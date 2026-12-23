(*
  PasClaw.Tools.SessionSearch - registers the session_search and
  session_read tools.

  session_search lets the model search the text of EVERY saved session,
  message by message -- past conversations, and the turns compaction
  summarised out of this one. Backed by PasClaw.Session.Search's FTS5
  index over each session's record (its transcript log, or the live
  file when it has none). Returns session id + title + the message's
  number + snippet + bm25 score; the model reads the message, and what
  is around it, with session_read at that number.

  session_read is the second half of the loop: given a session id from
  session_search, pull that conversation's messages -- from its whole
  record, so a compacted conversation's earlier turns too -- into the
  current context (optionally filtered by a substring, windowed by start/count,
  each message capped). Together they make past sessions usable as
  extra context windows: search -> read, the same grep -> read pattern
  the model already knows from files.

  Index DB lives at workspace/sessions/.search.db -- a derived
  cache, rebuilt lazily from the JSON files on each call (Sync
  compares UpdatedAt against the last-indexed mtime, so only
  changed sessions get re-read).

  Degrades the same way memory_search does: when Open() fails it
  returns False and the tool reports the index as unavailable rather
  than crashing, quoting the driver's own reason.
*)
unit PasClaw.Tools.SessionSearch;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  PasClaw.Tools.Registry;

procedure RegisterSessionSearchTool(R: TToolRegistry);

implementation

