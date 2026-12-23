(*
  PasClaw.Session.Search - SQLite + FTS5 keyword index over saved
  session transcripts.

  The gap hermes-agent's `session_search` fills: today the model can
  only see the CURRENT conversation. Anything from a prior session
  (a decision made last week, a command that worked, the user's
  stated preference three chats ago) is invisible unless the
  operator manually resumes that session. This unit indexes the
  text of every saved session so the model can search across all
  of them -- "have we set up the deploy script before?" finds the
  session where it happened.

  Source of truth stays the session JSON files under
  $PASCLAW_HOME/workspace/sessions/. This DB is a derived,
  lazily-rebuilt cache, same contract as PasClaw.Memory.Index.

  What gets indexed: every session's RECORD, one row per message --
  the append-only transcript log (<id>.log.jsonl) when there is one,
  which keeps the turns compaction summarised out of the live file, or
  the live file for a session that has no log. Each row is a user /
  assistant / tool message's Content with its number, counted from 1
  over the non-system messages exactly as session_read numbers them, so
  a hit names the message to read. The title is row 0. Tool-call
  argument JSON and metadata are NOT indexed -- they're noise for a
  "what did we talk about" search and would dilute BM25 ranking.

  Reuses PasClaw.Memory.Index.SanitizeFtsQuery for query
  normalisation so session_search and memory_search treat the same
  query string identically.

  Cross-target split mirrors PasClaw.Memory.Index exactly:
    - {$IFDEF FPC}: TSQLite3Connection + TSQLQuery (sqldb).
    - {$ELSE}: FireDAC TFDConnection + TFDQuery.

  Schema:
    session_index(rowid PK, id TEXT UNIQUE, mtime INTEGER, size INTEGER,
                  indexed_at INTEGER)  -- what each session was indexed at
    session_msgs USING fts5(id UNINDEXED, title UNINDEXED, msg UNINDEXED,
                            role UNINDEXED, content,
                            tokenize='porter unicode61')
  An index from before per-message rows (session_files / session_fts)
  is dropped on open and rebuilt.
*)
unit PasClaw.Session.Search;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Providers.Types;

