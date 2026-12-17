program teams_tests;
(*
  Pins PasClaw.Teams -- ready-made agent teams -- and the task assignee
  field they stand on.

  What is asserted, in the order it matters:

    - the BUILT-IN catalogue validates: a template we ship that fails
      our own referential-integrity rules should fail in CI, not in a
      user's workspace.
    - validation refuses the real mistakes: a parent not in the
      template, a duplicate agent, a reporting cycle, a model ID where
      a tier belongs.
    - seeding is idempotent skip-and-report, parents are created before
      their reports, and an operator's edited agent is KEPT.
    - a task's assignee round-trips through the store and the task
      tool, with '-' leave-alone and '' unassign semantics.
    - the wake policy: an idle agent with pending messages or an open
      assigned task is woken; one with nothing to do is left alone --
      with the WHY carried out for each, because the reasons are the
      policy.
    - a board with no tasks is NOT done; a board of done tasks is;
      state round-trips; a user template file overrides a built-in of
      the same name; a roster export parses back as a template.

  Runs against a temp PASCLAW_HOME; no network, no gateway.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF FPC}{$IFDEF UNIX}cthreads,{$ENDIF}{$ENDIF}
  SysUtils, Classes, SyncObjs,
  PasClaw.Utils,
  PasClaw.Workspaces,
  PasClaw.Session.Store,
  PasClaw.Projects.Store,
  PasClaw.Projects.Tools,
  PasClaw.Agent.Steering,
  PasClaw.Agents,
  PasClaw.Tools.Sandbox,   { ShellAllowed: the role's sweep command must pass it }
  PasClaw.Teams;

var
  Failures: Integer = 0;

procedure Fail(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Inc(Failures);
end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok: ' + Msg) else Fail(Msg);
end;

procedure AssertEqStr(const Got, Want, Msg: string);
begin
  if Got = Want then WriteLn('  ok: ' + Msg)
  else Fail(Msg + ' (got "' + Got + '", want "' + Want + '")');
end;

procedure AssertEqInt(Got, Want: Integer; const Msg: string);
begin
  if Got = Want then WriteLn('  ok: ' + Msg)
  else Fail(Msg + ' (got ' + IntToStr(Got) + ', want ' + IntToStr(Want) + ')');
end;

procedure AssertContains(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) > 0 then WriteLn('  ok: ' + Msg)
  else Fail(Msg + ' -- "' + Needle + '" not in: ' + Copy(Haystack, 1, 160));
end;

(* Make an agent genuinely BUSY for the duration of a check.

   AgentIsBusy asks whether the agent's session turn lock is held, and
   a critical section is re-entrant on its owning thread -- so a test
   that grabbed the lock itself would still read "idle". The only
   honest way to be busy is for another thread to hold it, which is
   also exactly what a real running turn does. Enter, signal, wait to
   be released. *)
type
  TBusyHolder = class(TThread)
  private
    FLock:  TCriticalSection;
    FHeld:  TEvent;   { set once the lock is actually held }
    FRelease: TEvent; { the test sets this to let go }
  protected
    procedure Execute; override;
  public
    constructor Create(const Sid: string);
    destructor Destroy; override;
    procedure WaitUntilHeld;
    procedure ReleaseAndJoin;
  end;

constructor TBusyHolder.Create(const Sid: string);
begin
  FLock    := SessionTurnLock(Sid);
  FHeld    := TEvent.Create(nil, True, False, '');
  FRelease := TEvent.Create(nil, True, False, '');
  inherited Create(False);
end;

destructor TBusyHolder.Destroy;
begin
  FHeld.Free;
  FRelease.Free;
  inherited Destroy;
end;

procedure TBusyHolder.Execute;
begin
  if FLock = nil then
  begin
    FHeld.SetEvent;
    Exit;
  end;
  FLock.Enter;
  try
    FHeld.SetEvent;
    FRelease.WaitFor(30000);
  finally
    FLock.Leave;
  end;
end;

procedure TBusyHolder.WaitUntilHeld;
begin
  FHeld.WaitFor(10000);
end;

procedure TBusyHolder.ReleaseAndJoin;
begin
  FRelease.SetEvent;
  WaitFor;
end;

function MiniTemplate: TTeamTemplate;
begin
  Result := Default(TTeamTemplate);
  Result.Name := 'mini';
  Result.Title := 'Mini';
  SetLength(Result.Agents, 3);
  Result.Agents[0].Name := 'boss';  Result.Agents[0].Title := 'Boss';
  Result.Agents[0].Role := 'Lead.'; Result.Agents[0].Parent := '';
  { Deliberately listed BEFORE its parent: seeding must order it after. }
  Result.Agents[1].Name := 'worker'; Result.Agents[1].Title := 'Worker';
  Result.Agents[1].Role := 'Does.';  Result.Agents[1].Parent := 'mid';
  Result.Agents[2].Name := 'mid';   Result.Agents[2].Title := 'Mid';
  Result.Agents[2].Role := 'Leads.'; Result.Agents[2].Parent := 'boss';
  Result.WakeMinutes := 15;
  Result.Exists := True;
end;

var
  All: TTeamTemplateArray;
  T, T2: TTeamTemplate;
  Sweep, Why: string;
  S, S2: TTeamState;
  Info: TAgentInfo;
  Created, Skipped, Removed, Told: TStringArray;
  Wakes: TWakeReasonArray;
  Verdicts: TAgentVerdictArray;
  Task: TTaskInfo;
  I, J, K: Integer;
  Err, Out_, Delivered, TaskId, Proj, Proj2, Proj3: string;
  N2: Integer;
  Found: Boolean;
  Holder: TBusyHolder;
begin
  { ------------------------------------------------- built-in catalogue -- }
  All := TeamTemplates;
  AssertTrue(Length(All) >= 2, 'catalogue has at least duo and software-team');
  Found := False;
  for I := 0 to High(All) do
  begin
    if not ValidateTeamTemplate(All[I], Err) then
      Fail('built-in template "' + All[I].Name + '" fails validation: ' + Err)
    else
      WriteLn('  ok: built-in "' + All[I].Name + '" validates');
    if All[I].Name = 'software-team' then Found := True;
  end;
  AssertTrue(Found, 'software-team is in the catalogue');

  AssertTrue(FindTeamTemplate('software-team', T), 'software-team loads');
  AssertEqInt(Length(TeamLeads(T)), 1, 'software-team has exactly one lead');
  AssertEqStr(TeamLeads(T)[0], 'foreman', 'and it is the foreman');
  (* The wake list is NOT the lead list. Shipping a template whose wake
     list held only the foreman meant a worker holding an assigned task
     never ran: the lead cannot start another agent's turn, and nothing
     else was looking. Caught by a live probe; pinned here. *)
  AssertEqInt(Length(TeamWakeList(T)), 6,
              'the whole team is eligible to be woken, not just the lead');
  (* The Security Engineer: on the team, handed the sweep by the kickoff,
     on the default tier, and told to file holes as findings -- the cause
     on create is what lets the board prove the check that keeps one
     fixed. *)
  AssertEqStr(T.Agents[5].Name, 'sec', 'the software team has a Security Engineer');
  AssertEqStr(T.Agents[5].Parent, 'foreman', 'reporting to the foreman');
  AssertEqStr(T.Agents[5].Model, '', 'on the default tier, not the cheap one');
  AssertContains(T.Kickoff, 'Security sweep', 'the kickoff hands it the sweep');
  AssertContains(T.Agents[5].Role, 'cause="<kind>"', 'it files holes as findings');
  AssertContains(T.Agents[5].Role, 'DEMONSTRATED', 'only holes it demonstrated');
  AssertContains(T.Agents[5].Role, 'rule action=draft', 'and keeps fixed ones fixed');
  (* From the live run: told that grep_files "finds the sinks", the agent
     sent it a regex (it matches one literal string); then shell grep -E
     was refused for the word eval in its pattern. The role carries the
     one call that works, and the way round the denylist that is not a
     way round it. *)
  AssertContains(T.Agents[5].Role, 'grep -rnEi', 'the sweep is one regex call in the shell');
  AssertContains(T.Agents[5].Role, 'pattern="eval("', 'and eval( is searched without one');
  Sweep := T.Agents[5].Role;
  Sweep := Copy(Sweep, Pos('grep -rnEi', Sweep), MaxInt);
  Sweep := StringReplace(Copy(Sweep, 1, Pos('/app/', Sweep) + 4), '<project>', 'notes', []);
  Found := ShellAllowed(Sweep, Why);   { before the message reads Why }
  AssertTrue(Found, 'and the shell runs that call as written: ' + Sweep + ' -- ' + Why);
  AssertTrue(FindTeamTemplate('security', T2), 'the security sweep team is in the catalogue');
  AssertEqInt(Length(T2.Agents), 2, 'two agents, like duo');
  AssertEqStr(T2.Agents[1].Role, T.Agents[5].Role, 'the same Security Engineer');
  AssertEqInt(Length(TeamLeads(T2)), 1, 'one lead');
  AssertTrue((Length(T2.ReviewBy) = 0) and not T2.SkipReview,
             'its board requires review, and the parent gives the verdict');
  AssertContains(T2.Kickoff, 'nothing to sweep', 'and it stops when there is no app');
  AssertContains(T.Agents[2].Role, 'app.json',
                 'the developer role carries the app recipe');
  AssertContains(T.Agents[0].Role, 'open_agent',
                 'the foreman role owns the screen');
  (* From driving the team by hand: with every task left todo, the UI
     reviewer and the tester were both woken to look at a project that
     had nothing in it yet. The mechanism was already right -- only
     todo/active wake an owner -- the lead was simply never told to use
     blocked. *)
  AssertContains(T.Agents[0].Role, 'BLOCKED',
                 'the foreman is told to block work that waits on other work');

  { ----------------------------------------------------------- validation -- }
  T2 := MiniTemplate;
  AssertTrue(ValidateTeamTemplate(T2, Err), 'a sound template validates');

  T2 := MiniTemplate; T2.Agents[1].Parent := 'nobody';
  AssertTrue(not ValidateTeamTemplate(T2, Err), 'a dangling parent is refused');
  AssertContains(Err, 'nobody', 'and named');

  T2 := MiniTemplate; T2.Agents[2].Name := 'boss';
  AssertTrue(not ValidateTeamTemplate(T2, Err), 'a duplicate agent is refused');

  T2 := MiniTemplate;
  T2.Agents[0].Parent := 'worker';   { boss -> worker -> mid -> boss }
  AssertTrue(not ValidateTeamTemplate(T2, Err), 'a reporting cycle is refused');

  T2 := MiniTemplate; T2.Agents[1].Model := 'gemini-3.5-flash';
  AssertTrue(not ValidateTeamTemplate(T2, Err),
             'a literal model id is refused where a tier belongs');
  AssertContains(Err, 'tier', 'and the error says tier');

  T2 := MiniTemplate;
  SetLength(T2.WakeWho, 1); T2.WakeWho[0] := 'stranger';
  AssertTrue(not ValidateTeamTemplate(T2, Err),
             'a wake list naming a stranger is refused');

  { -------------------------------------------------------------- seeding -- }
  T2 := MiniTemplate;
  AssertTrue(SeedTeam(T2, Created, Skipped, Err), 'seeding succeeds: ' + Err);
  AssertEqInt(Length(Created), 3, 'three agents created');
  AssertEqInt(Length(Skipped), 0, 'none skipped on a clean workspace');
  { Parents first: boss before mid before worker, whatever the listing
    order said. }
  AssertEqStr(Created[0], 'boss', 'the top of the chart is created first');
  AssertTrue(GetAgent('worker', Info), 'the worker exists');
  AssertEqStr(Info.Parent, 'mid', 'and reports to mid');

  { Idempotent, and an operator's edit survives. }
  Info.Role := 'Edited by the operator.';
  AssertTrue(SaveAgent(Info, Err) <> '', 'operator edits the worker');
  AssertTrue(SeedTeam(T2, Created, Skipped, Err), 'reseeding succeeds');
  AssertEqInt(Length(Created), 0, 'nothing recreated');
  AssertEqInt(Length(Skipped), 3, 'all three reported as kept');
  GetAgent('worker', Info);
  AssertEqStr(Info.Role, 'Edited by the operator.',
              'the edited role was NOT overwritten');

  (* ------------------------------------------------- goal -> project name -- *)
  (* From the live run: this goal became the project slug
     "a-book-comparison-app-enter-up-to-4-book-titles-and-compare-them",
     which then appeared in every path, task listing and message the
     team sent. The desktop's Ask path has always derived a short title
     from a brief; this is the same rule server-side. *)
  AssertEqStr(GoalToTitle('A book comparison app: enter up to 4 book ' +
                          'titles and compare them side by side'),
              'book comparison app', 'the goal that started this is trimmed');
  AssertEqStr(GoalToTitle('build me a stopwatch'), 'stopwatch',
              'the request framing and the article go');
  (* Parity with the desktop's deriveProjectTitle is the point, so
     these keep the trailing qualifier exactly as the client does: the
     title is already short, and trimming further would be this
     function inventing an opinion the desktop does not share. *)
  AssertEqStr(GoalToTitle('Please can you create an invoice tracker for ' +
                          'my shop'), 'invoice tracker for my shop',
              'the polite framing and the article go, the thing stays');
  AssertEqStr(GoalToTitle('I want a dashboard with charts and filters'),
              'dashboard with charts and filters',
              'a short-enough title is not trimmed further');
  AssertEqStr(GoalToTitle('an expense tracker'), 'expense tracker',
              '"an" is not read as "a" plus a stray "n"');
  AssertEqStr(GoalToTitle('Write a tool to rename photos. It should ' +
                          'handle EXIF.'), 'tool to rename photos',
              'the first sentence only');
  AssertEqStr(GoalToTitle('build a Node.js dashboard'), 'Node.js dashboard',
              'a dotted name is not a sentence end');
  AssertTrue(Length(GoalToTitle(StringOfChar('x', 200))) <= 48,
             'one enormous token is still bounded');
  AssertEqStr(GoalToTitle(''), '', 'nothing in, nothing out');
  AssertTrue(GoalToTitle('...') <> '', 'unusable input falls back to itself');

  { ------------------------------------------------------------- assignee -- }
  Proj := CreateProject('Team Board', '', '', Err);
  AssertEqStr(Proj, 'team-board', 'board project exists');
  TaskId := CreateTask(Proj, 'Build the thing', '', Err);
  AssertTrue(UpdateTask(Proj, TaskId, '', '-', '', Err, 'worker'),
             'assignee set through the store');
  GetTask(Proj, TaskId, Task);
  AssertEqStr(Task.Assignee, 'worker', 'assignee reads back');
  AssertTrue(UpdateTask(Proj, TaskId, '', '-', '', Err), 'update without assignee');
  GetTask(Proj, TaskId, Task);
  AssertEqStr(Task.Assignee, 'worker', 'the "-" default left it alone');

  Out_ := Tool_Task('{"action":"update","project":"' + Proj + '","id":"' +
                    TaskId + '","assignee":"mid"}', Err);
  AssertEqStr(Err, '', 'task tool sets assignee cleanly');
  GetTask(Proj, TaskId, Task);
  AssertEqStr(Task.Assignee, 'mid', 'tool-set assignee reads back');
  Out_ := Tool_Task('{"action":"list","project":"' + Proj + '"}', Err);
  AssertContains(Out_, '@mid', 'the board listing shows the owner');
  Out_ := Tool_Task('{"action":"update","project":"' + Proj + '","id":"' +
                    TaskId + '","assignee":""}', Err);
  GetTask(Proj, TaskId, Task);
  AssertEqStr(Task.Assignee, '', 'an explicit "" unassigns');

  (* Canonicalised, not merely lowercased. Stored as typed, "Dev Name"
     and "@dev" made a task that LOOKED assigned while the wake loop --
     which compares against agent slugs -- never matched it, so the
     owner was never woken. *)
  UpdateTask(Proj, TaskId, '', '-', '', Err, 'Dev Name');
  GetTask(Proj, TaskId, Task);
  AssertEqStr(Task.Assignee, 'dev-name', 'a human-form assignee is slugged');
  AssertEqStr(Task.Assignee, AgentSlug('Dev Name'),
              'and matches exactly what an agent of that name is called');
  UpdateTask(Proj, TaskId, '', '-', '', Err, '@dev');
  GetTask(Proj, TaskId, Task);
  AssertEqStr(Task.Assignee, 'dev', 'punctuation is stripped, not stored');

  { -------------------------------------------------------- wake decisions -- }
  S := Default(TTeamState);
  S.Name := 'mini'; S.Project := Proj; S.Enabled := True;
  S.WakeMinutes := 15;
  SetLength(S.WakeWho, 3);
  S.WakeWho[0] := 'boss'; S.WakeWho[1] := 'mid'; S.WakeWho[2] := 'worker';

  { boss: a pending message; worker: an assigned open task; mid: nothing. }
  AssertTrue(AgentSend('boss', 'operator', 'kickoff', Delivered, Err),
             'kickoff queued to boss');
  Out_ := Tool_Task('{"action":"update","project":"' + Proj + '","id":"' +
                    TaskId + '","assignee":"worker"}', Err);
  { Handing a task over tells its new owner -- mid and worker each got
    "assigned to you" above. That is mail, a wake reason of its own; read
    it, as their next turn would, so what is left is the board's reason. }
  AssertTrue(AgentPending('worker') > 0, 'the new owner was told');
  ClearSteering(AgentSessionId('mid'));
  ClearSteering(AgentSessionId('worker'));

  Wakes := TeamWakeDecisions(S);
  AssertEqInt(Length(Wakes), 3, 'a decision per wake-list agent');
  AssertTrue(Wakes[0].Wake, 'boss wakes (pending message)');
  AssertContains(Wakes[0].Why, 'message', 'and says why');
  AssertTrue(not Wakes[1].Wake, 'mid stays asleep');
  AssertContains(Wakes[1].Why, 'nothing to do', 'and says why');
  AssertTrue(Wakes[2].Wake, 'worker wakes (open assigned task)');
  AssertContains(Wakes[2].Why, 'assigned', 'and says why');

  (* ------------------------------------------------- scoped supervision -- *)
  (* A team's tick must supervise its OWN members. Sweeping the whole
     roster meant a team existing at all restarted an unrelated personal
     agent that had failed -- and went on restarting it every cadence. *)
  S := Default(TTeamState);
  S.Name := 'mini'; S.Project := Proj; S.Enabled := True; S.WakeMinutes := 15;
  SetLength(S.WakeWho, 3);
  S.WakeWho[0] := 'boss'; S.WakeWho[1] := 'mid'; S.WakeWho[2] := 'worker';

  { An agent that belongs to nobody's team, in the state a supervisor
    acts on: the manifest says running, no turn holds the lock. }
  Info := Default(TAgentInfo);
  Info.Name := 'loner'; Info.Title := 'Loner'; Info.Role := 'Alone.';
  AssertTrue(SaveAgent(Info, Err) <> '', 'an unrelated agent exists');
  MarkAgentRunStarted('loner');
  AssertTrue(AgentInTeam(S, 'worker'), 'a member is in the team');
  AssertTrue(not AgentInTeam(S, 'loner'), 'the loner is not');

  Verdicts := SuperviseAgents(0, 0);
  Found := False;
  for I := 0 to High(Verdicts) do
    if (Verdicts[I].Name = 'loner') and (Verdicts[I].Action = 'restart') then
      Found := True;
  AssertTrue(Found, 'a whole-roster sweep DOES want to restart the loner');

  Verdicts := TeamSupervise(S);
  Found := False;
  for I := 0 to High(Verdicts) do
    if Verdicts[I].Name = 'loner' then Found := True;
  AssertTrue(not Found,
             'but the team sweep leaves agents outside the team alone');
  MarkAgentRunFinished('loner', 'idle', '');

  { ----------------------------------------------------------- board done -- }
  AssertTrue(not TeamBoardDone(Proj), 'an open board is not done');
  Out_ := Tool_Task('{"action":"update","project":"' + Proj + '","id":"' +
                    TaskId + '","status":"done"}', Err);
  AssertTrue(TeamBoardDone(Proj), 'an all-done board is done');
  AssertTrue(not TeamBoardDone('no-such-project'), 'a missing board is not done');
  Proj := CreateProject('Empty Board', '', '', Err);
  AssertTrue(not TeamBoardDone(Proj),
             'an EMPTY board is "not started", never "finished"');

  { ---------------------------------------------------------------- state -- }
  AssertTrue(SaveTeamState(S, Err), 'state saves: ' + Err);
  AssertTrue(LoadTeamState('mini', S2), 'state loads');
  AssertEqStr(S2.Project, 'team-board', 'project survives');
  AssertTrue(S2.Enabled, 'enabled survives');
  AssertEqInt(S2.WakeMinutes, 15, 'cadence survives');
  AssertEqInt(Length(S2.WakeWho), 3, 'wake list survives');
  AssertTrue(TeamTickDue(S2), 'a never-ticked enabled team is due');
  S2.Enabled := False;
  AssertTrue(not TeamTickDue(S2), 'a parked team is never due');
  S2.Enabled := True; S2.LastTick := NowIsoUtc;
  AssertTrue(not TeamTickDue(S2), 'a just-ticked team is not due');
  (* ...but waiting mail skips the cadence. Without this a lead
     delegated and the whole team sat still until the next tick --
     measured at fifteen minutes, with the handoff the slowest thing
     in the system. *)
  AssertTrue(TeamHasWaitingMail(S2),
             'a just-ticked team with mail waiting is still due');
  AssertTrue(AgentSend('mid', 'boss', 'take T0001', Delivered, Err),
             'a second message queues');
  S2.Enabled := False;
  AssertTrue(not TeamHasWaitingMail(S2), 'a parked team ignores its mail');

  { ------------------------------------------------- user template override -- }
  AssertTrue(EnsureDir(WorkspaceSubdir('teams')), 'teams dir exists');
  WriteFileText(JoinPath(WorkspaceSubdir('teams'), 'duo.json'),
    '{"name":"duo","title":"My Duo","agents":[' +
    '{"name":"solo","title":"Solo","role":"Everything."}],' +
    '"wake":{"minutes":30}}');
  AssertTrue(FindTeamTemplate('duo', T2), 'duo still resolves');
  AssertEqStr(T2.Title, 'My Duo', 'the user file overrides the built-in');
  AssertEqInt(Length(T2.Agents), 1, 'with the user roster');
  AssertEqInt(T2.WakeMinutes, 30, 'and the user cadence');
  AssertTrue(FindTeamTemplate('software-team', T2),
             'unshadowed built-ins are untouched');

  (* ------------------------------------------------------- the brake -- *)
  (* Paused means NO NEW TURNS START. It is a workspace fact on disk,
     so a gateway restart cannot quietly resume a system the operator
     stopped -- the failure that would matter most. *)
  AssertTrue(not AgentsPaused, 'a fresh workspace is not paused');
  S := Default(TTeamState);
  S.Name := 'mini'; S.Project := Proj; S.Enabled := True; S.WakeMinutes := 15;
  SetLength(S.WakeWho, 1); S.WakeWho[0] := 'boss';
  AssertTrue(TeamTickDue(S), 'an unpaused team is due');

  AssertTrue(SetAgentsPaused(True, 'operator went to lunch', Told, Err),
             'pausing succeeds');
  AssertTrue(AgentsPaused, 'and it sticks');
  AssertEqStr(AgentsPausedNote, 'operator went to lunch', 'with its reason');
  AssertTrue(not TeamTickDue(S), 'a paused team is never due');
  AssertTrue(AgentSend('boss', 'operator', 'urgent', Delivered, Err),
             'a message still queues while paused');
  AssertTrue(not TeamHasWaitingMail(S),
             'but waiting mail does not restart a paused system');
  { Nothing was running, so there was nobody to report. }
  AssertEqInt(Length(Told), 0, 'no busy agent to name');

  AssertTrue(SetAgentsPaused(False, '', Told, Err), 'resuming succeeds');
  AssertTrue(not AgentsPaused, 'and it sticks');
  AssertTrue(TeamHasWaitingMail(S), 'the queued message is live again');

  (* Pausing a BUSY agent names it -- and queues it nothing.

     It used to push a "wind down, do not start anything new" note into
     the agent's steering queue. With the cancel hook that note can
     never reach the turn it was written for: a turn drains its queue
     at the top of an iteration, AFTER the boundary check, so the next
     boundary cancels the turn before the next drain, every time. The
     note then sat in the queue until the operator resumed and the
     agent ran again -- and that turn was handed "stop, do not pick up
     another task" as fresh instruction and stood back down.
     Reproduced against a live gateway. (Codex P1 on #591.) *)
  ClearSteering(AgentSessionId('boss'));
  Holder := TBusyHolder.Create(AgentSessionId('boss'));
  Holder.WaitUntilHeld;
  AssertTrue(AgentIsBusy('boss'), 'boss is mid-turn');
  AssertTrue(SetAgentsPaused(True, 'lunch', Told, Err), 'pausing succeeds');
  AssertEqInt(Length(Told), 1, 'the busy agent is named to the operator');
  if Length(Told) > 0 then AssertEqStr(Told[0], 'boss', 'by name');
  AssertEqInt(PendingSteeringCount(AgentSessionId('boss')), 0,
              'and NOTHING was queued for it -- a message that can only ' +
              'arrive after the resume is worse than no message');
  AssertTrue(SetAgentsPaused(False, '', Told, Err), 'resuming succeeds');
  AssertEqInt(PendingSteeringCount(AgentSessionId('boss')), 0,
              'and the resumed agent still has an empty queue');
  Holder.ReleaseAndJoin;
  Holder.Free;
  AssertTrue(not AgentIsBusy('boss'), 'and boss is idle again');

  (* ------------------------------------------------- retiring a team -- *)
  (* The roster could create agents and never remove one, so a
     workspace only ever accumulated them. *)
  S.Name := 'mini'; SetLength(S.WakeWho, 3);
  S.WakeWho[0] := 'boss'; S.WakeWho[1] := 'mid'; S.WakeWho[2] := 'worker';
  AssertTrue(SaveTeamState(S, Err), 'the team is up');
  AssertTrue(GetAgent('boss', Info), 'its lead exists');

  (* Refused while anyone on it is mid-turn, and refused BEFORE
     deleting anything -- a half-retired team is worse than one still
     standing. Retiring a single agent already refused this way;
     retiring a whole team skipped the check and deleted a working
     agent's manifest and mailbox out from under its own running turn.
     (Codex P1 on #591.) *)
  Holder := TBusyHolder.Create(AgentSessionId('worker'));
  Holder.WaitUntilHeld;
  AssertTrue(not RemoveTeam('mini', Removed, Err),
             'a team with someone mid-turn is not retired');
  AssertTrue(Pos('worker', Err) > 0, 'and the refusal names who: ' + Err);
  AssertTrue(Pos('pause', Err) > 0, 'and what to do about it');
  AssertTrue(GetAgent('boss', Info),
             'nothing was deleted -- the refusal came first');
  AssertTrue(GetAgent('worker', Info), 'the busy agent least of all');
  Holder.ReleaseAndJoin;
  Holder.Free;

  AssertTrue(RemoveTeam('mini', Removed, Err), 'the team is retired: ' + Err);
  AssertEqInt(Length(Removed), 3, 'all three agents removed');
  AssertTrue(not GetAgent('boss', Info), 'the lead is gone');
  AssertTrue(not GetAgent('worker', Info), 'and the worker');
  AssertTrue(not LoadTeamState('mini', S2), 'and the team state with them');
  AssertTrue(GetAgent('loner', Info), 'an agent outside the team survives');
  AssertTrue(ProjectExists(Proj), 'and the PROJECT is left alone');
  AssertTrue(not RemoveTeam('nosuchteam', Removed, Err),
             'retiring a team that never existed is a clean refusal');

  (* The roster is the template's AGENT list, not its wake list.

     Those differ the moment a template names a subset in wake.who on
     purpose -- a reviewer meant to run only when work is handed to it,
     say. Retiring off the wake list deleted the wakeable members, left
     the others in the roster, and still reported the team retired.
     (Codex P2 on #591.) *)
  WriteFileText(JoinPath(WorkspaceSubdir('teams'), 'subset.json'),
    '{"name":"subset","title":"Subset","agents":[' +
    '{"name":"lead","title":"Lead","role":"Lead."},' +
    '{"name":"quiet","title":"Quiet","role":"Only when asked.","parent":"lead"}],' +
    '"wake":{"minutes":10,"who":["lead"]}}');
  AssertTrue(FindTeamTemplate('subset', T2), 'the subset template resolves');
  AssertEqInt(Length(TeamWakeList(T2)), 1, 'and wakes only its lead');
  AssertTrue(SeedTeam(T2, Created, Skipped, Err), 'it seeds: ' + Err);
  AssertTrue(GetAgent('lead', Info)  and GetAgent('quiet', Info),
             'both members exist');
  S := Default(TTeamState);
  S.Name := 'subset'; S.Project := Proj; S.Enabled := True;
  S.WakeMinutes := 10;
  SetLength(S.WakeWho, 1); S.WakeWho[0] := 'lead';
  AssertTrue(SaveTeamState(S, Err), 'and it is up, waking one of two');

  AssertTrue(RemoveTeam('subset', Removed, Err), 'retired: ' + Err);
  AssertEqInt(Length(Removed), 2, 'BOTH members went, not just the wakeable one');
  AssertTrue(not GetAgent('lead', Info),  'the lead is gone');
  AssertTrue(not GetAgent('quiet', Info),
             'and so is the member the wake list never mentioned');

  (* ------------------------------------------- the executive team -- *)
  (* The OpenExecutive port: a Chief of Staff routing eight C-suite
     officers. The catalogue loop above already proved it validates;
     what is pinned here is the shape and the ECONOMY -- nine agents
     that price like the two actually working, because the wake policy
     only wakes an officer who was handed something. *)
  AssertTrue(FindTeamTemplate('executive-team', T), 'executive-team loads');
  AssertEqInt(Length(T.Agents), 9, 'a chief of staff and eight officers');
  AssertEqInt(Length(TeamLeads(T)), 1, 'exactly one lead');
  AssertEqStr(TeamLeads(T)[0], 'chief', 'and it is the chief of staff');
  for I := 1 to High(T.Agents) do
    AssertEqStr(T.Agents[I].Parent, 'chief',
                'officer "' + T.Agents[I].Name + '" reports to the chief');
  AssertEqInt(Length(TeamWakeList(T)), 9,
              'every officer is wake-ELIGIBLE -- the policy, not the ' +
              'list, is what keeps idle officers asleep');
  { The disciplines that make the roles safe and useful, spot-checked
    where wording IS the behavior. }
  AssertContains(T.Agents[0].Role, 'two is a normal number',
                 'the chief routes narrowly by instruction');
  AssertContains(T.Agents[0].Role, 'open_agent',
                 'and owns the screen like the foreman does');
  Found := False;
  for I := 0 to High(T.Agents) do
    if T.Agents[I].Name = 'counsel' then
    begin
      Found := True;
      AssertContains(T.Agents[I].Role, 'not licensed counsel',
                     'the AI counsel says so in every deliverable');
    end;
  AssertTrue(Found, 'there is a general counsel');
  AssertContains(T.Agents[1].Role, 'docs/',
                 'officer deliverables are DOCUMENTS in the project');

  { Seed it and prove the routing economy against the real wake policy. }
  AssertTrue(SeedTeam(T, Created, Skipped, Err), 'the c-suite seeds: ' + Err);
  AssertEqInt(Length(Created) + Length(Skipped), 9, 'all nine exist');
  Proj2 := CreateProject('Fund Raise', '', '', Err);
  S := Default(TTeamState);
  S.Name := 'executive-team'; S.Project := Proj2; S.Enabled := True;
  S.WakeMinutes := 15; S.WakeWho := TeamWakeList(T);
  AssertTrue(SaveTeamState(S, Err), 'and is up');

  { Nothing routed yet: NOBODY wakes. Nine idle agents cost nothing. }
  Wakes := TeamWakeDecisions(S);
  for I := 0 to High(Wakes) do
    if Wakes[I].Wake then
      Fail('"' + Wakes[I].Agent + '" woken with nothing to do: ' + Wakes[I].Why);
  WriteLn('  ok: an unrouted c-suite sleeps -- all nine left alone');

  { The chief routes to two officers: a task for finance, a message
    for strategy. Exactly those two wake; the other seven sleep on. }
  TaskId := CreateTask(Proj2, 'Model the runway', '', Err);
  AssertTrue(UpdateTask(Proj2, TaskId, '', '-', '', Err, 'finance'),
             'a task is assigned to finance: ' + Err);
  AssertTrue(AgentSend('strategy', 'chief', 'Positioning summary please',
                       Delivered, Err), 'and strategy gets a message');
  Wakes := TeamWakeDecisions(S);
  N2 := 0;
  for I := 0 to High(Wakes) do
    if Wakes[I].Wake then
    begin
      Inc(N2);
      AssertTrue((Wakes[I].Agent = 'finance') or (Wakes[I].Agent = 'strategy'),
                 'only the routed officers wake (got "' + Wakes[I].Agent +
                 '": ' + Wakes[I].Why + ')');
    end;
  AssertEqInt(N2, 2, 'exactly the two routed officers wake');

  { Clean up: the c-suite retires so the sections below see the same
    roster they always did. }
  AssertTrue(RemoveTeam('executive-team', Removed, Err),
             'the c-suite retires: ' + Err);
  AssertEqInt(Length(Removed), 9, 'all nine went');

  (* ------------------------------------------- the marketing team -- *)
  (* A Head of Marketing routing seven specialists. Pinned here: the
     shape, the economy (the executive team's: only a specialist handed
     work wakes), and the wording that IS the behavior -- nothing is
     published from the team, no number is invented, and AI answers
     (AEO/GEO) are a named deliverable of the search role, not a
     footnote to SEO. *)
  AssertTrue(FindTeamTemplate('marketing-team', T), 'marketing-team loads');
  AssertTrue(ValidateTeamTemplate(T, Err), 'and validates: ' + Err);
  AssertEqInt(Length(T.Agents), 8, 'a head of marketing and seven specialists');
  AssertEqInt(Length(TeamLeads(T)), 1, 'exactly one lead');
  AssertEqStr(TeamLeads(T)[0], 'head', 'and it is the head of marketing');
  for I := 1 to High(T.Agents) do
    AssertEqStr(T.Agents[I].Parent, 'head',
                'specialist "' + T.Agents[I].Name + '" reports to the head');
  AssertEqInt(Length(TeamWakeList(T)), 8,
              'every specialist is wake-eligible; the policy keeps the idle asleep');
  AssertTrue(not T.SkipReview, 'its board requires review');
  AssertEqInt(Length(T.ReviewBy), 0,
              'with no review list: each specialist''s parent, the head, reviews');

  (* Its slugs are its own. SeedTeam KEEPS an agent that already exists,
     so a slug shared with another built-in would leave that team's agent
     -- and its role -- answering to this one's name when both are up. *)
  All := TeamTemplates;
  for I := 0 to High(All) do
    if All[I].Name <> 'marketing-team' then
      for J := 0 to High(All[I].Agents) do
        for K := 0 to High(T.Agents) do
          if All[I].Agents[J].Name = T.Agents[K].Name then
            Fail('marketing-team''s "' + T.Agents[K].Name +
                 '" is also an agent of ' + All[I].Name);
  WriteLn('  ok: no marketing-team slug is another built-in''s');

  AssertContains(T.Agents[0].Role, 'three is a normal number',
                 'the head routes narrowly by instruction');
  AssertContains(T.Agents[0].Role, 'open_agent',
                 'and owns the screen like the other leads');
  AssertContains(T.Agents[0].Role, 'without the operator''s yes',
                 'publishing and spending are the operator''s call');
  AssertContains(T.Agents[0].Role, 'ask_operator',
                 'asked through the Needs-you queue');
  AssertContains(T.Agents[0].Role, 'marketing/plan.md', 'the head writes the plan first');
  AssertContains(T.Kickoff, 'Nothing is published from here',
                 'and the kickoff says so before anything is written');
  Found := False;
  for I := 1 to High(T.Agents) do
  begin
    AssertContains(T.Agents[I].Role, 'Nothing leaves this workspace on your say',
                   T.Agents[I].Name + ' does not publish');
    AssertContains(T.Agents[I].Role, 'Never invent',
                   T.Agents[I].Name + ' does not invent numbers or quotes');
    AssertContains(T.Agents[I].Role, 'projects/<project>/marketing/',
                   T.Agents[I].Name + '''s deliverables are files in the project');
    AssertContains(T.Agents[I].Role, 'never mark your own work done',
                   T.Agents[I].Name + ' carries the team loop and the review rule');
    if T.Agents[I].Name = 'search' then
    begin
      Found := True;
      AssertContains(T.Agents[I].Role, 'AEO (answer engine optimization)',
                     'the search role owns AEO by name');
      AssertContains(T.Agents[I].Role, 'GEO (generative engine optimization)',
                     'and GEO, as the same job');
      AssertContains(T.Agents[I].Role, 'ai-visibility.md',
                     'AI visibility is a deliverable of its own');
      AssertContains(T.Agents[I].Role, 'Never write what an assistant "says" from memory',
                     'and what an assistant answers is recorded, never recalled');
      AssertContains(T.Agents[I].Role, 'keywords.md', 'beside the SEO files');
    end;
  end;
  AssertTrue(Found, 'there is a search and AI visibility lead');
  AssertEqStr(T.Agents[1].Name, 'strategist', 'the strategist is second');
  AssertEqStr(T.Agents[1].Model, '',
              'on the default tier: every other role writes from its file');
  AssertContains(T.Agents[1].Role, 'positioning.md', 'which is positioning.md');
  (* The paragraph that tells a specialist to wait for positioning.md is
     not in the role that writes it. Found in a live run: the Strategist's
     prompt told it to wait on its own deliverable. *)
  AssertTrue(Pos('your task waits on it', T.Agents[1].Role) = 0,
             'the strategist is not told to wait for its own file');
  for I := 2 to High(T.Agents) do
    AssertContains(T.Agents[I].Role, 'your task waits on it',
                   T.Agents[I].Name + ' waits for positioning before writing');

  { Seed it and prove the routing economy against the real wake policy. }
  AssertTrue(SeedTeam(T, Created, Skipped, Err), 'the marketing team seeds: ' + Err);
  AssertEqInt(Length(Created), 8, 'all eight are new agents, none borrowed');
  Proj3 := CreateProject('Spring Launch', '', '', Err);
  S := Default(TTeamState);
  S.Name := 'marketing-team'; S.Project := Proj3; S.Enabled := True;
  S.WakeMinutes := 15; S.WakeWho := TeamWakeList(T);
  AssertTrue(SaveTeamState(S, Err), 'and is up');

  Wakes := TeamWakeDecisions(S);
  for I := 0 to High(Wakes) do
    if Wakes[I].Wake then
      Fail('"' + Wakes[I].Agent + '" woken with nothing to do: ' + Wakes[I].Why);
  WriteLn('  ok: an unrouted marketing team sleeps -- all eight left alone');

  { The head routes to two: a task for search, a message for the
    strategist. Exactly those two wake; the other six sleep on. }
  TaskId := CreateTask(Proj3, 'AI visibility audit', '', Err);
  AssertTrue(UpdateTask(Proj3, TaskId, '', '-', '', Err, 'search'),
             'a task is assigned to search: ' + Err);
  AssertTrue(AgentSend('strategist', 'head', 'Positioning first, please',
                       Delivered, Err), 'and the strategist gets a message');
  Wakes := TeamWakeDecisions(S);
  N2 := 0;
  for I := 0 to High(Wakes) do
    if Wakes[I].Wake then
    begin
      Inc(N2);
      AssertTrue((Wakes[I].Agent = 'search') or (Wakes[I].Agent = 'strategist'),
                 'only the routed specialists wake (got "' + Wakes[I].Agent +
                 '": ' + Wakes[I].Why + ')');
    end;
  AssertEqInt(N2, 2, 'exactly the two routed specialists wake');

  AssertTrue(RemoveTeam('marketing-team', Removed, Err),
             'the marketing team retires: ' + Err);
  AssertEqInt(Length(Removed), 8, 'all eight went');

  { --------------------------------------------------------------- export -- }
  Out_ := ExportRosterJSON('my-team', 'My Team');
  AssertTrue(ParseTemplateJSON(Out_, T2), 'an export parses back as a template');
  AssertEqStr(T2.Name, 'my-team', 'with its name');
  { The property, not a count: an export carries whatever is on the
    roster at the time, so a test that hard-codes three breaks the day
    a test above it adds a fourth agent -- as one did. }
  AssertEqInt(Length(T2.Agents), Length(ListAgents),
              'and every agent on the live roster');

  if Failures = 0 then
    WriteLn('teams_tests: OK')
  else
  begin
    WriteLn('teams_tests: ', Failures, ' failure(s)');
    Halt(1);
  end;
end.