uses
  PasClaw.Workspaces,
  SysUtils, Classes,
  PasClaw.JSON,
  PasClaw.Utils,
  PasClaw.Config,
  PasClaw.Logger,
  PasClaw.Tools.Types,
  PasClaw.Providers.Types,
  PasClaw.Session.Store,
  PasClaw.Session.Search,
  PasClaw.Session.Subagents,   { a subagent's conversation, by handle }
  PasClaw.Tools.ToolLoop;      { CurrentDispatchDrainKey: the chat asking }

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

function SessionsDir_: string;
begin
  Result := JoinPath(GetHome, ActiveWorkspaceName + '/sessions');
end;

function IndexDbPath: string;
begin
  Result := JoinPath(SessionsDir_, '.search.db');
end;

(* The chat this call belongs to: what owns a subagent conversation. '' when
   the call has no chat (an embedder's bare loop), and then no subagent is
   reachable from it. *)
function AskingChat: string;
begin
  Result := CurrentDispatchDrainKey;
  if Result = '' then Result := CurrentDispatchSessionKey;
end;

function SubagentIndexDbPath: string;
begin
  Result := JoinPath(SessionsDir_, '.subagents.db');
end;

(* Matches in the subagent conversations of chat Owner, at most K, as the
   lines session_search adds under its own. '' when there are none, when
   Owner owns no subagent, or when the index cannot be opened (the chat
   search has already said so about its own).

   The index holds every chat's subagents; only Owner's are shown. It is
   asked for more rows than K, growing, until K of Owner's are found or it
   has no more. *)
function SubagentSearchLines(const Owner, Query: string; K: Integer): string;
var
  Convs: TSubagentConvArray;
  Idx: ISessionSearchIndex;
  Hits: TSessionHitArray;
  Lines: TStringList;
  i, j, Want, Shown: Integer;
  Mine: Boolean;
  Handle: string;
begin
  Result := '';
  if Owner = '' then Exit;
  Convs := ListSubagentConvs;
  Mine := False;
  for i := 0 to High(Convs) do
    if SubagentOwnedBy(Convs[i], Owner) then Mine := True;
  if not Mine then Exit;
  Idx := NewSubagentSearchIndex;
  if not Idx.Open(SubagentIndexDbPath) then
  begin
    Idx := nil;
    Exit;
  end;
  Lines := TStringList.Create;
  try
    Shown := 0;
    Want := K * 4;
    try
      Idx.Sync;
      repeat
        Hits := Idx.Search(Query, Want);
        Lines.Clear;
        Shown := 0;
        for i := 0 to High(Hits) do
        begin
          if Shown >= K then Break;
          Handle := '';
          for j := 0 to High(Convs) do
            if (SubagentSessionId(Convs[j].Root) = Hits[i].Id) and
               SubagentOwnedBy(Convs[j], Owner) then
              Handle := SubagentLastRun(Convs[j]).Handle;
          if Handle = '' then Continue;
          if Shown > 0 then Lines.Add('');
          if Hits[i].Msg > 0 then
          begin
            Lines.Add(Format('subagent %s  "%s"  message [%d] (%s)  (bm25=%.3f)',
                             [Handle, Hits[i].Title, Hits[i].Msg, Hits[i].Role,
                              Hits[i].Score]));
            Lines.Add('  ' + Hits[i].Snippet);
            Lines.Add(Format('  read it: session_read session_id="%s" start=%d',
                             [Handle, Hits[i].Msg]));
          end
          else
          begin
            Lines.Add(Format('subagent %s  "%s"  (the title)  (bm25=%.3f)',
                             [Handle, Hits[i].Title, Hits[i].Score]));
            Lines.Add('  ' + Hits[i].Snippet);
            Lines.Add(Format('  read it: session_read session_id="%s"', [Handle]));
          end;
          Inc(Shown);
        end;
        if (Shown >= K) or (Length(Hits) < Want) or (Want >= 20000) then Break;
        Want := Want * 4;
      until False;
    finally
      Idx := nil;
    end;
    if Shown > 0 then
      Result := Format('%d message(s) of this chat''s subagents match %s:',
                       [Shown, Query]) + sLineBreak + sLineBreak + Lines.Text;
  finally
    Lines.Free;
  end;
end;

function Tool_SessionSearch(const ArgsJSON: string; out ErrMsg: string): string;
const
  DefaultK = 5;
  MaxK     = 25;
var
  Query, SubLines: string;
  K, i:  Integer;
  Idx:   ISessionSearchIndex;
  Hits:  TSessionHitArray;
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

  if not DirectoryExists(SessionsDir_) then
    Exit('(no sessions saved yet -- nothing to search)');

  Idx := NewSessionSearchIndex;
  if not Idx.Open(IndexDbPath) then
  begin
    { LastError must be read before the interface is released. }
    ErrMsg := 'session index unavailable (' +
              SqliteOpenFailureReason(Idx.LastError) + ')';
    Idx := nil;
    Exit;
  end;

  try
    Idx.Sync;
    Hits := Idx.Search(Query, K);
  finally
    Idx := nil;  { IInterface release closes the DB }
  end;

  SubLines := SubagentSearchLines(AskingChat, Query, K);

  if Length(Hits) = 0 then
  begin
    if SubLines <> '' then Exit(SubLines);
    Exit(Format('(no past sessions match %s)', [Query]));
  end;

  Lines := TStringList.Create;
  try
    Lines.Add(Format('%d message(s) match %s:', [Length(Hits), Query]));
    Lines.Add('');
    for i := 0 to High(Hits) do
    begin
      if Hits[i].Msg > 0 then
        Lines.Add(Format('%s  "%s"  message [%d] (%s)  (bm25=%.3f)',
                         [Hits[i].Id, Hits[i].Title, Hits[i].Msg, Hits[i].Role,
                          Hits[i].Score]))
      else
        Lines.Add(Format('%s  "%s"  (the title)  (bm25=%.3f)',
                         [Hits[i].Id, Hits[i].Title, Hits[i].Score]));
      Lines.Add('  ' + Hits[i].Snippet);
      if Hits[i].Msg > 0 then
        Lines.Add(Format('  read it: session_read session_id="%s" start=%d',
                         [Hits[i].Id, Hits[i].Msg]))
      else
        Lines.Add(Format('  read it: session_read session_id="%s"', [Hits[i].Id]));
      if i < High(Hits) then Lines.Add('');
    end;
    Result := Lines.Text;
    if SubLines <> '' then Result := Result + sLineBreak + SubLines;
  finally
    Lines.Free;
  end;

  LogDebug('session_search query=%s k=%d hits=%d', [Query, K, Length(Hits)]);
end;

function Tool_SessionRead(const ArgsJSON: string; out ErrMsg: string): string;
const
  DefaultCount = 20;
  MaxCount     = 100;
  DefaultChars = 1500;
  MaxChars     = 8000;
var
  Id, Query, QueryLC, Body, RoleStr: string;
  Start, Count, CapChars, i, j, Shown, Matched, ConvIdx: Integer;
  S: TSession;
  Msgs: TMessageArray;    { the whole record: the log, or the live file }
  Lines: TStringList;
  Idx:  array of Integer;  { message indexes surviving the role/query filter }
  Ords: array of Integer;  { each survivor's ORIGINAL conversation ordinal }
  Conv: TSubagentConv;     { when the id names a subagent }
  SubHandle, Who: string;
begin
  ErrMsg := '';
  Result := '';

  if not ParseStringArg(ArgsJSON, 'session_id', Id) then
  begin
    ErrMsg := 'missing required argument: session_id (find ids with session_search)';
    Exit;
  end;
  if not IsSafeSessionId(Id) then
  begin
    ErrMsg := 'invalid session id: ' + Id;
    Exit;
  end;
  (* A subagent, by any handle of its conversation (or its session id).
     Only the chat that started it reads it: on a gateway the store holds
     every chat's, and a handle seen elsewhere must not open one. Another
     chat's reads as unknown. *)
  SubHandle := '';
  Conv := Default(TSubagentConv);
  if LooksLikeSubagentHandle(Id) or IsSubagentSessionId(Id) then
  begin
    if (not FindSubagentConv(Id, Conv)) or
       (not SubagentOwnedBy(Conv, AskingChat)) then
    begin
      ErrMsg := 'no such subagent: ' + Id + ' -- spawn_list shows the ' +
                'subagents of this chat';
      Exit;
    end;
    SubHandle := Id;
    Id := SubagentSessionId(Conv.Root);
  end;
  ParseStringArg(ArgsJSON, 'query', Query);   { optional }
  QueryLC := LowerCase(Query);
  Start := ParseIntArg(ArgsJSON, 'start', 1);
  if Start < 1 then Start := 1;
  Count := ParseIntArg(ArgsJSON, 'count', DefaultCount);
  if Count < 1        then Count := 1;
  if Count > MaxCount then Count := MaxCount;
  CapChars := ParseIntArg(ArgsJSON, 'max_chars', DefaultChars);
  if CapChars < 100      then CapChars := 100;
  if CapChars > MaxChars then CapChars := MaxChars;

  S := TSession.Create(Id);
  try
    if (not S.MetaExists) and (SubHandle <> '') then
      Exit(Format('(subagent %s has no saved transcript: the state of its ' +
                  'first run is "%s". A transcript is saved when a run ends.)',
                  [SubHandle, SubagentLastRun(Conv).State]));
    if not S.MetaExists then
    begin
      ErrMsg := 'no such session: ' + Id + ' -- find ids with session_search';
      Exit;
    end;

    { The whole record: the transcript log, which keeps every message as it
      happened -- the turns compaction summarised out of the live file
      too -- or the live file for a session without a log. The same
      numbering session_search's hits give. }
    Msgs := SessionRecord(Id);

    { Filter pass: skip system turns (compacted prompt blobs, not
      conversation), apply the optional substring query over content. Each
      survivor keeps its ORIGINAL conversation ordinal (position among all
      non-system turns) in Ords, so the displayed [N] numbering is stable
      across calls regardless of query filters. }
    SetLength(Idx, 0);
    SetLength(Ords, 0);
    ConvIdx := 0;
    for i := 0 to High(Msgs) do
    begin
      if Msgs[i].Role = mrSystem then Continue;
      Inc(ConvIdx);
      if (QueryLC <> '') and
         (Pos(QueryLC, LowerCase(Msgs[i].Content)) = 0) then Continue;
      SetLength(Idx, Length(Idx) + 1);
      Idx[High(Idx)] := i;
      SetLength(Ords, Length(Ords) + 1);
      Ords[High(Ords)] := ConvIdx;
    end;
    Matched := Length(Idx);
    if Matched = 0 then
    begin
      if Query <> '' then
        Exit(Format('(session %s has no messages containing "%s")', [Id, Query]))
      else
        Exit(Format('(session %s has no conversation messages)', [Id]));
    end;

    Lines := TStringList.Create;
    try
      if Query <> '' then
        RoleStr := ' matching "' + Query + '"'   { reuse the local as a suffix }
      else
        RoleStr := '';
      if SubHandle <> '' then
      begin
        Who := Conv.Agent;
        if Conv.Persona <> '' then Who := Who + ' as ' + Conv.Persona;
        Lines.Add(Format('subagent %s  "%s"  (%s, %d run(s), latest %s, %d message(s)%s)',
          [SubHandle, Conv.Topic, Who, Length(Conv.Runs),
           SubagentLastRun(Conv).State, Matched, RoleStr]));
      end
      else
      Lines.Add(Format('session %s  "%s"  (%s, %d message(s)%s)',
        [S.Meta.Id, S.Meta.Title, S.Meta.Model, Matched, RoleStr]));
      Lines.Add('');
      Shown := 0;
      for j := Start - 1 to Matched - 1 do
      begin
        if Shown >= Count then Break;
        i := Idx[j];
        RoleStr := MsgRoleToString(Msgs[i].Role);
        Body := Msgs[i].Content;
        { An assistant tool-call turn often has empty content -- surface the
          call itself so the transcript stays readable. }
        if (Body = '') and (Length(Msgs[i].ToolCalls) > 0) then
          Body := '(tool call: ' + Msgs[i].ToolCalls[0].Func.Name + ')';
        if Length(Body) > CapChars then
          Body := Utf8SafeTruncate(Body, CapChars) + '...[truncated]';
        Lines.Add(Format('[%d] %s: %s', [Ords[j], RoleStr, Body]));
        Inc(Shown);
      end;
      if Start - 1 + Shown < Matched then
        Lines.Add(Format('(showing %d-%d of %d -- call again with start=%d for more)',
          [Start, Start - 1 + Shown, Matched, Start + Shown]));
      Result := Lines.Text;
    finally
      Lines.Free;
    end;
  finally
    S.Free;
  end;

  LogDebug('session_read id=%s start=%d count=%d matched=%d',
           [Id, Start, Count, Matched]);
end;

procedure RegisterSessionSearchTool(R: TToolRegistry);
var
  T: TTool;
begin
  if R = nil then Exit;
  T.Name        := 'session_search';
  T.Description :=
    'Search the full text of your conversations, message by message: past ' +
    'chats, and the earlier turns of THIS one that were summarised out of ' +
    'your context (the whole record is kept). Use it when the user refers ' +
    'to something not in front of you ("like we set up last week", "the ' +
    'port we picked earlier", "my deploy preferences"). Returns up to k ' +
    'matches: session id, title, the message''s number and a snippet ' +
    '(smaller score = stronger match). Read a match, and what is around ' +
    'it, with session_read at that session id and start=<number>.';
  T.Schema      :=
    '{"type":"object",' +
    '"properties":{' +
    '"query":{"type":"string","description":"What to look for across past sessions. ' +
                'Plain words; FTS5 BM25 ranked."},' +
    '"k":{"type":"integer","minimum":1,"maximum":25,"description":"Max results (default 5)."}' +
    '},"required":["query"]}';
  T.Handler     := Tool_SessionSearch;
  T.HandlerObj  := nil;
  T.IsCore      := True;
  T.Category    := tcReadOnly;  { SQLite SELECT only }
  R.Register(T);

  T.Name        := 'session_read';
  T.Description :=
    'Read the messages of a saved conversation by id -- a past session, or ' +
    'this one''s earlier turns that a summary replaced (its whole record is ' +
    'kept). Use after session_search points at a message, or when the ' +
    'summary leaves out a detail: pass the session_id and start=<message ' +
    'number>. Optional "query" filters to messages containing a substring; ' +
    '"start"/"count" page through long sessions (message numbering, from ' +
    'the start of the conversation, is stable across calls). System turns ' +
    'are skipped; long messages are truncated to max_chars.';
  T.Schema      :=
    '{"type":"object",' +
    '"properties":{' +
    '"session_id":{"type":"string","description":"Session id from session_search (e.g. 20260601T134215-a3f4c2e1), or a subagent handle (bg-...)."},' +
    '"query":{"type":"string","description":"Only return messages containing this substring (case-insensitive)."},' +
    '"start":{"type":"integer","minimum":1,"description":"1-based first message to return (default 1)."},' +
    '"count":{"type":"integer","minimum":1,"maximum":100,"description":"Max messages to return (default 20)."},' +
    '"max_chars":{"type":"integer","minimum":100,"maximum":8000,"description":"Per-message content cap (default 1500)."}' +
    '},"required":["session_id"]}';
  T.Handler     := Tool_SessionRead;
  T.HandlerObj  := nil;
  T.IsCore      := True;
  T.Category    := tcReadOnly;  { reads one JSON file }
  R.Register(T);
end;

end.
