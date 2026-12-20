program projects_tests;
(*
  Pins PasClaw.Projects.Store and the `project` / `task` tools: slug
  sanitisation (the only barrier between model/HTTP text and a directory
  path), ordinal id allocation, task/job lifecycle, and the two status
  side-effects the desktop depends on -- opening a job activates its task,
  reporting a job done closes it.

  Runs against a temp PASCLAW_HOME. No network, no gateway.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils,
  PasClaw.Utils,
  PasClaw.Config,
  PasClaw.Workspaces,
  PasClaw.Projects.Store,
  PasClaw.Tools.Registry,   { SetDispatchGatePassed -- what the tool loop's gate sets }
  PasClaw.Projects.Tools;

var
  Failures: Integer = 0;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Inc(Failures);
end;

procedure ExpectStr(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' -- got "' + Got + '", want "' + Want + '"');
end;

procedure ExpectInt(Got, Want: Integer; const Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' -- got ' + IntToStr(Got) + ', want ' + IntToStr(Want));
end;

procedure ExpectTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure ExpectContains(const Haystack, Needle, Msg: string);
begin
  if Pos(Needle, Haystack) = 0 then
    Fail_(Msg + ' -- "' + Needle + '" not in: ' + Haystack);
end;

var
  Slug, TaskId, JobId, Err, Out_, Stamp: string;
  Before: Integer;
  Projects: TProjectInfoArray;
  Tasks: TTaskInfoArray;
  Jobs: TJobInfoArray;
  P: TProjectInfo;
  T: TTaskInfo;
  J: TJobInfo;
begin
  { --------------------------------------------------------- sanitisation -- }
  ExpectStr(SanitizeName('Spam Filter'),      'spam-filter', 'spaces to dashes, lowercased');
  ExpectStr(SanitizeName('My  App!!'),        'my-app',      'separator runs collapse, trailing trimmed');
  ExpectStr(SanitizeName('  leading'),        'leading',     'no leading separator');
  ExpectStr(SanitizeName('Invoice #42'),      'invoice-42',  'digits kept');
  ExpectStr(SanitizeName('../../etc/passwd'), 'etc-passwd',  'traversal cannot survive');
  ExpectStr(SanitizeName('...'),              '',            'nothing usable -> empty');
  ExpectStr(SanitizeName(''),                 '',            'empty stays empty');
  ExpectTrue(not IsSafeName('../x'),   'traversal is not a safe name');
  ExpectTrue(not IsSafeName('a/b'),    'separators are not safe names');
  ExpectTrue(not IsSafeName('Upper'),  'uppercase is not the canonical form');
  ExpectTrue(IsSafeName('spam-filter'), 'canonical slug accepted');

  { A path built from an unsafe name must be refused outright, not coerced. }
  ExpectStr(ProjectDir('../escape'), '', 'ProjectDir refuses unsafe names');
  ExpectStr(TaskDir('spam-filter', '../..'), '', 'TaskDir refuses non-ids');
  ExpectStr(JobDir('spam-filter', 'T0001', 'nope'), '', 'JobDir refuses non-ids');
  { U+0131 (UTF-8 C4 B1) has the low byte of '1': ids are ASCII digits only. }
  ExpectStr(TaskDir('spam-filter', 'T1'#$C4#$B1), '', 'TaskDir refuses a non-ASCII digit lookalike');
  ExpectStr(JobDir('spam-filter', 'T0001', 'J1'#$C4#$B1), '', 'JobDir refuses a non-ASCII digit lookalike');

  { ------------------------------------------------------------- projects -- }
  Slug := CreateProject('Spam Filter', '', 'Filter my email', Err);
  ExpectStr(Slug, 'spam-filter', 'project slug derived from title');
  ExpectStr(Err, '', 'create is clean');
  ExpectTrue(ProjectExists('spam-filter'), 'project directory exists');
  ExpectTrue(DirectoryExists(JoinPath(ProjectDir('spam-filter'), 'app')),
             'app/ seeded for the factory to write into');

  { Idempotent -- an agent re-running its create step must not fail the job. }
  ExpectStr(CreateProject('Spam Filter', '', '', Err), 'spam-filter', 're-create returns the same slug');
  ExpectStr(Err, '', 're-create is not an error');

  ExpectStr(CreateProject('!!!', '', '', Err), '', 'unusable title refused');
  ExpectTrue(Err <> '', 'and it says why');

  ExpectTrue(GetProject('spam-filter', P), 'project loads');
  ExpectStr(P.Title, 'Spam Filter', 'title preserved verbatim');
  ExpectStr(P.Description, 'Filter my email', 'description preserved');
  ExpectTrue(P.Created <> '', 'created stamped');

  CreateProject('Reading Log', '', '', Err);
  Projects := ListProjects;
  ExpectInt(Length(Projects), 2, 'two projects listed');

  (* ------------------------------------------------------- archiving -- *)
  (* Filing a finished project away. Projects only ever accumulated:
     a board whose tasks were all done looked exactly like one being
     worked on, and the only way off the list was DELETE -- which takes
     the tasks, the job history and the app with it. Archiving is a
     flag, so nothing moves and nothing is lost. *)
  ExpectTrue(GetProject('reading-log', P), 'the project loads');
  ExpectTrue(not P.Archived, 'and starts un-archived');
  Stamp := P.Updated;

  ExpectTrue(SetProjectArchived('reading-log', True, Err), 'archiving succeeds');
  ExpectStr(Err, '', 'cleanly');
  ExpectTrue(GetProject('reading-log', P), 'it still loads -- nothing moved');
  ExpectTrue(P.Archived, 'and it is archived');
  ExpectStr(P.Title, 'Reading Log', 'with everything else intact');

  { The store still returns it. Filtering for display is the caller's
    job, and an agent looking for prior work must not be lied to. }
  Projects := ListProjects;
  ExpectInt(Length(Projects), 2, 'ListProjects still returns it');

  (* `updated` must NOT move. Filing something away is not work on it,
     and bumping the stamp would push a finished project to the top of
     anything sorted by recency -- the exact opposite of the point. *)
  ExpectStr(P.Updated, Stamp, 'archiving does not count as an edit');

  ExpectTrue(SetProjectArchived('reading-log', False, Err), 'un-archiving succeeds');
  ExpectTrue(GetProject('reading-log', P), 'it loads');
  ExpectTrue(not P.Archived, 'and it is back');

  ExpectTrue(not SetProjectArchived('nope', True, Err),
             'archiving a project that does not exist is refused');
  ExpectTrue(Err <> '', 'and it says why');

  (* ------------------------------------------- counting a board's state -- *)
  (* Three counts, not one, because "no open tasks" and "everything is
     done" are different states and conflating them puts an all-done
     tick on the projects most in need of attention. Blocked work is
     neither open (nobody can act on it) nor done. (Codex P2 on #593.) *)
  CreateProject('Stuck', '', '', Err);
  CreateTask('stuck', 'Waiting on the API key', '', Err);
  CreateTask('stuck', 'Waiting on review', '', Err);
  ExpectTrue(GetProject('stuck', P), 'the board loads');
  ExpectInt(P.OpenTasks, 2, 'two tasks open to start');
  ExpectInt(P.DoneTasks, 0, 'none done');
  ExpectInt(P.BlockedTasks, 0, 'none blocked');

  UpdateTask('stuck', 'T0001', '', '-', 'blocked', Err);
  UpdateTask('stuck', 'T0002', '', '-', 'blocked', Err);
  ExpectTrue(GetProject('stuck', P), 'the board reloads');
  ExpectInt(P.TaskCount, 2, 'still two tasks');
  ExpectInt(P.OpenTasks, 0, 'and none of them OPEN -- blocked is not open');
  ExpectInt(P.BlockedTasks, 2, 'they are blocked');
  ExpectInt(P.DoneTasks, 0,
            'and NONE are done -- which is what "finished" must ask about, ' +
            'since a fully blocked board has an open count of zero');

  UpdateTask('stuck', 'T0001', '', '-', 'done', Err);
  ExpectTrue(GetProject('stuck', P), 'the board reloads');
  ExpectInt(P.DoneTasks, 1, 'one done');
  ExpectInt(P.BlockedTasks, 1, 'one still blocked');
  UpdateTask('stuck', 'T0002', '', '-', 'done', Err);
  ExpectTrue(GetProject('stuck', P), 'the board reloads');
  ExpectInt(P.DoneTasks, 2, 'now every task is done');
  ExpectInt(P.BlockedTasks, 0, 'and nothing is blocked');

  { ---------------------------------------------------------------- tasks -- }
  TaskId := CreateTask('spam-filter', 'Connect to IMAP', 'use app password', Err);
  ExpectStr(TaskId, 'T0001', 'first task id');
  ExpectStr(CreateTask('spam-filter', 'Classify messages', '', Err), 'T0002', 'ids increment');
  ExpectStr(CreateTask('nope', 'x', '', Err), '', 'task in a missing project refused');
  ExpectStr(CreateTask('spam-filter', '', '', Err), '', 'task needs a title');

  Tasks := ListTasks('spam-filter');
  ExpectInt(Length(Tasks), 2, 'two tasks');
  ExpectStr(Tasks[0].Id, 'T0001', 'listed in ordinal order');
  ExpectStr(Tasks[1].Id, 'T0002', 'listed in ordinal order');
  ExpectTrue(Tasks[0].Status = tsTodo, 'new task starts todo');

  ExpectTrue(UpdateTask('spam-filter', 'T0001', '', '-', 'blocked', Err), 'status update');
  ExpectTrue(GetTask('spam-filter', 'T0001', T), 'task reloads');
  ExpectTrue(T.Status = tsBlocked, 'status persisted');
  ExpectStr(T.Notes, 'use app password', 'notes untouched by the "-" sentinel');
  ExpectTrue(not UpdateTask('spam-filter', 'T0001', '', '-', 'sideways', Err),
             'bogus status refused');
  ExpectContains(Err, 'todo', 'refusal names the legal values');

  { ----------------------------------------------------------------- jobs -- }
  JobId := CreateJob('spam-filter', 'T0002', 'sess-abc', Err);
  ExpectStr(JobId, 'J0001', 'first job id');
  ExpectTrue(GetTask('spam-filter', 'T0002', T), 'task reloads after job open');
  ExpectTrue(T.Status = tsActive, 'opening a job activates its task');

  ExpectTrue(GetJob('spam-filter', 'T0002', 'J0001', J), 'job loads');
  ExpectTrue(J.Status = jsRunning, 'job starts running');
  ExpectStr(J.SessionId, 'sess-abc', 'session linked');
  ExpectStr(J.Ended, '', 'not ended yet');

  AppendJobLog('spam-filter', 'T0002', 'J0001', 'reading inbox');
  AppendJobLog('spam-filter', 'T0002', 'J0001', 'wrote classifier');
  ExpectContains(ReadJobLog('spam-filter', 'T0002', 'J0001'), 'wrote classifier',
                 'job log appends');

  ExpectTrue(UpdateJob('spam-filter', 'T0002', 'J0001', 'done', 'built it', '-', Err),
             'job reported done');
  ExpectTrue(GetJob('spam-filter', 'T0002', 'J0001', J), 'job reloads');
  ExpectTrue(J.Status = jsDone, 'status persisted');
  ExpectTrue(J.Ended <> '', 'end stamped');
  ExpectStr(J.Summary, 'built it', 'summary persisted');

  { A task with another job still in flight must NOT close when one finishes. }
  ExpectStr(CreateJob('spam-filter', 'T0002', '', Err), 'J0002', 'job ids increment');
  Jobs := ListJobs('spam-filter', 'T0002');
  ExpectInt(Length(Jobs), 2, 'two jobs on the task');
  ExpectTrue(GetTask('spam-filter', 'T0002', T), 'task reloads');
  ExpectTrue(T.Status = tsActive, 'a second open job reactivates the task');
  ExpectTrue(UpdateJob('spam-filter', 'T0002', 'J0002', 'done', '-', '-', Err),
             'second job done');
  ExpectTrue(GetTask('spam-filter', 'T0002', T), 'task reloads');
  ExpectTrue(T.Status = tsDone, 'task closes once its LAST job finishes');

  { A failed run leaves work to do: back to todo, never done. }
  CreateTask('spam-filter', 'Flaky step', '', Err);
  CreateJob('spam-filter', 'T0003', '', Err);
  ExpectTrue(UpdateJob('spam-filter', 'T0003', 'J0001', 'failed', 'boom', '-', Err),
             'job reported failed');
  ExpectTrue(GetTask('spam-filter', 'T0003', T), 'task reloads');
  ExpectTrue(T.Status = tsTodo, 'a failed job returns its task to todo');

  { A blocked task is not quietly reopened by a finishing job. }
  CreateTask('spam-filter', 'Blocked step', '', Err);
  CreateJob('spam-filter', 'T0004', '', Err);
  UpdateTask('spam-filter', 'T0004', '', '-', 'blocked', Err);
  ExpectTrue(UpdateJob('spam-filter', 'T0004', 'J0001', 'done', '-', '-', Err),
             'job done on a blocked task');
  ExpectTrue(GetTask('spam-filter', 'T0004', T), 'task reloads');
  ExpectTrue(T.Status = tsBlocked, 'a blocked task stays blocked');

  { ---------------------------------------------------------------- tools -- }
  Out_ := Tool_Project('{"action":"list"}', Err);
  ExpectStr(Err, '', 'project list is clean');
  ExpectContains(Out_, 'spam-filter', 'list names the project');

  Out_ := Tool_Project('{"action":"create","title":"Invoice Desk"}', Err);
  ExpectStr(Err, '', 'tool create is clean');
  ExpectTrue(ProjectExists('invoice-desk'), 'tool created the project');

  Out_ := Tool_Project('{"action":"get","name":"spam-filter"}', Err);
  ExpectContains(Out_, 'T0001', 'get shows the board');

  Out_ := Tool_Project('{"action":"get"}', Err);
  ExpectTrue(Err <> '', 'get without a name is an error');

  Out_ := Tool_Project('{"action":"wat"}', Err);
  ExpectContains(Err, 'unknown action', 'unknown action refused');

  Out_ := Tool_Project('not json', Err);
  ExpectTrue(Err <> '', 'malformed arguments refused');

  Out_ := Tool_Task('{"action":"create","project":"invoice-desk","title":"Import PDFs"}', Err);
  ExpectStr(Err, '', 'task create via tool');
  ExpectContains(Out_, 'T0001', 'tool reports the new id');

  Out_ := Tool_Task('{"action":"list","project":"invoice-desk"}', Err);
  ExpectContains(Out_, 'Import PDFs', 'task list shows titles');

  Out_ := Tool_Task('{"action":"create","title":"orphan"}', Err);
  ExpectTrue(Err <> '', 'task without a project refused');

  { A run reports itself: no explicit job id -> the latest job on the task. }
  CreateJob('invoice-desk', 'T0001', 'sess-xyz', Err);
  Out_ := Tool_Task('{"action":"job","project":"invoice-desk","id":"T0001",' +
                    '"status":"done","summary":"imported 12 PDFs"}', Err);
  ExpectStr(Err, '', 'job report is clean');
  ExpectTrue(GetJob('invoice-desk', 'T0001', 'J0001', J), 'job reloads');
  ExpectTrue(J.Status = jsDone, 'reported status stuck');
  ExpectStr(J.Summary, 'imported 12 PDFs', 'summary stuck');
  ExpectTrue(GetTask('invoice-desk', 'T0001', T), 'task reloads');
  ExpectTrue(T.Status = tsDone, 'a done job closes its task');

  Out_ := Tool_Task('{"action":"job","project":"invoice-desk","id":"T0002"}', Err);
  ExpectTrue(Err <> '', 'reporting against a missing task is an error');

  (* ------------------------------------------ what a `desktop` call reads as -- *)
  (* The documented shape, and then the four near misses seen in real
     use. `desktop` is the only one of four sibling tools taking a
     plural "actions" ARRAY -- project, task and agent all take a
     singular "action" STRING -- so the wrong key and the wrong arity
     are the mistakes to expect, and refusing them spends a turn. *)
  ExpectContains(DesktopActionsJSON('{"actions":[{"do":"tile"}]}'),
                 '"tile"', 'the documented shape passes through');

  ExpectContains(DesktopActionsJSON('{"actions":{"do":"tile"}}'),
                 '"tile"', 'a single action object under "actions" is wrapped');
  ExpectTrue(Pos('[', DesktopActionsJSON('{"actions":{"do":"tile"}}')) = 1,
             'and it comes back as an array');

  ExpectContains(DesktopActionsJSON('{"actions":"[{\"do\":\"tile\"}]"}'),
                 '"tile"', 'a stringified array is parsed');

  { The sibling tools' habit, at the top level. }
  ExpectContains(DesktopActionsJSON(
                   '{"action":"build_app","title":"Book compare",' +
                   '"brief":"four Amazon URLs"}'),
                 '"build_app"', 'a top-level singular "action" is read as "do"');
  ExpectContains(DesktopActionsJSON(
                   '{"action":"build_app","title":"Book compare"}'),
                 'Book compare', 'and its siblings ride along');
  ExpectTrue(Pos('"action"', DesktopActionsJSON('{"action":"tile"}')) = 0,
             'the misspelt key is not passed on as well as "do"');

  ExpectContains(DesktopActionsJSON('{"do":"tile"}'),
                 '"tile"', 'a bare top-level action is wrapped');

  (* The two near misses COMBINED -- right arity, wrong key. The client
     dispatches on SHELL_ACTIONS[a.do] and reads nothing else, so an
     action that reaches the feed still keyed "action" is published,
     reported to the model as sent, and then rejected by the screen. A
     success the caller never receives is the worst of the three
     outcomes, so the rename has to happen wherever an action object
     can arrive -- not only at the top level. *)
  ExpectContains(DesktopActionsJSON('{"actions":{"action":"build_app","title":"X"}}'),
                 '"do"', 'a singular object under "actions" is renamed too');
  ExpectTrue(Pos('"action"', DesktopActionsJSON(
               '{"actions":{"action":"build_app","title":"X"}}')) = 0,
             'and does not keep the key the client cannot read');
  ExpectContains(DesktopActionsJSON('{"actions":[{"action":"tile"}]}'),
                 '"do"', 'an item inside the documented array is renamed');
  ExpectTrue(Pos('"action"', DesktopActionsJSON('{"actions":[{"action":"tile"}]}')) = 0,
             'and that one loses the wrong key as well');
  ExpectContains(DesktopActionsJSON('{"actions":"[{\"action\":\"tile\"}]"}'),
                 '"do"', 'a stringified array is renamed on the way through');

  { Every item keeps its own name; the rename is not a broadcast. }
  Out_ := DesktopActionsJSON('{"actions":[{"do":"tile"},{"action":"refresh"}]}');
  ExpectContains(Out_, 'tile', 'a mixed array keeps the item that was right');
  ExpectContains(Out_, 'refresh', 'and renames only the one that was wrong');
  ExpectTrue(Pos('"action"', Out_) = 0, 'with no stray key left behind');

  (* An item we cannot read is a malformed request, not a near miss:
     pass it through so the screen names it rather than reshaping the
     array around it. *)
  ExpectContains(DesktopActionsJSON('{"actions":[{"do":"tile"},{"note":"hi"}]}'),
                 '"note"', 'an unreadable item is passed through untouched');

  { Nothing usable stays an error -- coercion is for near misses, not guesses. }
  ExpectStr(DesktopActionsJSON('{}'), '', 'an empty call reads as nothing');
  ExpectStr(DesktopActionsJSON('{"actions":[]}'), '', 'an empty array too');
  ExpectStr(DesktopActionsJSON('{"project":"notes"}'), '',
            'arguments with no action at all read as nothing');

  (* And the refusal has to carry a call the model can copy: this text is
     the whole of what it reads before its retry. The turn that prompted
     this was spent on "missing required argument" and produced no app. *)
  Out_ := Tool_Desktop('{}', Err);
  ExpectTrue(Err <> '', 'an empty desktop call is still an error');
  ExpectContains(Err, '{"actions":[{"do":"build_app"',
                 'the error shows a correct call');
  Out_ := Tool_Desktop('{"actions":[{"do":"tile"}]}', Err);
  ExpectStr(Err, '', 'a good call is clean');
  ExpectContains(Out_, '1 desktop action', 'and reports what it sent');

  (* ------------------------------------------------ the team_up ask -- *)
  (* The `desktop` tool is registered ALWAYS -- window management should
     not need anyone's say-so. But team_up starts standing agents that go
     on working by themselves, so an ordinary chat's team_up asks the
     operator first. The question is put by the tool loop's permission
     gate BEFORE the tool runs -- the connected desktop acts on a published
     command immediately -- and DesktopConsent is what it asks with. *)
  ExpectTrue(DesktopConsent('desktop', '{"actions":[{"do":"team_up","template":"duo",' +
             '"brief":"a thing"}]}') <> '', 'a chat''s team_up needs the operator''s say-so');
  ExpectContains(DesktopConsent('desktop', '{"actions":[{"do":"team_up"}]}'),
                 'start an agent team', 'and the question says what it starts');
  ExpectStr(DesktopConsent('desktop', '{"actions":[{"do":"tile"}]}'), '',
            'tiling windows asks nothing');
  ExpectStr(DesktopConsent('task', '{"actions":[{"do":"team_up"}]}'), '',
            'only the desktop tool''s actions are read');

  { ...and cannot slip past through a near-miss shape, because the check
    reads the COERCED array, as the tool does. }
  ExpectTrue(DesktopConsent('desktop', '{"action":"team_up","template":"duo"}') <> '',
             'the singular-action shape asks too');
  ExpectTrue(DesktopConsent('desktop', '{"actions":[{"do":"tile"},{"do":"TEAM_UP"}]}') <> '',
             'case does not evade it, and one team_up in a batch asks for the batch');

  SetTeamActionsAllowed(True);
  ExpectStr(DesktopConsent('desktop', '{"actions":[{"do":"team_up","template":"duo"}]}'), '',
            'agent_tools_enabled says yes for good');
  SetTeamActionsAllowed(False);
  { And the tool holds the line for a call that never met the gate --
    PasClaw's MCP server runs it directly, and the desktop tool is exposed
    read-only. Through the gate, the answer was yes. }
  Out_ := Tool_Desktop('{"actions":[{"do":"team_up","template":"duo"}]}', Err);
  ExpectContains(Err, 'needs the operator', 'team_up that skipped the gate is refused');
  ExpectTrue(Pos('team_up', Out_) = 0, 'and nothing was sent');
  Out_ := Tool_Desktop('{"action":"team_up","template":"duo"}', Err);
  ExpectContains(Err, 'needs the operator', 'in any shape');
  Out_ := Tool_Desktop('{"actions":[{"do":"tile"}]}', Err);
  ExpectStr(Err, '', 'ordinary window actions are clean');
  SetDispatchGatePassed(True);
  Out_ := Tool_Desktop('{"actions":[{"do":"team_up","template":"duo"}]}', Err);
  ExpectStr(Err, '', 'through the gate it goes');
  SetDispatchGatePassed(False);

  { --------------------------------------------------- workspace isolation -- }
  { Projects belong to a workspace: switching desktops must switch boards. }
  { The property, not a hard-coded total: the count here is whatever
    the tests above happened to create, so a literal breaks the day one
    of them adds a project -- as one did. }
  Before := Length(ListProjects);
  CreateWorkspace('Home');
  ExpectTrue(SetActiveWorkspace('workspace2', Err), 'switched workspace');
  Projects := ListProjects;
  ExpectInt(Length(Projects), 0, 'a new workspace starts with no projects');
  ExpectTrue(not ProjectExists('spam-filter'), 'other workspace projects are invisible');
  CreateProject('Groceries', '', '', Err);
  ExpectInt(Length(ListProjects), 1, 'new project lands in the new workspace');

  ExpectTrue(SetActiveWorkspace('workspace', Err), 'switched back');
  ExpectInt(Length(ListProjects), Before, 'original workspace board intact');
  ExpectTrue(ProjectExists('spam-filter'), 'original projects back');

  if Failures = 0 then
    WriteLn('projects_tests: OK')
  else
  begin
    WriteLn('projects_tests: ', Failures, ' failure(s)');
    Halt(1);
  end;
end.
