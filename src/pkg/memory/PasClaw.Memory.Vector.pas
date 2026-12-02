(*
  PasClaw.Memory.Vector - hybrid FTS5 + sqlite-vec memory_search backend.

  Implements the same IMemoryIndex contract that PasClaw.Memory.Index
  serves over keyword-only FTS5, but routes through the localvector
  units (vendored in src/pkg/memory/localvector/) for the vector half:

    - LocalVector.VectorStore.IVectorStore wraps a SQLite database with
      parallel FTS5 (BM25) and vec0 (sqlite-vec / KNN) tables sharing
      the same row ids.
    - TEmbedder + TBertTokenizer run a sentence-transformer ONNX model
      locally -- MiniLM by default, ~90 MB of weights, 384-d output. No
      outbound API calls; embeddings never leave the host.
    - Search fuses the FTS5 and vec0 ranked id lists via Reciprocal
      Rank Fusion before returning hits.

  Open() returns False when any runtime piece is missing (sqlite-vec
  extension, ONNX Runtime DLL, model weights, vocab.txt). The caller --
  PasClaw.Tools.Memory -- falls back to the FTS-only NewMemoryIndex on
  False so missing provisioning never breaks memory_search, just
  degrades it. Provisioning itself lives in a future phase.

  Cache layout under PASCLAW_HOME (also where the provisioning phase
  will write the auto-downloaded artifacts):

    <home>/cache/localvector/
      onnxruntime.{so,dll,dylib}   ONNX Runtime -- Linux/macOS users
                                   install via system pkg manager
                                   until the auto-downloader extends
                                   beyond win-x64 (LocalVector.OrtProvision
                                   only auto-fetches win-x64 today).
      vec0.{so,dll,dylib}          sqlite-vec extension. Provisioning fetches.
      models/<modelKey>/
        model.onnx                 sentence-transformer weights
        vocab.txt                  BERT WordPiece vocab

  Model selection defaults to MiniLM (DEFAULT_MODEL from
  LocalVector.Models). A config knob can expose the other registered
  models (bge, mxbai) once provisioning lands.
*)
unit PasClaw.Memory.Vector;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Memory.Index;

(* Construct an IMemoryIndex backed by the in-tree localvector hybrid
   store. Open() returns False if any provisioning piece is missing --
   callers should fall back to PasClaw.Memory.Index.NewMemoryIndex on
   False. *)
function NewVectorMemoryIndex: IMemoryIndex;

implementation

uses
  {$IFDEF FPC}SyncObjs,{$ELSE}System.SyncObjs,{$ENDIF}
  LocalVector.VectorStore,
  LocalVector.Embedder,
  LocalVector.Tokenizer,
  LocalVector.Models,
  LocalVector.OrtProvision,
  PasClaw.Config,
  PasClaw.Utils,
  PasClaw.Logger,
  PasClaw.Memory.Rerank.Serve;   { optional cross-encoder rerank stage }

