(*
  PasClaw.Tools.KB - registers the knowledgebase tools (kb_search, kb_get).

  The knowledgebase is the operator-curated document corpus managed by
  `pasclaw kb add/sync` (PasClaw.Cmd.KB / PasClaw.KB.Index) — reference
  documents, NOT conversation memory (that's memory_search).

  The tools are a live source on the registry, asked on every lookup:
  when no kb.db exists, or it has no registered sources, neither tool is
  listed — the model never sees a knowledgebase it can't use — and one
  made while PasClaw runs (the web UI's KB tab, `pasclaw kb add`) is
  listed on the next request. They were registered once at start, so a
  knowledge base added to a running gateway had no kb_search until a
  restart, and the model, asked to search it, went looking with
  tool_search and called db_tables instead. When sources exist the tool
  description embeds the live corpus size so the model knows the KB
  is worth consulting.

  kb_search returns path#cN citations; kb_get expands a citation into
  the chunk text plus a window of neighbouring chunks, so the model can
  search cheap (snippets) and then pull exactly the context it needs.

  Unlike memory_search there is NO implicit sync on the query path:
  KB corpora can be thousands of chunks and (when the vector runtime
  is provisioned) re-embedding is expensive. `pasclaw kb sync` is the
  explicit refresh; the tool descriptions say so.
*)
unit PasClaw.Tools.KB;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry;

procedure RegisterKBTools(R: TToolRegistry);

implementation

uses
  Classes, SyncObjs, DateUtils,
  PasClaw.JSON,
  PasClaw.Utils,
  PasClaw.Logger,
  PasClaw.KB.Index;

function ParseStringArg(const ArgsJSON, Field: string; out V: string): Boolean;
var
  Obj: TJsonObject;
begin
  Result := False;
  V := '';
  if Trim(ArgsJSON) = '' then Exit;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
    if Obj = nil then Exit;
    try
      V := Obj.GetStr(Field, '');
      Result := V <> '';
    finally
      Obj.Free;
    end;
  except
    Result := False;
  end;
end;

function ParseIntArg(const ArgsJSON, Field: string; Default: Integer): Integer;
var
  Obj: TJsonObject;
begin
  Result := Default;
  if Trim(ArgsJSON) = '' then Exit;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
    if Obj = nil then Exit;
    try
      if Obj.Has(Field) then Result := Obj.GetInt(Field, Default);
    finally
      Obj.Free;
    end;
  except
    Result := Default;
  end;
end;

function Tool_KBSearch(const ArgsJSON: string; out ErrMsg: string): string;
const
  DefaultK = 5;
  MaxK     = 25;
var
  Query: string;
  K, i:  Integer;
  Idx:   IKBIndex;
  Hits:  TKBHitArray;
  Lines: TStringList;
begin
  ErrMsg := '';
  Result := '';

  if not ParseStringArg(ArgsJSON, 'query', Query) then
  begin
    ErrMsg := 'missing required argument: query';
    Exit;
  end;
  K := ParseIntArg(ArgsJSON, 'k', DefaultK);
  if K < 1    then K := 1;
  if K > MaxK then K := MaxK;

  Idx := NewKBIndex;
  if not Idx.Open(DefaultKBDbPath) then
  begin
    { LastError must be read before the interface is released -- the
      release destroys the object holding it. }
    ErrMsg := 'knowledgebase unavailable (' +
              SqliteOpenFailureReason(Idx.LastError) + ')';
    Idx := nil;
    Exit;
  end;
  try
    Hits := Idx.Search(Query, K);
  finally
    Idx := nil;  { interface release closes the DB }
  end;

  if Length(Hits) = 0 then
    Exit(Format('(no knowledgebase matches for %s — if documents changed ' +
                'recently the operator may need to run `pasclaw kb sync`)',
                [Query]));

  Lines := TStringList.Create;
  try
    Lines.Add(Format('%d knowledgebase match(es) for %s:', [Length(Hits), Query]));
    Lines.Add('');
    for i := 0 to High(Hits) do
    begin
      Lines.Add(Format('%s#c%d  (score=%.3f)',
                       [Hits[i].Path, Hits[i].ChunkNo, Hits[i].Score]));
      Lines.Add('  ' + Hits[i].Snippet);
      if i < High(Hits) then Lines.Add('');
    end;
    Result := Lines.Text;
  finally
    Lines.Free;
  end;

  LogDebug('kb_search query=%s k=%d hits=%d', [Query, K, Length(Hits)]);
end;

function Tool_KBGet(const ArgsJSON: string; out ErrMsg: string): string;
const
  DefaultWindow = 1;
  MaxWindow     = 5;
var
  Path:    string;
  ChunkNo: Integer;
  Window:  Integer;
  Idx:     IKBIndex;
begin
  ErrMsg := '';
  Result := '';

  if not ParseStringArg(ArgsJSON, 'path', Path) then
  begin
    ErrMsg := 'missing required argument: path';
    Exit;
  end;
  ChunkNo := ParseIntArg(ArgsJSON, 'chunk', -1);
  if ChunkNo < 0 then
  begin
    ErrMsg := 'missing required argument: chunk (the cN number from a kb_search hit)';
    Exit;
  end;
  Window := ParseIntArg(ArgsJSON, 'window', DefaultWindow);
  if Window < 0 then Window := 0;
  if Window > MaxWindow then Window := MaxWindow;

  Idx := NewKBIndex;
  if not Idx.Open(DefaultKBDbPath) then
  begin
    { LastError must be read before the interface is released -- the
      release destroys the object holding it. }
    ErrMsg := 'knowledgebase unavailable (' +
              SqliteOpenFailureReason(Idx.LastError) + ')';
    Idx := nil;
    Exit;
  end;
  try
    Result := Idx.GetChunks(Path, ChunkNo, Window);
  finally
    Idx := nil;
  end;

  if Result = '' then
    Result := Format('(no chunk %d for %s in the knowledgebase — use the ' +
                     'exact path and cN number from a kb_search result)',
                     [ChunkNo, Path]);
  LogDebug('kb_get path=%s chunk=%d window=%d', [Path, ChunkNo, Window]);
end;

var
  GKBLock:  TCriticalSection = nil;
  GKBSig:   string = '';
  GKBAt:    TDateTime = 0;
  GKBTools: TToolList = nil;

(* kb.db as a signature: the active workspace's path, its size and time, and
   SQLite's file change counter (header bytes 24-27, raised by every commit
   in rollback-journal mode, which kb.db uses) -- a small document added
   within the same second fits in pages the new database already had, so
   size and time alone missed it. 'none' when it is not there. *)
function KBSignature(const P: string): string;
var
  Info: TSearchRec;
  F: TFileStream;
  Hdr: array[0..27] of Byte;
begin
  Result := P + '|';
  if FindFirst(P, faAnyFile, Info) <> 0 then Exit(Result + 'none');
  try
    Result := Result + IntToStr(Info.Size) + ':' + DateTimeKey(SearchRecDateTime(Info));
  finally
    FindClose(Info);
  end;
  try
    F := TFileStream.Create(P, fmOpenRead or fmShareDenyNone);
    try
      if F.Read(Hdr, SizeOf(Hdr)) = SizeOf(Hdr) then
        Result := Result + ':' + IntToStr(Hdr[24]) + '.' + IntToStr(Hdr[25]) +
                  '.' + IntToStr(Hdr[26]) + '.' + IntToStr(Hdr[27]);
    finally
      F.Free;
    end;
  except
    { unreadable: size and time only }
  end;
end;

function KBTool(const AName, ADesc, ASchema: string; H: TToolHandler): TTool;
begin
  Result := Default(TTool);
  Result.Name        := AName;
  Result.Description := ADesc;
  Result.Schema      := ASchema;
  Result.Handler     := H;
  Result.IsCore      := True;
  Result.Category    := tcReadOnly;
end;

(* The two tools for the knowledge base as it is now, or Prev when kb.db is
   there but will not open: a knowledge base that was readable and broke
   keeps its tools, so a call says why (the driver's reason) instead of the
   tool vanishing. None when there is no kb.db (and none is made) or it has
   no sources. *)
function BuildKBTools(const P: string; const Prev: TToolList): TToolList;
var
  Idx:    IKBIndex;
  S:      TKBStats;
  Opened: Boolean;
  Sized:  string;
begin
  Result := nil;
  if not FileExists(P) then Exit;
  Idx := NewKBIndex;
  try
    Opened := Idx.Open(P);
    if Opened then S := Idx.Stats;
  finally
    Idx := nil;
  end;
  if not Opened then Exit(Copy(Prev));
  if S.Sources = 0 then Exit;

  Sized := Format('%d document(s) in %d chunk(s) from %d source(s)',
                  [S.Files, S.Chunks, S.Sources]);
  SetLength(Result, 2);
  Result[0] := KBTool('kb_search',
    'Search the operator''s knowledgebase — a curated set of reference ' +
    'documents (manuals, books, source code) indexed for retrieval; ' +
    'currently ' + Sized + '. Use it whenever the question may be ' +
    'answered by those documents. Returns up to k hits as path#cN + ' +
    'snippet + score; pass interesting hits to kb_get for full context. ' +
    'The index refreshes only via `pasclaw kb sync`.',
    '{"type":"object",' +
    '"properties":{' +
    '"query":{"type":"string","description":"Search query — plain natural language is fine."},' +
    '"k":{"type":"integer","minimum":1,"maximum":25,"description":"Max results (default 5)."}' +
    '},"required":["query"]}',
    Tool_KBSearch);
  Result[1] := KBTool('kb_get',
    'Fetch full chunk text from the knowledgebase around a kb_search hit. ' +
    'Give the exact path and cN chunk number from a hit; window controls ' +
    'how many neighbouring chunks are included on each side (default 1).',
    '{"type":"object",' +
    '"properties":{' +
    '"path":{"type":"string","description":"Document path exactly as returned by kb_search."},' +
    '"chunk":{"type":"integer","minimum":0,"description":"Chunk number (the N in #cN)."},' +
    '"window":{"type":"integer","minimum":0,"maximum":5,"description":"Neighbour chunks each side (default 1)."}' +
    '},"required":["path","chunk"]}',
    Tool_KBGet);
end;

function KBTools: TToolList;
const
  { Stats again at least this often, for a change that kept kb.db's size
    and second. }
  KB_RECHECK_MS = 30000;
var
  P, Sig: string;
  Now_: TDateTime;
begin
  P := DefaultKBDbPath;
  Sig := KBSignature(P);
  Now_ := Now;
  GKBLock.Acquire;
  try
    if (Sig = GKBSig) and (MilliSecondsBetween(Now_, GKBAt) < KB_RECHECK_MS) then
      Exit(Copy(GKBTools));
    GKBTools := BuildKBTools(P, GKBTools);
    { Opening kb.db can write its schema: the signature after, so that
      write does not count as a change next time. }
    GKBSig := KBSignature(P);
    GKBAt := Now_;
    Result := Copy(GKBTools);
  finally
    GKBLock.Release;
  end;
end;

procedure RegisterKBTools(R: TToolRegistry);
begin
  if R <> nil then R.AddDynamicSource(KBTools);
end;

initialization
  GKBLock := TCriticalSection.Create;

finalization
  FreeAndNil(GKBLock);

end.