type
  TSessionHit = record
    Id:      string;    { session id, so the operator can resume it }
    Title:   string;    { human-readable session title }
    Msg:     Integer;   { the message's number, as session_read numbers it; 0 = the title }
    Role:    string;    { user / assistant / tool; '' for the title }
    Snippet: string;    { FTS5 snippet around the match }
    Score:   Double;    { bm25; smaller = better }
  end;
  TSessionHitArray = array of TSessionHit;

  ISessionSearchIndex = interface
    ['{B2E7C1A4-5F3D-4E62-9A1C-8D4F2B6E3A57}']
    function  Open(const DbPath: string): Boolean;
    procedure Close;
    procedure Sync;     { walk the sessions dir, reindex changed transcripts }
    function  Search(const Query: string; K: Integer): TSessionHitArray;
    { Why the last Open returned False, verbatim from the driver.
      '' when Open never failed. Callers render it through
      PasClaw.Utils.SqliteOpenFailureReason. }
    function  LastError: string;
  end;

function NewSessionSearchIndex: ISessionSearchIndex;

(* The same index over the OTHER kind of saved conversation: subagents'
   (PasClaw.Session.Subagents; ListSubagentSessions). A database of its own
   -- ".subagents.db" beside ".search.db" -- so a search over chats never
   returns a subagent's transcript, and whoever searches these checks who
   owns each hit before showing it. *)
function NewSubagentSearchIndex: ISessionSearchIndex;

type
  { One chat of a search by chat: its best-ranked message, and how many
    of its messages matched. }
  TSessionChatHit = record
    Best:    TSessionHit;
    Matches: Integer;
    Exact:   Boolean;   { False: at least Matches; the count stopped early }
  end;
  TSessionChatHitArray = array of TSessionChatHit;

(* Search by chat: the K best chats, best first, each with its best hit.

   ISessionSearchIndex.Search ranks messages, so its first K rows can all
   be one chat's and hide every other chat that matched. This asks for
   more rows -- four times as many each round -- until it has K different
   chats or the index has no more, up to MaxRows rows. *)
function SearchSessionChats(const Idx: ISessionSearchIndex; const Query: string;
                            K: Integer; MaxRows: Integer = 20000): TSessionChatHitArray;

(* A session's whole record, oldest first: its transcript log when it has
   one -- every message as it happened, the turns compaction summarised
   out of the live file included -- else the live file's messages. What
   the index rows and session_read number from. *)
function SessionRecord(const Id: string): TMessageArray;

implementation

uses
  DateUtils,
  {$IFDEF FPC}
  sqldb, sqlite3conn, PasClaw.SqliteLib,
  {$ELSE}
  FireDAC.Comp.Client, FireDAC.Phys.SQLite, FireDAC.Stan.Def,
  FireDAC.Stan.Async, FireDAC.Stan.Param, FireDAC.DApt,
  {$ENDIF}
  PasClaw.Utils,
  PasClaw.Logger,
  PasClaw.Session.Store,
  PasClaw.Memory.Index;   { for SanitizeFtsQuery }

type
  TSessionSearchImpl = class(TInterfacedObject, ISessionSearchIndex)
  private
    {$IFDEF FPC}
    FConn:  TSQLite3Connection;
    FTx:    TSQLTransaction;
    {$ELSE}
    FConn:  TFDConnection;
    {$ENDIF}
    FOpen:  Boolean;
    FSubagents: Boolean;   { index subagent conversations, not chats }
    FLastError: string;
    procedure ExecSQL(const SQL: string);
    procedure EnsureSchema;
    function  IndexedSignature(const Id: string;
                               out Mtime, Size: Int64): Boolean;
    procedure ReindexSession(const Meta: TSessionMeta; FileSize_: Int64);
    procedure DropMissing(const KnownIds: TStringList);
  public
    destructor Destroy; override;
    function  Open(const DbPath: string): Boolean;
    procedure Close;
    procedure Sync;
    function  Search(const Query: string; K: Integer): TSessionHitArray;
    function  LastError: string;
  end;

function NewSessionSearchIndex: ISessionSearchIndex;
begin
  Result := TSessionSearchImpl.Create;
end;

function NewSubagentSearchIndex: ISessionSearchIndex;
var
  Impl: TSessionSearchImpl;
begin
  Impl := TSessionSearchImpl.Create;
  Impl.FSubagents := True;
  Result := Impl;
end;

function SearchSessionChats(const Idx: ISessionSearchIndex; const Query: string;
                            K: Integer; MaxRows: Integer = 20000): TSessionChatHitArray;
var
  Rows: TSessionHitArray;
  Want, i, j, At: Integer;
  Exhausted: Boolean;
begin
  SetLength(Result, 0);
  if (Idx = nil) or (K <= 0) then Exit;
  Want := K * 4;
  if Want < 40 then Want := 40;
  repeat
    if Want > MaxRows then Want := MaxRows;
    Rows := Idx.Search(Query, Want);
    Exhausted := Length(Rows) < Want;
    { Rows come best first, so a chat's first row is its best. }
    SetLength(Result, 0);
    for i := 0 to High(Rows) do
    begin
      At := -1;
      for j := 0 to High(Result) do
        if Result[j].Best.Id = Rows[i].Id then begin At := j; Break; end;
      if At < 0 then
      begin
        SetLength(Result, Length(Result) + 1);
        At := High(Result);
        Result[At].Best := Rows[i];
        Result[At].Matches := 0;
      end;
      Inc(Result[At].Matches);
    end;
    if Exhausted or (Length(Result) >= K) or (Want >= MaxRows) then Break;
    Want := Want * 4;
  until False;
  if Length(Result) > K then SetLength(Result, K);
  for i := 0 to High(Result) do Result[i].Exact := Exhausted;
end;

destructor TSessionSearchImpl.Destroy;
begin
  Close;
  inherited Destroy;
end;

procedure TSessionSearchImpl.ExecSQL(const SQL: string);
{$IFDEF FPC}
begin
  FConn.ExecuteDirect(SQL);
  FTx.CommitRetaining;
end;
{$ELSE}
begin
  FConn.ExecSQL(SQL);
end;
{$ENDIF}

procedure TSessionSearchImpl.EnsureSchema;
begin
  { The index before per-message rows: one row per session, built from
    the live file. Its rows cannot be reused (and would hide behind the
    new signatures), so it goes; Sync rebuilds everything once. }
  ExecSQL('DROP TABLE IF EXISTS session_fts');
  ExecSQL('DROP TABLE IF EXISTS session_files');
  ExecSQL(
    'CREATE TABLE IF NOT EXISTS session_index (' +
    '  rowid INTEGER PRIMARY KEY AUTOINCREMENT,' +
    '  id TEXT UNIQUE NOT NULL,' +
    '  mtime INTEGER NOT NULL,' +
    '  size INTEGER NOT NULL DEFAULT 0,' +
    '  indexed_at INTEGER NOT NULL)');
  ExecSQL(
    'CREATE VIRTUAL TABLE IF NOT EXISTS session_msgs USING fts5(' +
    '  id UNINDEXED, title UNINDEXED, msg UNINDEXED, role UNINDEXED, content,' +
    '  tokenize=''porter unicode61'')');
end;

function TSessionSearchImpl.Open(const DbPath: string): Boolean;
begin
  Result := False;
  if FOpen then Exit(True);
  FLastError := '';
  try
    {$IFDEF FPC}
    FConn := TSQLite3Connection.Create(nil);
    FTx   := TSQLTransaction.Create(nil);
    FConn.DatabaseName := DbPath;
    FConn.Transaction  := FTx;
    FTx.Database       := FConn;
    FConn.Open;
    FTx.StartTransaction;
    {$ELSE}
    FConn := TFDConnection.Create(nil);
    FConn.DriverName := 'SQLite';
    FConn.Params.Values['Database'] := DbPath;
    FConn.LoginPrompt := False;
    FConn.Connected := True;
    {$ENDIF}
    EnsureSchema;
    FOpen := True;
    Result := True;
    LogDebug('session.search: opened %s', [DbPath]);
  except
    on E: Exception do
    begin
      LogWarn('session.search: failed to open %s (%s) -- session_search disabled',
              [DbPath, E.Message]);
      FLastError := E.Message;
      {$IFDEF FPC}
      FreeAndNil(FTx);
      FreeAndNil(FConn);
      {$ELSE}
      FreeAndNil(FConn);
      {$ENDIF}
      FOpen := False;
    end;
  end;
end;

function TSessionSearchImpl.LastError: string;
begin
  Result := FLastError;
end;

procedure TSessionSearchImpl.Close;
begin
  if not FOpen then Exit;
  try
    {$IFDEF FPC}
    if (FTx <> nil) and FTx.Active then FTx.Commit;
    if (FConn <> nil) and FConn.Connected then FConn.Close;
    FreeAndNil(FTx);
    FreeAndNil(FConn);
    {$ELSE}
    if (FConn <> nil) and FConn.Connected then FConn.Connected := False;
    FreeAndNil(FConn);
    {$ENDIF}
  except
    on E: Exception do
      LogWarn('session.search: close error: %s', [E.Message]);
  end;
  FOpen := False;
end;

function FileSizeOf(const Path: string): Int64;
var
  Fs: TFileStream;
begin
  Result := 0;
  if not FileExists(Path) then Exit;
  try
    Fs := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
    try
      Result := Fs.Size;
    finally
      Fs.Free;
    end;
  except
    { Concurrent rename/delete -- treat as size-unknown so the caller
      reindexes defensively. }
    Result := 0;
  end;
end;

function GetSessionFileSize(const Id: string): Int64;
{ The live file's size plus the transcript log's, alongside Meta.UpdatedAt
  as a same-second-save tiebreaker: two writes in the same wall-clock
  second leave UpdatedAt unchanged but almost always touch a size, and
  the log only grows. Read-share so a concurrent save doesn't fail it. }
begin
  Result := FileSizeOf(SessionPath(Id)) + FileSizeOf(SessionLogPath(Id));
end;

function TSessionSearchImpl.IndexedSignature(const Id: string;
                                             out Mtime, Size: Int64): Boolean;
{$IFDEF FPC}
var
  Q: TSQLQuery;
begin
  Result := False;
  Mtime  := 0;
  Size   := 0;
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.SQL.Text := 'SELECT mtime, size FROM session_index WHERE id = :p';
    Q.Params.ParamByName('p').AsString := Id;
    Q.Open;
    if not Q.EOF then
    begin
      Mtime  := Q.Fields[0].AsLargeInt;
      Size   := Q.Fields[1].AsLargeInt;
      Result := True;
    end;
    Q.Close;
  finally
    Q.Free;
  end;
end;
{$ELSE}
var
  Q: TFDQuery;
begin
  Result := False;
  Mtime  := 0;
  Size   := 0;
  Q := TFDQuery.Create(nil);
  try
    Q.Connection := FConn;
    Q.SQL.Text := 'SELECT mtime, size FROM session_index WHERE id = :p';
    Q.ParamByName('p').AsString := Id;
    Q.Open;
    if not Q.Eof then
    begin
      Mtime  := Q.Fields[0].AsLargeInt;
      Size   := Q.Fields[1].AsLargeInt;
      Result := True;
    end;
    Q.Close;
  finally
    Q.Free;
  end;
end;
{$ENDIF}

function SessionRecord(const Id: string): TMessageArray;
var
  Total, From, N, i: Integer;
  S: TSession;
begin
  Result := nil;
  if HasSessionLog(Id) then
    Result := ReadSessionLog(Id, 0, 0, Total);
  S := TSession.Create(Id);
  try
    if Length(Result) = 0 then
    begin
      SetLength(Result, Length(S.Messages));
      for i := 0 to High(S.Messages) do Result[i] := S.Messages[i];
      Exit;
    end;
    (* The live file's messages the log has not taken yet -- past its
       LoggedCount -- belong at the record's end: a turn saved by a
       surface that did not log it (the CLI before it did) stays
       searchable and readable instead of hiding behind an older log.
       Not while a compaction's re-anchor is pending: then the count
       indexes an array that no longer exists. *)
    From := S.Meta.LoggedCount;
    if (not S.Meta.LogPending) and (From >= 0) and (From < Length(S.Messages)) then
    begin
      N := Length(Result);
      SetLength(Result, N + Length(S.Messages) - From);
      for i := From to High(S.Messages) do
        Result[N + i - From] := S.Messages[i];
    end;
  finally
    S.Free;
  end;
end;

type
  TIndexRow = record
    Msg:     Integer;
    Role:    string;
    Content: string;
  end;
  TIndexRows = array of TIndexRow;

{ The rows a session is indexed as: its title (row 0), then each non-system
  message of its record with text, numbered as session_read numbers them. }
function SessionRows(const Meta: TSessionMeta): TIndexRows;
var
  Msgs: TMessageArray;
  i, N, Ord_: Integer;
begin
  Msgs := SessionRecord(Meta.Id);
  SetLength(Result, Length(Msgs) + 1);
  N := 0;
  if Trim(Meta.Title) <> '' then
  begin
    Result[N].Msg := 0;
    Result[N].Role := '';
    Result[N].Content := Meta.Title;
    Inc(N);
  end;
  Ord_ := 0;
  for i := 0 to High(Msgs) do
  begin
    if Msgs[i].Role = mrSystem then Continue;
    Inc(Ord_);
    if Trim(Msgs[i].Content) = '' then Continue;
    Result[N].Msg := Ord_;
    Result[N].Role := MsgRoleToString(Msgs[i].Role);
    Result[N].Content := Msgs[i].Content;
    Inc(N);
  end;
  SetLength(Result, N);
end;

procedure TSessionSearchImpl.ReindexSession(const Meta: TSessionMeta;
                                            FileSize_: Int64);
var
  Rows: TIndexRows;
  Now_: Int64;
  i: Integer;
{$IFDEF FPC}
  Q: TSQLQuery;
{$ELSE}
  Q: TFDQuery;
{$ENDIF}
begin
  if not FileExists(SessionPath(Meta.Id)) then Exit;
  Rows := SessionRows(Meta);
  Now_ := DateTimeToUnix(Now, False);

  {$IFDEF FPC}
  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.SQL.Text := 'DELETE FROM session_msgs WHERE id = :p';
    Q.Params.ParamByName('p').AsString := Meta.Id;
    Q.ExecSQL;
    Q.SQL.Text := 'DELETE FROM session_index WHERE id = :p';
    Q.Params.ParamByName('p').AsString := Meta.Id;
    Q.ExecSQL;
    Q.SQL.Text :=
      'INSERT INTO session_index (id, mtime, size, indexed_at) VALUES (:p, :m, :s, :i)';
    Q.Params.ParamByName('p').AsString   := Meta.Id;
    Q.Params.ParamByName('m').AsLargeInt := Meta.UpdatedAt;
    Q.Params.ParamByName('s').AsLargeInt := FileSize_;
    Q.Params.ParamByName('i').AsLargeInt := Now_;
    Q.ExecSQL;
    Q.SQL.Text :=
      'INSERT INTO session_msgs (id, title, msg, role, content) VALUES (:p, :t, :n, :r, :c)';
    for i := 0 to High(Rows) do
    begin
      Q.Params.ParamByName('p').AsString  := Meta.Id;
      Q.Params.ParamByName('t').AsString  := Meta.Title;
      Q.Params.ParamByName('n').AsInteger := Rows[i].Msg;
      Q.Params.ParamByName('r').AsString  := Rows[i].Role;
      Q.Params.ParamByName('c').AsString  := Rows[i].Content;
      Q.ExecSQL;
    end;
    FTx.CommitRetaining;
  finally
    Q.Free;
  end;
  {$ELSE}
  Q := TFDQuery.Create(nil);
  try
    Q.Connection := FConn;
    Q.SQL.Text := 'DELETE FROM session_msgs WHERE id = :p';
    Q.ParamByName('p').AsString := Meta.Id;
    Q.ExecSQL;
    Q.SQL.Text := 'DELETE FROM session_index WHERE id = :p';
    Q.ParamByName('p').AsString := Meta.Id;
    Q.ExecSQL;
    Q.SQL.Text :=
      'INSERT INTO session_index (id, mtime, size, indexed_at) VALUES (:p, :m, :s, :i)';
    Q.ParamByName('p').AsString   := Meta.Id;
    Q.ParamByName('m').AsLargeInt := Meta.UpdatedAt;
    Q.ParamByName('s').AsLargeInt := FileSize_;
    Q.ParamByName('i').AsLargeInt := Now_;
    Q.ExecSQL;
    Q.SQL.Text :=
      'INSERT INTO session_msgs (id, title, msg, role, content) VALUES (:p, :t, :n, :r, :c)';
    for i := 0 to High(Rows) do
    begin
      Q.ParamByName('p').AsString  := Meta.Id;
      Q.ParamByName('t').AsString  := Meta.Title;
      Q.ParamByName('n').AsInteger := Rows[i].Msg;
      Q.ParamByName('r').AsString  := Rows[i].Role;
      Q.ParamByName('c').AsString  := Rows[i].Content;
      Q.ExecSQL;
    end;
  finally
    Q.Free;
  end;
  {$ENDIF}
end;

procedure TSessionSearchImpl.DropMissing(const KnownIds: TStringList);
{$IFDEF FPC}
var
  Q: TSQLQuery;
  Stale: TStringList;
  Id: string;
begin
  Stale := TStringList.Create;
  try
    Q := TSQLQuery.Create(nil);
    try
      Q.Database := FConn;
      Q.SQL.Text := 'SELECT id FROM session_index';
      Q.Open;
      while not Q.EOF do
      begin
        Id := Q.Fields[0].AsString;
        if KnownIds.IndexOf(Id) < 0 then Stale.Add(Id);
        Q.Next;
      end;
      Q.Close;
      for Id in Stale do
      begin
        Q.SQL.Text :=
          'DELETE FROM session_msgs WHERE id = :p';
        Q.Params.ParamByName('p').AsString := Id;
        Q.ExecSQL;
        Q.SQL.Text := 'DELETE FROM session_index WHERE id = :p';
        Q.Params.ParamByName('p').AsString := Id;
        Q.ExecSQL;
      end;
      if Stale.Count > 0 then FTx.CommitRetaining;
    finally
      Q.Free;
    end;
  finally
    Stale.Free;
  end;
end;
{$ELSE}
var
  Q: TFDQuery;
  Stale: TStringList;
  Id: string;
begin
  Stale := TStringList.Create;
  try
    Q := TFDQuery.Create(nil);
    try
      Q.Connection := FConn;
      Q.SQL.Text := 'SELECT id FROM session_index';
      Q.Open;
      while not Q.Eof do
      begin
        Id := Q.Fields[0].AsString;
        if KnownIds.IndexOf(Id) < 0 then Stale.Add(Id);
        Q.Next;
      end;
      Q.Close;
      for Id in Stale do
      begin
        Q.SQL.Text :=
          'DELETE FROM session_msgs WHERE id = :p';
        Q.ParamByName('p').AsString := Id;
        Q.ExecSQL;
        Q.SQL.Text := 'DELETE FROM session_index WHERE id = :p';
        Q.ParamByName('p').AsString := Id;
        Q.ExecSQL;
      end;
    finally
      Q.Free;
    end;
  finally
    Stale.Free;
  end;
end;
{$ENDIF}

procedure TSessionSearchImpl.Sync;
var
  Sessions: TSessionMetaArray;
  Known: TStringList;
  i: Integer;
  IdxMtime, IdxSize, FileSize_: Int64;
  Found: Boolean;
begin
  if not FOpen then Exit;
  { Default ListSessions hides gateway stat buckets -- good, those
    are empty pseudo-sessions with nothing worth searching. }
  if FSubagents then Sessions := ListSubagentSessions
  else Sessions := ListSessions;
  Known := TStringList.Create;
  try
    for i := 0 to High(Sessions) do
    begin
      Known.Add(Sessions[i].Id);
      Found     := IndexedSignature(Sessions[i].Id, IdxMtime, IdxSize);
      FileSize_ := GetSessionFileSize(Sessions[i].Id);
      { Reindex when:
          - never indexed
          - UpdatedAt advanced past what we last indexed
          - on-disk file size differs from the indexed size
        The size tiebreaker handles the same-wall-clock-second case
        Codex P2 on PR #209 caught: TSession.Touch sets UpdatedAt
        to NowUnix (second resolution), so two saves within the
        same second leave UpdatedAt unchanged. The transcript almost
        always changed bytes-on-disk; comparing size catches it. }
      if (not Found) or (IdxMtime < Sessions[i].UpdatedAt) or
         (IdxSize <> FileSize_) then
        ReindexSession(Sessions[i], FileSize_);
    end;
    DropMissing(Known);
  finally
    Known.Free;
  end;
end;

function TSessionSearchImpl.Search(const Query: string; K: Integer): TSessionHitArray;
{$IFDEF FPC}
var
  Q: TSQLQuery;
  N: Integer;
  Sanitized: string;
begin
  SetLength(Result, 0);
  if not FOpen then Exit;
  Sanitized := SanitizeFtsQuery(Query);
  if Sanitized = '' then Exit;
  if K <= 0 then K := 5;

  Q := TSQLQuery.Create(nil);
  try
    Q.Database := FConn;
    Q.SQL.Text :=
      'SELECT id, title, msg, role, ' +
      '       snippet(session_msgs, 4, ''['', '']'', ''...'', 16) AS snip, ' +
      '       bm25(session_msgs) AS score ' +
      'FROM session_msgs WHERE session_msgs MATCH :q ' +
      'ORDER BY score LIMIT :k';
    Q.Params.ParamByName('q').AsString  := Sanitized;
    Q.Params.ParamByName('k').AsInteger := K;
    Q.Open;
    N := 0;
    while (not Q.EOF) and (N < K) do
    begin
      SetLength(Result, N + 1);
      Result[N].Id      := Q.FieldByName('id').AsString;
      Result[N].Title   := Q.FieldByName('title').AsString;
      Result[N].Msg     := Q.FieldByName('msg').AsInteger;
      Result[N].Role    := Q.FieldByName('role').AsString;
      Result[N].Snippet := Q.FieldByName('snip').AsString;
      Result[N].Score   := Q.FieldByName('score').AsFloat;
      Inc(N);
      Q.Next;
    end;
    Q.Close;
  except
    on E: Exception do
      LogWarn('session.search: query failed (%s)', [E.Message]);
  end;
  Q.Free;
end;
{$ELSE}
var
  Q: TFDQuery;
  N: Integer;
  Sanitized: string;
begin
  SetLength(Result, 0);
  if not FOpen then Exit;
  Sanitized := SanitizeFtsQuery(Query);
  if Sanitized = '' then Exit;
  if K <= 0 then K := 5;

  Q := TFDQuery.Create(nil);
  try
    Q.Connection := FConn;
    Q.SQL.Text :=
      'SELECT id, title, msg, role, ' +
      '       snippet(session_msgs, 4, ''['', '']'', ''...'', 16) AS snip, ' +
      '       bm25(session_msgs) AS score ' +
      'FROM session_msgs WHERE session_msgs MATCH :q ' +
      'ORDER BY score LIMIT :k';
    Q.ParamByName('q').AsString  := Sanitized;
    Q.ParamByName('k').AsInteger := K;
    Q.Open;
    N := 0;
    while (not Q.Eof) and (N < K) do
    begin
      SetLength(Result, N + 1);
      Result[N].Id      := Q.FieldByName('id').AsString;
      Result[N].Title   := Q.FieldByName('title').AsString;
      Result[N].Msg     := Q.FieldByName('msg').AsInteger;
      Result[N].Role    := Q.FieldByName('role').AsString;
      Result[N].Snippet := Q.FieldByName('snip').AsString;
      Result[N].Score   := Q.FieldByName('score').AsFloat;
      Inc(N);
      Q.Next;
    end;
    Q.Close;
  except
    on E: Exception do
      LogWarn('session.search: query failed (%s)', [E.Message]);
  end;
  Q.Free;
end;
{$ENDIF}

end.
