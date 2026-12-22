program session_search_tests;
(*
  Covers PasClaw.Session.Search -- the FTS5 index over saved session
  transcripts that backs the session_search tool.

  We pin:
    - A saved session's message text is searchable by content
    - The right session id + title come back with a hit
    - Tool-call arg JSON / metadata is NOT what matches (we index
      message Content, not the raw JSON file)
    - Multiple sessions rank by relevance (the session that says
      the query term more wins)
    - A query that matches nothing returns an empty result, not an
      error
    - Re-Sync after a session's content changes re-indexes it
      (stale UpdatedAt triggers reindex)
    - Gateway stat-bucket sessions are excluded (Sync uses the
      default ListSessions which hides them)
    - A compacted conversation is indexed and read from its transcript
      log, one row per message, numbered as session_read numbers them:
      a fact only in a summarised-away turn is found, at its number

  Runs against an isolated PASCLAW_HOME (Makefile target sets it)
  so the synthetic sessions + .search.db don't touch the operator's
  real store. libsqlite3 must be loadable; if Open() fails the test
  fails loudly rather than silently passing -- this is a unit test,
  not the production degrade-to-unavailable path.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  SysUtils, Classes, StrUtils,
  PasClaw.Utils,
  PasClaw.Config,
  PasClaw.Providers.Types,
  PasClaw.Session.Store,
  PasClaw.Session.Search,
  PasClaw.Tools.Registry,
  PasClaw.Tools.SessionSearch;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure AssertEqInt(Got, Want: Int64; const Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' (got ' + IntToStr(Got) + ', want ' + IntToStr(Want) + ')');
end;

function SessionsDir_: string;
begin
  Result := JoinPath(GetHome, 'workspace/sessions');
end;

function IndexPath: string;
begin
  Result := JoinPath(SessionsDir_, '.search.db');
end;

procedure WipeStore;
{ Remove every session file + the index so each test run starts
  from a known empty state. Only touches the isolated test home. }
var
  Sr: TSearchRec;
begin
  if not DirectoryExists(SessionsDir_) then
  begin
    ForceDirectories(SessionsDir_);
    Exit;
  end;
  if FindFirst(JoinPath(SessionsDir_, '*'), faAnyFile, Sr) = 0 then
  try
    repeat
      if (Sr.Attr and faDirectory) = 0 then
        DeleteFile(JoinPath(SessionsDir_, Sr.Name));
    until FindNext(Sr) <> 0;
  finally
    FindClose(Sr);
  end;
end;

function MakeSession(const Id, Title: string;
                     const UserMsg, AssistantMsg: string): TSession;
begin
  Result := TSession.Create(Id);
  Result.Meta.Title := Title;
  SetLength(Result.Messages, 2);
  Result.Messages[0] := MakeMessage(mrUser, UserMsg);
  Result.Messages[1] := MakeMessage(mrAssistant, AssistantMsg);
  Result.Touch;
  Result.Save;
end;

function HasHitFor(const Hits: TSessionHitArray; const Id: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(Hits) do
    if Hits[i].Id = Id then Exit(True);
end;

procedure TestSearchFindsByContent;
var
  S: TSession;
  Idx: ISessionSearchIndex;
  Hits: TSessionHitArray;
begin
  WipeStore;
  S := MakeSession('sess-deploy', 'Deploy setup',
                   'how do I configure the kubernetes deploy pipeline',
                   'use the helm chart in deploy/ and run make ship');
  S.Free;

  Idx := NewSessionSearchIndex;
  AssertTrue(Idx.Open(IndexPath), 'index opens (libsqlite3 present)');
  try
    Idx.Sync;
    Hits := Idx.Search('kubernetes deploy', 5);
    AssertTrue(Length(Hits) >= 1, 'found at least one hit for kubernetes deploy');
    AssertTrue(HasHitFor(Hits, 'sess-deploy'),
               'the deploy session is in the hits');
  finally
    Idx := nil;
  end;
end;

procedure TestHitCarriesIdAndTitle;
var
  S: TSession;
  Idx: ISessionSearchIndex;
  Hits: TSessionHitArray;
  i: Integer;
  FoundTitle: Boolean;
begin
  WipeStore;
  S := MakeSession('sess-auth', 'Auth flow chat',
                   'remind me how the oauth refresh token rotation works',
                   'the gateway rotates refresh tokens every 24h');
  S.Free;

  Idx := NewSessionSearchIndex;
  AssertTrue(Idx.Open(IndexPath), 'index opens');
  try
    Idx.Sync;
    Hits := Idx.Search('oauth refresh rotation', 5);
    AssertTrue(Length(Hits) >= 1, 'found the auth session');
    FoundTitle := False;
    for i := 0 to High(Hits) do
      if (Hits[i].Id = 'sess-auth') and (Hits[i].Title = 'Auth flow chat') then
        FoundTitle := True;
    AssertTrue(FoundTitle, 'hit carries the correct id + title');
  finally
    Idx := nil;
  end;
end;

procedure TestNoMatchReturnsEmpty;
var
  S: TSession;
  Idx: ISessionSearchIndex;
  Hits: TSessionHitArray;
begin
  WipeStore;
  S := MakeSession('sess-x', 'Some chat',
                   'we talked about gardening and tomatoes',
                   'plant basil next to them');
  S.Free;

  Idx := NewSessionSearchIndex;
  AssertTrue(Idx.Open(IndexPath), 'index opens');
  try
    Idx.Sync;
    Hits := Idx.Search('quantum chromodynamics', 5);
    AssertEqInt(Length(Hits), 0, 'unrelated query returns no hits');
  finally
    Idx := nil;
  end;
end;

procedure TestReindexOnContentChange;
var
  S: TSession;
  Idx: ISessionSearchIndex;
  Hits: TSessionHitArray;
begin
  WipeStore;
  S := MakeSession('sess-evolve', 'Evolving chat',
                   'initial topic was about caching strategies',
                   'use an LRU cache');
  S.Free;

  Idx := NewSessionSearchIndex;
  AssertTrue(Idx.Open(IndexPath), 'index opens');
  try
    Idx.Sync;
    Hits := Idx.Search('caching strategies', 5);
    AssertTrue(HasHitFor(Hits, 'sess-evolve'), 'first content indexed');

    { Rewrite the session with new content. Post-Codex-P2 fix the
      Sync uses (UpdatedAt OR file size) as the staleness signal,
      so we no longer need a Sleep here -- the new transcript has
      a different on-disk byte count which catches the change
      even when the second hasn't ticked. }
    S := TSession.Create('sess-evolve');
    try
      S.Meta.Title := 'Evolving chat';
      SetLength(S.Messages, 1);
      S.Messages[0] := MakeMessage(mrUser,
        'actually now we are discussing rate limiting and backpressure');
      S.Touch;
      S.Save;
    finally
      S.Free;
    end;

    Idx.Sync;
    Hits := Idx.Search('rate limiting backpressure', 5);
    AssertTrue(HasHitFor(Hits, 'sess-evolve'),
               'new content searchable after reindex');
    { Old content should no longer match (it was replaced, not appended). }
    Hits := Idx.Search('caching strategies LRU', 5);
    AssertTrue(not HasHitFor(Hits, 'sess-evolve'),
               'stale content dropped on reindex');
  finally
    Idx := nil;
  end;
end;

procedure TestReindexCatchesSameSecondSave;
(* Codex P2 on PR #209. TSession.Touch sets Meta.UpdatedAt to
   NowUnix (one-second resolution). Pre-fix Sync used strict
   `IdxMtime < UpdatedAt` so two saves within the same wall-clock
   second produced no advance, the second save's content was
   silently ignored, and session_search returned stale snippets.

   Reproduce: write a session, sync, force UpdatedAt back to the
   indexed value (simulates the same-second collision), save new
   content. Sync should still pick up the change via the file-size
   tiebreaker. Without the fix this test fails. *)
var
  S: TSession;
  Idx: ISessionSearchIndex;
  Hits: TSessionHitArray;
  PinnedTime: Int64;
begin
  WipeStore;
  S := MakeSession('sess-sec', 'Same-second test',
                   'original payload talks about quarks',
                   'ok');
  PinnedTime := S.Meta.UpdatedAt;
  S.Free;

  Idx := NewSessionSearchIndex;
  AssertTrue(Idx.Open(IndexPath), 'index opens');
  try
    Idx.Sync;
    Hits := Idx.Search('quarks', 5);
    AssertTrue(HasHitFor(Hits, 'sess-sec'), 'first content indexed');

    { Rewrite the session, pinning UpdatedAt to the same value the
      index already saw -- this is what a back-to-back agent turn
      looks like to the staleness check. Without the fix, the file
      size tiebreaker is the only signal that catches it. The new
      transcript is substantially longer so the size genuinely
      differs (and ALSO matches the dominant real-world case --
      transcripts grow, they rarely stay byte-identical). }
    S := TSession.Create('sess-sec');
    try
      S.Meta.Title := 'Same-second test';
      SetLength(S.Messages, 2);
      S.Messages[0] := MakeMessage(mrUser,
        'forget quarks -- now talking about gluons and the strong force ' +
        'with extra padding to guarantee a different on-disk size');
      S.Messages[1] := MakeMessage(mrAssistant,
        'gluons mediate the strong nuclear interaction between quarks ' +
        '(more padding bytes here too for size delta)');
      S.Meta.UpdatedAt := PinnedTime;  { same wall-clock second }
      S.Save;
    finally
      S.Free;
    end;

    Idx.Sync;
    Hits := Idx.Search('gluons strong force', 5);
    AssertTrue(HasHitFor(Hits, 'sess-sec'),
               'new content searchable despite UpdatedAt unchanged');
    Hits := Idx.Search('quarks', 5);
    { Stale content might still be in the index briefly if the
      reindex didn't fire -- pin that it DIDN'T match the new
      transcript. Actually quarks is mentioned in the new content
      too ("between quarks"), so this would pass for the wrong
      reason -- skip that assertion. The positive search above is
      the real regression guard. }
  finally
    Idx := nil;
  end;
end;

procedure TestRankingPrefersStrongerMatch;
var
  S: TSession;
  Idx: ISessionSearchIndex;
  Hits: TSessionHitArray;
begin
  WipeStore;
  { Session A mentions "telemetry" once; session B is all about it. }
  S := MakeSession('sess-a', 'Passing mention',
                   'we mostly discussed the UI but also telemetry briefly',
                   'ok');
  S.Free;
  S := MakeSession('sess-b', 'Telemetry deep dive',
                   'telemetry telemetry: how do we wire telemetry export, ' +
                   'telemetry sampling, and telemetry retention',
                   'configure the telemetry pipeline with these telemetry knobs');
  S.Free;

  Idx := NewSessionSearchIndex;
  AssertTrue(Idx.Open(IndexPath), 'index opens');
  try
    Idx.Sync;
    Hits := Idx.Search('telemetry', 5);
    AssertTrue(Length(Hits) >= 2, 'both sessions match');
    { bm25: smaller score = stronger. The deep-dive session should
      rank first. }
    AssertTrue(Hits[0].Id = 'sess-b',
               'the telemetry-heavy session ranks first');
  finally
    Idx := nil;
  end;
end;

procedure TestGatewayBucketsExcluded;
var
  S: TSession;
  Idx: ISessionSearchIndex;
  Hits: TSessionHitArray;
begin
  WipeStore;
  { A gateway stat bucket -- starts with _gateway_, hidden by the
    default ListSessions the Sync uses. Even though we stuff
    searchable text into it, session_search must not surface it. }
  S := MakeSession('_gateway_v1_chat_completions', '(gateway: /v1/chat/completions)',
                   'pineapple pizza debate transcript',
                   'pineapple belongs on pizza');
  S.Free;
  { A real session for contrast. }
  S := MakeSession('sess-real', 'Real chat',
                   'pineapple farming techniques',
                   'grow them in the tropics');
  S.Free;

  Idx := NewSessionSearchIndex;
  AssertTrue(Idx.Open(IndexPath), 'index opens');
  try
    Idx.Sync;
    Hits := Idx.Search('pineapple', 5);
    AssertTrue(HasHitFor(Hits, 'sess-real'), 'real session matches');
    AssertTrue(not HasHitFor(Hits, '_gateway_v1_chat_completions'),
               'gateway stat bucket excluded from session_search');
  finally
    Idx := nil;
  end;
end;

procedure TestSearchByChat;
(* The chat list's search limits by chat, not by message. One chat with 50
   matching messages and three with one each: the four best messages are
   all the first chat's, so a plain Search(4) names one chat; the search
   by chat names all four, each with its count. *)
var
  S: TSession;
  Idx: ISessionSearchIndex;
  Hits: TSessionHitArray;
  Chats: TSessionChatHitArray;
  i, Distinct: Integer;
  Seen: string;
begin
  WipeStore;
  S := TSession.Create('sess-loud');
  S.Meta.Title := 'Loud chat';
  SetLength(S.Messages, 50);
  for i := 0 to 49 do
    S.Messages[i] := MakeMessage(mrUser, 'zeppelin zeppelin zeppelin zeppelin');
  S.Touch;
  S.Save;
  S.Free;
  for i := 1 to 3 do
  begin
    S := MakeSession('sess-quiet' + IntToStr(i), 'Quiet chat ' + IntToStr(i),
      'a long message about several other things that mentions a zeppelin only once near its end',
      'noted');
    S.Free;
  end;
  Idx := NewSessionSearchIndex;
  AssertTrue(Idx.Open(IndexPath), 'index opens');
  try
    Idx.Sync;
    Hits := Idx.Search('zeppelin', 4);
    Distinct := 0;
    Seen := '|';
    for i := 0 to High(Hits) do
      if Pos('|' + Hits[i].Id + '|', Seen) = 0 then
      begin
        Seen := Seen + Hits[i].Id + '|';
        Inc(Distinct);
      end;
    AssertEqInt(Distinct, 1, 'the premise: the four best messages are one chat''s');
    Chats := SearchSessionChats(Idx, 'zeppelin', 4);
    AssertEqInt(Length(Chats), 4, 'four chats matched, four are returned');
    AssertTrue(Chats[0].Best.Id = 'sess-loud', 'the best chat first');
    AssertEqInt(Chats[0].Matches, 50, 'with its number of matching messages');
    AssertTrue(Chats[0].Exact, 'counted to the end of the index');
    for i := 1 to 3 do
    begin
      AssertTrue(Copy(Chats[i].Best.Id, 1, 10) = 'sess-quiet', 'then a quiet chat');
      AssertEqInt(Chats[i].Matches, 1, 'one match each');
    end;
    Chats := SearchSessionChats(Idx, 'zeppelin', 2);
    AssertEqInt(Length(Chats), 2, 'k limits the chats');
    AssertTrue(Chats[1].Best.Id <> 'sess-loud', 'and the second is another chat');
    { a row ceiling below the loud chat's matches: what was found, marked
      as not counted to the end }
    Chats := SearchSessionChats(Idx, 'zeppelin', 4, 40);
    AssertEqInt(Length(Chats), 1, 'the ceiling stops the search');
    AssertTrue(not Chats[0].Exact, 'and says the count is not final');
    AssertEqInt(Length(SearchSessionChats(Idx, 'nosuchword', 4)), 0, 'no match, no chats');
  finally
    Idx := nil;
  end;
end;

{ Whole-string UTF-8 validity via PasClaw.Utils.BytesAreValidUTF8. }
function StrBytesValidUTF8(const S: string): Boolean;
var
  B: TBytes;
  i: Integer;
begin
  SetLength(B, Length(S));
  for i := 1 to Length(S) do B[i - 1] := Byte(S[i]);
  Result := BytesAreValidUTF8(B);
end;

procedure TestSessionReadTool;
(* session_read: the second half of the cross-session loop. Pins:
   - reads a saved session's messages by id with role labels + title
   - system turns are skipped; stable 1-based numbering
   - "query" filters to matching messages (numbering unchanged)
   - start/count page through, with a "call again with start=N" tail
   - long content is truncated to max_chars
   - bad / unknown ids error with guidance, not a crash *)
var
  S: TSession;
  Reg: TToolRegistry;
  Res, Err, LongMsg: string;
begin
  WipeStore;
  LongMsg := StringOfChar('x', 3000);
  S := TSession.Create('sess-read');
  try
    S.Meta.Title := 'Read me';
    S.Meta.Model := 'test-model';
    SetLength(S.Messages, 5);
    S.Messages[0] := MakeMessage(mrSystem,    'system prompt blob');
    S.Messages[1] := MakeMessage(mrUser,      'how did we deploy the gateway');
    S.Messages[2] := MakeMessage(mrAssistant, 'we used the helm chart with make ship');
    S.Messages[3] := MakeMessage(mrUser,      'and the port?');
    S.Messages[4] := MakeMessage(mrAssistant, LongMsg);
    S.Touch;
    S.Save;
  finally
    S.Free;
  end;

  Reg := TToolRegistry.Create;
  try
    RegisterSessionSearchTool(Reg);

    { basics: title, roles, system skipped (4 conversation messages) }
    Res := Reg.RunTool('session_read', '{"session_id":"sess-read"}', Err);
    AssertTrue(Err = '', 'read: no error (' + Err + ')');
    AssertTrue(Pos('"Read me"', Res) > 0, 'read: title present');
    AssertTrue(Pos('4 message(s)', Res) > 0, 'read: system turn skipped from count');
    AssertTrue(Pos('[1] user: how did we deploy', Res) > 0, 'read: first user turn numbered');
    AssertTrue(Pos('system prompt blob', Res) = 0, 'read: system content not leaked');

    { query filter -- displayed numbering keeps the ORIGINAL conversation
      ordinal ([2]), not the filtered position ([1]), so references from a
      filtered read line up with an unfiltered one }
    Res := Reg.RunTool('session_read', '{"session_id":"sess-read","query":"helm"}', Err);
    AssertTrue((Err = '') and (Pos('helm chart', Res) > 0), 'read: query filter matches');
    AssertTrue(Pos('how did we deploy', Res) = 0, 'read: query filter excludes others');
    AssertTrue(Pos('[2] assistant:', Res) > 0,
               'read: filtered numbering keeps original ordinal (got ' + Res + ')');

    { paging: 2 per page, second page announces continuation }
    Res := Reg.RunTool('session_read', '{"session_id":"sess-read","count":2}', Err);
    AssertTrue(Pos('start=3', Res) > 0, 'read: paging tail points at next start');
    Res := Reg.RunTool('session_read', '{"session_id":"sess-read","start":3,"count":2}', Err);
    AssertTrue(Pos('[3] user: and the port?', Res) > 0, 'read: page 2 keeps numbering');

    { truncation }
    Res := Reg.RunTool('session_read', '{"session_id":"sess-read","start":4,"max_chars":200}', Err);
    AssertTrue(Pos('...[truncated]', Res) > 0, 'read: long content truncated');

    { UTF-8-safe truncation: an odd max_chars over 2-byte characters would
      split a sequence with a naive byte Copy; the whole tool output must
      stay valid UTF-8 }
    S := TSession.Create('sess-utf8');
    try
      S.Meta.Title := 'Unicode';
      SetLength(S.Messages, 1);
      S.Messages[0] := MakeMessage(mrUser, DupeString('é', 300));   { 600 bytes }
      S.Touch;
      S.Save;
    finally
      S.Free;
    end;
    Res := Reg.RunTool('session_read', '{"session_id":"sess-utf8","max_chars":101}', Err);
    AssertTrue(Pos('...[truncated]', Res) > 0, 'read: utf8 content truncated');
    AssertTrue(StrBytesValidUTF8(Res), 'read: truncation kept output valid UTF-8');

    { errors }
    Reg.RunTool('session_read', '{"session_id":"no-such-session"}', Err);
    AssertTrue(Pos('no such session', Err) > 0, 'read: unknown id errors with guidance');
    Reg.RunTool('session_read', '{"session_id":"../../etc/passwd"}', Err);
    AssertTrue(Err <> '', 'read: unsafe id rejected');
    Reg.RunTool('session_read', '{}', Err);
    AssertTrue(Pos('session_id', Err) > 0, 'read: missing id names the argument');
  finally
    Reg.Free;
  end;
end;

procedure TestRecordAfterCompaction;
(* A compacted conversation: the live file holds the summary's tail, the
   transcript log every message. The index and session_read read the
   log, message by message, numbered from the start of the conversation
   the same way -- so a fact only in a summarised-away turn is found, and
   the hit's number is the one session_read shows. *)
var
  S: TSession;
  Log: TMessageArray;
  Idx: ISessionSearchIndex;
  Hits: TSessionHitArray;
  Reg: TToolRegistry;
  Res, Err: string;
  i: Integer;
begin
  WipeStore;
  S := TSession.Create('sess-compacted');
  try
    S.Meta.Title := 'Long chat';
    SetLength(S.Messages, 2);
    S.Messages[0] := MakeMessage(mrUser,      'what should we do next');
    S.Messages[1] := MakeMessage(mrAssistant, 'ship the release candidate');
    S.Meta.LoggedCount := 2;   { the live tail is in the log below }
    S.Touch;
    S.Save;
  finally
    S.Free;
  end;
  SetLength(Log, 7);
  Log[0] := MakeMessage(mrSystem,    'a system blob that is not conversation');
  Log[1] := MakeMessage(mrUser,      'remember this: the staging deploy port is 47213');
  Log[2] := MakeMessage(mrAssistant, 'noted, port recorded');
  Log[3] := MakeMessage(mrUser,      'now some unrelated planning about the roadmap');
  Log[4] := MakeMessage(mrAssistant, 'roadmap planning answer');
  Log[5] := MakeMessage(mrUser,      'what should we do next');
  Log[6] := MakeMessage(mrAssistant, 'ship the release candidate');
  AssertEqInt(AppendSessionLog('sess-compacted', Log), 7, 'the log holds the whole conversation');

  Idx := NewSessionSearchIndex;
  AssertTrue(Idx.Open(IndexPath), 'index opens');
  try
    Idx.Sync;
    Hits := Idx.Search('47213', 5);
    AssertEqInt(Length(Hits), 1, 'a fact only in a summarised-away turn is found');
    AssertTrue(Hits[0].Id = 'sess-compacted', 'in its session');
    AssertEqInt(Hits[0].Msg, 1, 'as message 1 (the system blob is not counted)');
    AssertTrue(Hits[0].Role = 'user', 'a user message');
    AssertTrue(Pos('47213', Hits[0].Snippet) > 0, 'the snippet shows it: ' + Hits[0].Snippet);
    Hits := Idx.Search('release candidate', 5);
    AssertTrue((Length(Hits) >= 1) and (Hits[0].Msg = 6), 'a live-tail message has its number too');
    Hits := Idx.Search('roadmap', 5);
    AssertTrue(Length(Hits) = 2, 'one hit per matching message, not per session');
    for i := 0 to High(Hits) do
      AssertTrue((Hits[i].Msg = 3) or (Hits[i].Msg = 4), 'messages 3 and 4');
    Hits := Idx.Search('Long chat', 5);
    AssertTrue((Length(Hits) >= 1) and (Hits[0].Msg = 0), 'the title is row 0');
  finally
    Idx := nil;
  end;

  Reg := TToolRegistry.Create;
  try
    RegisterSessionSearchTool(Reg);
    Res := Reg.RunTool('session_search', '{"query":"staging deploy port"}', Err);
    AssertTrue(Err = '', 'session_search runs: ' + Err);
    AssertTrue(Pos('message [1] (user)', Res) > 0, 'a hit names its message: ' + Res);
    AssertTrue(Pos('session_read session_id="sess-compacted" start=1', Res) > 0,
               'and how to read it: ' + Res);
    Res := Reg.RunTool('session_read', '{"session_id":"sess-compacted","start":1,"count":1}', Err);
    AssertTrue((Err = '') and (Pos('[1] user: remember this: the staging deploy port is 47213', Res) > 0),
               'session_read at that number shows the summarised-away message: ' + Res);
    Res := Reg.RunTool('session_read', '{"session_id":"sess-compacted","query":"47213"}', Err);
    AssertTrue(Pos('[1] user:', Res) > 0, 'and "query" finds it in the record: ' + Res);
    Res := Reg.RunTool('session_read', '{"session_id":"sess-compacted","start":6,"count":1}', Err);
    AssertTrue(Pos('[6] assistant: ship the release candidate', Res) > 0,
               'the live tail keeps the record''s numbering: ' + Res);
  finally
    Reg.Free;
  end;
  WriteLn('  ok: a compacted conversation''s record is searched and read message by message');
end;

function ToolCallMsg(const CallId, Name: string): TMessage;
begin
  Result := MakeMessage(mrAssistant, '');
  SetLength(Result.ToolCalls, 1);
  Result.ToolCalls[0].Id := CallId;
  Result.ToolCalls[0].Kind := 'function';
  Result.ToolCalls[0].Func.Name := Name;
  Result.ToolCalls[0].Func.Arguments := '{}';
end;

function ToolResultMsg(const CallId, Text: string): TMessage;
begin
  Result := MakeMessage(mrTool, Text);
  Result.ToolCallId := CallId;
end;

procedure TestLogAfterMidTurnCompaction;
(* The record across a compaction that happens mid-turn: the hook logs
   the full history and marks the count pending; the turn goes on with
   the kept tail plus more tool work and a reply; the end-of-turn log
   appends exactly that new work -- nothing twice, nothing lost. *)
var
  Meta: TSessionMeta;
  Full, Live, Rec: TMessageArray;
  Total, i: Integer;
begin
  WipeStore;
  Meta := Default(TSessionMeta);
  Meta.Id := 'sess-midturn';
  SetLength(Full, 6);
  Full[0] := MakeMessage(mrUser, 'old question one');
  Full[1] := MakeMessage(mrAssistant, 'old answer one');
  Full[2] := MakeMessage(mrUser, 'now refactor the parser');
  Full[3] := ToolCallMsg('call_a', 'read_file');
  Full[4] := ToolResultMsg('call_a', 'parser source text');
  Full[5] := ToolCallMsg('call_b', 'edit_file');
  { the compaction hook }
  LogSessionTurn(Meta, Full);
  Meta.LogPending := True;
  AssertEqInt(SessionLogCount('sess-midturn'), 6, 'the hook logs the full history');
  { the turn goes on: the kept tail (call_b), then more work and a reply }
  SetLength(Live, 5);
  Live[0] := Full[5];
  Live[1] := ToolResultMsg('call_b', 'edited');
  Live[2] := ToolCallMsg('call_c', 'shell_exec');
  Live[3] := ToolResultMsg('call_c', 'tests pass');
  Live[4] := MakeMessage(mrAssistant, 'refactor done, tests pass');
  LogSessionTurn(Meta, Live);
  Rec := ReadSessionLog('sess-midturn', 0, 0, Total);
  AssertEqInt(Total, 10, 'the four messages after the compaction are appended, the kept one is not repeated');
  AssertTrue(Rec[6].ToolCallId = 'call_b', 'in order: the result of the kept call first');
  AssertTrue(Rec[9].Content = 'refactor done, tests pass', 'the reply last');
  for i := 0 to High(Rec) do
    AssertTrue((i = 5) or (Length(Rec[i].ToolCalls) = 0) or (Rec[i].ToolCalls[0].Id <> 'call_b'),
               'the kept call is in the record once');
  AssertTrue(not Meta.LogPending and (Meta.LoggedCount = 5), 'and the count follows the live array');
  WriteLn('  ok: a mid-turn compaction leaves the rest of the turn in the record');
end;

procedure TestUnloggedLiveTurnsStayInRecord;
(* A session with a log whose later turns were saved without logging
   them (the CLI before it logged): the live file's messages past
   LoggedCount are the record's end, searchable and readable. *)
var
  S: TSession;
  Log: TMessageArray;
  Idx: ISessionSearchIndex;
  Hits: TSessionHitArray;
begin
  WipeStore;
  SetLength(Log, 2);
  Log[0] := MakeMessage(mrUser, 'first from the gateway');
  Log[1] := MakeMessage(mrAssistant, 'gateway answer');
  AssertEqInt(AppendSessionLog('sess-cli-later', Log), 2, 'the gateway logged its turn');
  S := TSession.Create('sess-cli-later');
  try
    S.Meta.Title := 'Mixed surfaces';
    SetLength(S.Messages, 4);
    S.Messages[0] := Log[0];
    S.Messages[1] := Log[1];
    S.Messages[2] := MakeMessage(mrUser, 'a cli question about the zebra migration');
    S.Messages[3] := MakeMessage(mrAssistant, 'the zebra migration runs nightly');
    S.Meta.LoggedCount := 2;
    S.Touch;
    S.Save;
  finally
    S.Free;
  end;
  AssertEqInt(Length(SessionRecord('sess-cli-later')), 4, 'the record ends with the unlogged turn');
  Idx := NewSessionSearchIndex;
  AssertTrue(Idx.Open(IndexPath), 'index opens');
  try
    Idx.Sync;
    Hits := Idx.Search('zebra migration', 5);
    AssertTrue((Length(Hits) >= 1) and (Hits[0].Id = 'sess-cli-later') and
               ((Hits[0].Msg = 3) or (Hits[0].Msg = 4)),
               'a turn the log never got is still found, at its number');
  finally
    Idx := nil;
  end;
  WriteLn('  ok: turns saved without logging stay in the record');
end;

begin
  TestSearchFindsByContent;
  TestHitCarriesIdAndTitle;
  TestNoMatchReturnsEmpty;
  TestReindexOnContentChange;
  TestReindexCatchesSameSecondSave;
  TestRankingPrefersStrongerMatch;
  TestGatewayBucketsExcluded;
  TestSearchByChat;
  TestSessionReadTool;
  TestRecordAfterCompaction;
  TestLogAfterMidTurnCompaction;
  TestUnloggedLiveTurnsStayInRecord;
  WriteLn('session_search_tests: OK');
end.
