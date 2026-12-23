(*
  PasClaw.Client.LocalModel.Files - the models folder, and fetching into it.

  A download is one model from one Hugging Face repository: the file list
  is read first (sizes and SHA-256 hashes come from it), then each part is
  fetched to "<name>.part", checked, and renamed. Stopping keeps the .part
  file, and the next start continues it with a Range request. A part whose
  size or hash is wrong is thrown away.

  Only https://huggingface.co is asked (the Hub argument exists so the tests
  can stand in a local server), and only for the repository and file the
  caller names -- nothing is fetched until Start. Hugging Face answers a
  file request with a redirect to its own storage, which is followed.

  HTTP is PasClaw.Client.Api's HttpGetTo. No UI: Status is a copy for a
  timer to draw. See docs/local-models.md.
*)
unit PasClaw.Client.LocalModel.Files;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.Client.LocalModel;

type
  (* One model in the folder: a .gguf, or a sharded one by its first part. *)
  TLocalFile = record
    FileName: string;      { the first part }
    Path: string;
    Bytes: Int64;          { all parts there are }
    Parts: Integer;
    Complete: Boolean;     { every part is there }
    Partial: Boolean;      { a download of it was stopped part-way }
  end;
  TLocalFiles = array of TLocalFile;

(* <PASCLAW_HOME or ~/.pasclaw>/models *)
function LocalDefaultModelsDir: string;
function ListLocalModels(const Dir: string): TLocalFiles;
(* Every part of the model, and any .part left of it. FileName is a name
   inside Dir, never a path. *)
function DeleteLocalModel(const Dir, FileName: string; out Err: string): Boolean;
(* Where a stopped download picks up: the .part file's size, or 0 when it
   is larger than the file should be (it is then of no use). *)
function ResumeOffset(PartBytes, ExpectedBytes: Int64): Int64;

