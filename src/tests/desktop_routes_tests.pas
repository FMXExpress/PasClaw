program desktop_routes_tests;
(*
  Pins the desktop HTTP surface (PasClaw.Gateway.Desktop) end to end without
  a socket: every route, its status codes, and -- the part that matters --
  that path traversal cannot reach a file through the *routing* layer either,
  not just through PasClaw.Apps' resolver.

  Also pins the two injected capabilities (job runner, page generator):
  absent, their routes must answer 503 with an explanation rather than
  pretending to work.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  { Starting an app spawns a drain thread, and on FPC/Linux the pthreads
    driver has to be linked in before anything that touches TThread. }
  {$IFDEF FPC}{$IFDEF UNIX}cthreads,{$ENDIF}{$ENDIF}
  SysUtils, Classes,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Config,
  PasClaw.Workspaces,
  PasClaw.Projects.Store,
  PasClaw.Apps,
  PasClaw.Pages,
  PasClaw.Suite,
  PasClaw.Suite.Notes,
  PasClaw.Apps.Runner,
  PasClaw.Apps.Errors,
  PasClaw.Projects.Tools,
  PasClaw.Desktop.Events,
  PasClaw.Decisions,
  PasClaw.Agents,
  PasClaw.Teams,
  PasClaw.Tools.ToolLoop,   { TryHoldWorkspaceSwitch -- a chat turn's hold }
  PasClaw.Gateway.Desktop;

var
  Failures: Integer = 0;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Inc(Failures);
end;

procedure ExpectTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure ExpectStr(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' -- got "' + Got + '", want "' + Want + '"');
end;

function Req(const Method, Doc, Body: string; out Resp: TDesktopResponse): Boolean;
begin
  Result := DesktopRoute(Method, Doc, '', Body, Resp);
end;

function Req2(const Method, Doc, Query, Body: string;
  out Resp: TDesktopResponse): Boolean;
begin
  Result := DesktopRoute(Method, Doc, Query, Body, Resp);
end;

{ Assert a route answers with the given status. }
procedure ExpectStatus(const Method, Doc, Body: string; Want: Integer;
  const Msg: string);
var
  R: TDesktopResponse;
begin
  if not Req(Method, Doc, Body, R) then
  begin
    Fail_(Msg + ' -- route not handled at all');
    Exit;
  end;
  if R.Status <> Want then
    Fail_(Msg + ' -- got ' + IntToStr(R.Status) + ', want ' + IntToStr(Want) +
          ' (body: ' + Copy(R.Body, 1, 200) + ')');
end;

{ The JSON writer pretty-prints ("key" : "value"), so a raw substring match
  against compact JSON would fail for formatting reasons rather than real
  ones. Compare with all spaces removed. }
function Squeeze(const S: string): string;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to Length(S) do
    if S[I] <> ' ' then Result := Result + S[I];
end;

procedure ExpectBodyContains(const Method, Doc, Body, Needle, Msg: string);
var
  R: TDesktopResponse;
begin
  if not Req(Method, Doc, Body, R) then
  begin
    Fail_(Msg + ' -- route not handled');
    Exit;
  end;
  if Pos(Squeeze(Needle), Squeeze(R.Body)) = 0 then
    Fail_(Msg + ' -- "' + Needle + '" not in: ' + Copy(R.Body, 1, 300));
end;

{ The opposite assertion. Worth having explicitly: "this is absent" is
  most of what a filter is FOR, and a test that only ever checks for
  presence cannot tell a working filter from no filter at all. }
procedure ExpectBodyMissing(const Method, Doc, Body, Needle, Msg: string);
var
  R: TDesktopResponse;
begin
  if not Req(Method, Doc, Body, R) then
  begin
    Fail_(Msg + ' -- route not handled');
    Exit;
  end;
  if Pos(Squeeze(Needle), Squeeze(R.Body)) > 0 then
    Fail_(Msg + ' -- "' + Needle + '" should NOT be in: ' + Copy(R.Body, 1, 300));
end;

{ String field of a JSON response, compared after decoding -- the right way
  to assert a value that itself contains quotes. }
procedure ExpectField(const Method, Doc, Body, Key, Want, Msg: string);
var
  R: TDesktopResponse;
  Obj: TJsonObject;
  Got: string;
begin
  if not Req(Method, Doc, Body, R) then
  begin
    Fail_(Msg + ' -- route not handled');
    Exit;
  end;
  try
    Obj := TJsonObject.Parse(R.Body);
  except
    Fail_(Msg + ' -- response is not JSON: ' + Copy(R.Body, 1, 200));
    Exit;
  end;
  try
    Got := Obj.GetStr(Key, #1'missing');
  finally
    Obj.Free;
  end;
  if Got <> Want then
    Fail_(Msg + ' -- ' + Key + ' is "' + Got + '", want "' + Want + '"');
end;

{ No asset route may ever hand back a FilePath outside the app dir. }
procedure ExpectNoFile(const Doc, Msg: string);
var
  R: TDesktopResponse;
begin
  if not Req('GET', Doc, '', R) then Exit;   { unrouted is fine }
  if R.FilePath <> '' then
    Fail_('ESCAPE: ' + Msg + ' served ' + R.FilePath);
  if R.Status = 200 then
    Fail_('ESCAPE: ' + Msg + ' answered 200');
end;

{ ---- stub capabilities, to prove the wiring and the 503 fallback ---- }

var
  RunnerCalledWith: string = '';

function StubRunner(const Project, TaskId, Prompt: string;
  out JobId, Err: string): Boolean;
begin
  RunnerCalledWith := Project + '/' + TaskId + '/' + Prompt;
  Err := '';
  JobId := CreateJob(Project, TaskId, 'stub-session', Err);
  Result := JobId <> '';
end;

{ Records what the route handed the generator, so the assertions can check
  that a follow-up actually arrived as one. }
var
  GLastRevise: string = '';

function StubPageGen(const Query: string; Kind: TPageKind;
  const RevisePageId: string;
  out Title, BodyHTML, SourcesJSON, Err: string): Boolean;
begin
  Err := '';
  GLastRevise := RevisePageId;
  Title := 'About ' + Query;
  BodyHTML := '<p>Answer about ' + Query + '</p>';
  SourcesJSON := '[{"title":"Example","url":"https://example.com/a"}]';
  Result := True;
end;

{ Drain a subscriber until Needle shows up or the wait runs out. Bounded so
  a missing event fails the test rather than hanging the suite. }
function SawEvent(Sub: TEventSubscriber; const Needle: string): Boolean;
var
  Lines: TStringList;
  I, Waited: Integer;
begin
  Result := False;
  Waited := 0;
  while (not Result) and (Waited < 60) do
  begin
    Sub.WaitFor(50);
    Lines := Sub.Drain(128);
    try
      for I := 0 to Lines.Count - 1 do
        if Pos(Needle, Lines[I]) > 0 then Result := True;
    finally
      Lines.Free;
    end;
    Inc(Waited);
  end;
end;

(* The review routes are the OPERATOR's: a person can switch review on,
   close or send back a submitted task, and read the receipts. The rules
   that bind agents are pinned in team_review_tests; what is pinned here
   is that the HTTP surface speaks them -- right status codes, the new
   fields, and verdicts attributed to the operator. *)
procedure TestReviewRoutes;
var
  R: TDesktopResponse;
  Err: string;
  Obj, Last: TJsonObject;
  Arr: TJsonArray;
begin
  CreateProject('Review Routes', 'review-routes', '', Err);
  ExpectBodyContains('POST', '/v1/projects/review-routes/review',
                     '{"review":true,"reviewers":["QA"]}', '"review":true',
                     'review switched on over HTTP');
  ExpectBodyContains('GET', '/v1/projects/review-routes', '', '"reviewers":["qa"]',
                     'the project reports its reviewers, slugged');
  ExpectStatus('POST', '/v1/projects/review-routes/review', '', 400,
               'switching review needs a body');
  ExpectStatus('POST', '/v1/projects/nope/review', '{"review":true}', 404,
               'and a project');

  ExpectBodyContains('POST', '/v1/projects/review-routes/tasks',
                     '{"title":"Form","criteria":"save adds a row"}', 'T0001',
                     'a task created with criteria');
  ExpectBodyContains('GET', '/v1/projects/review-routes/tasks/T0001', '',
                     '"criteria":"save adds a row"', 'criteria in the task JSON');
  ExpectStatus('PATCH', '/v1/projects/review-routes/tasks/T0001',
               '{"status":"review"}', 400, 'review is not a status you PATCH');
  ExpectStatus('POST', '/v1/projects/review-routes/tasks/T0001/verdict',
               '{"verdict":"accept"}', 409, 'a verdict on a task not in review is a 409');

  UpdateTask('review-routes', 'T0001', '', '-', 'active', Err, 'dev');
  SubmitTask('review-routes', 'T0001', 'dev', 'ran it: a row', '', Err);
  ExpectBodyContains('GET', '/v1/projects/review-routes/tasks/T0001', '',
                     '"status":"review"', 'the task shows review');
  ExpectBodyContains('GET', '/v1/projects/review-routes/tasks/T0001', '',
                     '"submitted_by":"dev"', 'with who submitted it');
  ExpectBodyContains('GET', '/v1/projects/review-routes', '', '"review_tasks":1',
                     'and the board counts it');

  ExpectStatus('POST', '/v1/projects/review-routes/tasks/T0001/verdict',
               '{"verdict":"maybe"}', 400, 'a verdict is accept or reject');
  ExpectStatus('POST', '/v1/projects/review-routes/tasks/T0001/verdict',
               '{"verdict":"reject"}', 400, 'a reject needs a reason');
  ExpectBodyContains('POST', '/v1/projects/review-routes/tasks/T0001/verdict',
                     '{"verdict":"reject","reason":"blank rows save"}', '"status":"active"',
                     'the operator sends it back');
  ExpectBodyContains('GET', '/v1/projects/review-routes/tasks/T0001', '',
                     'blank rows save', 'with the reason in its notes');
  SubmitTask('review-routes', 'T0001', 'dev', 'blank rows refused now', '', Err);
  ExpectBodyContains('POST', '/v1/projects/review-routes/tasks/T0001/verdict',
                     '{"verdict":"accept"}', '"status":"done"', 'the operator accepts');
  ExpectBodyContains('GET', '/v1/projects/review-routes/tasks/T0001', '',
                     '"verdict_by":"operator"', 'recorded as the operator''s');

  ExpectBodyContains('GET', '/v1/projects/review-routes/activity', '', '"event":"accept"',
                     'the activity route serves the receipts');
  ExpectBodyContains('GET', '/v1/projects/review-routes/activity', '', '"by":"operator"',
                     'attributed');
  ExpectStatus('GET', '/v1/projects/nope/activity', '', 404, 'activity of a missing project');

  { waits_on over HTTP: set on create, computed readiness in the JSON, a
    cycle refused on PATCH. }
  ExpectBodyContains('POST', '/v1/projects/review-routes/tasks',
                     '{"title":"Later","waits_on":["T0001"]}', 'T0002',
                     'a task created waiting on another');
  ExpectBodyContains('GET', '/v1/projects/review-routes/tasks/T0002', '',
                     '"waits_on":["T0001"]', 'its waits_on is in the JSON');
  ExpectBodyContains('GET', '/v1/projects/review-routes/tasks/T0002', '',
                     '"ready":true', 'ready, since T0001 is done');
  ExpectBodyContains('POST', '/v1/projects/review-routes/tasks', '{"title":"Third"}',
                     'T0003', 'a third task');
  ExpectStatus('PATCH', '/v1/projects/review-routes/tasks/T0002',
               '{"waits_on":["T0003"]}', 200, 'a new edge');
  ExpectBodyContains('GET', '/v1/projects/review-routes/tasks/T0002', '',
                     '"ready":false', 'and now it waits');
  ExpectStatus('PATCH', '/v1/projects/review-routes/tasks/T0003',
               '{"waits_on":["T0002"]}', 400, 'a cycle is a 400');
  ExpectStatus('POST', '/v1/projects/review-routes/tasks',
               '{"title":"Orphan","waits_on":["T0099"]}', 400,
               'an unknown prerequisite is a 400');

  { `team up` turns review on for the board it works -- here one it made
    from a goal, parked so nothing tries to run. }
  ExpectBodyContains('POST', '/v1/teams/up',
                     '{"template":"software-team","goal":"a tally counter","parked":true}',
                     '"project"', 'a parked team comes up');
  ExpectBodyContains('GET', '/v1/projects/tally-counter', '', '"review":true',
                     'and its board requires review');
  ExpectBodyContains('GET', '/v1/projects/tally-counter', '', '"reviewers":["qa"]',
                     'with the template''s reviewer');
  (* Resumed on its own board (up again with the project, no goal -- what
     the clients' Resume sends), the team keeps the goal it was started
     on: a resume that blanked it left the lead a kickoff with no goal. *)
  ExpectStatus('POST', '/v1/teams/up',
               '{"template":"software-team","project":"tally-counter","parked":true}', 200,
               'up again on its board');
  ExpectBodyContains('GET', '/v1/teams/status', '', '"goal" : "a tally counter"',
                     'keeps the goal it was started on');
  (* A name that is not a template is answered with the names that are:
     the desktop's team_up reaches this route with whatever the model
     chose to call the team, and has no way to list them. *)
  ExpectStatus('POST', '/v1/teams/up',
               '{"template":"marketing","goal":"launch the app","parked":true}', 404,
               'an unknown template is a 404');
  ExpectBodyContains('POST', '/v1/teams/up',
                     '{"template":"marketing","goal":"launch the app","parked":true}',
                     'marketing-team', 'that names the templates there are');
  ExpectBodyContains('GET', '/v1/teams', '', '"marketing-team"',
                     'the marketing team is in the catalogue the desktops list');
  if Req2('GET', '/v1/projects/review-routes/activity', 'task=T0001&limit=2', '', R) then
  begin
    Obj := TJsonObject.Parse(R.Body);
    try
      Arr := Obj.ChildArray('events');
      try
        ExpectTrue((Arr <> nil) and (Arr.Count = 2), 'limit keeps the newest lines');
        if (Arr <> nil) and (Arr.Count = 2) then
        begin
          Last := Arr.ItemObject(1);
          try
            ExpectTrue((Last <> nil) and (Last.GetStr('event', '') = 'accept'),
                       'oldest first, so the last line is the latest');
          finally
            Last.Free;
          end;
        end;
      finally
        Arr.Free;
      end;
    finally
      Obj.Free;
    end;
  end
  else
    Fail_('activity with a query -- route not handled');
end;

(* The operator's queue over HTTP: decisions listed and answered, and
   /v1/needs-you gathering open decisions with the reviews no agent can
   give. *)
(* The tick's reports ride the cadence, not the mail. A stall report is
   itself mail, and mail makes a team due -- so a report sent on every
   due pass was sent again on the next one, and the next, for as long as
   the lead had not acted: every 30 seconds, and every second once mail
   ends the tick's sleep. *)
procedure TestTickReportsOnCadence;
var
  Info: TAgentInfo;
  S: TTeamState;
  Err, Path: string;
  Obj: TJsonObject;
  First, Second: Integer;
  Stamp: string;
begin
  WriteLn('-- the tick reports a stall once per cadence, not once per pass');
  Info := Default(TAgentInfo);
  Info.Name := 'tp-lead'; Info.Role := 'r';
  SaveAgent(Info, Err);
  Info.Name := 'tp-dev'; Info.Parent := 'tp-lead';
  SaveAgent(Info, Err);
  ForceDirectories(WorkspaceSubdir('teams'));
  WriteFileText(JoinPath(WorkspaceSubdir('teams'), 'tick-team.json'),
    '{"name":"tick-team","agents":[{"name":"tp-lead","role":"r"},' +
    '{"name":"tp-dev","role":"r","parent":"tp-lead"}]}');
  CreateProject('Tick Board', 'tick-board', '', Err);
  CreateTask('tick-board', 'Nobody owns this', '', Err);
  Path := JoinPath(TaskDir('tick-board', 'T0001'), 'task.json');
  Obj := TJsonObject.Parse(ReadFileText(Path));
  try
    Obj.PutStr('updated', '2000-01-01T00:00:00Z');
    WriteFileText(Path, Obj.ToJSON);
  finally
    Obj.Free;
  end;
  S := Default(TTeamState);
  S.Name := 'tick-team';
  S.Project := 'tick-board';
  S.Enabled := True;
  S.WakeMinutes := 15;
  SetLength(S.WakeWho, 2);
  S.WakeWho[0] := 'tp-lead';
  S.WakeWho[1] := 'tp-dev';
  ExpectTrue(SaveTeamState(S, Err), 'the tick team is up: ' + Err);
  while WaitForAgentMail(0) do ;   { whatever earlier tests sent }

  TeamTickPass;
  First := AgentPending('tp-lead');
  ExpectTrue(First = 1, Format('the due pass reports the unowned task to the lead ' +
                               '(pending %d)', [First]));
  LoadTeamState('tick-team', S);
  Stamp := S.LastTick;
  ExpectTrue(Stamp <> '', 'the cadence pass stamps the clock');
  ExpectTrue(WaitForAgentMail(0), 'the report signalled the tick: mail for an idle agent');
  ExpectTrue(not WaitForAgentMail(0), 'one burst of mail, one signal');
  Sleep(1100);   { second-resolution stamps: a re-stamp would now differ }
  TeamTickPass;
  Second := AgentPending('tp-lead');
  ExpectTrue(Second = First, Format('a pass the waiting report made due does not ' +
                                    'send it again (pending %d, was %d)', [Second, First]));
  LoadTeamState('tick-team', S);
  ExpectStr(S.LastTick, Stamp, 'and does not move the cadence clock');
  S.Enabled := False;
  SaveTeamState(S, Err);
end;

(* The desktop adds work to a team's board: the board parks a finished
   team by itself, and a task created from the desktop -- with an owner,
   or without one -- brings it back and reaches the right agent. The
   desktop's checklist mirror is the chat agent's own steps and does not. *)
procedure TestNewWorkRoutes;
var
  Info: TAgentInfo;
  S: TTeamState;
  Err: string;
  R: TDesktopResponse;
  LeadMail, DevMail: Integer;
  T: TTaskInfo;
begin
  WriteLn('-- desktop tasks reach a team, and wake one the board parked');
  Info := Default(TAgentInfo);
  Info.Name := 'nr-lead'; Info.Role := 'r';
  SaveAgent(Info, Err);
  Info.Name := 'nr-dev'; Info.Parent := 'nr-lead';
  SaveAgent(Info, Err);
  WriteFileText(JoinPath(WorkspaceSubdir('teams'), 'nr-team.json'),
    '{"name":"nr-team","agents":[{"name":"nr-lead","role":"r"},' +
    '{"name":"nr-dev","role":"r","parent":"nr-lead"}]}');
  CreateProject('Done Board', 'done-board', '', Err);
  CreateTask('done-board', 'The only thing', '', Err);
  UpdateTask('done-board', 'T0001', '', '-', 'done', Err);
  S := Default(TTeamState);
  S.Name := 'nr-team';
  S.Project := 'done-board';
  S.Enabled := True;
  S.WakeMinutes := 15;
  SetLength(S.WakeWho, 2);
  S.WakeWho[0] := 'nr-lead';
  S.WakeWho[1] := 'nr-dev';
  SaveTeamState(S, Err);

  TeamTickPass;                       { done once }
  LoadTeamState('nr-team', S);
  S.LastTick := '2000-01-01T00:00:00Z';
  SaveTeamState(S, Err);
  TeamTickPass;                       { done twice: parks }
  LoadTeamState('nr-team', S);
  ExpectTrue(not S.Enabled and S.AutoParked,
             'a board done for two ticks parks its team, marked as the board''s doing');

  LeadMail := AgentPending('nr-lead');
  ExpectTrue(Req('POST', '/v1/projects/done-board/tasks',
                 '{"title":"Step one","source":"checklist"}', R) and (R.Status = 200),
             'the checklist mirror creates a task');
  LoadTeamState('nr-team', S);
  ExpectTrue(not S.Enabled, 'its steps do not wake the team');
  ExpectTrue(AgentPending('nr-lead') = LeadMail, 'nor reach the lead');

  ExpectTrue(Req('POST', '/v1/projects/done-board/tasks', '{"title":"Add search"}', R) and
             (R.Status = 200), 'the operator adds a task');
  LoadTeamState('nr-team', S);
  ExpectTrue(S.Enabled and not S.AutoParked, 'new work puts the parked team back on');
  ExpectTrue(AgentPending('nr-lead') = LeadMail + 1, 'and the lead is told it needs an owner');

  DevMail := AgentPending('nr-dev');
  ExpectTrue(Req('POST', '/v1/projects/done-board/tasks',
                 '{"title":"Add filters","assignee":"nr-dev","criteria":"filters narrow the list"}', R) and
             (R.Status = 200), 'a task created with an owner and checks');
  ExpectTrue(GetTask('done-board', 'T0004', T) and (T.Assignee = 'nr-dev') and
             (T.Criteria = 'filters narrow the list'), 'keeps both');
  ExpectTrue(AgentPending('nr-dev') = DevMail + 1, 'and its owner is told');
  ExpectTrue(AgentPending('nr-lead') = LeadMail + 1, 'the lead is not: it has an owner');

  { The operator files a finding from the desktop: "cause" on create. }
  ExpectTrue(Req('POST', '/v1/projects/done-board/tasks',
                 '{"title":"[security] hardcoded-secret: config","cause":"hardcoded-secret"}', R) and
             (R.Status = 200), 'a finding is filed over HTTP');
  ExpectTrue(GetTask('done-board', 'T0005', T) and (T.FindingCause = 'hardcoded-secret') and
             (T.FoundBy = 'operator'), 'as the operator''s, by its kind');
  ExpectTrue(Req('GET', '/v1/projects/done-board/tasks/T0005', '', R) and
             (Pos('"finding_cause"', R.Body) > 0), 'and the task reads back as a finding');
  ExpectTrue(Req('GET', '/v1/projects/done-board/tasks/T0004', '', R) and
             (Pos('"finding_cause"', R.Body) = 0), 'an ordinary task carries no finding fields');

  { The operator's park outlasts new work: team down clears the board's
    mark, so the next task does not undo it. }
  LoadTeamState('nr-team', S);
  S.Enabled := True; S.AutoParked := True;   { as if the board had parked it }
  SaveTeamState(S, Err);
  ExpectTrue(Req('POST', '/v1/teams/down', '{"team":"nr-team"}', R) and (R.Status = 200),
             'the operator parks the team: ' + R.Body);
  ExpectTrue(Req('POST', '/v1/projects/done-board/tasks', '{"title":"Later"}', R) and
             (R.Status = 200), 'and adds a task');
  LoadTeamState('nr-team', S);
  ExpectTrue(not S.Enabled, 'a team the operator parked stays parked');

  S.Enabled := False;
  SaveTeamState(S, Err);
end;

(* The Software Factory reads a team as one timeline: what the operator
   told the lead (its message record), what the lead said back (its reply
   record, written when each turn ends), what happened on the board (the
   activity log) -- merged by time. And writing to a team the finished
   board parked puts it back to work. *)
procedure TestFactoryRoutes;
var
  Info: TAgentInfo;
  S: TTeamState;
  Err, Delivered, Kinds: string;
  R: TDesktopResponse;
  Obj, It: TJsonObject;
  Arr: TJsonArray;
  I: Integer;
  Replies: TAgentMessageArray;
begin
  WriteLn('-- the factory: a team as one timeline, and talking to it');
  Info := Default(TAgentInfo);
  Info.Name := 'fa-lead'; Info.Title := 'Lead'; Info.Role := 'r';
  SaveAgent(Info, Err);
  Info.Name := 'fa-dev'; Info.Title := 'Dev'; Info.Parent := 'fa-lead';
  SaveAgent(Info, Err);
  WriteFileText(JoinPath(WorkspaceSubdir('teams'), 'fa-team.json'),
    '{"name":"fa-team","title":"Factory Team","agents":[' +
    '{"name":"fa-lead","title":"Lead","role":"r"},' +
    '{"name":"fa-dev","title":"Dev","role":"r","parent":"fa-lead"}]}');
  CreateProject('Fact', 'fact', '', Err);
  S := Default(TTeamState);
  S.Name := 'fa-team';
  S.Project := 'fact';
  S.Goal := 'a todo app';
  S.Enabled := True;
  S.WakeMinutes := 15;
  SetLength(S.WakeWho, 2);
  S.WakeWho[0] := 'fa-lead';
  S.WakeWho[1] := 'fa-dev';
  SaveTeamState(S, Err);

  { Made in a different order from the one the feed reads them in, a
    second apart, so the order it returns is the merge's doing. }
  CreateTask('fact', 'Build the list', '', Err);
  Sleep(1100);
  AgentSend('fa-lead', 'operator', 'Build a todo app', Delivered, Err);
  AgentSend('fa-lead', 'team-tick', 'a stall report', Delivered, Err);
  Sleep(1100);
  MarkAgentRunFinished('fa-lead', 'done', 'Plan: T0001 builds the list.');
  Replies := AgentReplies('fa-lead', 0);
  ExpectTrue((Length(Replies) = 1) and (Replies[0].Text = 'Plan: T0001 builds the list.') and
             (Replies[0].Delivered = 'done') and (Replies[0].At <> ''),
             'a finished turn''s reply is recorded, with its time and state');

  ExpectTrue(Req('GET', '/v1/teams/fa-team/feed', '', R) and (R.Status = 200),
             'the feed route answers: ' + R.Body);
  Obj := TJsonObject.Parse(R.Body);
  try
    ExpectStr(Obj.GetStr('title', ''), 'Factory Team', 'the feed names the team');
    ExpectStr(Obj.GetStr('project', ''), 'fact', 'and its board');
    ExpectTrue(Pos('"leads" : ["fa-lead"]', R.Body) > 0, 'and who to talk to');
    ExpectTrue(Pos('"name" : "fa-dev"', R.Body) > 0, 'and each member');
    Arr := Obj.ChildArray('feed');
    try
      Kinds := '';
      for I := 0 to Arr.Count - 1 do
      begin
        It := Arr.ItemObject(I);
        try
          Kinds := Kinds + It.GetStr('kind', '') + ' ';
          if It.GetStr('kind', '') = 'board' then
            ExpectStr(It.GetStr('text', ''), 'operator created T0001: Build the list',
                      'a board event reads as a sentence');
        finally
          It.Free;
        end;
      end;
    finally
      Arr.Free;
    end;
    ExpectStr(Trim(Kinds), 'board you lead',
              'oldest first across the three records; the tick''s mail is not the operator''s');
  finally
    Obj.Free;
  end;

  { One turn inside one second: the reply that ends it comes after the
    board events it made. }
  CreateTask('fact', 'Same second', '', Err);
  MarkAgentRunFinished('fa-lead', 'done', 'Made the same-second task.');
  ExpectTrue(Req('GET', '/v1/teams/fa-team/feed', '', R) and
             (Pos('Same second', R.Body) > 0) and
             (Pos('Same second', R.Body) < Pos('Made the same-second task.', R.Body)),
             'a tie puts the board''s events before the reply that followed them');

  ExpectTrue(Req2('GET', '/v1/teams/fa-team/feed', 'limit=1', '', R) and
             (Pos('"kind" : "lead"', R.Body) > 0) and (Pos('"kind" : "board"', R.Body) = 0) and
             (Pos('Made the same-second task.', R.Body) > 0), 'limit keeps the newest');
  MarkAgentRunFinished('fa-lead', 'failed', 'provider timed out');
  ExpectTrue(Req('GET', '/v1/teams/fa-team/feed', '', R) and
             (Pos('"event" : "failed"', R.Body) > 0), 'a failed turn says so');
  ExpectStatus('GET', '/v1/teams/nope/feed', '', 404, 'an unknown team is a 404');
  ExpectBodyContains('GET', '/v1/teams/status', '', '"leads" : ["fa-lead"]',
                     'the team list names each team''s leads');

  { Talking to a finished team is new work; to a stopped one, it is not. }
  LoadTeamState('fa-team', S);
  S.Enabled := False; S.AutoParked := True;
  SaveTeamState(S, Err);
  ExpectTrue(Req('POST', '/v1/agents/fa-lead/send', '{"from":"fa-dev","text":"done?"}', R) and
             (R.Status = 200), 'a colleague writes to the lead');
  LoadTeamState('fa-team', S);
  ExpectTrue(not S.Enabled, 'which does not wake a parked team');
  ExpectTrue(Req('POST', '/v1/agents/fa-lead/send',
                 '{"from":"operator","text":"also add dark mode"}', R) and (R.Status = 200),
             'the operator writes to the lead');
  LoadTeamState('fa-team', S);
  ExpectTrue(S.Enabled and not S.AutoParked, 'which puts the board-parked team back on');
  S.Enabled := False; S.AutoParked := False;
  SaveTeamState(S, Err);
  Req('POST', '/v1/agents/fa-lead/send', '{"from":"operator","text":"and more"}', R);
  LoadTeamState('fa-team', S);
  ExpectTrue(not S.Enabled, 'a team the operator parked stays parked');

  Info := Default(TAgentInfo);
  Info.Name := 'fa-gone'; Info.Role := 'r';
  SaveAgent(Info, Err);
  MarkAgentRunFinished('fa-gone', 'done', 'bye');
  DeleteAgent('fa-gone', Err);
  ExpectTrue(Length(AgentReplies('fa-gone', 0)) = 0, 'deleting an agent removes its replies');
end;

procedure TestDecisionRoutes;
var
  Err, Id: string;
  Choices: TStringArray;
begin
  SetLength(Choices, 2);
  Choices[0] := 'yes'; Choices[1] := 'no';
  Id := CreateDecision('question', 'lead', 'Ship it?', Choices, '', '', '', '', Err);
  ExpectBodyContains('GET', '/v1/decisions', '', '"question":"Ship it?"', 'decisions are listed');
  ExpectBodyContains('GET', '/v1/needs-you', '', Id, 'an open decision needs you');
  ExpectStatus('GET', '/v1/decisions/D9999', '', 404, 'a missing decision is a 404');
  ExpectStatus('POST', '/v1/decisions/' + Id + '/answer', '{}', 400, 'an answer needs a body');
  ExpectStatus('POST', '/v1/decisions/' + Id + '/answer', '{"answer":"maybe"}', 409,
               'an answer outside the choices is a 409');
  ExpectBodyContains('POST', '/v1/decisions/' + Id + '/answer', '{"answer":"yes"}',
                     '"answered_by":"operator"', 'the operator answers');
  ExpectStatus('POST', '/v1/decisions/' + Id + '/answer', '{"answer":"no"}', 409,
               'and cannot answer twice');
  ExpectBodyMissing('GET', '/v1/needs-you', '', Id, 'an answered decision no longer needs you');

  { A task in review that no agent can review -- submitted by an agent
    with no parent on a board that names no reviewers -- is the
    operator's verdict. }
  CreateProject('Lone', 'lone', '', Err);
  CreateTask('lone', 'Solo work', '', Err);
  UpdateTask('lone', 'T0001', '', '-', 'active', Err, 'nobody-above');
  SubmitTask('lone', 'T0001', 'nobody-above', 'ran it', '', Err);
  ExpectBodyContains('GET', '/v1/needs-you', '', '"project":"lone"',
                     'a verdict only the operator can give needs you');

  { The operator's own rule still has to be proven. }
  ExpectBodyContains('GET', '/v1/projects/lone/rules', '', '"rules"', 'the rules are listed');
  ExpectStatus('POST', '/v1/projects/lone/rules', '{"cause":"x","script":"exit 0"}', 422,
               'a rule with nothing to prove it against is a 422');
  ExpectStatus('POST', '/v1/projects/lone/rules', '', 400, 'a rule needs a body');
  ExpectStatus('POST', '/v1/projects/nope/rules', '{"cause":"x","script":"exit 0"}', 404,
               'and a project');
end;

(* The gateway hands DesktopRoute only the paths IsDesktopPath names, and
   these tests call DesktopRoute directly -- so a route missing from that
   list passes here and is a 404 in a running gateway. Needs you was: a
   live team's ask_operator and proven rules never reached the desktop.
   Every prefix DesktopRoute dispatches is listed; a new one goes in both. *)
procedure TestEveryRouteIsReachable;
const
  Paths: array[0..17] of string = (
    '/v1/desktop/config', '/v1/desktop/state', '/v1/desktop/desktops',
    '/v1/suite', '/v1/teams', '/v1/teams/up', '/v1/agents', '/v1/agents/pause',
    '/v1/decisions', '/v1/decisions/D0001/answer', '/v1/needs-you',
    '/v1/workspaces', '/v1/projects', '/v1/projects/p/tasks', '/v1/apps',
    '/v1/pages', '/apps/x/index.html', '/pages/x');
var
  I: Integer;
begin
  for I := 0 to High(Paths) do
    ExpectTrue(IsDesktopPath(Paths[I]), 'the gateway routes ' + Paths[I] + ' to the desktop');
  ExpectTrue(not IsDesktopPath('/v1/decisionsx'), 'and not a path that only starts like one');
end;

(* The keyed URL an app is framed from (AppFrameURL, /apps/<p>/~<key>/).
   An app frame's origin is opaque, so its ES modules, imports and fetches
   of its own files arrive with Origin: null, which a token-less gateway
   refuses from anyone else. Pinned here: the keyed URL serves exactly what
   the plain one does, a wrong key is a 404, GET /v1/apps/<p> hands the key
   to the operator's UI while the `project` tool's answer leaves it out,
   and IsKeyedAppPath / IsAppFrameRequest -- what the gateway checks before
   it lets the opaque origin through -- hold for the app's own key only.
   Needs the spam-filter html app. *)
procedure TestKeyedAppFrames;
var
  R: TDesktopResponse;
  Key, OtherKey, Base, Wrong, Err: string;
  I: Integer;
  Hex: Boolean;
begin
  Key := AppFrameKey('spam-filter');
  Hex := Length(Key) = 32;
  for I := 1 to Length(Key) do
    if not CharInSet(Key[I], ['0'..'9', 'a'..'f']) then Hex := False;
  ExpectTrue(Hex, 'the frame key is 32 hex digits: "' + Key + '"');
  ExpectStr(AppFrameKey('spam-filter'), Key, 'and stays the same while the gateway runs');
  CreateProject('Frame Other', 'frame-other', '', Err);
  WriteFileText(JoinPath(ProjectAppDir('frame-other'), 'app.json'),
    '{"name":"Frame Other","kind":"html","entry":"index.html"}');
  WriteFileText(JoinPath(ProjectAppDir('frame-other'), 'index.html'), '<h1>other</h1>');
  OtherKey := AppFrameKey('frame-other');
  ExpectTrue((OtherKey <> '') and (OtherKey <> Key), 'each project has a key of its own');
  Base  := '/apps/spam-filter/~' + Key + '/';
  Wrong := '/apps/spam-filter/~' + StringOfChar('0', 32) + '/';

  { Handed to the operator's UI, not to the model. }
  ExpectField('GET', '/v1/apps/spam-filter', '', 'url', Base,
              'GET /v1/apps/<p> answers the keyed url the UI frames the app from');
  ExpectTrue((Pos('"url":"/apps/spam-filter/"', Squeeze(AppStatusJSON('spam-filter'))) > 0) and
             (Pos(Key, AppStatusJSON('spam-filter')) = 0),
             'the `project` tool''s answer keeps the plain url, without the key: ' +
             AppStatusJSON('spam-filter'));

  { The keyed URL serves what the plain one does. }
  if Req('GET', Base + 'index.html', '', R) then
  begin
    ExpectTrue((R.Status = 200) and ((R.FilePath <> '') or (Pos('<h1>spam</h1>', R.Body) > 0)),
               'the keyed URL serves the app''s file (' + IntToStr(R.Status) + ')');
    ExpectTrue(Pos('Content-Security-Policy', R.Headers) > 0, 'under the same CSP');
    ExpectTrue(Pos('Vary: Origin', R.Headers) > 0,
               'and says the answer varies by Origin: ' + R.Headers);
  end
  else
    Fail_('keyed asset route not handled');
  ExpectStatus('GET', Base, '', 200, 'the keyed directory serves the entry');
  if Req('GET', Base + 'pasclaw.js', '', R) then
  begin
    ExpectTrue(R.Status = 200, 'the keyed URL serves the virtual SDK (' + IntToStr(R.Status) + ')');
    ExpectTrue(Pos('"spam-filter"', R.Body) > 0, 'scoped to its project');
    ExpectTrue(Pos('Vary: Origin', R.Headers) > 0, 'and varying by Origin too');
  end
  else
    Fail_('keyed SDK route not handled');
  { A page in a folder asks for its SDK beside it (views/pasclaw.js): the
    generated one answers at any depth, keyed or not. }
  if Req('GET', Base + 'views/pasclaw.js', '', R) then
    ExpectTrue((R.Status = 200) and (Pos('"spam-filter"', R.Body) > 0),
               'the keyed URL serves the SDK to a page in a folder (' + IntToStr(R.Status) + ')')
  else
    Fail_('keyed nested SDK route not handled');
  ExpectStatus('GET', '/apps/spam-filter/views/deep/pasclaw.js', '', 200,
               'and the plain one, at any depth');
  if Req('GET', '/apps/spam-filter/index.html', '', R) then
    ExpectTrue((R.Status = 200) and (Pos('Vary', R.Headers) = 0),
               'the plain URL is served as before')
  else
    Fail_('plain asset route not handled');

  { A key that is not the project's opens nothing. }
  ExpectStatus('GET', Wrong + 'index.html', '', 404, 'a wrong key is a 404');
  ExpectStatus('GET', Wrong + 'pasclaw.js', '', 404, 'for the virtual SDK too');
  ExpectStatus('GET', Wrong, '', 404, 'and for the entry');
  ExpectStatus('GET', '/apps/spam-filter/~' + OtherKey + '/index.html', '', 404,
               'another project''s key is a 404');
  ExpectStatus('GET', '/apps/spam-filter/~' + UpperCase(Key) + '/index.html', '', 404,
               'the key is not case-folded');
  ExpectNoFile(Base + '../project.json', 'traversal under the key');
  ExpectNoFile(Base + '%2e%2e/project.json', 'encoded traversal under the key');
  ExpectNoFile('/apps/spam-filter/~' + Key + '/../../frame-other/app/index.html',
               'out of the app under the key');

  { The check the gateway makes. }
  ExpectTrue(IsKeyedAppPath(Base + 'pasclaw.js'), 'a keyed path with the right key');
  ExpectTrue(IsKeyedAppPath('/apps/spam-filter/~' + Key), 'the key alone');
  ExpectTrue(not IsKeyedAppPath(Wrong + 'pasclaw.js'), 'a wrong key is no keyed path');
  ExpectTrue(not IsKeyedAppPath('/apps/spam-filter/pasclaw.js'), 'nor is a missing one');
  ExpectTrue(not IsKeyedAppPath('/apps/spam-filter/~/pasclaw.js'), 'nor an empty one');
  ExpectTrue(not IsKeyedAppPath('/apps/spam-filter/~' + OtherKey + '/pasclaw.js'),
             'nor another project''s key');
  ExpectTrue(not IsKeyedAppPath('/apps/frame-other/~' + Key + '/pasclaw.js'),
             'nor this key on another project');
  ExpectTrue(not IsKeyedAppPath('/apps/~' + Key + '/pasclaw.js'), 'nor a key in the project slot');
  ExpectTrue(not IsKeyedAppPath('/v1/apps/spam-filter/~' + Key + '/state'), 'only under /apps/');
  ExpectTrue(IsAppFrameRequest('GET', Base + 'main.js', 'null'),
             'an app frame''s own module: GET, keyed, Origin null');
  ExpectTrue(IsAppFrameRequest('HEAD', Base + 'main.js', 'null'), 'HEAD too');
  ExpectTrue(not IsAppFrameRequest('POST', Base + 'main.js', 'null'), 'not a POST');
  ExpectTrue(not IsAppFrameRequest('GET', Base + 'main.js', ''), 'not without the opaque Origin');
  ExpectTrue(not IsAppFrameRequest('GET', Base + 'main.js', 'https://evil.example'),
             'not another site''s Origin');
  ExpectTrue(not IsAppFrameRequest('GET', '/apps/spam-filter/main.js', 'null'), 'not unkeyed');
  ExpectTrue(not IsAppFrameRequest('GET', Wrong + 'main.js', 'null'), 'not with a wrong key');
  ExpectTrue(not IsAppFrameRequest('GET', '/v1/apps/spam-filter/state/k', 'null'), 'not the API');
end;

{ ------------------------------------------- the app action `workflow` -- }

var
  GWfCalls: Integer = 0;
  GWfGotId, GWfGotBody: string;

{ Stands in for the gateway's RunWorkflowForApp: records what it was asked
  to run, answers like a run that went well. }
procedure FakeWorkflowAppRunner(const WorkflowId, Body: string;
  out Status: Integer; out Answer: string);
begin
  Inc(GWfCalls);
  GWfGotId := WorkflowId;
  GWfGotBody := Body;
  Status := 200;
  Answer := '{"ok":true,"workflow":"' + WorkflowId + '","outputs":{"summary":"done"}}';
end;

(* An app made from a workflow runs THAT workflow: the id comes from its
   own app.json, whatever the request body names; an app whose manifest
   names none has no such action; with no runner the gateway says so. *)
procedure TestWorkflowAppAction;
var
  Err, Dir: string;
  R: TDesktopResponse;
begin
  if CreateProject('Made From Flow', 'made-from-flow', '', Err) = '' then
  begin
    Fail_('workflow app project: ' + Err);
    Exit;
  end;
  Dir := ProjectAppDir('made-from-flow');
  ForceDirectories(Dir);
  WriteFileText(JoinPath(Dir, 'app.json'),
    '{"name":"Made","kind":"html","entry":"index.html","workflow":"mine"}');
  WriteFileText(JoinPath(Dir, 'index.html'), '<script src="pasclaw.js"></script>');
  if CreateProject('Plain Html', 'plain-html', '', Err) = '' then
  begin
    Fail_('plain project: ' + Err);
    Exit;
  end;
  Dir := ProjectAppDir('plain-html');
  ForceDirectories(Dir);
  WriteFileText(JoinPath(Dir, 'app.json'), '{"name":"Plain","kind":"html","entry":"index.html"}');

  ExpectTrue(AppWorkflowId('made-from-flow') = 'mine', 'the app names its workflow');
  ExpectTrue(IsAppScopedPath('/v1/apps/made-from-flow/action/workflow'),
             'the action is reachable from the apps origin, like the others');

  SetWorkflowAppRunner(nil);
  ExpectStatus('POST', '/v1/apps/made-from-flow/action/workflow', '{"inputs":{}}', 503,
               'no runner: the gateway says it does not run workflows');

  SetWorkflowAppRunner(FakeWorkflowAppRunner);
  GWfCalls := 0;
  ExpectStatus('POST', '/v1/apps/made-from-flow/action/workflow',
               '{"workflow":"theirs","id":"theirs","inputs":{"topic":"cats"}}', 200,
               'the action runs');
  ExpectTrue(GWfCalls = 1, 'the runner was called once');
  ExpectTrue(GWfGotId = 'mine', 'it runs the app''s own workflow, not the one the body names -- got "' +
             GWfGotId + '"');
  ExpectTrue(GWfGotBody = '{"workflow":"theirs","id":"theirs","inputs":{"topic":"cats"}}',
             'the body reaches the runner as data, unchanged');
  ExpectBodyContains('POST', '/v1/apps/made-from-flow/action/workflow', '{"describe":true}',
                     '"workflow":"mine"', 'the runner''s answer is the action''s');

  GWfCalls := 0;
  ExpectStatus('POST', '/v1/apps/plain-html/action/workflow', '{"inputs":{}}', 404,
               'an app made otherwise has no workflow action');
  ExpectStatus('POST', '/v1/apps/spam-filter/action/workflow', '{"workflow":"mine"}', 404,
               'and cannot borrow one by naming it');
  ExpectTrue(GWfCalls = 0, 'neither reached the runner');
  ExpectStatus('GET', '/v1/apps/made-from-flow/action/workflow', '', 405, 'the action is POST');
  if Req('POST', '/v1/apps/plain-html/action/workflow', '', R) then
    ExpectTrue(Pos('names none', R.Body) > 0, 'the refusal says why: ' + R.Body);
  SetWorkflowAppRunner(nil);
end;

{ ------------------------------------------------------- page sanitiser -- }
(* SanitizeBodyHTML rebuilds a page body from an allowlist, tokenising the
   way the HTML spec does. The table pins both halves of that: BYPASS rows
   are markup a browser would run (every one tries to set window.__x), and
   each must come out inert -- here, exactly as written in Want; BENIGN rows
   are what pages legitimately contain, and must survive with at most their
   quoting normalised. Every row is also checked for idempotence (promotion
   sanitises an already-sanitised page again) and against a structural net
   that knows nothing about the row. *)
type
  TSanCase = record
    Name, Input, Want: string;
  end;

const
  SanBenign: array[0..19] of TSanCase = (
    (Name: 'plain attributes';
     Input: '<p class="note" title="Go on">Hello</p>';
     Want: '<p class="note" title="Go on">Hello</p>'),
    (Name: 'onboarding as a value';
     Input: '<span title="onboarding" class=onboarding>onboarding</span>';
     Want: '<span title="onboarding" class="onboarding">onboarding</span' +
      '>'),
    (Name: 'onclick in prose';
     Input: '<p>Set the onclick attribute, or use onerror=handler.</p>';
     Want: '<p>Set the onclick attribute, or use onerror=handler.</p>'),
    (Name: 'javascript: in prose';
     Input: '<p>Never paste javascript: links.</p>';
     Want: '<p>Never paste javascript: links.</p>'),
    (Name: 'table';
     Input: '<table><tr><th scope=col>A</th></tr><tr><td colspan=2 style=' +
      '"text-align:right">1 &lt; 2</td></tr></table>';
     Want: '<table><tr><th scope="col">A</th></tr><tr><td colspan="2" st' +
      'yle="text-align:right">1 &lt; 2</td></tr></table>'),
    (Name: 'https link with query';
     Input: '<a href="https://example.com/a?b=1&amp;c=2" target="_blank" ' +
      'rel="noopener">x</a>';
     Want: '<a href="https://example.com/a?b=1&amp;c=2" target="_blank" ' +
      'rel="noopener">x</a>'),
    (Name: 'relative and fragment links';
     Input: '<a href="/pages/P0002/">p</a> <a href="#s2">s</a> <a href="n' +
      'otes.html">n</a>';
     Want: '<a href="/pages/P0002/">p</a> <a href="#s2">s</a> <a href="n' +
      'otes.html">n</a>'),
    (Name: 'mailto and tel';
     Input: '<a href="mailto:a@b.example">m</a><a href="tel:+15551234">t<' +
      '/a>';
     Want: '<a href="mailto:a@b.example">m</a><a href="tel:+15551234">t<' +
      '/a>'),
    (Name: 'raster data image';
     Input: '<img src="data:image/png;base64,iVBORw0KGgo=" alt="dot">';
     Want: '<img src="data:image/png;base64,iVBORw0KGgo=" alt="dot">'),
    (Name: 'single quotes re-quoted';
     Input: '<p title=''say "hi"''>q</p>';
     Want: '<p title="say &quot;hi&quot;">q</p>'),
    (Name: 'lists and code';
     Input: '<ol start=3><li>a</li></ol><pre><code>x &amp;&amp; y</code><' +
      '/pre><br/>';
     Want: '<ol start="3"><li>a</li></ol><pre><code>x &amp;&amp; y</code' +
      '></pre><br>'),
    (Name: 'inline svg chart';
     Input: '<svg viewBox="0 0 10 10" role="img" aria-label="bar"><rect x' +
      '=1 y=1 width=8 height=8 fill="#c00"/><text x="5" y="5">t</te' +
      'xt></svg>';
     Want: '<svg viewbox="0 0 10 10" role="img" aria-label="bar"><rect x' +
      '="1" y="1" width="8" height="8" fill="#c00" /><text x="5" y=' +
      '"5">t</text></svg>'),
    (Name: 'bare less-than in text';
     Input: 'a < b and c > d, 3<4';
     Want: 'a &lt; b and c > d, 3&lt;4'),
    (Name: 'unknown tag keeps its text';
     Input: '<font color=red>red</font> <center>c</center>';
     Want: 'red c'),
    (Name: 'document wrapper discarded';
     Input: '<html><head><title>T</title></head><body><p>x</p></body></ht' +
      'ml>';
     Want: '<p>x</p>'),
    (Name: 'details';
     Input: '<details open><summary>More</summary>body</details>';
     Want: '<details open><summary>More</summary>body</details>'),
    (Name: 'svg tooltips and description';
     Input: '<svg viewBox="0 0 4 4"><title>Revenue</title><desc>By quarte' +
      'r</desc><rect width=1 height=3><title>Q1: 3</title></rect></' +
      'svg>';
     Want: '<svg viewbox="0 0 4 4"><title>Revenue</title><desc>By quarte' +
      'r</desc><rect width="1" height="3"><title>Q1: 3</title></rec' +
      't></svg>'),
    (Name: 'harmless style declarations';
     Input: '<p style="color:#333; text-align:center; margin:0 0 1em">c</' +
      'p>';
     Want: '<p style="color:#333; text-align:center; margin:0 0 1em">c</' +
      'p>'),
    (Name: 'noopener kept';
     Input: '<a href="https://x.example/" target=_blank rel="noopener nor' +
      'eferrer">t</a>';
     Want: '<a href="https://x.example/" target="_blank" rel="noopener n' +
      'oreferrer">t</a>'),
    (Name: 'self-closed svg';
     Input: '<p>a<svg/>b</p>';
     Want: '<p>a<svg></svg>b</p>'));

  SanBypass: array[0..73] of TSanCase = (
    (Name: 'slash after tag name';
     Input: '<img/onerror=window.__x=1 src=x>';
     Want: '<img src="x">'),
    (Name: 'slash between attributes';
     Input: '<img src=x/ /onerror=window.__x=1>';
     Want: '<img src="x/">'),
    (Name: 'svg slash onload';
     Input: '<svg/onload=window.__x=1>';
     Want: '<svg></svg>'),
    (Name: 'no separator after quoted value';
     Input: '<img src="x"onerror="window.__x=1">';
     Want: '<img src="x">'),
    (Name: 'href then slash then handler';
     Input: '<a href="https://ok.example/"/onclick=window.__x=1>t</a>';
     Want: '<a href="https://ok.example/">t</a>'),
    (Name: 'form feed before handler';
     Input: '<img src=x'#12'onerror=window.__x=1>';
     Want: '<img src="x">'),
    (Name: 'form feed after script name';
     Input: '<script'#12'>window.__x=1</script>';
     Want: ''),
    (Name: 'form feed in script end tag';
     Input: '<script>window.__x=1</script'#12'>after';
     Want: 'after'),
    (Name: 'spaces around equals';
     Input: '<img src=x onerror =  window.__x=1>';
     Want: '<img src="x">'),
    (Name: 'equals-led attribute name';
     Input: '<img src="x" =onerror=window.__x=1>';
     Want: '<img src="x">'),
    (Name: 'several handlers';
     Input: '<a href="x" onclick="window.__x=1" onmouseover=''window.__x=' +
      '1'' onfocus=window.__x=1 autofocus>t</a>';
     Want: '<a href="x">t</a>'),
    (Name: 'ontoggle on details';
     Input: '<details open ontoggle=window.__x=1>d</details>';
     Want: '<details open>d</details>'),
    (Name: 'mixed case handler';
     Input: '<a href=x OnClick=window.__x=1>t</a>';
     Want: '<a href="x">t</a>'),
    (Name: 'upper case everything';
     Input: '<IMG SRC=X ONERROR=window.__x=1>';
     Want: '<img src="X">'),
    (Name: 'entity in handler name';
     Input: '<img src=x on&#101;rror=window.__x=1>';
     Want: '<img src="x">'),
    (Name: 'NUL in handler name';
     Input: '<img src=x on'#0'error=window.__x=1>';
     Want: '<img src="x">'),
    (Name: 'javascript href';
     Input: '<a href="javascript:window.__x=1">t</a>';
     Want: '<a>t</a>'),
    (Name: 'unquoted javascript href';
     Input: '<a href=javascript:window.__x=1>t</a>';
     Want: '<a>t</a>'),
    (Name: 'padded mixed-case scheme';
     Input: '<a href="  JaVaScRiPt:window.__x=1">t</a>';
     Want: '<a>t</a>'),
    (Name: 'leading control char';
     Input: '<a href="'#1'javascript:window.__x=1">t</a>';
     Want: '<a>t</a>'),
    (Name: 'raw tab in scheme';
     Input: '<a href="java'#9'script:window.__x=1">t</a>';
     Want: '<a>t</a>'),
    (Name: 'entity tab in scheme';
     Input: '<a href="java&#x09;script:window.__x=1">t</a>';
     Want: '<a>t</a>'),
    (Name: 'named Tab in scheme';
     Input: '<a href="ja&Tab;vascript:window.__x=1">t</a>';
     Want: '<a>t</a>'),
    (Name: 'decimal entities';
     Input: '<a href="&#106;avascript&#58;window.__x=1">t</a>';
     Want: '<a>t</a>'),
    (Name: 'hex entities, no semicolons';
     Input: '<a href="&#x6A&#x61vascript:window.__x=1">t</a>';
     Want: '<a>t</a>'),
    (Name: 'zero-padded entity';
     Input: '<a href="&#0000106avascript:window.__x=1">t</a>';
     Want: '<a>t</a>'),
    (Name: 'named colon';
     Input: '<a href="javascript&colon;window.__x=1">t</a>';
     Want: '<a>t</a>'),
    (Name: 'vbscript';
     Input: '<a href="vbscript:msgbox(1)">t</a>';
     Want: '<a>t</a>'),
    (Name: 'data text/html href';
     Input: '<a href="data:text/html,<script>window.__x=1</script>">t</a>';
     Want: '<a>t</a>'),
    (Name: 'data base64 href';
     Input: '<a href="data:text/html;base64,PHNjcmlwdD53aW5kb3cuX194PTE8L' +
      '3NjcmlwdD4=">t</a>';
     Want: '<a>t</a>'),
    (Name: 'javascript img src';
     Input: '<img src="javascript:window.__x=1">';
     Want: '<img>'),
    (Name: 'svg data image src';
     Input: '<img src="data:image/svg+xml,<svg onload=window.__x=1>">';
     Want: '<img>'),
    (Name: 'javascript blockquote cite';
     Input: '<blockquote cite="javascript:window.__x=1">q</blockquote>';
     Want: '<blockquote>q</blockquote>'),
    (Name: 'form action and formaction';
     Input: '<form action="javascript:window.__x=1"><button formaction="j' +
      'avascript:window.__x=1">go</button><input type=submit></form' +
      '>';
     Want: 'go'),
    (Name: 'svg xlink href';
     Input: '<svg><a xlink:href="javascript:window.__x=1"><text>t</text><' +
      '/a></svg>';
     Want: '<svg><a><text>t</text></a></svg>'),
    (Name: 'srcdoc';
     Input: '<iframe srcdoc="<script>window.__x=1</script>"></iframe>afte' +
      'r';
     Want: 'after'),
    (Name: 'svg script';
     Input: '<svg><script>window.__x=1</script></svg>';
     Want: '<svg></svg>'),
    (Name: 'svg animate to javascript';
     Input: '<svg><a><animate attributeName=href to=javascript:window.__x' +
      '=1 /><text>t</text></a></svg>';
     Want: '<svg><a><text>t</text></a></svg>'),
    (Name: 'svg foreignObject';
     Input: '<svg><foreignObject><iframe src=javascript:window.__x=1></if' +
      'rame></foreignObject></svg>';
     Want: '<svg></svg>'),
    (Name: 'object and embed';
     Input: '<object data="javascript:window.__x=1"></object><embed src="' +
      'javascript:window.__x=1">';
     Want: ''),
    (Name: 'base href';
     Input: '<base href="javascript:/">';
     Want: ''),
    (Name: 'meta refresh';
     Input: '<meta http-equiv="refresh" content="0;url=javascript:window.' +
      '__x=1">';
     Want: ''),
    (Name: 'math wrapper';
     Input: '<math><mtext><img src=x onerror=window.__x=1></mtext></math>';
     Want: '<img src="x">'),
    (Name: 'style element';
     Input: '<style>@import ''x.css'';body{background:url(javascript:wind' +
      'ow.__x=1)}</style>';
     Want: ''),
    (Name: 'style expression';
     Input: '<p style="width:expression(window.__x=1)">t</p>';
     Want: '<p>t</p>'),
    (Name: 'style css escape';
     Input: '<p style="width:\65xpression(1)">t</p>';
     Want: '<p>t</p>'),
    (Name: 'style url';
     Input: '<p style="background:url(https://x.example/a.png)">t</p>';
     Want: '<p>t</p>'),
    (Name: 'style behavior';
     Input: '<a href="#" style="behavior:url(x.htc)">t</a>';
     Want: '<a href="#">t</a>'),
    (Name: 'textarea content';
     Input: '<textarea><img src=x onerror=window.__x=1></textarea>';
     Want: ''),
    (Name: 'plaintext';
     Input: '<p>a</p><plaintext><img src=x onerror=window.__x=1>';
     Want: '<p>a</p>'),
    (Name: 'unclosed tag';
     Input: '<p>ok<img src=x onerror=window.__x=1';
     Want: '<p>ok</p>'),
    (Name: 'unterminated quote';
     Input: '<p>ok<img src=x onerror="window.__x=1>';
     Want: '<p>ok</p>'),
    (Name: 'nested script name';
     Input: '<scr<script>ipt>window.__x=1</scr</script>ipt>';
     Want: 'ipt>window.__x=1ipt>'),
    (Name: 'comment hides a tag';
     Input: '<!--<img src=x onerror=window.__x=1>-->after';
     Want: 'after'),
    (Name: 'abrupt comment';
     Input: '<!--><img src=x onerror=window.__x=1>-->';
     Want: '<img src="x">-->'),
    (Name: 'unclosed comment';
     Input: '<p>1</p><!-- <img src=x onerror=window.__x=1>';
     Want: '<p>1</p>'),
    (Name: 'cdata';
     Input: '<![CDATA[<img src=x onerror=window.__x=1>]]>after';
     Want: 'after'),
    (Name: 'noscript mXSS';
     Input: '<noscript><p title="</noscript><img src=x onerror=window.__x' +
      '=1>">';
     Want: '<img src="x">">'),
    (Name: 'svg style mXSS';
     Input: '<svg></p><style><a id="</style><img src=1 onerror=window.__x' +
      '=1>">';
     Want: '<svg>"></svg>'),
    (Name: 'unclosed div swallowing the footer';
     Input: '<div style="display:none"><div><p>x';
     Want: '<div><div><p>x</p></div></div>'),
    (Name: 'unclosed table cell';
     Input: '<table><tr><td>x';
     Want: '<table><tr><td>x</td></tr></table>'),
    (Name: 'unclosed details';
     Input: '<details><summary>s</summary>hidden';
     Want: '<details><summary>s</summary>hidden</details>'),
    (Name: 'fixed overlay';
     Input: '<div style="position:fixed;inset:0;z-index:99;background:#ff' +
      'f">cover</div>';
     Want: '<div>cover</div>'),
    (Name: 'absolute overlay';
     Input: '<div style="position: absolute; top:0">cover</div>';
     Want: '<div>cover</div>'),
    (Name: 'transform over the footer';
     Input: '<div style="transform:translateY(200px)">x</div>';
     Want: '<div>x</div>'),
    (Name: 'negative margin';
     Input: '<div style="margin-bottom:-400px">x</div>';
     Want: '<div>x</div>'),
    (Name: 'visibility hidden';
     Input: '<div style="visibility:hidden">x</div>';
     Want: '<div>x</div>'),
    (Name: 'svg overflow visible';
     Input: '<svg style="overflow:visible"><rect width=9 height=9 /></svg' +
      '>';
     Want: '<svg><rect width="9" height="9" /></svg>'),
    (Name: 'stray end tags';
     Input: '</div></td></table></svg><p>x</p>';
     Want: '<p>x</p>'),
    (Name: 'misnested formatting';
     Input: '<b><i>x</b>y</i>';
     Want: '<b><i>x</i></b>y'),
    (Name: 'title outside svg is dropped';
     Input: '<title>T</title><p>x</p>';
     Want: '<p>x</p>'),
    (Name: 'html inside svg';
     Input: '<svg><p>x</p><img src=x onerror=window.__x=1></svg>';
     Want: '<svg>x</svg>'),
    (Name: 'rel opener';
     Input: '<a href="https://x.example/" target=_blank rel="opener">t</a' +
      '>';
     Want: '<a href="https://x.example/" target="_blank">t</a>'),
    (Name: 'processing instruction';
     Input: '<?xml version="1.0"?><p>x</p>';
     Want: '<p>x</p>'));

{ The net under the table: in canonical output (every attribute written as
  ` name="value"`), no attribute name inside a tag may start with "on", and
  nothing script-shaped may appear as a tag. }
function SanitizedLooksInert(const Html: string): Boolean;
var
  L: string;
  I: Integer;
  InTag, InQuote: Boolean;
begin
  Result := False;
  L := LowerCase(Html);
  if (Pos('<script', L) > 0) or (Pos('<iframe', L) > 0) or
     (Pos('<style', L) > 0) or (Pos('<object', L) > 0) or
     (Pos('<embed', L) > 0) or (Pos('<base', L) > 0) or
     (Pos('<meta', L) > 0) or (Pos('<form', L) > 0) or
     (Pos('<!--', L) > 0) or (Pos('srcdoc', L) > 0) or
     (Pos('="javascript', L) > 0) or (Pos('="vbscript', L) > 0) or
     (Pos('="data:text', L) > 0) then
    Exit;
  InTag := False;
  InQuote := False;
  for I := 1 to Length(L) do
  begin
    if InQuote then
    begin
      if L[I] = '"' then InQuote := False;
      Continue;
    end;
    if L[I] = '<' then InTag := True
    else if L[I] = '>' then InTag := False
    else if InTag and (L[I] = '"') then InQuote := True
    else if InTag and (L[I] = ' ') and (Copy(L, I + 1, 2) = 'on') then
      Exit;
  end;
  Result := True;
end;

procedure CheckSanCase(const C: TSanCase; const Kind: string);
var
  Got: string;
begin
  Got := SanitizeBodyHTML(C.Input);
  ExpectStr(Got, C.Want, 'sanitiser ' + Kind + ': ' + C.Name);
  ExpectStr(SanitizeBodyHTML(Got), Got,
            'sanitiser is idempotent: ' + C.Name);
  ExpectTrue(SanitizedLooksInert(Got), 'sanitiser output is inert: ' +
             C.Name + ' -- ' + Got);
end;

procedure TestPageSanitizer;
var
  I: Integer;
  Sources: TPageSourceArray;
  PageId, Path, Doc, Err, Big, Got: string;
  R: TDesktopResponse;
  T0: QWord;
begin
  for I := Low(SanBenign) to High(SanBenign) do
    CheckSanCase(SanBenign[I], 'keeps');
  for I := Low(SanBypass) to High(SanBypass) do
    CheckSanCase(SanBypass[I], 'neutralises');

  (* The body is model output and can be large, so the sanitiser must be
     linear. Each of these took seconds to minutes when a loop rescanned
     the input; the bound is generous so a slow machine does not flake. *)
  Big := '';
  for I := 1 to 55000 do Big := Big + '<p>x<!-- c --></p>';
  T0 := GetTickCount64;
  Got := SanitizeBodyHTML(Big);
  ExpectTrue(GetTickCount64 - T0 < 2000,
             'a 1 MB body of comments sanitises in under 2 s (' +
             IntToStr(GetTickCount64 - T0) + ' ms)');
  ExpectTrue(Length(Got) = 55000 * Length('<p>x</p>'),
             'and every comment is gone');

  Big := '<a href="' + StringOfChar(' ', 1000000) + 'x">t</a>';
  T0 := GetTickCount64;
  Got := SanitizeBodyHTML(Big);
  ExpectTrue(GetTickCount64 - T0 < 2000,
             'a URL padded with 1M spaces is checked in under 2 s (' +
             IntToStr(GetTickCount64 - T0) + ' ms)');

  Big := '<p';
  for I := 1 to 50000 do Big := Big + ' a' + IntToStr(I) + '=1';
  Big := Big + ' class="k">x</p>' + StringOfChar('<', 200000) +
         StringOfChar('&', 200000);
  for I := 1 to 20000 do Big := Big + '<div><span>';
  for I := 1 to 20000 do Big := Big + '</b>';
  T0 := GetTickCount64;
  Got := SanitizeBodyHTML(Big);
  ExpectTrue(GetTickCount64 - T0 < 2000,
             'many attributes, bare < and &, deep nesting and stray end ' +
             'tags sanitise in under 2 s (' +
             IntToStr(GetTickCount64 - T0) + ' ms)');
  ExpectTrue(Pos('<p class="k">x</p>', Got) = 1,
             'only the allowlisted attribute of 50000 survives');
  ExpectTrue(Copy(Got, Length(Got) - 5, 6) = '</div>',
             'nesting past the cap is still closed at the end');

  (* Promotion sanitises again. The app a page becomes may run inline
     script, so a page stored by an older, weaker sanitiser must not carry
     its payload across. Simulate one by writing the payload straight into
     a rendered page's body. *)
  SetLength(Sources, 1);
  Sources[0].Title := 'Ex';
  Sources[0].URL   := 'https://example.com/old';
  PageId := SavePage('Legacy page', 'q', pkSearch, '<p>kept</p>', Sources, Err);
  ExpectTrue(PageId <> '', 'a page to age');
  Path := JoinPath(PageDir(PageId), 'index.html');
  Doc := ReadFileText(Path);
  Doc := StringReplace(Doc, '<p>kept</p>',
    '<p>kept</p><img/onerror=window.__x=1 src=x>' +
    '<div class="pg-src">fake footer</div>', []);
  WriteFileText(Path, Doc);
  if Req('POST', '/v1/pages/' + PageId + '/promote',
         '{"title":"Legacy promoted"}', R) then
    ExpectTrue(R.Status = 200, 'the aged page promotes (' +
               IntToStr(R.Status) + ')')
  else
    Fail_('promote not handled');
  Doc := ReadFileText(JoinPath(ProjectAppDir('legacy-promoted'), 'index.html'));
  ExpectTrue(Pos('onerror', Doc) = 0,
             'promotion strips what an older sanitiser let through');
  ExpectTrue(Pos('<p>kept</p><img src="x">', Doc) > 0,
             'and keeps the body around it');
  ExpectTrue(Pos('.pg-body h2', Doc) > 0, 'the shell''s stylesheet survives');
  ExpectTrue(Pos('example.com/old', Doc) > 0, 'and so does the real footer');
end;

var
  R: TDesktopResponse;
  Err, AppDir, Slug, Blueprint: string;
  Sub: TEventSubscriber;
  Obj: TJsonObject;
  Sources: TPageSourceArray;
  PageId: string;
  AppInfo: TAppInfo;
  N, i: Integer;
  Skipped: TStringArray;
  Found: Boolean;
  NonAsciiNote: TNoteInfo;
  HandNote: TNoteInfo;
begin
  { --------------------------------------------------------- unowned paths -- }
  ExpectTrue(not Req('GET', '/v1/health', '', R), 'health is not ours');
  ExpectTrue(not Req('GET', '/v1/chat', '', R), 'chat is not ours');
  ExpectTrue(IsDesktopPath('/v1/projects'), 'projects is ours');
  ExpectTrue(IsDesktopPath('/apps/x/index.html'), 'app assets are ours');
  ExpectTrue(not IsDesktopPath('/v1/memory'), 'memory is not ours');

  { ----------------------------------------------------------- workspaces -- }
  ExpectStatus('GET', '/v1/workspaces', '', 200, 'list workspaces');
  ExpectBodyContains('GET', '/v1/workspaces', '', '"active":"workspace"',
                     'reports the active workspace');

  ExpectStatus('POST', '/v1/workspaces', '{"label":"Home"}', 200, 'create workspace');
  ExpectBodyContains('GET', '/v1/workspaces', '', 'workspace2', 'new workspace listed');

  ExpectStatus('POST', '/v1/workspaces/activate', '{"name":"workspace2"}', 200,
               'activate workspace');
  ExpectStr(ActiveWorkspaceName, 'workspace2', 'activation took effect');
  ExpectStatus('POST', '/v1/workspaces/activate', '{"name":"workspace9"}', 400,
               'activating a missing workspace is a 400');
  ExpectStatus('POST', '/v1/workspaces/activate', '{"name":"../etc"}', 400,
               'activating a malformed name is a 400');
  ExpectStatus('POST', '/v1/workspaces/activate', 'not json', 400,
               'malformed body is a 400');
  ExpectStatus('POST', '/v1/workspaces/activate', '{"name":"workspace"}', 200,
               'back to workspace 1');
  (* A chat turn follows the active workspace, so no switch under one:
     the hold a running chat keeps off is taken here, as a turn would
     have it, and the switch is a 409 that names why and changes
     nothing. Released, the same switch goes through. *)
  ExpectTrue(TryHoldWorkspaceSwitch, 'nothing runs: the switch hold is free');
  try
    ExpectStatus('POST', '/v1/workspaces/activate', '{"name":"workspace2"}', 409,
                 'no switch while a conversation runs');
    ExpectBodyContains('POST', '/v1/workspaces/activate', '{"name":"workspace2"}',
                       'a conversation is running', 'the refusal says why');
    ExpectBodyContains('POST', '/v1/workspaces/activate', '{"name":"workspace2"}',
                       '"busy":"turn"', 'and what is busy');
    ExpectStr(ActiveWorkspaceName, 'workspace', 'the refused switch changed nothing');
  finally
    ReleaseWorkspaceSwitch;
  end;
  ExpectStatus('POST', '/v1/workspaces/activate', '{"name":"workspace2"}', 200,
               'once the turn is over the switch goes through');
  ExpectStr(ActiveWorkspaceName, 'workspace2', 'and takes effect');
  ExpectStatus('POST', '/v1/workspaces/activate', '{"name":"workspace"}', 200,
               'back to workspace 1 again');

  { ------------------------------------------------------------- projects -- }
  ExpectStatus('GET', '/v1/projects', '', 200, 'list projects');
  ExpectStatus('POST', '/v1/projects', '{"title":"Spam Filter"}', 200, 'create project');
  ExpectBodyContains('POST', '/v1/projects', '{"title":"Reading Log"}',
                     'reading-log', 'create returns the slug');
  ExpectStatus('POST', '/v1/projects', '{"title":"!!!"}', 400, 'unusable title is a 400');
  ExpectStatus('POST', '/v1/projects', '', 400, 'missing body is a 400');

  (* ------------------------------------------------------- archiving -- *)
  (* Filed away, not deleted. The dock listed every project forever and
     the only way off the list destroyed the work, so a finished board
     sat there looking like live work. *)
  ExpectBodyContains('POST', '/v1/projects/reading-log/archive',
                     '{"archived":true}', '"archived":true',
                     'archiving answers with the project''s new state');
  ExpectBodyContains('GET', '/v1/projects', '', '"archived":1',
                     'the list counts what it left out');
  { The project OBJECT is gone from the list -- matched on the "name"
    field specifically, because the bare slug still appears further
    down in the roll call and a loose substring check would pass
    against a filter that did nothing. }
  ExpectBodyMissing('GET', '/v1/projects', '', '"name":"reading-log"',
                    'an archived project is NOT in the default list');
  { That roll call is unfiltered on purpose: a client answering "does
    this project exist?" from the displayed list would start saying no
    about a project that is merely filed away. }
  ExpectBodyContains('GET', '/v1/projects', '', 'reading-log',
                     'but its NAME is still in the roll call');

  if not Req2('GET', '/v1/projects', 'archived=1', '', R) then
    Fail_('archived=1 not handled')
  else if Pos('reading-log', R.Body) = 0 then
    Fail_('archived=1 must include it');

  ExpectBodyContains('POST', '/v1/projects/reading-log/archive',
                     '{"archived":false}', '"archived":false',
                     'un-archiving says so');
  ExpectStatus('POST', '/v1/projects/nope/archive', '{}', 404,
               'archiving a project that does not exist is a 404');

  { No body means archive -- the common call. Un-archiving is the one
    that has to be explicit. }
  ExpectBodyContains('POST', '/v1/projects/reading-log/archive', '',
                     '"archived":true', 'an empty body archives');

  (* A body that was SENT and could not be parsed means nothing, and
     must not be read as the empty-body default. BodyObj answers nil to
     both, so `{` used to archive the project and return 200 -- a
     truncated request quietly mutating state, where every other
     project route would have said 400. (Codex P2 on #593.)

     Asserted here, with the project ALREADY archived, so the second
     half can be checked too: the refusal has to leave the state alone.
     A 400 that still mutated would pass a status-only test. *)
  ExpectStatus('POST', '/v1/projects/reading-log/archive', '{', 400,
               'a truncated body is a 400, not a silent archive');
  ExpectStatus('POST', '/v1/projects/reading-log/archive', 'nonsense', 400,
               'and so is anything else that will not parse');
  ExpectBodyContains('GET', '/v1/projects', '', '"archived":1',
                     'and neither refusal touched the state');

  ExpectBodyContains('POST', '/v1/projects/reading-log/archive',
                     '{"archived":false}', '"archived":false', 'put it back');
  ExpectBodyContains('GET', '/v1/projects', '', '"name":"reading-log"',
                     'and it is back in the list');

  (* ------------------------------------------------ finished vs blocked -- *)
  (* "Finished" asks whether every task is DONE, not whether none are
     open. OpenTasks counts todo + active, so a board of nothing but
     BLOCKED tasks has zero open -- and used to get the all-done tick
     while every one of its tasks sat waiting on somebody. That put the
     finished mark on exactly the projects most in need of attention.
     (Codex P2 on #593.) *)
  ExpectStatus('POST', '/v1/projects', '{"title":"Stuck Board"}', 200,
               'a board to get stuck');
  ExpectStatus('POST', '/v1/projects/stuck-board/tasks',
               '{"title":"Waiting on a key"}', 200, 'give it a task');
  ExpectBodyContains('GET', '/v1/projects/stuck-board', '', '"finished":false',
                     'one open task -- not finished');

  ExpectStatus('PATCH', '/v1/projects/stuck-board/tasks/T0001',
               '{"status":"blocked"}', 200, 'block it');
  ExpectBodyContains('GET', '/v1/projects/stuck-board', '', '"open_tasks":0',
                     'blocked is not open...');
  ExpectBodyContains('GET', '/v1/projects/stuck-board', '', '"blocked_tasks":1',
                     '...it is blocked...');
  ExpectBodyContains('GET', '/v1/projects/stuck-board', '', '"finished":false',
                     '...and a board of blocked work is NOT finished');

  ExpectStatus('PATCH', '/v1/projects/stuck-board/tasks/T0001',
               '{"status":"done"}', 200, 'unblock and finish it');
  ExpectBodyContains('GET', '/v1/projects/stuck-board', '', '"finished":true',
                     'NOW it is finished');

  ExpectStatus('GET', '/v1/projects/spam-filter', '', 200, 'get project');
  ExpectStatus('GET', '/v1/projects/nope', '', 404, 'missing project is a 404');
  ExpectStatus('GET', '/v1/projects/..', '', 404, 'traversal as a project name is a 404');
  ExpectStatus('GET', '/v1/projects/%2e%2e%2f%2e%2e', '', 404,
               'url-encoded traversal is a 404');

  (* DELETING A PROJECT MUST NOT LEAVE ITS APP RUNNING.

     DeleteProject removes a directory and knows nothing about the runner --
     it cannot, since the runner is built on top of it. So a project whose
     process app was running used to lose the project and keep the child: a
     program the agent wrote, still executing, with no entry left in any UI
     to stop it. The route stops it first now, and this is that. *)
  Slug := CreateProject('Doomed', '', '', Err);
  EnsureDir(ProjectAppDir(Slug));
  WriteFileText(JoinPath(ProjectAppDir(Slug), 'app.json'),
    '{"name":"Sleeper","kind":"python","entry":"main.py","run":"/bin/sleep 30"}');
  ExpectStatus('POST', '/v1/apps/' + Slug + '/run', '{"confirm":true}', 200,
               'a probe app starts');
  ExpectTrue(AppRunInfo(Slug).State = rsRunning, 'and is running');
  ExpectStatus('DELETE', '/v1/projects/' + Slug, '', 200, 'delete it');
  ExpectTrue(AppRunInfo(Slug).State <> rsRunning,
             'and its app is not still running afterwards');

  ExpectStatus('PATCH', '/v1/projects/spam-filter', '{"icon":"Mail"}', 200, 'patch project');
  ExpectBodyContains('GET', '/v1/projects/spam-filter', '', '"icon":"Mail"',
                     'patch persisted');
  ExpectBodyContains('GET', '/v1/projects/spam-filter', '', '"title":"Spam Filter"',
                     'patch did not clobber the title');

  (* Omitting a key means LEAVE IT ALONE, and clients lean on that: a rename
     dialog knows the new title and nothing else, so it sends only "title".
     If an absent key read as "make it empty", renaming a project would wipe
     its description as a side effect. *)
  ExpectStatus('PATCH', '/v1/projects/spam-filter',
               '{"description":"Filters mail"}', 200, 'set a description');
  ExpectStatus('PATCH', '/v1/projects/spam-filter', '{"title":"Junk Filter"}',
               200, 'rename with title alone');
  ExpectBodyContains('GET', '/v1/projects/spam-filter', '', '"title":"Junk Filter"',
                     'the rename took');
  ExpectBodyContains('GET', '/v1/projects/spam-filter', '', 'Filters mail',
                     'and the description it never mentioned survived');

  { ---------------------------------------------------------------- tasks -- }
  ExpectStatus('GET', '/v1/projects/spam-filter/tasks', '', 200, 'list tasks');
  ExpectBodyContains('POST', '/v1/projects/spam-filter/tasks',
                     '{"title":"Connect IMAP"}', 'T0001', 'create task');
  ExpectStatus('POST', '/v1/projects/spam-filter/tasks', '{"title":""}', 400,
               'task without a title is a 400');
  ExpectStatus('POST', '/v1/projects/nope/tasks', '{"title":"x"}', 404,
               'task in a missing project is a 404');

  ExpectStatus('GET', '/v1/projects/spam-filter/tasks/T0001', '', 200, 'get task');
  ExpectStatus('PATCH', '/v1/projects/spam-filter/tasks/T0001',
               '{"status":"active"}', 200, 'patch task status');
  ExpectStatus('PATCH', '/v1/projects/spam-filter/tasks/T0001',
               '{"status":"sideways"}', 400, 'bogus status is a 400');
  { Same rule one level down: the desktop's Status button sends a status and
    nothing else, and must not erase the notes that say what the task is. }
  ExpectStatus('PATCH', '/v1/projects/spam-filter/tasks/T0001',
               '{"notes":"needs an app password"}', 200, 'set task notes');
  ExpectStatus('PATCH', '/v1/projects/spam-filter/tasks/T0001',
               '{"status":"done"}', 200, 'status alone');
  ExpectBodyContains('GET', '/v1/projects/spam-filter/tasks/T0001', '',
                     'app password', 'the notes survived a status-only patch');
  ExpectBodyContains('GET', '/v1/projects/spam-filter/tasks/T0001', '',
                     'Connect IMAP', 'and so did the title');
  ExpectStatus('GET', '/v1/projects/spam-filter/tasks/nope', '', 404,
               'bad task id is a 404');

  TestReviewRoutes;
  TestDecisionRoutes;
  TestEveryRouteIsReachable;
  TestTickReportsOnCadence;
  TestNewWorkRoutes;
  TestFactoryRoutes;

  { ----------------------------------------------------------------- jobs -- }
  ExpectStatus('GET', '/v1/projects/spam-filter/tasks/T0001/jobs', '', 200, 'list jobs');
  ExpectBodyContains('POST', '/v1/projects/spam-filter/tasks/T0001/jobs',
                     '{"session_id":"s1"}', 'J0001', 'open job');
  ExpectBodyContains('GET', '/v1/projects/spam-filter/tasks/T0001/jobs/J0001', '',
                     '"session_id":"s1"', 'job carries its session');
  ExpectStatus('PATCH', '/v1/projects/spam-filter/tasks/T0001/jobs/J0001',
               '{"status":"done","summary":"ok"}', 200, 'patch job');
  ExpectBodyContains('GET', '/v1/projects/spam-filter/tasks/T0001/jobs/J0001', '',
                     '"status":"done"', 'job status persisted');
  ExpectStatus('GET', '/v1/projects/spam-filter/tasks/T0001/jobs/J0001/log', '',
               200, 'job log');
  ExpectStatus('GET', '/v1/projects/spam-filter/tasks/T0001/jobs/J9999', '', 404,
               'missing job is a 404');

  { ---------------------------------------------------- run (injected hook) -- }
  { With no agent attached the route must say so, not fake a job. }
  ExpectStatus('POST', '/v1/projects/spam-filter/tasks/T0001/run',
               '{"prompt":"go"}', 503, 'run without an agent is a 503');
  ExpectBodyContains('POST', '/v1/projects/spam-filter/tasks/T0001/run',
                     '{"prompt":"go"}', 'no agent',
                     '503 explains that no agent is attached');

  SetJobRunner(StubRunner);
  ExpectStatus('POST', '/v1/projects/spam-filter/tasks/T0001/run',
               '{"prompt":"go"}', 200, 'run with an agent attached');
  ExpectStr(RunnerCalledWith, 'spam-filter/T0001/go', 'runner got the right arguments');
  { No prompt is the ordinary case: the task's own title and notes are what
    it is about, so the desktop leaves the key out entirely rather than
    inventing a sentence. That must still start a job. }
  ExpectStatus('POST', '/v1/projects/spam-filter/tasks/T0001/run', '{}', 200,
               'run with no prompt at all');
  ExpectStr(RunnerCalledWith, 'spam-filter/T0001/',
            'and the runner is told there was none');
  SetJobRunner(nil);

  { ------------------------------------------------------------------ apps -- }
  AppDir := ProjectAppDir('spam-filter');
  ExpectBodyContains('GET', '/v1/apps/spam-filter', '', '"exists":false',
                     'appless project reports no app');

  WriteFileText(JoinPath(AppDir, 'app.json'),
    '{"name":"Spam Filter","kind":"html","entry":"index.html",' +
    '"window":{"width":700,"height":520},' +
    '"permissions":{"network":["imap.gmail.com:993"]}}');
  WriteFileText(JoinPath(AppDir, 'index.html'), '<h1>spam</h1>');

  ExpectBodyContains('GET', '/v1/apps/spam-filter', '', '"kind":"html"',
                     'manifest surfaced');
  ExpectBodyContains('GET', '/v1/apps/spam-filter', '', 'imap.gmail.com:993',
                     'declared network surfaced for consent');
  ExpectStatus('GET', '/v1/apps/nope', '', 404, 'app of a missing project is a 404');

  { --- asset serving --- }
  if Req('GET', '/apps/spam-filter/index.html', '', R) then
  begin
    ExpectTrue(R.Status = 200, 'asset served');
    { The page names no pasclaw.js, so it is served with the SDK added --
      the SDK is what reports the app's runtime errors (WithAppSDK). }
    ExpectTrue((R.FilePath = '') and (Pos('<h1>spam</h1>', R.Body) > 0) and
               (Pos('<script src="pasclaw.js"></script>', R.Body) > 0),
               'an html page without the SDK is served with it added: ' + Copy(R.Body, 1, 120));
    ExpectTrue(Pos('Content-Security-Policy', R.Headers) > 0, 'CSP attached');
    ExpectTrue(Pos('connect-src ''self''', R.Headers) > 0,
               'html apps may reach only this gateway');
    ExpectTrue(Pos('nosniff', R.Headers) > 0, 'nosniff attached');
  end
  else
    Fail_('asset route not handled');

  { Directory request serves the entry document. }
  ExpectStatus('GET', '/apps/spam-filter/', '', 200, 'directory request serves the entry');

  { On the apps listener the frame parent is the desktop's port under the
    name the app was asked for: a desktop opened as localhost frames
    localhost:<apps-port>, whatever --addr was. }
  SetFrameParentOrigin('http://0.0.0.0:8910');
  SetFrameParentPort(8910);
  if DesktopRoute('GET', '/apps/spam-filter/index.html', '', '', R, 'localhost:9999') then
    ExpectTrue(Pos('frame-ancestors ''self'' http://localhost:8910', R.Headers) > 0,
               'an app asked for as localhost may be framed by the localhost desktop (' +
               R.Headers + ')')
  else
    Fail_('asset route not handled with a Host');
  if DesktopRoute('GET', '/apps/spam-filter/index.html', '', '', R, '') then
    ExpectTrue(Pos('frame-ancestors ''self'' http://0.0.0.0:8910', R.Headers) > 0,
               'with no Host, the --addr origin is the fallback');
  SetFrameParentOrigin('');
  SetFrameParentPort(0);

  { --- the escape suite, replayed through routing --- }
  ExpectNoFile('/apps/spam-filter/../project.json',           'parent traversal');
  ExpectNoFile('/apps/spam-filter/../../../../etc/passwd',    'deep traversal');
  ExpectNoFile('/apps/spam-filter/%2e%2e/project.json',       'encoded traversal');
  ExpectNoFile('/apps/spam-filter/%2e%2e%2f%2e%2e%2fconfig.json', 'encoded deep traversal');
  ExpectNoFile('/apps/../config.json',                        'traversal in the project slot');
  ExpectNoFile('/apps/spam-filter/index.html%00.png',         'NUL byte');
  ExpectNoFile('/apps/spam-filter/state.json',                'state store is not a servable asset');

  { A `page` kind must not be reachable as an app with scripts, and a project
    with no app must not serve files at all. }
  CreateProject('No App', 'no-app', '', Err);
  WriteFileText(JoinPath(ProjectAppDir('no-app'), 'secret.html'), 'hi');
  ExpectStatus('GET', '/apps/no-app/secret.html', '', 404,
               'files of an app-less project are not served');

  { --- state store --- }
  ExpectStatus('PUT', '/v1/apps/spam-filter/state/rules', '["a","b"]', 200, 'state put');
  { Now that state.json exists, it still is not an asset -- plain or keyed. }
  ExpectNoFile('/apps/spam-filter/state.json', 'the saved state is not served as a file');
  ExpectNoFile('/apps/spam-filter/~' + AppFrameKey('spam-filter') + '/state.json',
               'nor under the frame key');
  ExpectField('GET', '/v1/apps/spam-filter/state/rules', '', 'value', '["a","b"]',
              'state round-trips verbatim');
  { An unset key answers 200 with exists:false -- an app's first run reads
    keys it has never written, and a 404 there makes every cold start log a
    console error. }
  ExpectStatus('GET', '/v1/apps/spam-filter/state/missing', '', 200,
               'missing key is not an error');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/state/missing', '',
                     '"exists":false', 'missing key reports exists:false');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/state/rules', '',
                     '"exists":true', 'present key reports exists:true');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/state', '', 'rules', 'state key list');
  ExpectStatus('DELETE', '/v1/apps/spam-filter/state/rules', '', 200, 'state delete');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/state/rules', '',
                     '"exists":false', 'deleted key is gone');
  ExpectStatus('PUT', '/v1/apps/nope/state/k', 'v', 400, 'state on a missing project');

  { --- unsaved work, from an app that is not in a frame ---
    Its SDK has no parent page to tell, so it tells the gateway, which
    passes it on to the desktops. Subscribed first: PublishRaw does no
    work when nobody is listening. }
  Sub := DesktopSubscribe;
  try
    ExpectStatus('PUT', '/v1/apps/spam-filter/dirty', '1', 200,
                 'an app says it has unsaved work');
    ExpectTrue(SawEvent(Sub, '"type":"app-dirty","project":"spam-filter","dirty":true'),
               'and the desktops hear it');
    ExpectStatus('PUT', '/v1/apps/spam-filter/dirty', '0', 200, 'and that it saved');
    ExpectTrue(SawEvent(Sub, '"type":"app-dirty","project":"spam-filter","dirty":false'),
               'which they hear too');
  finally
    DesktopUnsubscribe(Sub);
  end;
  { --- what the running app threw (PasClaw.Apps.Errors) ---
    Each load of the app sends its run id; errors of that load collect,
    repeats are counted, and a new load starts the list again. }
  ExpectStatus('POST', '/v1/apps/spam-filter/errors', '{"run":"r1","load":true}', 200,
               'an app says it loaded');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/errors', '', '"errors":[]',
                     'and has thrown nothing yet');
  ExpectStatus('POST', '/v1/apps/spam-filter/errors',
               '{"run":"r1","kind":"error","message":"Uncaught TypeError: this.hud.triggerPainFlash is not a function",' +
               '"source":"game.js","line":901,"col":14,' +
               '"stack":"TypeError: this.hud.triggerPainFlash is not a function\n    at DoomGameApp.damagePlayer (game.js:901:14)\n    at DoomGameApp.update (game.js:864:16)"}',
               200, 'an app reports what it threw');
  ExpectStatus('POST', '/v1/apps/spam-filter/errors',
               '{"run":"r1","kind":"error","message":"Uncaught TypeError: this.hud.triggerPainFlash is not a function",' +
               '"source":"game.js","line":901,"col":14,"count":36}', 200, 'and its repeats, batched');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/errors', '', '"count":37',
                     'one error, counted 37 times');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/errors', '', '"line":901',
                     'with its file and line');
  ExpectTrue(Pos('game.js:901:14', AppErrorsText('spam-filter')) > 0,
             'the agent reads it as file:line:col: ' + AppErrorsText('spam-filter'));
  ExpectTrue(Pos('(37 times)', AppErrorsText('spam-filter')) > 0, 'with the count');
  ExpectTrue(Pos('at DoomGameApp.damagePlayer (game.js:901:14)', AppErrorsText('spam-filter')) > 0,
             'and the top of its stack');
  ExpectTrue(Pos('## The app''s runtime errors', AppErrorsSessionNote('desktop-spam-filter')) > 0,
             'a project chat gets them in its prompt');
  ExpectTrue(Pos('triggerPainFlash', AppErrorsSessionNote('desktop-spam-filter')) > 0,
             'the errors themselves');
  ExpectStr(AppErrorsSessionNote('desktop-other'), '', 'another project''s chat does not');
  ExpectStr(AppErrorsSessionNote('chat-1234'), '', 'nor does an ordinary chat');
  ExpectTrue(Pos('triggerPainFlash', Tool_Project('{"action":"errors","name":"spam-filter"}', Err)) > 0,
             'project action="errors" reads them from any chat');
  ExpectTrue(Pos('no runtime errors', Tool_Project('{"action":"errors","name":"frame-other"}', Err)) > 0,
             'and says so when there are none');
  ExpectStatus('POST', '/v1/apps/spam-filter/errors', '{"run":"r2","load":true}', 200,
               'the app reloads');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/errors', '', '"errors":[]',
                     'and the old load''s errors go with it');
  ExpectStr(AppErrorsSessionNote('desktop-spam-filter'), '',
            'so the next turn is not sent after a bug already fixed');
  ExpectStatus('POST', '/v1/apps/spam-filter/errors',
               '{"run":"r3","kind":"console","message":"boom"}', 200,
               'an error from a load not announced yet starts that load');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/errors', '', '"run":"r3"', 'as the current one');
  { The app open twice: a window whose load was replaced keeps reporting.
    It must not take the list back to its run, wiping the newer load's
    errors (and the two windows wiping each other's in turn). }
  ExpectStatus('POST', '/v1/apps/spam-filter/errors',
               '{"run":"r2","kind":"error","message":"from code since replaced"}', 200,
               'a replaced load still reports');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/errors', '', '"run":"r3"',
                     'but the current load stays current');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/errors', '', 'boom',
                     'with its errors kept');
  ExpectTrue(Pos('since replaced', AppErrorsText('spam-filter')) = 0,
             'and the replaced load''s error is not among them');
  ExpectStatus('POST', '/v1/apps/spam-filter/errors', '{"run":"r1","load":true}', 200,
               'nor does an older load announcing itself again');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/errors', '', '"run":"r3"', 'take over');
  ExpectStatus('DELETE', '/v1/apps/spam-filter/errors', '', 200, 'the list can be cleared');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/errors', '', '"errors":[]', 'and is');
  ExpectStatus('POST', '/v1/apps/spam-filter/errors', '{"kind":"error","message":"x"}', 400,
               'a report names its load');
  ExpectStatus('POST', '/v1/apps/spam-filter/errors', '{"run":"r4"}', 400,
               'and an error report its message');
  ExpectStatus('POST', '/v1/apps/spam-filter/errors', 'not json', 400, 'and is JSON');
  ExpectStatus('PUT', '/v1/apps/spam-filter/errors', '{}', 405, 'POST, GET or DELETE');
  ExpectStatus('POST', '/v1/apps/no-app/errors', '{"run":"r1","load":true}', 404,
               'a project with no app throws nothing');

  { The SDK goes into an html app's pages that lack it, just inside <head>. }
  ExpectStr(WithAppSDK('<html><head><title>t</title></head><body></body></html>'),
            '<html><head><script src="pasclaw.js"></script><title>t</title></head><body></body></html>',
            'just inside <head>');
  ExpectStr(WithAppSDK('<HTML lang="en"><HEAD data-x="1">x'),
            '<HTML lang="en"><HEAD data-x="1"><script src="pasclaw.js"></script>x',
            'whatever its case and attributes');
  ExpectStr(WithAppSDK('<html><header>no head</header></html>'),
            '<html><script src="pasclaw.js"></script><header>no head</header></html>',
            '<header> is not <head>: inside <html> then');
  ExpectStr(WithAppSDK('<p>bare</p>'), '<script src="pasclaw.js"></script><p>bare</p>',
            'and at the top of a page with neither');
  ExpectStr(WithAppSDK('<head><script src="pasclaw.js"></script></head>'),
            '<head><script src="pasclaw.js"></script></head>', 'never twice');

  ExpectStatus('PUT', '/v1/apps/spam-filter/dirty', 'maybe', 400, 'it is one or the other');
  ExpectStatus('GET', '/v1/apps/spam-filter/dirty', '', 405, 'and it is said, not read');
  ExpectStatus('PUT', '/v1/apps/no-app/dirty', '1', 404,
               'a project with no app has no unsaved work to report');

  { ------------------------------------------------- run consent + surfaces -- }
  { An html app is served, never run -- asking to run one is a 400, not a
    silently-spawned process. }
  ExpectStatus('POST', '/v1/apps/spam-filter/run', '{"confirm":true}', 400,
               'a servable app has nothing to run');

  { A process app must not start without explicit consent, and the refusal
    has to hand back the command so a client can show what it is asking
    about. This is the containment story for model-authored `run` lines. }
  CreateProject('Proc App', 'proc-app', '', Err);
  WriteFileText(JoinPath(ProjectAppDir('proc-app'), 'app.json'),
    '{"name":"Proc","kind":"python","entry":"main.py","run":"python3 main.py {port}"}');
  WriteFileText(JoinPath(ProjectAppDir('proc-app'), 'main.py'), 'print(1)');
  ExpectStatus('POST', '/v1/apps/proc-app/run', '{}', 409,
               'running without confirmation is refused');
  ExpectBodyContains('POST', '/v1/apps/proc-app/run', '{}', 'python3 main.py',
                     'the refusal shows the command being consented to');
  ExpectBodyContains('POST', '/v1/apps/proc-app/run', '{}', '"needs_confirm":true',
                     'and marks itself as a consent prompt');
  ExpectStatus('POST', '/v1/apps/proc-app/stop', '', 400, 'stopping a stopped app');
  ExpectStatus('GET', '/v1/apps/proc-app/runlog', '', 200, 'run log readable');
  ExpectBodyContains('GET', '/v1/apps/proc-app', '', '"run_state":"stopped"',
                     'manifest carries run state for process kinds');

  { The allowlisted read surface: apps get these projections and nothing
    else. The refusal is what keeps it a window rather than a hole. }
  ExpectStatus('GET', '/v1/apps/spam-filter/read/cron',      '', 200, 'read cron');
  ExpectStatus('GET', '/v1/apps/spam-filter/read/projects',  '', 200, 'read projects');
  ExpectStatus('GET', '/v1/apps/spam-filter/read/pages',     '', 200, 'read pages');
  ExpectStatus('GET', '/v1/apps/spam-filter/read/providers', '', 200, 'read providers');
  ExpectStatus('GET', '/v1/apps/spam-filter/read/sessions',  '', 200, 'read sessions');
  ExpectStatus('GET', '/v1/apps/spam-filter/read/config',    '', 404,
               'config is NOT a readable surface');
  ExpectStatus('GET', '/v1/apps/spam-filter/read/../../etc', '', 404,
               'traversal is not a surface');
  ExpectStatus('POST', '/v1/apps/spam-filter/read/cron', '', 405,
               'the read surface is read-only');
  ExpectBodyContains('GET', '/v1/apps/spam-filter/read/projects', '',
                     'spam-filter', 'the projects surface carries real data');
  { A provider's key must never reach an app -- only whether one is set. }
  ExpectBodyContains('GET', '/v1/apps/spam-filter/read/providers', '',
                     '"surface":"providers"', 'providers surface labelled');

  { The action surface. `read` and `state` cannot make anything happen, so
    an app that needs a side effect -- Mail fetching from IMAP -- needs a
    third verb. It is an ALLOWLIST, and these are the two ways it says no:
    an action nobody implements, and a real action asked for by a project it
    does not belong to. The second is the interesting one -- without the
    scope check, any app could drive mail-sync and write attacker-chosen
    JSON into the Mail app's store. }
  ExpectStatus('POST', '/v1/apps/spam-filter/action/mail-sync', '', 404,
               'a real action is refused to a project that does not own it');
  ExpectStatus('POST', '/v1/apps/spam-filter/action/rm-rf', '', 404,
               'an unknown action is not an action');
  ExpectStatus('POST', '/v1/apps/mail/action/rm-rf', '', 404,
               'not even for the app that owns the surface');
  { The allowlisted call for the owning project reaches the bridge. There is
    no IMAP server here, so the honest answer is 503 -- a service that is not
    configured, not a request that was wrong. }
  ExpectStatus('POST', '/v1/apps/mail/action/mail-sync', '', 503,
               'mail-sync reaches the bridge and reports it is unconfigured');
  ExpectBodyContains('POST', '/v1/apps/mail/action/mail-sync', '',
                     '"configured":false',
                     'and says so in a form the app can render');
  ExpectTrue(IsAppScopedPath('/v1/apps/mail/action/mail-sync'),
             'actions are reachable from the apps origin');

  { ------------------------------------------------- memory + notes -- }
  (* The two surfaces that make Brain and Notes honest. Brain over its own
     state store would be a notepad wearing the word "memory"; these assert
     that the app is looking at the agent's own data and can change it. *)
  ExpectStatus('GET', '/v1/apps/brain/read/memory', '', 200,
               'the memory surface exists');
  ExpectBodyContains('GET', '/v1/apps/brain/read/memory', '', '"surface":"memory"',
                     'and is labelled');
  ExpectStatus('POST', '/v1/apps/brain/action/memory-remember',
               '{"text":"Ships on Fridays"}', 200, 'Brain can remember');
  ExpectBodyContains('GET', '/v1/apps/brain/read/memory', '', 'Ships on Fridays',
                     'and the fact comes back on the surface the app reads');

  { Scope, again: these are the actions that edit what the assistant knows,
    so the wrong project asking must get nowhere. }
  ExpectStatus('POST', '/v1/apps/notes/action/memory-forget', '{"id":1}', 404,
               'only Brain may forget');
  ExpectStatus('POST', '/v1/apps/brain/action/note-save', '{"title":"x"}', 404,
               'only Notes may write notes');
  ExpectStatus('POST', '/v1/apps/brain/action/memory-forget', '{}', 400,
               'forget needs to say which fact');

  { Notes land as markdown in the memory directory -- that IS the feature,
    so assert the file, not just the response. }
  ExpectStatus('POST', '/v1/apps/notes/action/note-save',
               '{"title":"Invoice terms","body":"Net 30."}', 200, 'note saved');
  ExpectTrue(FileExists(JoinPath(NotesDir, 'invoice-terms.md')),
             'a note is a markdown file the agent can read');
  ExpectBodyContains('GET', '/v1/apps/notes/read/notes', '', 'Invoice terms',
                     'and shows up on the notes surface');

  (* A note somebody else put there -- an editor, the agent's file tool --
     under a name that is no slug. The listing skipped every such file, so
     the Notes app opened on an empty list beside a directory of notes. It
     is listed under its own name, read, saved and deleted by it; a name
     that is not a slug still cannot make a file, or leave the directory. *)
  WriteFileText(JoinPath(NotesDir, 'Gift list.md'), '- Tiles' + #10 + '- Postcards' + #10);
  WriteFileText(JoinPath(NotesDir, 'Lisbon ideas.md'),
                '# Places to see' + #10 + #10 + 'The viewpoint at sunset.' + #10);
  WriteFileText(JoinPath(NotesDir, '.hidden.md'), 'a dot file' + #10);
  WriteFileText(JoinPath(NotesDir, 'not-a-note.txt'), 'not markdown' + #10);
  ExpectBodyContains('GET', '/v1/apps/notes/read/notes', '', '"name":"Gift list"',
                     'a note file named by hand is listed under its own name');
  ExpectBodyContains('GET', '/v1/apps/notes/read/notes', '', '"title":"Gift list"',
                     'with its name as its title when it has no heading');
  ExpectBodyContains('GET', '/v1/apps/notes/read/notes', '', '"title":"Places to see"',
                     'and its heading when it has one');
  ExpectBodyContains('GET', '/v1/apps/notes/read/notes', '', '"name":"Lisbon ideas"',
                     'under the file''s name');
  ExpectTrue(Length(ListNotes) = 3, 'three notes: no dot file, nothing that is not .md');
  ExpectTrue(GetNote('Gift list', HandNote) and (Pos('Postcards', HandNote.Body) > 0),
             'a note named by hand is read by that name');
  ExpectStatus('POST', '/v1/apps/notes/action/note-save',
               '{"name":"Gift list","title":"Gift list","body":"- Tiles\n- Tinned fish\n"}',
               200, 'and saved by it');
  ExpectStr(ReadFileText(JoinPath(NotesDir, 'Gift list.md')), '- Tiles' + #10 + '- Tinned fish' + #10,
            'into the same file, with no heading made of its name');
  ExpectTrue(not FileExists(JoinPath(NotesDir, 'gift-list.md')),
             'and no second file under a slug');
  ExpectStatus('POST', '/v1/apps/notes/action/note-save',
               '{"name":"No such note","title":"x","body":"y"}', 400,
               'a name that is not a slug cannot make a file');
  ExpectTrue(not FileExists(JoinPath(NotesDir, 'No such note.md')), 'none was made');
  ExpectStatus('POST', '/v1/apps/notes/action/note-save',
               '{"name":"../notes/Gift list","title":"x","body":"ESCAPED"}', 400,
               'ESCAPE: a path to a note that exists is not its name');
  ExpectStatus('POST', '/v1/apps/notes/action/note-delete',
               '{"name":"../notes/Gift list"}', 400, 'ESCAPE: nor on delete');
  ExpectTrue(Pos('ESCAPED', ReadFileText(JoinPath(NotesDir, 'Gift list.md'))) = 0,
             'ESCAPE: the note is as it was');
  ExpectStatus('POST', '/v1/apps/notes/action/note-delete',
               '{"name":"Gift list"}', 200, 'a note named by hand is deleted by its name');
  ExpectTrue(not FileExists(JoinPath(NotesDir, 'Gift list.md')), 'its file is gone');
  ExpectStatus('POST', '/v1/apps/notes/action/note-delete',
               '{"name":"Gift list"}', 200, 'and deleting it again is fine');
  ExpectStatus('POST', '/v1/apps/notes/action/note-delete',
               '{"name":"Lisbon ideas"}', 200, 'the other one too');
  ExpectTrue(FileExists(JoinPath(NotesDir, '.hidden.md')) and
             FileExists(JoinPath(NotesDir, 'not-a-note.txt')),
             'what is not a note is left alone');
  DeleteFile(JoinPath(NotesDir, '.hidden.md'));
  DeleteFile(JoinPath(NotesDir, 'not-a-note.txt'));

  (* The slug is the only path from a text box to a filename. Every one of
     these must fail to name a file -- and they fail by not being in the
     alphabet at all, which is why this is a whitelist and not a list of
     traversal patterns to block. *)
  ExpectStatus('POST', '/v1/apps/notes/action/note-save',
               '{"name":"../../../../escaped","title":"x","body":"y"}', 400,
               'ESCAPE: traversal in a note name');
  ExpectStatus('POST', '/v1/apps/notes/action/note-save',
               '{"name":"/etc/passwd","title":"x","body":"y"}', 400,
               'ESCAPE: absolute path in a note name');
  ExpectTrue(not FileExists(JoinPath(GetHome, 'escaped.md')),
             'ESCAPE: nothing was written outside the notes directory');

  { A title of pure punctuation still has to produce a usable filename
    rather than '', which would resolve to the notes directory itself. }
  ExpectTrue(SlugForNote('!!!') <> '', 'an unsluggable title still gets a name');
  ExpectStr(SlugForNote('Hello, World!'), 'hello-world', 'ordinary slug');
  ExpectStr(SlugForNote('  spaced  out  '), 'spaced-out', 'no leading/trailing dashes');

  (* Regression tests for the ASCII-only contract: non-ASCII never reaches a
     note filename. U+0161 (UTF-8 C5 A1) is a letter whose low byte is 'a',
     the kind of input a character-set check must not let through. *)
  ExpectStr(SlugForNote('Ko'#$C5#$A1'ice'), 'ko-ice', 'non-ASCII letters become dashes');
  ExpectTrue(not GetNote('ko'#$C5#$A1'ice', NonAsciiNote),
             'a non-ASCII note name is not a note');
  ExpectTrue(SaveNote('ko'#$C5#$A1'ice', 'x', 'y', Err) = '',
             'a non-ASCII note name is refused on save');

  { Page ids are P + ASCII digits only; U+0131 (C4 B1) is not a digit. }
  ExpectTrue(PageDir('P0001') <> '', 'an ordinary page id has a directory');
  ExpectStr(PageDir('P1'#$C4#$B1), '', 'a non-ASCII digit lookalike is not a page id');

  { The sanitizer's whitespace and quote sets are ASCII: U+0120 (C4 A0) is
    not a space and U+02A2 (CA A2) is not a quote. }
  ExpectStr(SanitizeBodyHTML('<p onclick=a'#$C4#$A0'b>hi</p>'), '<p>hi</p>',
            'an unquoted handler value runs to a real space or >');
  ExpectStr(SanitizeBodyHTML('<p onclick='#$CA#$A2'a>hi</p><b>kept</b>'),
            '<p>hi</p><b>kept</b>', 'a lookalike quote does not swallow the rest');
  ExpectStr(SanitizeBodyHTML('<p onclick="x" title=t>a</p><script>bad()</script>'),
            '<p title="t">a</p>', 'ASCII handlers and scripts are still stripped' +
            ' (kept attributes come back double-quoted)');

  { Deleting twice is not an error -- the caller wanted it gone and it is. }
  ExpectStatus('POST', '/v1/apps/notes/action/note-delete',
               '{"name":"invoice-terms"}', 200, 'note deleted');
  ExpectStatus('POST', '/v1/apps/notes/action/note-delete',
               '{"name":"invoice-terms"}', 200, 'deleting it again is fine');

  { ------------------------------------------- calendar + to-do actions -- }
  { These two act on real records, so the suite has to be installed for
    there to be anything to act on. }
  SeedSuite(Err);
  ExpectTrue(ProjectExists('todo'), 'the to-do app is a project');

  (* The seeder never overwrites -- a project that owns a suite name
     keeps it -- and the report has to SAY so: {"created":1} with no
     skipped list turned "your notes project is shadowing the suite's
     Notes app" into a silent nothing. The notes project exists by this
     point (the actions above used it), so a re-seed must both skip it
     and name it. *)
  N := SeedSuiteReporting(Err, Skipped);
  ExpectTrue(N = 0, 're-seeding an installed suite creates nothing');
  Found := False;
  for i := 0 to High(Skipped) do
    if Skipped[i] = 'notes' then Found := True;
  ExpectTrue(Found, 'the skipped list names the project that shadows notes');
  ExpectTrue(Length(Skipped) >= 5, 'every already-present app is reported, not just one');
  (* Calendar schedules through Tool_Cron, so the interesting assertions are
     that a bad schedule is REFUSED rather than silently accepted. A cron
     entry with a malformed spec, or one naming a skill nobody installed,
     never fires -- and a normal person has no way to discover that. *)
  ExpectStatus('POST', '/v1/apps/calendar/action/cron-add',
               '{"spec":"nonsense","skill":"whatever"}', 400,
               'a malformed cron spec is refused');
  ExpectStatus('POST', '/v1/apps/calendar/action/cron-add',
               '{"spec":"0 9 * * 1","skill":"not-installed"}', 400,
               'scheduling an uninstalled skill is refused');
  ExpectStatus('POST', '/v1/apps/todo/action/cron-add',
               '{"spec":"0 9 * * 1","skill":"x"}', 404,
               'only Calendar may schedule');
  ExpectStatus('GET', '/v1/apps/calendar/read/skills', '', 200,
               'the skills surface exists so Calendar can offer a choice');

  (* To Do writes to the REAL board -- that unification is the feature, so
     assert against the store rather than the response. *)
  ExpectStatus('POST', '/v1/apps/todo/action/task-add',
               '{"title":"Renew the domain"}', 200, 'to-do adds a task');
  ExpectBodyContains('GET', '/v1/projects/todo/tasks', '', 'Renew the domain',
                     'and it is an ordinary task on the project board');
  ExpectBodyContains('GET', '/v1/apps/todo/read/tasks', '', 'Renew the domain',
                     'visible on the app surface too');
  ExpectStatus('POST', '/v1/apps/calendar/action/task-add', '{"title":"x"}', 404,
               'only To Do may add to its board');

  { The tasks surface is scoped by the ROUTE, not by anything the app says --
    an app cannot read another project's board by naming it. }
  ExpectBodyContains('GET', '/v1/apps/calendar/read/tasks', '', '"items":[]',
                     'the tasks surface is scoped to the calling app');

  (* Ticking the checkbox must not wipe the title. It did once: the store
     spells "leave this field alone" as '' for the title and '-' for the
     notes, and a caller using the wrong one silently cleared the text. *)
  ExpectStatus('POST', '/v1/apps/todo/action/task-done',
               '{"id":"T0001","status":"done"}', 200, 'to-do closes a task');
  ExpectBodyContains('GET', '/v1/apps/todo/read/tasks', '', 'Renew the domain',
                     'closing a task keeps its title');
  ExpectBodyContains('GET', '/v1/apps/todo/read/tasks', '', '"status":"done"',
                     'and actually closes it');

  { The apps-origin split. IsAppScopedPath decides what the --apps-port
    listener will serve; everything it excludes is unreachable from an app's
    own origin, which is the whole point of the second listener. }
  ExpectTrue(IsAppScopedPath('/v1/apps/spam-filter/state/rules'),
             'an app may reach its own state');
  ExpectTrue(IsAppScopedPath('/v1/apps/spam-filter/read/cron'),
             'an app may reach its read window');
  ExpectTrue(IsAppScopedPath('/v1/apps/spam-filter/dirty'),
             'an app may say it has unsaved work');
  ExpectTrue(IsAppScopedPath('/v1/apps/spam-filter/errors'),
             'and report what it threw');
  ExpectTrue(not IsAppScopedPath('/v1/apps/spam-filter'),
             'the manifest is desktop business, not app business');
  ExpectTrue(not IsAppScopedPath('/v1/apps/spam-filter/run'),
             'an app may NOT start a process');
  ExpectTrue(not IsAppScopedPath('/v1/projects'),
             'an app may NOT read the board');
  ExpectTrue(not IsAppScopedPath('/v1/config'),
             'an app may NOT read config');
  ExpectTrue(not IsAppScopedPath('/v1/chat/completions'),
             'an app may NOT talk to the model');

  { The desktop learns the arrangement rather than guessing it. }
  ExpectStatus('GET', '/v1/desktop/config', '', 200, 'desktop config route');
  ExpectBodyContains('GET', '/v1/desktop/config', '', '"apps_isolated":false',
                     'a single-listener gateway reports apps are NOT isolated');
  SetAppsOrigin('http://127.0.0.1:9999');
  ExpectBodyContains('GET', '/v1/desktop/config', '', '"apps_isolated":true',
                     'and reports isolation once an apps origin is set');
  ExpectBodyContains('GET', '/v1/desktop/config', '', '127.0.0.1:9999',
                     'carrying the origin the client must use');
  { With the apps port known, the origin follows the name the desktop was
    opened with -- not --addr, which may be 0.0.0.0 or a name the browser
    never used. }
  SetAppsOrigin('http://0.0.0.0:9999');
  SetAppsPort(9999);
  if DesktopRoute('GET', '/v1/desktop/config', '', '', R, 'localhost:8088') then
    ExpectTrue(Pos('"apps_origin":"http:\/\/localhost:9999"', StringReplace(R.Body, ' ', '', [rfReplaceAll])) +
               Pos('"apps_origin":"http://localhost:9999"', StringReplace(R.Body, ' ', '', [rfReplaceAll])) > 0,
               'a desktop opened as localhost gets localhost:9999 (' + R.Body + ')');
  if DesktopRoute('GET', '/v1/desktop/config', '', '', R, '192.168.1.5:8088') then
    ExpectTrue(Pos('192.168.1.5:9999', R.Body) > 0,
               'one opened by LAN address gets that address');
  if DesktopRoute('GET', '/v1/desktop/config', '', '', R, '') then
    ExpectTrue(Pos('0.0.0.0:9999', R.Body) > 0, 'no Host: the --addr origin');
  SetAppsPort(0);
  SetAppsOrigin('');

  { SiblingOrigin: the same machine's name, another port; nothing that
    could break out of a header or a URL. }
  ExpectTrue(SiblingOrigin('localhost:8088', 9) = 'http://localhost:9', 'name:port');
  ExpectTrue(SiblingOrigin('LocalHost', 9) = 'http://localhost:9', 'no port, any case');
  ExpectTrue(SiblingOrigin('[::1]:8088', 9) = 'http://[::1]:9', 'v6 keeps its brackets');
  ExpectTrue(SiblingOrigin('0.0.0.0:8088', 9) = 'http://0.0.0.0:9', '0.0.0.0');
  ExpectTrue(SiblingOrigin('', 9) = '', 'no Host');
  ExpectTrue(SiblingOrigin('a.example:1', 0) = '', 'no port');
  ExpectTrue(SiblingOrigin('evil.example; script-src *', 9) = '', 'no directive injection');
  ExpectTrue(SiblingOrigin('a:b:c', 9) = '', 'a bare v6 is no Host');
  ExpectTrue(SiblingOrigin('[::1', 9) = '', 'an unclosed bracket');

  { When apps live on their own origin the desktop must still be allowed to
    frame them, or the isolation would break the product. }
  ExpectTrue(Pos('frame-ancestors ''self''',
                 AppContentSecurityPolicy(akHtml)) > 0,
             'by default only same-origin framing');
  SetFrameParentOrigin('http://127.0.0.1:8910');
  ExpectTrue(Pos('frame-ancestors ''self'' http://127.0.0.1:8910',
                 AppContentSecurityPolicy(akHtml)) > 0,
             'the desktop origin is named once apps are isolated');
  SetFrameParentOrigin('');

  { The virtual SDK is served per project and carries that project's name. }
  if Req('GET', '/apps/spam-filter/pasclaw.js', '', R) then
  begin
    ExpectTrue(R.Status = 200, 'the SDK is served');
    ExpectTrue(Pos('"spam-filter"', R.Body) > 0, 'SDK is scoped to its project');
    ExpectTrue(Pos('getJSON', R.Body) > 0, 'SDK exposes the state helpers');
    ExpectTrue(Pos('read:', R.Body) > 0, 'SDK exposes the read helper');
  end
  else
    Fail_('SDK route not handled');

  TestKeyedAppFrames;

  { ------------------------------------------------------------ blueprints -- }
  if Req('GET', '/v1/projects/spam-filter/blueprint', '', R) then
  begin
    ExpectTrue(R.Status = 200, 'blueprint exported');
    Blueprint := R.Body;
    ExpectTrue(Pos('index.html', Blueprint) > 0, 'blueprint carries app files');
  end
  else
    Fail_('blueprint route not handled');

  Obj := TJsonObject.Create;
  try
    Obj.PutStr('blueprint', Blueprint);
    Obj.PutStr('name', 'copied');
    ExpectStatus('POST', '/v1/projects/import', Obj.ToJSON, 200, 'blueprint import');
  finally
    Obj.Free;
  end;
  ExpectTrue(ProjectExists('copied'), 'imported project exists');
  ExpectStatus('POST', '/v1/projects/import', '{"name":"x"}', 400,
               'import without a blueprint is a 400');

  (* ---- what the event stream says about the two things that FINISH ----

     Both of these had a publisher and no caller, so the stream was silent
     about exactly the transitions a client would want to act on: a page
     landing (the end of a research turn, minutes of it) and a launch that
     never got off the ground. The requesting client saw the outcome in its
     own response and every other client saw nothing at all.

     Subscribed for the whole section, drained after each act: PublishRaw
     does no work when nobody is listening, so this has to be in place before
     the route runs. *)
  Sub := DesktopSubscribe;
  try
    { A page, generated through the hook. }
    SetPageGenerator(StubPageGen);
    ExpectStatus('POST', '/v1/pages', '{"query":"event probe"}', 200,
                 'page generated');
    SetPageGenerator(nil);
    ExpectTrue(SawEvent(Sub, '"type":"page"'),
               'a finished page announces itself');

    (* And a launch that fails. Its own project, not spam-filter's: this
       manifest names a program that does not exist, and later assertions
       here still need spam-filter's real app. *)
    Slug := CreateProject('Launch Probe', '', '', Err);
    EnsureDir(ProjectAppDir(Slug));
    WriteFileText(JoinPath(ProjectAppDir(Slug), 'app.json'),
      '{"name":"Nope","kind":"python","entry":"main.py",' +
      '"run":"/nonexistent/definitely-not-here"}');
    ExpectStatus('POST', '/v1/apps/' + Slug + '/run', '{"confirm":true}', 400,
                 'a launch that cannot start is a 400');
    ExpectTrue(SawEvent(Sub, '"state":"failed"'),
               'and the failure reaches the stream, not just the caller');
  finally
    DesktopUnsubscribe(Sub);
  end;

  { ----------------------------------------------------------------- pages -- }
  ExpectStatus('GET', '/v1/pages', '', 200, 'list pages');
  ExpectStatus('POST', '/v1/pages', '{"kind":"search"}', 400, 'page without a query');
  ExpectStatus('POST', '/v1/pages', '{"query":"delphi news"}', 503,
               'page generation without an agent is a 503');

  { A caller may post a rendered body directly -- this is the path the agent
    loop itself uses once it has done the searching. }
  ExpectStatus('POST', '/v1/pages',
    '{"query":"delphi news","title":"Delphi News","body":"<p>hi</p>",' +
    '"sources":[{"title":"Embarcadero","url":"https://example.com"}]}',
    200, 'page from a supplied body');

  SetPageGenerator(StubPageGen);
  if Req('POST', '/v1/pages', '{"query":"fpc release"}', R) then
  begin
    ExpectTrue(R.Status = 200, 'page generated via the hook');
    ExpectTrue(Pos('"source_count":1', Squeeze(R.Body)) > 0, 'sources counted');
    ExpectTrue(GLastRevise = '',
               'an ordinary question revises nothing');
    { The id of the page just made, for the follow-up below. }
    PageId := JsonReadStr(R.Body, 'id', '');
  end
  else
    Fail_('page generation route not handled');

  (* Follow-up. A browser where every question throws away the last answer
     is a search box; asking again with a page open should CHANGE it. The
     route's job is to recognise the id and pass it on -- what the model
     does with it is the prompt's business, not this test's. *)
  GLastRevise := 'not-called';
  if Req('POST', '/v1/pages',
         '{"query":"now sort it by date","revise":"' + PageId + '"}', R) then
  begin
    ExpectTrue(R.Status = 200, 'a follow-up produces a page');
    ExpectTrue(GLastRevise = PageId,
               'and the generator is told which page it revises');
    { Still a NEW page: the old one is the record of an answer at a time
      and editing it in place would falsify it. }
    ExpectTrue(JsonReadStr(R.Body, 'id', '') <> PageId,
               'revision writes a new page rather than overwriting');
  end
  else
    Fail_('revise request not handled');

  { An id naming no page must not fail the whole request -- a stale tab is
    not a reason to lose the question. }
  GLastRevise := 'not-called';
  if Req('POST', '/v1/pages',
         '{"query":"anything","revise":"P9999"}', R) then
  begin
    ExpectTrue(R.Status = 200, 'a stale revise id still answers');
    ExpectTrue(GLastRevise = '', 'and is treated as a new question');
  end
  else
    Fail_('stale revise request not handled');

  SetPageGenerator(nil);

  ExpectBodyContains('GET', '/v1/pages', '', 'P0001', 'pages listed');
  ExpectStatus('GET', '/v1/pages/P0001', '', 200, 'get page metadata');
  ExpectStatus('GET', '/v1/pages/nope', '', 404, 'bad page id is a 404');

  { The rendered document is served from disk under a script-free CSP. }
  if Req('GET', '/pages/P0001/', '', R) then
  begin
    ExpectTrue(R.Status = 200, 'page document served');
    ExpectTrue(R.FilePath <> '', 'served from disk');
    ExpectTrue(Pos('script-src ''none''', R.Headers) > 0,
               'pages are served script-free');
    ExpectTrue(Pos('connect-src ''none''', R.Headers) > 0,
               'pages reach no network');
    ExpectTrue(Pos('sandbox allow-popups allow-popups-to-escape-sandbox',
                   R.Headers) > 0,
               'pages are an opaque origin, even opened in a tab');
  end
  else
    Fail_('page document route not handled');

  ExpectNoFile('/pages/../config.json', 'traversal in the page slot');
  ExpectStatus('DELETE', '/v1/pages/P0001', '', 200, 'delete page');
  ExpectStatus('GET', '/v1/pages/P0001', '', 404, 'deleted page is gone');

  { --------------------------------------------- page rendering guarantees -- }
  { The sources strip is written by Pascal, not by the model, so a body that
    tries to fake or suppress provenance cannot. }
  SetLength(Sources, 0);
  PageId := SavePage('Ungrounded', 'q', pkSearch, '<p>x</p>', Sources, Err);
  ExpectTrue(PageId <> '', 'ungrounded page still saves');
  ExpectTrue(Pos('could not be grounded',
             ReadFileText(JoinPath(PageDir(PageId), 'index.html'))) > 0,
             'an ungrounded page says so on its face');

  SetLength(Sources, 1);
  Sources[0].Title := 'Ex';
  Sources[0].URL   := 'https://example.com/x';
  PageId := SavePage('Scripted', 'q', pkSearch,
    '<p>ok</p><script>fetch("/v1/config")</script>' +
    '<img src=x onerror="alert(1)"><a href="javascript:alert(2)">go</a>',
    Sources, Err);
  Blueprint := ReadFileText(JoinPath(PageDir(PageId), 'index.html'));
  ExpectTrue(Pos('<script', LowerCase(Blueprint)) = 0, 'scripts stripped from page bodies');
  ExpectTrue(Pos('onerror', LowerCase(Blueprint)) = 0, 'event handlers stripped');
  ExpectTrue(Pos('javascript:', LowerCase(Blueprint)) = 0, 'javascript: URLs neutralised');
  ExpectTrue(Pos('example.com/x', Blueprint) > 0, 'sources footer present');
  ExpectTrue(Pos('ok', Blueprint) > 0, 'legitimate content survives');

  { --------------------------------------------------- artifact versions -- }
  (* An old artifact card opens the version THAT turn produced, and can put
     it back. The write is deliberately narrow: one file, the entry the
     manifest already declares, resolved through the same two-barrier
     resolver that serves it. *)
  ExpectStatus('PUT', '/v1/apps/spam-filter/entry',
               '<!doctype html><h1>v2</h1>', 200, 'an earlier version restores');
  ExpectTrue(Pos('v2', ReadFileText(JoinPath(ProjectAppDir('spam-filter'),
                                             'index.html'))) > 0,
             'and lands in the entry file');
  ExpectStatus('GET', '/v1/apps/spam-filter/entry', '', 405,
               'entry is write-only -- reading it is what /apps/ is for');
  ExpectStatus('PUT', '/v1/apps/nope/entry', 'x', 404,
               'a project with no app has no entry to restore');

  { An app must not be able to rewrite ITSELF: the apps-origin listener has
    to refuse this path, or a generated page could edit its own source. }
  ExpectTrue(not IsAppScopedPath('/v1/apps/spam-filter/entry'),
             'ESCAPE: an app may NOT write its own entry');

  { ------------------------------------------------------- mail drafts -- }
  (* The "answer this for me" half. Nothing is SENT from here -- the draft
     lands in the app for the user to send from their own client -- so the
     assertions are about scope and about failing honestly when there is no
     model, not about delivery. *)
  ExpectStatus('POST', '/v1/apps/notes/action/mail-draft', '{"subject":"x"}', 404,
               'only Mail may draft');
  ExpectStatus('POST', '/v1/apps/mail/action/mail-draft', '{}', 503,
               'no model configured is a 503, not a fabricated draft');

  { ---------------------------------------------------- desktop state -- }
  (* The layout belongs to the WORKSPACE, not the browser: switching to the
     "home" workspace should bring back the home desktop from any machine
     pointed at this gateway. *)
  ExpectStatus('GET', '/v1/desktop/state', '', 200, 'a fresh desktop has state');
  ExpectBodyContains('GET', '/v1/desktop/state', '', '{}',
                     'and it is empty rather than a 404');
  ExpectStatus('PUT', '/v1/desktop/state',
               '{"v":1,"windows":[{"fn":"library"}]}', 200, 'state saves');
  ExpectBodyContains('GET', '/v1/desktop/state', '', 'library',
                     'and comes back');

  { A truncated PUT must not leave a state file that breaks every load. }
  ExpectStatus('PUT', '/v1/desktop/state', '{"v":1,"windows":', 400,
               'malformed state is refused before it is written');
  ExpectBodyContains('GET', '/v1/desktop/state', '', 'library',
                     'and the good state survives the bad write');

  ExpectStatus('DELETE', '/v1/desktop/state', '', 405, 'no delete verb');

  { --------------------------------------------------------- desktops -- }
  (* Desktops are VIEWS inside the workspace: numbered layouts on a pager.
     The property under test is that switching one moves nothing but the
     window arrangement -- each desktop's layout is its own document. *)
  ExpectBodyContains('GET', '/v1/desktop/desktops', '', '"current":1',
                     'a fresh workspace has one desktop');
  ExpectStatus('POST', '/v1/desktop/desktops', '{"current":2}', 200,
               'asking for the next number up creates it');
  ExpectBodyContains('GET', '/v1/desktop/desktops', '', '"count":2',
                     'and the count grew');
  ExpectStatus('POST', '/v1/desktop/desktops', '{"current":7}', 400,
               'but not by skipping ahead');
  ExpectStatus('POST', '/v1/desktop/desktops', '{"current":0}', 400,
               'and zero is not a desktop');

  { Layouts are per desktop. Write one on 2, one on 1 via ?desktop=,
    and prove they do not bleed. }
  ExpectStatus('PUT', '/v1/desktop/state', '{"v":1,"windows":[{"fn":"files"}]}',
               200, 'the current desktop (2) takes a layout');
  if Req2('PUT', '/v1/desktop/state', 'desktop=1',
          '{"v":1,"windows":[{"fn":"library"}]}', R) then
    ExpectTrue(R.Status = 200, 'desktop 1 takes a layout by name');
  ExpectBodyContains('GET', '/v1/desktop/state', '', 'files',
                     'the current desktop reads its own layout');
  if Req2('GET', '/v1/desktop/state', 'desktop=1', '', R) then
    ExpectTrue(Pos('library', R.Body) > 0, 'desktop 1 kept its own');
  ExpectStatus('POST', '/v1/desktop/desktops', '{"current":1}', 200,
               'switch back to desktop 1');
  ExpectBodyContains('GET', '/v1/desktop/state', '', 'library',
                     'and the default now reads desktop 1');


  { ------------------------------------------------------ research mode -- }
  (* Deep research is a distinct KIND, not a longer search. The prompt is
     where the difference lives, so assert the three phases are actually
     demanded -- a prompt that merely said "try harder" would produce a
     longer version of the same one-pass answer. *)
  ExpectStr(PageKindToStr(StrToPageKind('research')), 'research',
            'research round-trips as a kind');
  ExpectTrue(Pos('DEEP RESEARCH', BuildPagePrompt('x', pkResearch)) > 0,
             'the research prompt names itself');
  ExpectTrue((Pos('1. PLAN', BuildPagePrompt('x', pkResearch)) > 0) and
             (Pos('2. READ', BuildPagePrompt('x', pkResearch)) > 0) and
             (Pos('3. SYNTHESISE', BuildPagePrompt('x', pkResearch)) > 0),
             'and lays out the three phases');
  ExpectTrue(Pos('INDEPENDENT', BuildPagePrompt('x', pkResearch)) > 0,
             'and demands independent sources, not one source repeated');
  ExpectTrue(Pos('DEEP RESEARCH', BuildPagePrompt('x', pkSearch)) = 0,
             'an ordinary search is not silently upgraded');

  { ------------------------------------------- research keeps digging -- }
  (* One three-phase pass is a report, not research. The deepening round
     is what makes it a loop, and the loop's stop condition is a NUMBER --
     independent sources actually cited -- rather than the model's own
     sense of having done enough. These assertions pin the two halves the
     loop depends on: a prompt that asks for new ground and offers an
     honest way out, and the two predicates the caller counts with. *)
  ExpectTrue(Pos('CONTINUATION', BuildDeepenPrompt('q', '<p>b</p>', '[]')) > 0,
             'a deepening round knows it is not the first');
  ExpectTrue(Pos('MISSING', BuildDeepenPrompt('q', '<p>b</p>', '[]')) > 0,
             'and hunts what the report lacks, not what it already has');
  ExpectTrue(Pos('SATURATED', BuildDeepenPrompt('q', '<p>b</p>', '[]')) > 0,
             'with an honest way to say there is nothing left');
  ExpectTrue(Pos('COMPLETE revised body',
                 BuildDeepenPrompt('q', '<p>b</p>', '[]')) > 0,
             'and it returns a whole page, never a diff');
  { The prior report and its sources have to REACH the model -- a round
    that cannot see what is already cited will re-find it and call that
    progress. }
  ExpectTrue(Pos('<p>prior body</p>',
                 BuildDeepenPrompt('q', '<p>prior body</p>', '[]')) > 0,
             'the round is shown the report it is deepening');
  ExpectTrue(Pos('https://a.example',
                 BuildDeepenPrompt('q', '<p>b</p>',
                   '[{"title":"A","url":"https://a.example"}]')) > 0,
             'and the sources it already rests on');

  ExpectTrue(ReplyIsSaturated('SATURATED'), 'the stop word stops');
  ExpectTrue(ReplyIsSaturated('  saturated. '),
             'whatever the case and spacing');
  ExpectTrue(not ReplyIsSaturated(
               '<p>The field is SATURATED with papers.</p>'),
             'but a page that merely says the word is still a page');
  ExpectTrue(not ReplyIsSaturated(''), 'and an empty reply is not a stop');

  ExpectTrue(CountSources('[{"title":"A","url":"https://a.example"},' +
                          '{"title":"B","url":"https://b.example"}]') = 2,
             'sources are counted the way the loop measures progress');
  ExpectTrue(CountSources('[]') = 0, 'an empty list is no progress');
  ExpectTrue(CountSources('not json') = 0,
             'and garbage counts as none rather than crashing the round');
  { DISTINCT urls. A round that re-lists what it was shown would
    otherwise raise the count and buy itself another round -- exactly
    the padding this measurement exists to refuse. }
  ExpectTrue(CountSources('[{"title":"A","url":"https://a.example"},' +
                          '{"title":"A again","url":"https://a.example"}]') = 1,
             'the same source twice is one source');
  ExpectTrue(CountSources('[{"title":"A","url":"https://a.example/"},' +
                          '{"title":"A","url":"https://A.example"}]') = 1,
             'and case or a trailing slash does not make it a new one');
  ExpectTrue(CountSources('[{"title":"A book","url":""},' +
                          '{"title":"A book","url":""}]') = 1,
             'an entry with no url counts once, by title');

  { A deepening round is handed the report VERBATIM, because it returns
    a complete replacement -- so the loop must refuse to deepen a report
    it cannot show in full rather than truncate it and let the unseen
    tail be deleted. }
  ExpectTrue(DeepenFitsBudget('<p>a short report</p>'),
             'an ordinary report deepens');
  ExpectTrue(not DeepenFitsBudget(StringOfChar('x', 25 * 1024)),
             'one too large to hand over intact does not');
  ExpectTrue(Pos('truncated',
                 BuildDeepenPrompt('q', StringOfChar('y', 30 * 1024), '[]')) = 0,
             'and the prompt never truncates the body it asks to be replaced');
  ExpectTrue(Length(BuildDeepenPrompt('q', StringOfChar('y', 30 * 1024), '[]'))
               > 30 * 1024,
             'the whole report reaches the model');

  { ----------------------------------------------------- page promotion -- }
  (* "Make this interactive" -- a page becomes an app you own. The copy is
     the design: a page is the record of an answer at a time, so promotion
     must leave it exactly as generated. *)
  SetLength(Sources, 1);
  Sources[0].Title := 'Tracker';
  Sources[0].URL   := 'https://example.com/bugs';
  PageId := SavePage('Open bugs by age', 'open bugs by age', pkReport,
                     '<h2>Open bugs</h2><p>Four over 30 days.</p>', Sources, Err);
  ExpectTrue(PageId <> '', 'a page to promote');

  if Req('POST', '/v1/pages/' + PageId + '/promote', '', R) then
  begin
    ExpectTrue(R.Status = 200, 'a page promotes to an app (' + IntToStr(R.Status) + ')');
    ExpectTrue(Pos(Squeeze('"url":"' + AppFrameURL('open-bugs-by-age') + 'index.html"'),
                   Squeeze(R.Body)) > 0,
               'and answers the keyed url the UI frames it from: ' + R.Body);
  end
  else
    Fail_('promote not handled');
  ExpectTrue(ProjectExists('open-bugs-by-age'), 'and lands as a real project');
  ExpectTrue(GetApp('open-bugs-by-age', AppInfo) and AppInfo.Exists,
             'with an app manifest');
  ExpectStr(AppKindToStr(AppInfo.Kind), 'html',
            'as html -- a page is inert, an app can move');

  Blueprint := ReadFileText(JoinPath(ProjectAppDir('open-bugs-by-age'),
                                     'index.html'));
  ExpectTrue(Pos('example.com/bugs', Blueprint) > 0,
             'provenance survives promotion -- it does not stop mattering');
  ExpectTrue(Pos('pasclaw.js', Blueprint) > 0,
             'and the SDK is wired for the first "now make it sortable"');

  { The page is a record, not a draft. Promotion must not touch it. }
  ExpectStatus('GET', '/pages/' + PageId + '/', '', 200,
               'the page is still there afterwards');

  ExpectStatus('POST', '/v1/pages/P9999/promote', '', 400,
               'promoting a page that does not exist is a 400, not a crash');

  { ------------------------------------------------- workspace scoping again -- }
  { The board a client sees must follow the active workspace. }
  ExpectStatus('POST', '/v1/workspaces/activate', '{"name":"workspace2"}', 200,
               'switch to workspace2');
  if Req('GET', '/v1/projects', '', R) then
    ExpectTrue(Pos('spam-filter', R.Body) = 0,
               'workspace2 does not see workspace1 projects');
  ExpectStatus('GET', '/v1/projects/spam-filter', '', 404,
               'and cannot address them directly');
  ExpectStatus('GET', '/apps/spam-filter/index.html', '', 404,
               'nor serve their app files');

  { The desktop's own way into the suite. This runs in workspace2, which
    was never seeded -- so the first POST installs, and the SECOND is the
    assertion that matters: installing from the desktop can never
    duplicate, however many times the chip is clicked. }
  if Req('POST', '/v1/suite', '', R) then
    ExpectTrue(R.Status = 200, 'POST /v1/suite answers')
  else
    Fail_('POST /v1/suite did not route');
  if Req('POST', '/v1/suite', '', R) then
    ExpectTrue(Pos('"created":0', StringReplace(R.Body, ' ', '',
               [rfReplaceAll])) > 0,
               'seeding an already-seeded workspace creates nothing');
  ExpectStatus('GET', '/v1/suite', '', 405, 'the suite route is POST-only');

  (* The off-origin scan behind the "app may render unstyled" warning.

     The app CSP blocks every off-origin load SILENTLY -- an app styled
     from a CDN renders bare in every PasClaw viewer while the same file
     opened straight into a browser looks perfect. The scan is what turns
     that silence into a log line, so what it counts (and what it must
     not) is worth pinning. *)
  ExpectTrue(OffOriginHosts(
    '<script src="https://cdn.tailwindcss.com"></script>') =
    'cdn.tailwindcss.com',
    'a CDN script is an off-origin load');
  ExpectTrue(OffOriginHosts(
    '<link rel="stylesheet" href="https://cdnjs.cloudflare.com/x.css">') =
    'cdnjs.cloudflare.com',
    'a CDN stylesheet is too');
  ExpectTrue(OffOriginHosts(
    '<script src="https://a.test/x.js"></script>' +
    '<link href="https://fonts.googleapis.com/css2?family=Inter" rel="stylesheet">' +
    '<script src="https://a.test/y.js"></script>') =
    'a.test fonts.googleapis.com',
    'hosts are collected once each');
  ExpectTrue(OffOriginHosts(
    '<script src="//cdn.jsdelivr.net/x.js"></script>') =
    'cdn.jsdelivr.net',
    'a scheme-relative URL is an off-origin load too -- the browser ' +
    'resolves // to the current scheme and the CSP blocks it the same');
  ExpectTrue(OffOriginHosts(
    '<link rel="stylesheet" href=''//fonts.gstatic.com/f.css''>') =
    'fonts.gstatic.com',
    'single-quoted and scheme-relative together');
  ExpectTrue(OffOriginHosts(
    '<a href="https://example.com/docs">read the docs</a>') = '',
    'a plain link is navigation, not a load -- no warning');
  ExpectTrue(OffOriginHosts(
    '<script src="pasclaw.js"></script>' +
    '<link rel="stylesheet" href="style.css">') = '',
    'same-origin references are fine');
  ExpectTrue(OffOriginHosts('<p>see https://example.com in prose</p>') = '',
    'a URL in text content is not a load either');

  TestWorkflowAppAction;
  TestPageSanitizer;

  if Failures = 0 then
    WriteLn('desktop_routes_tests: OK')
  else
  begin
    WriteLn('desktop_routes_tests: ', Failures, ' failure(s)');
    Halt(1);
  end;
end.