const
  { Bound the embedder's sequence length so a giant memory file doesn't
    burn seconds per chunk. 256 tokens covers a paragraph comfortably
    and matches localvector's own default. }
  MAX_SEQ_LEN = 256;

type
  TVectorMemoryIndex = class(TInterfacedObject, IMemoryIndex)
  private
    FStore:     IVectorStore;
    FEmbedder:  TEmbedder;
    FTokenizer: TBertTokenizer;
    FModelSpec: TModelSpec;
    FOpen:      Boolean;
    FLastError: string;
    FDbPath:    string;
    procedure OpenStoreAt(const DbPath: string);
    function CacheDir: string;
    function VecExtPath: string;
    function ModelOnnxPath: string;
    function VocabPath: string;
    function EmbedText(const T: string): TArray<Single>;
  public
    constructor Create;
    destructor  Destroy; override;
    function  Open(const DbPath: string): Boolean;
    procedure Close;
    procedure SyncDir(const Dir: string);
    function  Search(const Query: string; K: Integer): TMemoryHitArray;
    function LastError: string;
  end;

constructor TVectorMemoryIndex.Create;
begin
  inherited Create;
  if not FindModelSpec(DEFAULT_MODEL, FModelSpec) then
    { Should never happen -- DEFAULT_MODEL is hard-coded in the registry.
      If localvector ever drops the default we'd want loud failure. }
    raise Exception.CreateFmt(
      'localvector default model "%s" not in registry', [DEFAULT_MODEL]);
end;

destructor TVectorMemoryIndex.Destroy;
begin
  Close;
  FEmbedder.Free;
  FTokenizer.Free;
  inherited;
end;

function TVectorMemoryIndex.CacheDir: string;
{ Two JoinPath calls (not a single `'cache/localvector'` literal)
  because on Windows JoinPath only inserts a PathDelim BETWEEN the
  two args; an embedded `/` inside one of them survives, producing
  mixed-separator paths like `C:\...\.pasclaw\cache/localvector` that
  ForceDirectories and CreateFile then disagree about. Same root
  cause Codex / user reported on PR #168's provisioning trace. }
begin
  Result := JoinPath(JoinPath(GetHome, 'cache'), 'localvector');
end;

function TVectorMemoryIndex.VecExtPath: string;
{ sqlite-vec extension. SQLite's load_extension takes the path WITHOUT
  the platform suffix and adds the right one (.so / .dll / .dylib),
  but it's clearer to record the actual filename we expect on disk. }
begin
  {$IFDEF MSWINDOWS}
  Result := JoinPath(CacheDir, 'vec0.dll');
  {$ELSE}
    {$IFDEF DARWIN}
    Result := JoinPath(CacheDir, 'vec0.dylib');
    {$ELSE}
    Result := JoinPath(CacheDir, 'vec0.so');
    {$ENDIF}
  {$ENDIF}
end;

function TVectorMemoryIndex.ModelOnnxPath: string;
begin
  Result := JoinPath(JoinPath(JoinPath(CacheDir, 'models'),
                              FModelSpec.SubDir), 'model.onnx');
end;

function TVectorMemoryIndex.VocabPath: string;
begin
  Result := JoinPath(JoinPath(JoinPath(CacheDir, 'models'),
                              FModelSpec.SubDir), 'vocab.txt');
end;

function TVectorMemoryIndex.EmbedText(const T: string): TArray<Single>;
var
  TokenIds: TArray<Int64>;
begin
  TokenIds := FTokenizer.Encode(UnicodeString(T), MAX_SEQ_LEN);
  Result := FEmbedder.Embed(TokenIds, FModelSpec.Pooling,
                            FModelSpec.NeedsTokenTypeIds,
                            {ANormalize=} True,
                            {AVerbose=}  False);
end;

function TVectorMemoryIndex.Open(const DbPath: string): Boolean;
{ Returns False (silently, with one debug-level log line per missing
  piece) rather than raising so PasClaw.Tools.Memory can degrade to
  the FTS-only path without a stack trace landing in the agent
  transcript. Every failure mode here is "operator hasn't provisioned
  the runtime artifacts yet" -- expected for now. }
begin
  Result := False;
  if FOpen then Exit(True);
  FLastError := '';
  { These three are provisioning gaps, not SQLite problems. Recording
    them keeps the caller from attributing a missing ONNX model to a
    missing SQLite library. }
  if not FileExists(VecExtPath) then
  begin
    FLastError := 'sqlite-vec extension not found at ' + VecExtPath;
    LogDebug('vector memory: sqlite-vec extension not found at %s -- ' +
             'falling back to FTS5-only', [VecExtPath]);
    Exit;
  end;
  if not FileExists(ModelOnnxPath) then
  begin
    FLastError := 'embedding model not found at ' + ModelOnnxPath;
    LogDebug('vector memory: embedding model not found at %s -- ' +
             'falling back to FTS5-only', [ModelOnnxPath]);
    Exit;
  end;
  if not FileExists(VocabPath) then
  begin
    FLastError := 'tokenizer vocab not found at ' + VocabPath;
    LogDebug('vector memory: tokenizer vocab not found at %s -- ' +
             'falling back to FTS5-only', [VocabPath]);
    Exit;
  end;
  try
    { ONNX Runtime: try the cache dir first (where provisioning will
      drop it), then let the system loader try (LD_LIBRARY_PATH /
      system libonnxruntime). AAllowDownload stays False here -- the
      agent transcript is the wrong place to surface a multi-hundred-MB
      download.

      EnsureOnnxRuntime raises on every "couldn't find the runtime"
      path, so we sit inside the outer try/except. }
    EnsureOnnxRuntime(CacheDir, {AAllowDownload=} False, {AVerbose=} False);

    FTokenizer := TBertTokenizer.Create(VocabPath, FModelSpec.DoLowerCase);
    FEmbedder  := TEmbedder.Create(ModelOnnxPath);
    FEmbedder.Load({AVerbose=} False);

    OpenStoreAt(DbPath);

    FOpen  := True;
    Result := True;
    LogDebug('vector memory: opened %s with model %s (dim=%d)',
             [DbPath, FModelSpec.Key, FModelSpec.Dim]);
  except
    on E: Exception do
    begin
      LogDebug('vector memory open failed: %s -- falling back to FTS5-only',
               [E.Message]);
      FLastError := E.Message;
      Close;
      Result := False;
    end;
  end;
end;

function TVectorMemoryIndex.LastError: string;
begin
  Result := FLastError;
end;

procedure TVectorMemoryIndex.Close;
begin
  if FStore <> nil then
  begin
    try FStore.CloseStore; except end;
    FStore := nil;
  end;
  FOpen := False;
end;

procedure TVectorMemoryIndex.OpenStoreAt(const DbPath: string);
begin
  FDbPath := DbPath;
  FStore := CreateVectorStore;
  FStore.OpenStore(DbPath, VecExtPath);
  FStore.InitSchema(FModelSpec.Dim, FModelSpec.Key);
end;

var
  { One sync at a time in this process: a rebuild deletes the store file
    another search may be about to fill. }
  GSyncLock: TCriticalSection;

{ What the index was built from: each note's path, size and modification
  time, one per line, sorted. Equal signatures, nothing to redo. }
function NotesSignature(Files: TStringList): string;
var
  i: Integer;
  Dt: TDateTime;
  Size: Int64;
  Sr: TSearchRec;
begin
  Result := '';
  for i := 0 to Files.Count - 1 do
  begin
    Size := -1;
    if FindFirst(Files[i], faAnyFile, Sr) = 0 then
    begin
      Size := Sr.Size;
      FindClose(Sr);
    end;
    if not FileAge(Files[i], Dt) then Dt := 0;
    Result := Result + Files[i] + '|' + IntToStr(Size) + '|' +
              FormatDateTime('yyyymmddhhnnsszzz', Dt) + #10;
  end;
end;

procedure InternalFindMdFiles(L: TStringList; const Dir: string);
{ Recursively collect *.md files. Standalone inside this unit --
  PasClaw.Memory.Index doesn't expose its own walker and reusing it
  would tighten the unit-dependency direction we don't want yet. }
var
  Rec: TSearchRec;
  Sub: string;
begin
  if FindFirst(JoinPath(Dir, '*'), faAnyFile, Rec) = 0 then
  try
    repeat
      if (Rec.Name = '.') or (Rec.Name = '..') then Continue;
      Sub := JoinPath(Dir, Rec.Name);
      if (Rec.Attr and faDirectory) <> 0 then
        InternalFindMdFiles(L, Sub)
      else if SameText(ExtractFileExt(Rec.Name), '.md') then
        L.Add(Sub);
    until FindNext(Rec) <> 0;
  finally
    FindClose(Rec);
  end;
end;

procedure TVectorMemoryIndex.SyncDir(const Dir: string);
{ Walk *.md files in Dir; chunk, embed, batch-add into the store.

  Rebuilt from scratch when the notes changed, left alone when they did
  not. The store has no per-file delete, so the rebuild is a new file:
  the old one is deleted and every note embedded again (MiniLM is ~5 ms
  a chunk; a memory dir of hundreds of small notes is well under a
  second). What it was built from -- each note's path, size and mtime --
  is kept next to the store (<db>.sync), so a search with nothing new
  re-embeds nothing.

  This once appended every note's chunks on EVERY call, and memory_search
  calls it on every search: the store held each note once per search
  ever run, the copies crowded everything else out of the candidate
  pool, and each search re-embedded the whole directory. }
var
  Files: TStringList;
  i, j: Integer;
  Body, Sig, SigPath: string;
  Chunks: TArray<string>;
  Emb: TArray<Single>;
  Skipped: Boolean;
begin
  if not FOpen then Exit;

  GSyncLock.Enter;
  Files := TStringList.Create;
  try
    { Open was outside the lock: another search may have rebuilt the store
      since, deleting the file this connection holds. A signature it wrote
      describes the NEW file, so reconnect before trusting one (Codex P2,
      PR #671). }
    try FStore.CloseStore; except end;
    FStore := nil;
    OpenStoreAt(FDbPath);

    if DirectoryExists(Dir) then
      InternalFindMdFiles(Files, Dir);
    Files.Sort;
    Sig := NotesSignature(Files);
    SigPath := FDbPath + '.sync';
    if FileExists(SigPath) then
      try
        if ReadFileText(SigPath) = Sig then Exit;   { nothing changed }
      except
        { unreadable: rebuild }
      end;

    { Start over in a fresh file. A store another process still holds
      open can't be deleted on Windows: keep it, rebuild next time. }
    try FStore.CloseStore; except end;
    FStore := nil;
    DeleteFile(FDbPath + '-wal');
    DeleteFile(FDbPath + '-shm');
    DeleteFile(FDbPath + '-journal');
    DeleteFile(SigPath);
    if FileExists(FDbPath) and not DeleteFile(FDbPath) then
    begin
      LogDebug('vector memory: %s is in use -- rebuilding on a later search', [FDbPath]);
      OpenStoreAt(FDbPath);
      Exit;
    end;
    OpenStoreAt(FDbPath);

    Skipped := False;
    FStore.BeginBatch;
    try
      for i := 0 to Files.Count - 1 do
      begin
        try
          Body := ReadFileText(Files[i]);
        except
          { Unreadable file -- log and skip rather than tear down the
            whole sync (one borked memory note shouldn't break
            search). }
          on E: Exception do
          begin
            LogDebug('vector memory: skipping %s -- %s',
                     [Files[i], E.Message]);
            Skipped := True;
            Continue;
          end;
        end;
        Chunks := ChunkText(Body, 'paragraphs');
        for j := 0 to High(Chunks) do
        begin
          try
            Emb := EmbedText(Chunks[j]);
            FStore.AddChunk(Files[i], j, Chunks[j], Emb);
          except
            on E: Exception do
            begin
              LogDebug('vector memory: skipping chunk %d of %s -- %s',
                       [j, Files[i], E.Message]);
              Skipped := True;
            end;
          end;
        end;
      end;
      FStore.CommitBatch;
      { Recorded only once the whole build is in: one with a note or a
        chunk left out (unreadable, an embedding that failed) is redone on
        the next search instead of standing as complete (Codex P2, PR #671). }
      if not Skipped then
        try WriteFileText(SigPath, Sig); except end;
    except
      on E: Exception do
      begin
        LogDebug('vector memory: SyncDir failed mid-batch -- %s', [E.Message]);
        try FStore.CommitBatch; except end;
      end;
    end;
  finally
    Files.Free;
    GSyncLock.Leave;
  end;
end;

function TVectorMemoryIndex.Search(const Query: string; K: Integer): TMemoryHitArray;
var
  Emb: TArray<Single>;
  Hits: TSearchHits;
  i: Integer;
begin
  SetLength(Result, 0);
  if not FOpen then Exit;
  try
    Emb := EmbedText(Query);
  except
    on E: Exception do
    begin
      LogDebug('vector memory: query embedding failed -- %s', [E.Message]);
      Exit;
    end;
  end;
  { RerankedStoreSearch is a plain hybrid search when reranking is off, and a
    widen -> cross-encoder rescore -> truncate-to-K pass when it's on. }
  Hits := RerankedStoreSearch(GetHome, Query, Emb, FStore, smHybrid, K);
  SetLength(Result, Length(Hits));
  for i := 0 to High(Hits) do
  begin
    Result[i].Path    := Hits[i].Source;
    Result[i].Score   := Hits[i].Score;
    { localvector returns the chunk text itself as the "snippet"; that
      gives the model the same kind of context the FTS path's
      bm25-highlighted snippet does without the highlighting markup. }
    Result[i].Snippet := Hits[i].Text;
  end;
end;

function NewVectorMemoryIndex: IMemoryIndex;
begin
  Result := TVectorMemoryIndex.Create;
end;

initialization
  GSyncLock := TCriticalSection.Create;

finalization
  GSyncLock.Free;

end.