type
  TLocalDownloadState = (ldIdle, ldListing, ldDownloading, ldVerifying,
    ldDone, ldFailed, ldStopped);

  TLocalDownloadStatus = record
    State: TLocalDownloadState;
    RepoId: string;
    RepoPath: string;
    Part: Integer;          { 1-based, the part in hand }
    Parts: Integer;
    Done: Int64;            { bytes on disk, all parts }
    Total: Int64;
    BytesPerSec: Double;
    Error: string;
    FileName: string;       { the model's first part, once known }
    Verified: Boolean;      { every part was hashed and matched its SHA-256 }
  end;

  TLocalDownload = class
  private
    FHub: string;
    FDir: string;
    FLock: TCriticalSection;
    FStatus: TLocalDownloadStatus;
    FThread: TThread;
    FStop: Boolean;
    FBase: Int64;           { bytes of the parts already finished }
    FTick: TDateTime;
    FTickBytes: Int64;
    function Stopped: Boolean;
    procedure Fail(const Msg: string);
    procedure SetState(S: TLocalDownloadState);
    procedure Run;
    function FetchPart(const Part: TLocalHubPart; Index: Integer;
      out Checked: Boolean; out Err: string): Boolean;
    function HashOf(const Path: string; out Sum, Err: string): Boolean;
  public
    constructor Create(const Hub, ModelsDir: string);
    destructor Destroy; override;
    (* False when one is already running, or the names are not a repository
       and a .gguf path. *)
    function Start(const RepoId, RepoPath: string): Boolean;
    (* Ends it, keeping what arrived. Waits for the thread. *)
    procedure Stop;
    function Busy: Boolean;
    function Status: TLocalDownloadStatus;
    (* Called by the writing stream as bytes arrive. *)
    procedure Progress(Count: Integer);
    property ModelsDir: string read FDir;
  end;

  (* A question to the hub that is not a download: a search, or a
     repository's files. Run on a thread; the answer waits in Status. *)
  TLocalHubQuery = class
  private
    FHub: string;
    FLock: TCriticalSection;
    FThread: TThread;
    FURL: string;
    FBusy: Boolean;
    FDone: Boolean;
    FBody: string;
    FError: string;
    FTag: string;
    FStop: Boolean;
    function Stopped: Boolean;
    procedure Run;
  public
    constructor Create(const Hub: string);
    destructor Destroy; override;
    function Search(const Query: string): Boolean;
    function Files(const RepoId: string): Boolean;
    function Busy: Boolean;
    (* True once, when an answer has arrived since the last call: Tag is
       what was asked ("search:<query>" or "files:<repo>"). *)
    function Take(out Tag, Body, Err: string): Boolean;
  end;

function LocalDownloadText(const S: TLocalDownloadStatus): string;

implementation

uses
  DateUtils,
  PasClaw.Client.Api;

type
  TDownloadThread = class(TThread)
  private
    FOwner: TLocalDownload;
  protected
    procedure Execute; override;
  end;

  TQueryThread = class(TThread)
  private
    FOwner: TLocalHubQuery;
  protected
    procedure Execute; override;
  end;

  { Appends to the part file and tells the download how far it is. }
  TPartStream = class(TFileStream)
  private
    FOwner: TLocalDownload;
  public
    function Write(const Buffer; Count: Longint): Longint; override;
  end;

function TPartStream.Write(const Buffer; Count: Longint): Longint;
begin
  Result := inherited Write(Buffer, Count);
  if Result > 0 then FOwner.Progress(Result);
end;

procedure TDownloadThread.Execute;
begin
  FOwner.Run;
end;

procedure TQueryThread.Execute;
begin
  FOwner.Run;
end;

(* What a hub answered, as text: it sends UTF-8. *)
function StreamText(M: TMemoryStream): string;
{$IFDEF FPC}
var
  A: AnsiString;
begin
  SetLength(A, M.Size);
  if M.Size > 0 then Move(M.Memory^, A[1], M.Size);
  Result := string(A);
end;
{$ELSE}
var
  B: TBytes;
begin
  SetLength(B, M.Size);
  if M.Size > 0 then Move(M.Memory^, B[0], M.Size);
  Result := TEncoding.UTF8.GetString(B);
end;
{$ENDIF}

function SizeOfFile(const Path: string): Int64;
var
  FS: TFileStream;
begin
  Result := -1;
  if not FileExists(Path) then Exit;
  try
    FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
    try
      Result := FS.Size;
    finally
      FS.Free;
    end;
  except
  end;
end;

function LocalDefaultModelsDir: string;
var
  Home: string;
begin
  Home := SysUtils.GetEnvironmentVariable('PASCLAW_HOME');
  if Home = '' then
  begin
    Home := SysUtils.GetEnvironmentVariable('USERPROFILE');
    if Home = '' then Home := SysUtils.GetEnvironmentVariable('HOME');
    if Home = '' then Home := GetCurrentDir;
    Home := IncludeTrailingPathDelimiter(Home) + '.pasclaw';
  end;
  Result := IncludeTrailingPathDelimiter(Home) + 'models';
end;

function ResumeOffset(PartBytes, ExpectedBytes: Int64): Int64;
begin
  if PartBytes <= 0 then Exit(0);
  if (ExpectedBytes > 0) and (PartBytes > ExpectedBytes) then Exit(0);
  Result := PartBytes;
end;

function ListLocalModels(const Dir: string): TLocalFiles;
var
  SR: TSearchRec;
  Names: TStringList;
  I, J, N, Index, Total, Width: Integer;
  D, Prefix, Base, Name: string;
  Parts: TLocalStrings;
  F: TLocalFile;
  Sz: Int64;
begin
  SetLength(Result, 0);
  if (Dir = '') or not DirectoryExists(Dir) then Exit;
  Base := IncludeTrailingPathDelimiter(Dir);
  Names := TStringList.Create;
  try
    if FindFirst(Base + '*', faAnyFile, SR) = 0 then
      try
        repeat
          if (SR.Attr and faDirectory) <> 0 then Continue;
          Name := SR.Name;
          if SameText(ExtractFileExt(Name), '.part') then
            Name := Copy(Name, 1, Length(Name) - 5);
          if not SameText(ExtractFileExt(Name), '.gguf') then Continue;
          { a sharded model is one entry, under its first part }
          if SplitShardName(Name, D, Prefix, Index, Total, Width) then
          begin
            Parts := ShardPaths(Name);
            Name := Parts[0];
          end;
          if Names.IndexOf(Name) < 0 then Names.Add(Name);
        until FindNext(SR) <> 0;
      finally
        SysUtils.FindClose(SR);
      end;
    Names.Sort;
    SetLength(Result, Names.Count);
    N := 0;
    for I := 0 to Names.Count - 1 do
    begin
      F.FileName := Names[I];
      F.Path := Base + Names[I];
      F.Bytes := 0;
      F.Complete := True;
      F.Partial := False;
      Parts := ShardPaths(Names[I]);
      F.Parts := Length(Parts);
      for J := 0 to High(Parts) do
      begin
        Sz := SizeOfFile(Base + Parts[J]);
        if Sz >= 0 then
          F.Bytes := F.Bytes + Sz
        else
          F.Complete := False;
        Sz := SizeOfFile(Base + Parts[J] + '.part');
        if Sz >= 0 then
        begin
          F.Partial := True;
          F.Bytes := F.Bytes + Sz;
        end;
      end;
      Result[N] := F;
      Inc(N);
    end;
    SetLength(Result, N);
  finally
    Names.Free;
  end;
end;

function DeleteLocalModel(const Dir, FileName: string; out Err: string): Boolean;
var
  Parts: TLocalStrings;
  I: Integer;
  Base, P: string;
begin
  Result := False;
  Err := '';
  if (FileName = '') or (LocalFileNameOf(FileName) <> FileName) or
     not SameText(ExtractFileExt(FileName), '.gguf') then
  begin
    Err := 'not a model file name';
    Exit;
  end;
  Base := IncludeTrailingPathDelimiter(Dir);
  Parts := ShardPaths(FileName);
  Result := True;
  for I := 0 to High(Parts) do
  begin
    P := Base + Parts[I];
    if FileExists(P) and not SysUtils.DeleteFile(P) then
    begin
      Result := False;
      Err := 'could not delete ' + Parts[I] + ' (is the model loaded?)';
    end;
    if FileExists(P + '.part') then SysUtils.DeleteFile(P + '.part');
  end;
end;

function LocalDownloadText(const S: TLocalDownloadStatus): string;
begin
  case S.State of
    ldIdle: Result := '';
    ldListing: Result := 'Asking Hugging Face about ' + S.RepoId + '...';
    ldDownloading: Result := 'Downloading ' + LocalFileNameOf(S.RepoPath) + ': ' +
      LocalProgressText(S.Done, S.Total, S.BytesPerSec, S.Part, S.Parts);
    ldVerifying: Result := 'Checking ' + LocalFileNameOf(S.RepoPath) + ' (SHA-256)...';
    ldDone:
      if S.Verified then Result := 'Downloaded and checked: ' + S.FileName
      else Result := 'Downloaded, not checked (Hugging Face lists no SHA-256 for it): ' +
        S.FileName;
    ldFailed: Result := 'Download failed: ' + S.Error;
  else
    Result := 'Download stopped at ' + LocalProgressText(S.Done, S.Total, 0, 0, 0) +
      '. Download again to continue.';
  end;
end;

{ TLocalDownload }

constructor TLocalDownload.Create(const Hub, ModelsDir: string);
begin
  inherited Create;
  FHub := Hub;
  FDir := ModelsDir;
  FLock := TCriticalSection.Create;
  FStatus.State := ldIdle;
end;

destructor TLocalDownload.Destroy;
begin
  Stop;
  FreeAndNil(FLock);
  inherited;
end;

function TLocalDownload.Stopped: Boolean;
begin
  Result := FStop;
end;

function TLocalDownload.Busy: Boolean;
begin
  Result := (FThread <> nil) and not FThread.Finished;
end;

function TLocalDownload.Status: TLocalDownloadStatus;
begin
  FLock.Acquire;
  try
    Result := FStatus;
  finally
    FLock.Release;
  end;
end;

procedure TLocalDownload.SetState(S: TLocalDownloadState);
begin
  FLock.Acquire;
  try
    FStatus.State := S;
  finally
    FLock.Release;
  end;
end;

procedure TLocalDownload.Fail(const Msg: string);
begin
  FLock.Acquire;
  try
    if FStop then
      FStatus.State := ldStopped
    else
    begin
      FStatus.State := ldFailed;
      FStatus.Error := Msg;
    end;
    FStatus.BytesPerSec := 0;
  finally
    FLock.Release;
  end;
end;

function TLocalDownload.Start(const RepoId, RepoPath: string): Boolean;
var
  T: TDownloadThread;
begin
  Result := False;
  if Busy then Exit;
  if not ValidRepoId(RepoId) or not ValidRepoPath(RepoPath) then Exit;
  if FThread <> nil then
  begin
    FThread.WaitFor;
    FreeAndNil(FThread);
  end;
  FStop := False;
  FLock.Acquire;
  try
    FStatus.State := ldListing;
    FStatus.RepoId := RepoId;
    FStatus.RepoPath := RepoPath;
    FStatus.Part := 0;
    FStatus.Parts := 0;
    FStatus.Done := 0;
    FStatus.Total := 0;
    FStatus.BytesPerSec := 0;
    FStatus.Error := '';
    FStatus.FileName := '';
    FStatus.Verified := False;
  finally
    FLock.Release;
  end;
  T := TDownloadThread.Create(True);
  T.FOwner := Self;
  FThread := T;
  T.Start;
  Result := True;
end;

procedure TLocalDownload.Stop;
begin
  if FThread = nil then Exit;
  FStop := True;
  FThread.WaitFor;
  FreeAndNil(FThread);
end;

procedure TLocalDownload.Progress(Count: Integer);
var
  Ms: Int64;
begin
  FLock.Acquire;
  try
    FStatus.Done := FStatus.Done + Count;
    FTickBytes := FTickBytes + Count;
    Ms := MilliSecondsBetween(Now, FTick);
    if Ms >= 1000 then
    begin
      FStatus.BytesPerSec := FTickBytes / (Ms / 1000);
      FTick := Now;
      FTickBytes := 0;
    end;
  finally
    FLock.Release;
  end;
end;

(* The SHA-256 of a file, on the download thread: the status says
   "checking" and counts the bytes read, and Stop ends it. *)
function TLocalDownload.HashOf(const Path: string; out Sum, Err: string): Boolean;
var
  FS: TFileStream;
  H: TLocalSha256;
  Buf: array of Byte;
  N: Integer;
  Read_: Int64;
begin
  Result := False;
  Sum := '';
  Err := '';
  SetState(ldVerifying);
  try
    FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyWrite);
    try
      H.Init;
      SetLength(Buf, 1024 * 1024);
      Read_ := 0;
      repeat
        N := FS.Read(Buf[0], Length(Buf));
        if N > 0 then
        begin
          H.Update(Buf[0], N);
          Read_ := Read_ + N;
          FLock.Acquire;
          try
            FStatus.Done := FBase + Read_;
          finally
            FLock.Release;
          end;
        end;
        if FStop then
        begin
          Err := 'stopped';
          Exit;
        end;
      until N <= 0;
      Sum := H.Final;
      Result := True;
    finally
      FS.Free;
    end;
  except
    on E: Exception do
      Err := 'cannot read ' + Path + ': ' + E.Message;
  end;
end;

(* Checked: the part's bytes were hashed here and matched the SHA-256 the
   hub lists. A part with no listed hash is taken on its size alone and is
   not Checked. *)
function TLocalDownload.FetchPart(const Part: TLocalHubPart; Index: Integer;
  out Checked: Boolean; out Err: string): Boolean;
var
  Dest, Tmp, URL, Sum: string;
  Have, Offset: Int64;
  Out_: TPartStream;
  Status_, Tries: Integer;
  Ok: Boolean;
  FS: TFileStream;
begin
  Result := False;
  Checked := False;
  Err := '';
  Dest := IncludeTrailingPathDelimiter(FDir) + LocalFileNameOf(Part.Path);
  Tmp := Dest + '.part';
  FLock.Acquire;
  try
    FStatus.State := ldDownloading;
    FStatus.Part := Index + 1;
    FStatus.Done := FBase;
  finally
    FLock.Release;
  end;
  (* There already, the right size: nothing to fetch -- if it is the file.
     The size says little (a damaged file, or another repository's file of
     the same name, can have it), so the bytes are hashed when the hub
     lists a hash, and a file that does not match is replaced. *)
  Have := SizeOfFile(Dest);
  if (Have >= 0) and ((Part.Size <= 0) or (Have = Part.Size)) then
  begin
    if Part.Sha256 = '' then
    begin
      FBase := FBase + Have;
      Exit(True);
    end;
    if not HashOf(Dest, Sum, Err) then Exit;
    if SameText(Sum, Part.Sha256) then
    begin
      Checked := True;
      FBase := FBase + Have;
      Exit(True);
    end;
    if not SysUtils.DeleteFile(Dest) then
    begin
      Err := LocalFileNameOf(Dest) + ' is there but does not match its SHA-256, ' +
        'and cannot be replaced; delete it and download again';
      Exit;
    end;
    FLock.Acquire;
    try
      FStatus.State := ldDownloading;
      FStatus.Done := FBase;
    finally
      FLock.Release;
    end;
  end;
  URL := HubResolveURL(FHub, FStatus.RepoId, Part.Path);
  if not IsHubURL(FHub, URL) then
  begin
    Err := 'not a Hugging Face address';
    Exit;
  end;
  Tries := 0;
  repeat
    Inc(Tries);
    Offset := ResumeOffset(SizeOfFile(Tmp), Part.Size);
    if (Offset = 0) and FileExists(Tmp) then SysUtils.DeleteFile(Tmp);
    if (Part.Size > 0) and (Offset = Part.Size) then Break;   { it had all arrived }
    try
      if Offset > 0 then
      begin
        Out_ := TPartStream.Create(Tmp, fmOpenReadWrite or fmShareDenyWrite);
        Out_.Position := Out_.Size;
      end
      else
        Out_ := TPartStream.Create(Tmp, fmCreate);
    except
      on E: Exception do
      begin
        Err := 'cannot write ' + Tmp + ': ' + E.Message;
        Exit;
      end;
    end;
    Out_.FOwner := Self;
    FLock.Acquire;
    try
      FStatus.Done := FBase + Offset;
      FTick := Now;
      FTickBytes := 0;
    finally
      FLock.Release;
    end;
    try
      if Offset > 0 then
        Ok := HttpGetTo(URL, ['Range', 'bytes=' + IntToStr(Offset) + '-'], Out_,
          Stopped, 60000, Status_, Err)
      else
        Ok := HttpGetTo(URL, [], Out_, Stopped, 60000, Status_, Err);
    finally
      Out_.Free;
    end;
    if FStop then
    begin
      Err := 'stopped';
      Exit;
    end;
    if Ok and (Offset > 0) and (Status_ = 200) then
    begin
      { the server sent the whole file after what was there: start clean }
      SysUtils.DeleteFile(Tmp);
      Ok := False;
      Err := 'the server did not continue the download';
      if Tries < 2 then Continue;
    end;
    if (not Ok) and (Status_ = 416) and (Tries < 2) then
    begin
      SysUtils.DeleteFile(Tmp);   { what was kept is no part of this file }
      Continue;
    end;
    if not Ok then
    begin
      { an error page may have been written after the kept bytes }
      if (Status_ >= 300) and FileExists(Tmp) then
      begin
        if Offset > 0 then
          try
            FS := TFileStream.Create(Tmp, fmOpenReadWrite or fmShareDenyWrite);
            try
              FS.Size := Offset;
            finally
              FS.Free;
            end;
          except
          end
        else
          SysUtils.DeleteFile(Tmp);
      end;
      if Status_ = 401 then Err := 'Hugging Face asks for a sign-in for this file (a gated or private repository)'
      else if Status_ = 404 then Err := 'the file is not in the repository'
      else if Status_ = 429 then Err := 'Hugging Face is limiting requests; try again in a minute';
      Exit;
    end;
    Break;
  until Tries >= 2;
  Have := SizeOfFile(Tmp);
  if (Part.Size > 0) and (Have <> Part.Size) then
  begin
    if Have > Part.Size then SysUtils.DeleteFile(Tmp);
    Err := 'the download ended early (' + LocalBytesText(Have) + ' of ' +
      LocalBytesText(Part.Size) + '); download again to continue';
    Exit;
  end;
  if Part.Sha256 <> '' then
  begin
    if not HashOf(Tmp, Sum, Err) then Exit;
    if not SameText(Sum, Part.Sha256) then
    begin
      SysUtils.DeleteFile(Tmp);
      Err := 'the file does not match its SHA-256 and was deleted; download it again';
      Exit;
    end;
    Checked := True;
  end;
  if FileExists(Dest) then SysUtils.DeleteFile(Dest);
  if not RenameFile(Tmp, Dest) then
  begin
    Err := 'cannot rename ' + Tmp;
    Exit;
  end;
  FBase := FBase + Have;
  Result := True;
end;

procedure TLocalDownload.Run;
var
  Info: TMemoryStream;
  Status_, I: Integer;
  Err, URL, JSON: string;
  Parts: TLocalHubParts;
  Total: Int64;
  AllChecked, Checked: Boolean;
begin
  try
    if not ForceDirectories(FDir) then
    begin
      Fail('cannot create the models folder ' + FDir);
      Exit;
    end;
    URL := HubModelInfoURL(FHub, FStatus.RepoId);
    if not IsHubURL(FHub, URL) then
    begin
      Fail('not a Hugging Face address');
      Exit;
    end;
    Info := TMemoryStream.Create;
    try
      if not HttpGetTo(URL, ['Accept', 'application/json'], Info, Stopped, 30000,
           Status_, Err) then
      begin
        if Status_ = 404 then Err := 'no such repository on Hugging Face'
        else if Status_ = 401 then Err := 'the repository is private or gated'
        else if Status_ = 429 then Err := 'Hugging Face is limiting requests; try again in a minute';
        Fail('could not read the file list of ' + FStatus.RepoId + ': ' + Err);
        Exit;
      end;
      JSON := StreamText(Info);
    finally
      Info.Free;
    end;
    Parts := ParseHubParts(JSON, FStatus.RepoPath);
    if Length(Parts) = 0 then
    begin
      Fail(FStatus.RepoPath + ' (or one of its parts) is not in ' + FStatus.RepoId);
      Exit;
    end;
    Total := 0;
    AllChecked := True;
    for I := 0 to High(Parts) do
      Total := Total + Parts[I].Size;
    FBase := 0;
    FLock.Acquire;
    try
      FStatus.Parts := Length(Parts);
      FStatus.Total := Total;
      FStatus.FileName := LocalFileNameOf(Parts[0].Path);
    finally
      FLock.Release;
    end;
    for I := 0 to High(Parts) do
    begin
      if FStop then
      begin
        Fail('stopped');
        Exit;
      end;
      if not FetchPart(Parts[I], I, Checked, Err) then
      begin
        if HubRepoGated(JSON) and (Pos('sign-in', Err) > 0) then
          Err := Err + '. Gated repositories are not supported yet';
        Fail(Err);
        Exit;
      end;
      if not Checked then AllChecked := False;
    end;
    FLock.Acquire;
    try
      FStatus.State := ldDone;
      FStatus.Done := FStatus.Total;
      FStatus.BytesPerSec := 0;
      FStatus.Verified := AllChecked;
    finally
      FLock.Release;
    end;
  except
    on E: Exception do Fail(E.Message);
  end;
end;

{ TLocalHubQuery }

constructor TLocalHubQuery.Create(const Hub: string);
begin
  inherited Create;
  FHub := Hub;
  FLock := TCriticalSection.Create;
end;

destructor TLocalHubQuery.Destroy;
begin
  FStop := True;
  if FThread <> nil then
  begin
    FThread.WaitFor;
    FreeAndNil(FThread);
  end;
  FreeAndNil(FLock);
  inherited;
end;

function TLocalHubQuery.Stopped: Boolean;
begin
  Result := FStop;
end;

function TLocalHubQuery.Busy: Boolean;
begin
  FLock.Acquire;
  try
    Result := FBusy;
  finally
    FLock.Release;
  end;
end;

procedure TLocalHubQuery.Run;
var
  Body: TMemoryStream;
  Status_: Integer;
  Err: string;
  Ok: Boolean;
begin
  Err := '';
  Ok := False;
  Body := TMemoryStream.Create;
  try
    try
      if not IsHubURL(FHub, FURL) then
        Err := 'not a Hugging Face address'
      else
      begin
        Ok := HttpGetTo(FURL, ['Accept', 'application/json'], Body, Stopped, 30000,
          Status_, Err);
        if not Ok then
        begin
          if Status_ = 404 then Err := 'not found on Hugging Face'
          else if Status_ = 401 then Err := 'the repository is private or gated'
          else if Status_ = 429 then Err := 'Hugging Face is limiting requests; try again in a minute';
        end;
      end;
    except
      on E: Exception do Err := E.Message;
    end;
    FLock.Acquire;
    try
      if Ok then FBody := StreamText(Body) else FBody := '';
      FError := Err;
      FBusy := False;
      FDone := True;
    finally
      FLock.Release;
    end;
  finally
    Body.Free;
  end;
end;

function StartQuery(Q: TLocalHubQuery; const URL, Tag: string): Boolean;
var
  T: TQueryThread;
begin
  Result := False;
  if (URL = '') or Q.Busy then Exit;
  if Q.FThread <> nil then
  begin
    Q.FThread.WaitFor;
    FreeAndNil(Q.FThread);
  end;
  Q.FURL := URL;
  Q.FTag := Tag;
  Q.FBusy := True;
  Q.FDone := False;
  T := TQueryThread.Create(True);
  T.FOwner := Q;
  Q.FThread := T;
  T.Start;
  Result := True;
end;

function TLocalHubQuery.Search(const Query: string): Boolean;
begin
  if Trim(Query) = '' then Exit(False);
  Result := StartQuery(Self, HubSearchURL(FHub, Query, 20), 'search:' + Trim(Query));
end;

function TLocalHubQuery.Files(const RepoId: string): Boolean;
begin
  Result := StartQuery(Self, HubModelInfoURL(FHub, RepoId), 'files:' + RepoId);
end;

function TLocalHubQuery.Take(out Tag, Body, Err: string): Boolean;
begin
  FLock.Acquire;
  try
    Result := FDone;
    if Result then
    begin
      Tag := FTag;
      Body := FBody;
      Err := FError;
      FDone := False;
    end
    else
    begin
      Tag := '';
      Body := '';
      Err := '';
    end;
  finally
    FLock.Release;
  end;
end;

end.
