program gateway_stats_buckets_tests;
(*
  Covers the per-endpoint stats buckets the gateway writes for
  stateless requests (/v1/chat, /v1/chat/completions, /v1/responses).

  We can't drive a real HTTP request from a unit test without
  standing up the Indy server, so the surface we pin is the
  on-disk shape:

    - Leading-underscore session ids ('_gateway_v1_chat' etc.)
      pass IsSafeSessionId.
    - The bucket session round-trips through Save / Load like any
      other session.
    - Repeated AccumulateTurnStats calls on the same bucket sum
      across calls (simulating two gateway requests hitting the
      same endpoint back-to-back), which is the key property the
      gateway helper relies on.
    - The Title we stamp on first create survives subsequent
      saves (operator-facing label in the web UI sidebar).

  The actual concurrency helper (TCriticalSection) and the http
  wiring belong to the gateway unit and are exercised in
  integration; this test pins the per-session contract.

  Also the cached /v1/stats answer (StatsCacheGet / Put / Drop): an
  answer put together before the cache was dropped -- a request already
  reading the sessions when POST /v1/stats/reset ran -- is not stored
  after it, and one started after the drop is.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  SysUtils,
  PasClaw.Config,
  PasClaw.Providers.Types,
  PasClaw.Session.Store,
  PasClaw.Tools.ToolLoop,
  PasClaw.Gateway.Server;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure AssertEqStr(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' (got "' + Got + '", want "' + Want + '")');
end;

procedure AssertEqInt(Got, Want: Int64; const Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' (got ' + IntToStr(Got) + ', want ' + IntToStr(Want) + ')');
end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure AssertFalse(Cond: Boolean; const Msg: string);
begin
  if Cond then Fail_(Msg);
end;

procedure TestLeadingUnderscoreIdIsSafe;
{ The bucket ids start with '_' on purpose -- they sort to the
  top of the sidebar and visually distinguish from operator
  sessions. Pin that IsSafeSessionId tolerates the leading
  underscore; a future tightening of the validator would
  silently lose every gateway bucket. }
begin
  AssertTrue(IsSafeSessionId('_gateway_v1_chat'),
             '_gateway_v1_chat is a safe id');
  AssertTrue(IsSafeSessionId('_gateway_v1_chat_completions'),
             '_gateway_v1_chat_completions is a safe id');
  AssertTrue(IsSafeSessionId('_gateway_v1_responses'),
             '_gateway_v1_responses is a safe id');
end;

procedure TestBucketAccumulatesAcrossCalls;
{ Two gateway requests to the same endpoint should sum into the
  same on-disk bucket. We simulate by opening the bucket session
  twice (once per request), bumping counters each time, saving,
  and reading back the cumulative totals. If accumulation drops
  the prior turn on every save, the test fails. }
const
  Id = '_gateway_v1_chat_completions';
var
  S: TSession;
begin
  { Make sure we're starting clean. }
  if FileExists(SessionPath(Id)) then DeleteFile(SessionPath(Id));

  { First "request" -- bucket created on first save. }
  S := TSession.Create(Id);
  try
    S.Meta.Title    := '(gateway: /v1/chat/completions)';
    S.Meta.Provider := 'anthropic';
    S.Meta.Model    := 'claude-opus-4-8';
    AccumulateTurnStats(S.Meta, 100, 200, 0, 0, 1, 0);
    S.Save;
  finally
    S.Free;
  end;

  { Second "request" -- bucket re-opened, counters bumped, saved. }
  S := TSession.Create(Id);
  try
    AssertEqStr(S.Meta.Title, '(gateway: /v1/chat/completions)',
                'title survives the second open');
    AssertEqInt(S.Meta.Stats.InputTokens, 100,
                'first turn counters loaded back from disk');
    AccumulateTurnStats(S.Meta, 50, 75, 0, 0, 2, 0);
    S.Save;
  finally
    S.Free;
  end;

  { Final read: totals must be the SUM of the two requests, not
    the second alone. }
  S := TSession.Create(Id);
  try
    AssertEqInt(S.Meta.Stats.InputTokens,  150,
                'input tokens summed across both turns');
    AssertEqInt(S.Meta.Stats.OutputTokens, 275,
                'output tokens summed');
    AssertEqInt(S.Meta.Stats.Turns,        2,
                'turns count = number of accumulate calls');
    AssertEqInt(S.Meta.Stats.ToolCalls,    3,
                'tool calls summed');
  finally
    S.Free;
    DeleteFile(SessionPath(Id));
  end;
end;

procedure TestDistinctBucketsDontInterfere;
{ Different endpoints get different ids, must not collide.
  Bumping the chat-completions bucket leaves the responses
  bucket untouched. }
const
  IdA = '_gateway_v1_chat_completions';
  IdB = '_gateway_v1_responses';
var
  S: TSession;
begin
  if FileExists(SessionPath(IdA)) then DeleteFile(SessionPath(IdA));
  if FileExists(SessionPath(IdB)) then DeleteFile(SessionPath(IdB));

  S := TSession.Create(IdA);
  try
    AccumulateTurnStats(S.Meta, 999, 999, 0, 0, 5, 0);
    S.Save;
  finally
    S.Free;
  end;

  S := TSession.Create(IdB);
  try
    AssertEqInt(S.Meta.Stats.InputTokens, 0,
                'sibling bucket starts at zero');
    AssertEqInt(S.Meta.Stats.Turns,       0,
                'sibling bucket turns at zero');
  finally
    S.Free;
    DeleteFile(SessionPath(IdA));
    if FileExists(SessionPath(IdB)) then DeleteFile(SessionPath(IdB));
  end;
end;

procedure TestRawHelperAccumulatesPassthroughTraffic;
(* Codex P2 on PR #204. The /v1/responses HasFunctionTools branch
   (Codex CLI's dominant flow) doesn't run RunToolLoop -- it calls
   FProvider.Chat / ChatStream directly. The Loop-shape accumulator
   wouldn't fire on that path, so the responses bucket stayed at
   zero for client-tools traffic.

   Fix exposes AccumulateGatewayStatsRaw in the interface so the
   passthrough sites can hand it the provider's Usage + tool-call
   count without faking a TToolLoopResult. We pin here that the
   raw helper accumulates the same way the existing Loop-shape
   helper does -- two calls sum across, the bucket title sticks,
   the provider/model labels survive. *)
const
  Id = '_gateway_v1_responses';
var
  Cfg: TConfig;
  U: TUsageInfo;
  S: TSession;
begin
  if FileExists(SessionPath(Id)) then DeleteFile(SessionPath(Id));

  Cfg := TConfig.Create;
  try
    Cfg.StatsCollectionEnabled := True;
    SetLength(Cfg.Providers, 0);
    SetLength(Cfg.Fallbacks, 0);

    { First passthrough call: 500 in / 200 out, 3 tool calls
      the model emitted (client executes them, we don't). }
    U := Default(TUsageInfo);
    U.InputTokens  := 500;
    U.OutputTokens := 200;
    AccumulateGatewayStatsRaw(Cfg, Id, '(gateway: /v1/responses)',
                               'anthropic', 'claude-opus-4-8',
                               U, 3, 0);

    { Second passthrough call: another 700/300, 1 tool call. }
    U := Default(TUsageInfo);
    U.InputTokens  := 700;
    U.OutputTokens := 300;
    AccumulateGatewayStatsRaw(Cfg, Id, '(gateway: /v1/responses)',
                               'anthropic', 'claude-opus-4-8',
                               U, 1, 0);
  finally
    Cfg.Free;
  end;

  S := TSession.Create(Id);
  try
    AssertEqStr(S.Meta.Title, '(gateway: /v1/responses)',
                'title stamped on first save');
    AssertEqInt(S.Meta.Stats.InputTokens,  1200,
                'input tokens summed across two passthrough turns');
    AssertEqInt(S.Meta.Stats.OutputTokens, 500,
                'output tokens summed');
    AssertEqInt(S.Meta.Stats.Turns,        2,
                'turns count = number of passthrough calls');
    AssertEqInt(S.Meta.Stats.ToolCalls,    4,
                'tool calls summed across both turns');
  finally
    S.Free;
    DeleteFile(SessionPath(Id));
  end;
end;

procedure TestRawHelperRespectsStatsFlag;
{ Sanity: with stats collection off, the raw helper writes
  nothing (no bucket file appears). Pins the early-exit so the
  Codex review's fix doesn't accidentally always-on the
  accumulator. }
const
  Id = '_gateway_v1_responses';
var
  Cfg: TConfig;
  U: TUsageInfo;
begin
  if FileExists(SessionPath(Id)) then DeleteFile(SessionPath(Id));

  Cfg := TConfig.Create;
  try
    Cfg.StatsCollectionEnabled := False;
    U := Default(TUsageInfo);
    U.InputTokens  := 100;
    U.OutputTokens := 200;
    AccumulateGatewayStatsRaw(Cfg, Id, '(gateway: /v1/responses)',
                               'anthropic', 'claude-opus-4-8', U, 0, 0);
    AssertFalse(FileExists(SessionPath(Id)),
                'stats flag off -> no bucket file written');
  finally
    Cfg.Free;
    if FileExists(SessionPath(Id)) then DeleteFile(SessionPath(Id));
  end;
end;

procedure TestSessionFromUserField;
{ /v1/chat/completions derives a session from the OpenAI `user` field
  when no X-PasClaw-Session header is present (OpenClaw-compatible).
  Pin the contract: stable per value, distinct across values, hashed
  (raw user string never appears in the id), '' / blank -> stateless. }
var
  A, B: string;
  i: Integer;
begin
  AssertEqStr(SessionFromUserField(''), '', 'no user field -> stateless');
  AssertEqStr(SessionFromUserField('   '), '', 'blank user field -> stateless');

  A := SessionFromUserField('sweetconsole-tasker');
  B := SessionFromUserField('sweetconsole-tasker');
  AssertEqStr(A, B, 'same user value -> same session across calls');
  AssertTrue(A <> SessionFromUserField('sweetconsole-other'),
             'different user values -> different sessions');
  AssertEqStr(SessionFromUserField('  sweetconsole-tasker  '), A,
              'surrounding whitespace does not change the session');

  AssertEqStr(Copy(A, 1, 5), 'user-', 'derived id carries the user- prefix');
  AssertEqInt(Length(A), 5 + 16, 'user- prefix + 16 hex chars');
  for i := 6 to Length(A) do
    AssertTrue(CharInSet(A[i], ['0'..'9', 'a'..'f']),
               'hash part is lowercase hex');
  AssertTrue(Pos('sweetconsole', A) = 0,
             'raw user string never appears in the session id');
end;

procedure TestNamedSessionTurnCountsInItsSession;
(* A turn on a named session (X-PasClaw-Session: an attached `pasclaw
   agent --attach --session X`, the web UI) is counted in X, and no stats
   bucket appears. Seen in a real run: the transcript went into X and the
   tokens into a separate, empty _gateway_v1_chat_completions_<model>-<hash>
   file, X's own totals stuck at its last local turn. A turn on no
   session still goes to the bucket, and each is counted once. *)
const
  Sid = 'stats-follow-session';
var
  Cfg: TConfig;
  Loop: TToolLoopResult;
  S: TSession;
  Bucket: string;
begin
  Bucket := '_gateway_v1_chat_completions_anthropic-m-1-test';
  if FileExists(SessionPath(Sid)) then DeleteFile(SessionPath(Sid));
  if FileExists(SessionPath(Bucket)) then DeleteFile(SessionPath(Bucket));

  Cfg := TConfig.Create;
  try
    Cfg.StatsCollectionEnabled := True;
    SetLength(Cfg.Providers, 0);
    SetLength(Cfg.Fallbacks, 0);

    { the session already has a local turn on its books }
    S := TSession.Create(Sid);
    try
      AccumulateTurnStats(S.Meta, 10, 5, 0, 0, 0, 0);
      S.Save;
    finally
      S.Free;
    end;

    Loop := Default(TToolLoopResult);
    Loop.Content := 'done';
    Loop.TotalUsage.InputTokens := 1000;
    Loop.TotalUsage.OutputTokens := 200;
    Loop.TotalUsage.CacheReadTokens := 300;
    Loop.TotalUsage.CacheCreatedTokens := 40;
    Loop.ToolCallsDispatched := 7;
    RecordGatewayTurn(Cfg, Sid, '(gateway: /v1/chat/completions)', Bucket,
                      '(gateway: /v1/chat/completions m-1)', 'anthropic', 'm-1', Loop);

    AssertFalse(FileExists(SessionPath(Bucket)),
                'a turn on a named session leaves no stats bucket behind');
    S := TSession.Create(Sid);
    try
      AssertEqInt(S.Meta.Stats.InputTokens, 1010, 'input tokens land in the named session');
      AssertEqInt(S.Meta.Stats.OutputTokens, 205, 'output tokens land in the named session');
      AssertEqInt(S.Meta.Stats.CacheReadTokens, 300, 'cache reads land in the named session');
      AssertEqInt(S.Meta.Stats.CacheCreatedTokens, 40, 'cache writes land in the named session');
      AssertEqInt(S.Meta.Stats.Turns, 2, 'the gateway turn adds to the local one');
      AssertEqInt(S.Meta.Stats.ToolCalls, 7, 'tool calls land in the named session');
      AssertEqStr(S.Meta.Model, 'm-1', 'the session names the model the turn ran on');
    finally
      S.Free;
    end;

    { no session: the bucket, as before, and the session is untouched }
    RecordGatewayTurn(Cfg, '', '(gateway: /v1/chat/completions)', Bucket,
                      '(gateway: /v1/chat/completions m-1)', 'anthropic', 'm-1', Loop);
    AssertTrue(FileExists(SessionPath(Bucket)), 'a turn on no session is counted in the bucket');
    S := TSession.Create(Bucket);
    try
      AssertEqInt(S.Meta.Stats.InputTokens, 1000, 'bucket: one turn''s input tokens');
      AssertEqInt(S.Meta.Stats.Turns, 1, 'bucket: one turn');
      AssertEqInt(Length(S.Messages), 0, 'bucket: counters, no transcript');
    finally
      S.Free;
    end;
    S := TSession.Create(Sid);
    try
      AssertEqInt(S.Meta.Stats.Turns, 2, 'a stateless turn does not touch the named session');
    finally
      S.Free;
    end;

    { an unsafe id is no session: the bucket gets it, no file is minted }
    RecordGatewayTurn(Cfg, '../evil', 't', Bucket, 'b', 'anthropic', 'm-1', Loop);
    S := TSession.Create(Bucket);
    try
      AssertEqInt(S.Meta.Stats.Turns, 2, 'an unsafe session id falls back to the bucket');
    finally
      S.Free;
    end;
  finally
    Cfg.Free;
    if FileExists(SessionPath(Sid)) then DeleteFile(SessionPath(Sid));
    if FileExists(SessionPath(Bucket)) then DeleteFile(SessionPath(Bucket));
  end;
end;

procedure TestStaleStatsAnswerIsNotCached;
var
  Body: string;
  Before, After, Now_: Int64;
begin
  StatsCacheDrop;
  AssertFalse(StatsCacheGet(Body, Before), 'nothing is cached after a drop');

  { A request starts adding the totals up; a reset lands; the request
    finishes and tries to store what it has. }
  StatsCacheDrop;
  AssertFalse(StatsCachePut(Before, '{"input_tokens":1631552496}'),
              'an answer from before the drop is refused');
  AssertFalse(StatsCacheGet(Body, After), 'and it is not served afterwards');
  AssertEqStr(Body, '', 'no body comes back with a miss');
  AssertTrue(After <> Before, 'a drop changes the generation');

  { One started after the drop is kept, and served. }
  AssertTrue(StatsCachePut(After, '{"input_tokens":0}'),
             'an answer from after the drop is stored');
  AssertTrue(StatsCacheGet(Body, Now_), 'and served while fresh');
  AssertEqStr(Body, '{"input_tokens":0}', 'the stored body is what comes back');
  AssertEqInt(Now_, After, 'storing does not change the generation');

  { Two requests under the same generation: the later store wins, as
    before -- both are from after the last drop. }
  AssertTrue(StatsCachePut(After, '{"input_tokens":18}'), 'a second store under the same generation');
  AssertTrue(StatsCacheGet(Body, Now_) and (Body = '{"input_tokens":18}'), 'replaces the first');

  StatsCacheDrop;
  AssertFalse(StatsCacheGet(Body, Now_), 'a drop empties the cache');
end;

begin
  TestStaleStatsAnswerIsNotCached;
  TestLeadingUnderscoreIdIsSafe;
  TestBucketAccumulatesAcrossCalls;
  TestDistinctBucketsDontInterfere;
  TestRawHelperAccumulatesPassthroughTraffic;
  TestRawHelperRespectsStatsFlag;
  TestSessionFromUserField;
  TestNamedSessionTurnCountsInItsSession;
  WriteLn('gateway_stats_buckets_tests: OK');
end.
