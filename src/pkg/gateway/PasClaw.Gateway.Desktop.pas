(*
  PasClaw.Gateway.Desktop - the desktop client's HTTP surface.

  Everything the retro desktop needs: workspaces, the project/task/job board,
  app serving, the per-app state store, and answer pages. One entry point --
  DesktopRoute -- which the gateway calls before its own dispatch chain and
  which returns False for anything that isn't ours, so PasClaw.Gateway.Server
  needs exactly one new line.

  Deliberately transport-agnostic: strings in, a response record out, no Indy
  types anywhere. That is what lets desktop_routes_tests exercise every route
  (including the traversal attempts) without opening a socket.

  Two things this unit cannot do by itself -- run an agent turn, and generate
  a page -- arrive as injected callbacks (SetJobRunner / SetPageGenerator)
  that the gateway wires to its agent at startup. Unset, those routes answer
  503 with a plain explanation instead of pretending.
*)
unit PasClaw.Gateway.Desktop;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Pages;

type
  TDesktopResponse = record
    Status:      Integer;
    ContentType: string;
    Body:        string;
    { When set, the caller streams this file instead of Body -- app assets
      and page documents are served from disk. }
    FilePath:    string;
    { Extra response headers as "Name: Value" lines, e.g. the CSP an app's
      content must be served under. }
    Headers:     string;
  end;

  { Runs one agent turn against a task, returning the job id it opened.
    Wired to the gateway's agent; nil in tests and in a gateway started
    without a model. }
  TJobRunner = function(const Project, TaskId, Prompt: string;
    out JobId, Err: string): Boolean;

  (* Produces a page body + a SOURCES JSON array for a query.

     RevisePageId names an existing page when the query is a FOLLOW-UP to
     it: the generator then edits that document rather than starting a new
     topic. Empty for an ordinary question, which is the common case and
     costs nothing. *)
  TPageGenerator = function(const Query: string; Kind: TPageKind;
    const RevisePageId: string;
    out Title, BodyHTML, SourcesJSON, Err: string): Boolean;

  (* One agent turn, plain text in and out. The general-purpose sibling of
     the two above: Mail's summarise-and-draft needs a model but not a page
     and not a job, and inventing a third bespoke callback shape for every
     such feature would be the wrong trade. *)
  TTextGenerator = function(const SystemPrompt, Prompt: string;
    out Reply, Err: string): Boolean;

  (* Starts one turn on a standing agent's own session, in the
     background, and returns immediately. Wired to the gateway's agent;
     nil in tests and in a gateway started without a model.

     Returns False when the run could not be STARTED -- no agent, no
     provider, already running, too many in flight. A run that started
     and then failed reports through the agent's run state, not here:
     by then the caller has long since had its answer. *)
  TAgentRunner = function(const AgentName, Prompt: string;
    out Err: string): Boolean;

  (* Runs the workflow an app was made from, for the app action
     `workflow`. WorkflowId is the one the app's own app.json names --
     never one from the request -- and Body is the action's body, passed on
     as it came ({"inputs": {...}} or {"describe": true}). Answers an HTTP
     status and a JSON body. Wired to PasClaw.Workflow.App's
     RunWorkflowForApp by the gateway; nil in tests and in a gateway
     without workflows. *)
  TWorkflowAppRunner = procedure(const WorkflowId, Body: string;
    out Status: Integer; out Answer: string);


(* The off-origin hosts an HTML document tries to LOAD from -- <script src>
   and <link href> pointing at http(s), space-separated, deduped. A plain
   <a href> is navigation, not a resource, and is not counted. Public
   because the rule is worth pinning in tests: the app CSP blocks these
   silently, and this scan is what turns that silence into a log line. *)
function OffOriginHosts(const Html: string): string;

procedure SetJobRunner(Runner: TJobRunner);
procedure SetPageGenerator(Gen: TPageGenerator);
procedure SetTextGenerator(Gen: TTextGenerator);
procedure SetAgentRunner(Runner: TAgentRunner);
procedure SetWorkflowAppRunner(Runner: TWorkflowAppRunner);


(* One pass of the team wake loop, called by the gateway's tick thread
   (and by tests directly): for every enabled team that is due, sweep
   supervision, message the lead about stalls, wake agents that have
   work, and park teams whose board has stayed done. Safe to call with
   no runner installed -- it then only records and messages. *)
procedure TeamTickPass;

(* The origin generated apps are served from. Empty (the default) means "the
   same origin as everything else", which is the simple arrangement and the
   one where an app shares storage with the desktop page. Set by the gateway
   when --apps-port spins up a separate listener; the desktop reads it from
   /v1/desktop/config and points its iframes there. *)
procedure SetAppsOrigin(const Origin: string);
function AppsOrigin: string;

(* The port the apps listener is on. When set, /v1/desktop/config answers
   with that port under the name the desktop itself was opened with -- so a
   desktop at localhost, 127.0.0.1, 0.0.0.0 or a LAN address points its
   iframes at the same name, and the apps listener (SetFrameParentPort)
   lets that desktop frame them. SetAppsOrigin is the fallback for a
   request with no usable Host. *)
procedure SetAppsPort(Port: Integer);

{ True when Doc is a path this unit owns -- used by the gateway to decide
  whether to consult us at all (and to keep auth gating in one place). }
function IsDesktopPath(const Doc: string): Boolean;

(* True for the per-app routes an app may call FROM ITS OWN ORIGIN: its state
   store and its allowlisted read window. The apps-only listener (--apps-port)
   serves these and nothing else, so an app opened standalone on that origin
   can still persist its data without being able to reach /v1/chat, the
   project board, or the desktop's stored token. *)
function IsAppScopedPath(const Doc: string): Boolean;

(* A keyed app path: /apps/<project>/~<key>[/...] carrying that project's
   frame key (PasClaw.Apps.AppFrameKey, compared in constant time). The
   route serves it exactly as /apps/<project>/[...]; a wrong key is a 404.
   A third segment that is not '~' and 32 hex digits is no key at all, just
   a path inside the app. *)
function IsKeyedAppPath(const Doc: string): Boolean;

(* The one exception the gateway makes for an app frame's own requests:
   a GET or HEAD of a keyed app path sent with `Origin: null`. That is what
   the app's sandboxed, opaque-origin frame sends for an ES module, an
   import, a <script crossorigin> or a fetch() of its own files -- and what
   any other site's sandboxed frame sends too, which the key tells apart.
   For such a request a gateway with no token does not refuse the opaque
   origin, and the answer carries Access-Control-Allow-Origin: null, which
   the browser needs before it hands a CORS answer to the frame. Nothing
   else is waived: the Host is still checked (DNS rebinding), and with a
   token the bearer still is. *)
function IsAppFrameRequest(const Method, Doc, Origin: string): Boolean;

{ Handle a request. Returns False when the path isn't ours. Method is
  'GET'/'POST'/'PATCH'/'DELETE'; Doc is the path with no query string;
  Query is the raw query string; Body is the request body; Host is the
  request's Host header (it names the origins the desktop and its apps
  frame each other under). }
function DesktopRoute(const Method, Doc, Query, Body: string;
  out Resp: TDesktopResponse; const Host: string = ''): Boolean;

implementation

uses
  StrUtils, SyncObjs,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Logger,           { the off-origin warning when serving an app }
  PasClaw.Agents,        { standing agents + the mailbox between them }
  PasClaw.Teams,         { ready-made teams: templates, seeding, the tick }
  PasClaw.Decisions,     { the operator's queue -- /v1/decisions, /v1/needs-you }
  PasClaw.Projects.Tools,  { ProposeRule / RulesJSON -- /v1/projects/<p>/rules }
  PasClaw.Workspaces,
  PasClaw.Projects.Store,
  PasClaw.Apps,
  PasClaw.Apps.Runner,
  PasClaw.Apps.Errors,      { /v1/apps/<p>/errors -- what the running app threw }
  PasClaw.Desktop.Events,
  PasClaw.Desktop.Screen,   { ScreenAnswer -- the desktop's answer to a screen tool }
  PasClaw.Desktop.Computer, { ComputerAnswer -- a client computer's answer to a screen_* tool }
  PasClaw.Config,           { cron entries + provider names for the read surface }
  PasClaw.Suite,            { SeedSuite -- POST /v1/suite }
  PasClaw.Suite.Mail,       { the mail-sync action }
  PasClaw.Suite.Notes,      { the notes surface + note-save/note-delete }
  PasClaw.Memory.Facts,     { the memory surface -- what Brain shows }
  PasClaw.Memory.Distill,   { TFact, for a fact the user types themselves }
  PasClaw.Tools.Cron,       { Tool_Cron -- Calendar schedules through it }
  PasClaw.Skills.Loader,    { the skills surface -- what Calendar may schedule }
  PasClaw.KB.Index,         { the kb surface -- Library searches it }
  PasClaw.Checkpoints,      { the checkpoints surface -- how far undo reaches }
  PasClaw.MCP.Bridge,       { MCPServerStatuses -- servers waiting for a sign-in }
  PasClaw.MCP.SignIn,       {   and where each sign-in is, for Needs you }
  DateUtils,                { DateTimeToUnix }
  PasClaw.Session.Store,    { session list for the Library app }
  PasClaw.Tools.ToolLoop;   { TryHoldWorkspaceSwitch -- no switch under a running chat }

var
  GJobRunner: TJobRunner = nil;
  GAgentRunner: TAgentRunner = nil;
  GPageGen: TPageGenerator = nil;
  GTextGen: TTextGenerator = nil;
  GWorkflowAppRunner: TWorkflowAppRunner = nil;
  GAppsOrigin: string = '';
  GAppsPort: Integer = 0;

procedure SetAgentRunner(Runner: TAgentRunner);
begin
  GAgentRunner := Runner;
end;

procedure SetWorkflowAppRunner(Runner: TWorkflowAppRunner);
begin
  GWorkflowAppRunner := Runner;
end;

procedure SetJobRunner(Runner: TJobRunner);
begin
  GJobRunner := Runner;
end;

procedure SetPageGenerator(Gen: TPageGenerator);
begin
  GPageGen := Gen;
end;

procedure SetTextGenerator(Gen: TTextGenerator);
begin
  GTextGen := Gen;
end;

procedure SetAppsOrigin(const Origin: string);
begin
  GAppsOrigin := Origin;
end;

function AppsOrigin: string;
begin
  Result := GAppsOrigin;
end;

procedure SetAppsPort(Port: Integer);
begin
  GAppsPort := Port;
end;

const
  { A window layout, not a document store. Anything past this is a mistake
    or an attempt to use the gateway as one. }
  MaxDesktopState = 256 * 1024;
  { An app entry is a page or a script. Anything past this is not one. }
  MaxEntryBytes   = 2 * 1024 * 1024;

(* Desktops inside a workspace: numbered layouts, like the Linux pager --
   but INSIDE the wall, because which windows are on screen is a view and
   must never be the isolation boundary. desktop 1 is state.json (the
   pre-desktops file, so an existing layout just becomes desktop 1);
   desktop N>1 is stateN.json. desktops.json holds {current, count}. *)
const
  MaxDesktops = 9;

function DesktopMetaPath: string;
begin
  Result := JoinPath(WorkspaceSubdir('desktop'), 'desktops.json');
end;

procedure ReadDesktopMeta(out Current, Count: Integer);
var
  Obj: TJsonObject;
begin
  Current := 1;
  Count := 1;
  if not FileExists(DesktopMetaPath) then Exit;
  try
    Obj := TJsonObject.Parse(ReadFileText(DesktopMetaPath));
  except
    Exit;
  end;
  if Obj = nil then Exit;
  try
    Current := Integer(Obj.GetInt('current', 1));
    Count   := Integer(Obj.GetInt('count', 1));
  finally
    Obj.Free;
  end;
  if Count < 1 then Count := 1;
  if Count > MaxDesktops then Count := MaxDesktops;
  if (Current < 1) or (Current > Count) then Current := 1;
end;

procedure WriteDesktopMeta(Current, Count: Integer);
begin
  if EnsureDir(WorkspaceSubdir('desktop')) then
    WriteFileText(DesktopMetaPath,
      '{"current":' + IntToStr(Current) + ',"count":' + IntToStr(Count) + '}');
end;

{ Layout file for one desktop of the active workspace. 0 = the current one. }
function DesktopStatePath(N: Integer = 0): string;
var
  Cur, Cnt: Integer;
begin
  if N <= 0 then
  begin
    ReadDesktopMeta(Cur, Cnt);
    N := Cur;
  end;
  if N = 1 then
    Result := JoinPath(WorkspaceSubdir('desktop'), 'state.json')
  else
    Result := JoinPath(WorkspaceSubdir('desktop'), 'state' + IntToStr(N) + '.json');
end;

function ReadDesktopState(N: Integer; out Body: string): Boolean;
begin
  Body := '';
  Result := False;
  if not FileExists(DesktopStatePath(N)) then Exit;
  try
    Body := ReadFileText(DesktopStatePath(N));
  except
    Exit;
  end;
  Result := Trim(Body) <> '';
end;

function WriteDesktopState(N: Integer; const Body: string;
  out Err: string): Boolean;
begin
  Err := '';
  Result := False;
  if not EnsureDir(WorkspaceSubdir('desktop')) then
  begin
    Err := 'could not create the desktop directory';
    Exit;
  end;
  try
    WriteFileText(DesktopStatePath(N), Body);
  except
    on E: Exception do
    begin
      Err := 'could not write the desktop state: ' + E.Message;
      Exit;
    end;
  end;
  Result := True;
end;

{ ---------------------------------------------------------------- helpers -- }

procedure Reply(out Resp: TDesktopResponse; Status: Integer;
  const ContentType, Body: string);
begin
  Resp.Status      := Status;
  Resp.ContentType := ContentType;
  Resp.Body        := Body;
  Resp.FilePath    := '';
  Resp.Headers     := '';
end;

procedure ReplyJSON(out Resp: TDesktopResponse; Status: Integer; const Body: string);
begin
  Reply(Resp, Status, 'application/json; charset=utf-8', Body);
end;

procedure ReplyErr(out Resp: TDesktopResponse; Status: Integer; const Msg: string);
var
  Obj: TJsonObject;
begin
  Obj := TJsonObject.Create;
  try
    Obj.PutStr('error', Msg);
    ReplyJSON(Resp, Status, Obj.ToJSON);
  finally
    Obj.Free;
  end;
end;

procedure ReplyOK(out Resp: TDesktopResponse; const Extra: string = '');
var
  Obj: TJsonObject;
begin
  if Extra <> '' then
  begin
    ReplyJSON(Resp, 200, Extra);
    Exit;
  end;
  Obj := TJsonObject.Create;
  try
    Obj.PutBool('ok', True);
    ReplyJSON(Resp, 200, Obj.ToJSON);
  finally
    Obj.Free;
  end;
end;

function UrlDecode(const S: string): string;
var
  I, Code: Integer;
begin
  Result := '';
  I := 1;
  while I <= Length(S) do
  begin
    if (S[I] = '%') and (I + 2 <= Length(S)) then
    begin
      Code := StrToIntDef('$' + Copy(S, I + 1, 2), -1);
      if Code >= 0 then
      begin
        Result := Result + Chr(Code);
        Inc(I, 3);
        Continue;
      end;
    end;
    if S[I] = '+' then
      Result := Result + ' '
    else
      Result := Result + S[I];
    Inc(I);
  end;
end;

function QueryValue(const Query, Key: string): string;
var
  Parts: TStringList;
  I, P: Integer;
  K: string;
begin
  Result := '';
  if Query = '' then Exit;
  Parts := SplitToList(Query, '&');
  try
    for I := 0 to Parts.Count - 1 do
    begin
      P := Pos('=', Parts[I]);
      if P <= 0 then Continue;
      K := Copy(Parts[I], 1, P - 1);
      if SameText(K, Key) then
        Exit(UrlDecode(Copy(Parts[I], P + 1, MaxInt)));
    end;
  finally
    Parts.Free;
  end;
end;

{ Split a path into its '/' segments, URL-decoded. }
function PathSegments(const Doc: string): TStringList;
var
  Raw: TStringList;
  I: Integer;
begin
  Result := TStringList.Create;
  Raw := SplitToList(Doc, '/');
  try
    for I := 0 to Raw.Count - 1 do
      if Raw[I] <> '' then
        Result.Add(UrlDecode(Raw[I]));
  finally
    Raw.Free;
  end;
end;

{ '-' is the store's "leave this field alone" sentinel; an absent JSON key
  must not clear text the user wrote. }
function FieldOrKeep(Obj: TJsonObject; const Key: string): string;
begin
  if (Obj <> nil) and Obj.Has(Key) then
    Result := Obj.GetStr(Key, '')
  else
    Result := '-';
end;

{ A string field from an optional body object -- '' when either is absent. }
function IfEmpty(Obj: TJsonObject; const Key: string): string;
begin
  if Obj = nil then Result := '' else Result := Trim(Obj.GetStr(Key, ''));
end;

function BodyObj(const Body: string): TJsonObject;
begin
  Result := nil;
  if Trim(Body) = '' then Exit;
  try
    Result := TJsonObject.Parse(Body);
  except
    Result := nil;
  end;
end;

{ ------------------------------------------------------------- serialisers -- }

function WorkspaceJSON(const W: TWorkspaceInfo): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr ('name',     W.Name);
  Result.PutInt ('slot',     W.Slot);
  Result.PutStr ('label',    W.Label_);
  Result.PutBool('active',   W.Active);
  Result.PutInt ('projects', W.Projects);
end;

function ProjectJSON(const P: TProjectInfo): TJsonObject;
var
  App: TAppInfo;
  Arr: TJsonArray;
  LObj: TJsonObject;
  Lanes: TLaneArray;
  I, J: Integer;
begin
  Result := TJsonObject.Create;
  Result.PutStr ('name',        P.Name);
  Result.PutStr ('title',       P.Title);
  Result.PutStr ('description', P.Description);
  Result.PutStr ('created',     P.Created);
  Result.PutStr ('updated',     P.Updated);
  Result.PutStr ('icon',        P.Icon);
  Result.PutBool('suite',       P.Suite);
  Result.PutBool('has_app',     P.HasApp);
  Result.PutBool('archived',    P.Archived);
  Result.PutInt ('tasks',        P.TaskCount);
  Result.PutInt ('open_tasks',   P.OpenTasks);
  Result.PutInt ('done_tasks',   P.DoneTasks);
  Result.PutInt ('blocked_tasks', P.BlockedTasks);
  Result.PutInt ('review_tasks', P.ReviewTasks);
  Result.PutBool('review',       P.Review);
  Arr := TJsonArray.Create;
  for I := 0 to High(P.Takers) do Arr.AddStr(P.Takers[I]);
  Result.PutArray('takers', Arr);
  { Lanes: who may write where on this board (Phase 5). }
  Lanes := ProjectLanes(P.Name);
  LObj := TJsonObject.Create;
  for I := 0 to High(Lanes) do
  begin
    Arr := TJsonArray.Create;
    for J := 0 to High(Lanes[I].Globs) do Arr.AddStr(Lanes[I].Globs[J]);
    LObj.PutArray(Lanes[I].Agent, Arr);
  end;
  Result.PutObject('lanes', LObj);
  Arr := TJsonArray.Create;
  for I := 0 to High(P.Reviewers) do Arr.AddStr(P.Reviewers[I]);
  Result.PutArray('reviewers', Arr);
  (* "Everything on this board is finished."

     Computed here rather than left to each client to derive, because
     both qualifiers are easy to get wrong and expensive to get wrong
     in the same way -- by telling someone work is done when it is not.

     A board with NO tasks is not finished, it is empty; a UI that
     marks both the same way tells you a brand-new project is done.

     And it is DONE tasks that decide it, not the absence of open ones.
     OpenTasks counts todo + active, so a board of nothing but BLOCKED
     tasks has zero open and is the furthest thing from finished --
     every one of them is waiting on somebody. Asking "are none open?"
     put a tick on exactly the projects most in need of attention.
     (Codex P2 on #593.) *)
  Result.PutBool('finished',
                 (P.TaskCount > 0) and (P.DoneTasks = P.TaskCount));
  { The desktop needs the app's kind and window size to open a window without
    a second round trip. }
  if P.HasApp and GetApp(P.Name, App) and App.Exists then
  begin
    Result.PutStr('app_kind', AppKindToStr(App.Kind));
    Result.PutInt('app_width', App.Width);
    Result.PutInt('app_height', App.Height);
    Result.PutBool('app_ready', App.EntryExists);
  end;
end;

(* Board is the project's tasks, for what is computed rather than stored:
   whether the task is READY and what it still waits on. Callers listing a
   board pass the list they already have; TaskJSON reads it for one. *)
function TaskJSONOn(const T: TTaskInfo; const Board: TTaskInfoArray): TJsonObject;
var
  Arr: TJsonArray;
  Waiting: TStringArray;
  I: Integer;
begin
  Result := TJsonObject.Create;
  Arr := TJsonArray.Create;
  for I := 0 to High(T.WaitsOn) do Arr.AddStr(T.WaitsOn[I]);
  Result.PutArray('waits_on', Arr);
  Waiting := TaskWaitingOn(T, Board);
  Arr := TJsonArray.Create;
  for I := 0 to High(Waiting) do Arr.AddStr(Waiting[I]);
  Result.PutArray('waiting_on', Arr);
  Result.PutBool('ready', Length(Waiting) = 0);
  Result.PutStr('lease_by', T.LeaseBy);
  Result.PutStr('lease_until', T.LeaseUntil);
  Result.PutStr('id',      T.Id);
  Result.PutStr('project', T.Project);
  Result.PutStr('title',   T.Title);
  Result.PutStr('status',  TaskStatusToStr(T.Status));
  Result.PutStr('notes',   T.Notes);
  Result.PutStr('assignee', T.Assignee);
  Result.PutStr('criteria', T.Criteria);
  Result.PutStr('started', T.Started);
  Result.PutStr('submitted_by',  T.SubmittedBy);
  Result.PutStr('submitted_at',  T.SubmittedAt);
  Result.PutStr('evidence',      T.Evidence);
  Result.PutStr('submitted_job', T.SubmittedJob);
  Result.PutStr('verdict',       T.Verdict);
  Result.PutStr('verdict_by',    T.VerdictBy);
  Result.PutStr('verdict_at',    T.VerdictAt);
  Result.PutStr('verdict_note',  T.VerdictNote);
  if T.FindingCause <> '' then
  begin
    Result.PutStr('finding_cause', T.FindingCause);
    Result.PutStr('found_by', T.FoundBy);
  end;
  Result.PutStr('created', T.Created);
  Result.PutStr('updated', T.Updated);
  Result.PutInt('jobs',    T.JobCount);
end;

function TaskJSON(const T: TTaskInfo): TJsonObject;
begin
  Result := TaskJSONOn(T, ListTasks(T.Project));
end;

function JobJSON(const J: TJobInfo): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr('id',         J.Id);
  Result.PutStr('project',    J.Project);
  Result.PutStr('task',       J.Task);
  Result.PutStr('status',     JobStatusToStr(J.Status));
  Result.PutStr('session_id', J.SessionId);
  Result.PutStr('started',    J.Started);
  Result.PutStr('ended',      J.Ended);
  Result.PutStr('summary',    J.Summary);
end;

function PageJSON(const P: TPageInfo): TJsonObject;
var
  Arr: TJsonArray;
  Item: TJsonObject;
  I: Integer;
begin
  Result := TJsonObject.Create;
  Result.PutStr('id',      P.Id);
  Result.PutStr('title',   P.Title);
  Result.PutStr('query',   P.Query);
  Result.PutStr('kind',    PageKindToStr(P.Kind));
  Result.PutStr('created', P.Created);
  Result.PutStr('url',     '/pages/' + P.Id + '/');
  Arr := TJsonArray.Create;
  for I := 0 to High(P.Sources) do
  begin
    Item := TJsonObject.Create;
    Item.PutStr('title', P.Sources[I].Title);
    Item.PutStr('url',   P.Sources[I].URL);
    Arr.AddObject(Item);
  end;
  Result.PutArray('sources', Arr);
  Result.PutInt('source_count', Length(P.Sources));
end;

{ --------------------------------------------------------------- routing -- }

function IsAppScopedPath(const Doc: string): Boolean;
var
  Segs: TStringList;
  Tail: string;
begin
  Result := False;
  if not HasPrefix(Doc, '/v1/apps/') then Exit;
  Segs := PathSegments(Doc);
  try
    { v1 / apps / <project> / (state|read|action|dirty|errors) [/ <key>] --
      the manifest route (3 segments) is deliberately NOT included: it
      carries the declared permissions and window geometry, which is
      desktop business. }
    if Segs.Count < 4 then Exit;
    Tail := LowerCase(Segs[3]);
    Result := (Tail = 'state') or (Tail = 'read') or (Tail = 'action') or
              (Tail = 'dirty') or (Tail = 'errors');
  finally
    Segs.Free;
  end;
end;

function IsKeyedAppPath(const Doc: string): Boolean;
var
  Segs: TStringList;
begin
  Result := False;
  if not HasPrefix(Doc, '/apps/') then Exit;
  Segs := PathSegments(Doc);
  try
    { apps / <project> / ~<key> [/ ...] }
    Result := (Segs.Count >= 3) and IsSafeName(Segs[1]) and
              AppFrameKeyMatches(Segs[1], Segs[2]);
  finally
    Segs.Free;
  end;
end;

function IsAppFrameRequest(const Method, Doc, Origin: string): Boolean;
begin
  Result := ((Method = 'GET') or (Method = 'HEAD')) and
            (Trim(Origin) = 'null') and IsKeyedAppPath(Doc);
end;

function IsDesktopPath(const Doc: string): Boolean;
begin
  Result := (Doc = '/v1/desktop/config')
         or (Doc = '/v1/desktop/state')
         or (Doc = '/v1/desktop/desktops')
         { the screen tools' answers and the ask-first switch }
         or (Copy(Doc, 1, 19) = '/v1/desktop/screen/')
         or (Doc = '/v1/desktop/screen-auto')
         { a client computer's answers to the screen_* tools }
         or (Copy(Doc, 1, 21) = '/v1/desktop/computer/')
         or (Doc = '/v1/suite')
         (* Needs you: what the operator decides -- an agent's question, a
            proven rule. DesktopRoute has answered these since they were
            added, but a path missing here never reaches it: the gateway
            replied 404 and the desktop's queue showed no decisions at all.
            Unit tests call DesktopRoute directly, which is how it hid. *)
         or (Doc = '/v1/needs-you')
         or (Doc = '/v1/decisions')
         or HasPrefix(Doc, '/v1/decisions/')
         or HasPrefix(Doc, '/v1/agents')
         or HasPrefix(Doc, '/v1/teams')
         or HasPrefix(Doc, '/v1/workspaces')
         or HasPrefix(Doc, '/v1/projects')
         or HasPrefix(Doc, '/v1/apps')
         or HasPrefix(Doc, '/v1/pages')
         or HasPrefix(Doc, '/apps/')
         or HasPrefix(Doc, '/pages/');
end;


{ ---- /v1/teams ---- }

(* Ready-made teams. Same actor story as /v1/agents: this surface is
   the OPERATOR's (and both desktop clients'), so it sits outside
   agent_tools_enabled -- but `team up` warns when the flags the TEAM
   itself needs are off, because a seeded team whose members cannot
   reach the board is a support ticket, not a feature. *)

function TeamJSONFor(const T: TTeamTemplate): TJsonObject;
var
  Arr: TJsonArray;
  Item: TJsonObject;
  S: TTeamState;
  I: Integer;
begin
  Result := TJsonObject.Create;
  Result.PutStr('name', T.Name);
  Result.PutStr('title', T.Title);
  Result.PutStr('description', T.Description);
  Result.PutInt('wake_minutes', T.WakeMinutes);
  Arr := TJsonArray.Create;
  for I := 0 to High(T.Agents) do
  begin
    Item := TJsonObject.Create;
    Item.PutStr('name', T.Agents[I].Name);
    Item.PutStr('title', T.Agents[I].Title);
    Item.PutStr('parent', T.Agents[I].Parent);
    Item.PutStr('model', T.Agents[I].Model);
    Arr.AddObject(Item);
  end;
  Result.PutArray('agents', Arr);
  if LoadTeamState(T.Name, S) then
  begin
    Result.PutBool('up', True);
    Result.PutBool('enabled', S.Enabled);
    Result.PutStr('project', S.Project);
  end
  else
    Result.PutBool('up', False);
end;

(* One team, as the Software Factory window shows it: who is on it and
   how each is doing, what waits on the operator, and one timeline -- what
   the operator told the lead, what the lead said back, and what happened
   on the board -- every entry with its time, oldest first, the last
   Limit of them.

   Three records, merged rather than invented: the lead's message record
   (what it was told), its reply record (what each finished turn said),
   and the project's activity log (what the board saw). None of them is
   new state; the factory is a way of reading the team. *)
{ The first line of a free-text field, capped -- a feed line, not the
  evidence itself. }
function FeedLine(const Text: string): string;
var
  P: Integer;
begin
  Result := Trim(Text);
  P := Pos(#10, Result);
  if P > 0 then Result := TrimRight(Copy(Result, 1, P - 1));
  if Length(Result) > 200 then Result := Copy(Result, 1, 197) + '...';
end;

function BoardEventText(Obj: TJsonObject): string;
var
  Ev, By, Tk: string;
begin
  Ev := Obj.GetStr('event', '');
  By := ActorLabel(Obj.GetStr('by', ''));
  Tk := Obj.GetStr('task', '');
  if Ev = 'create' then Result := By + ' created ' + Tk + ': ' + Obj.GetStr('title', '')
  else if Ev = 'assign' then
  begin
    if Obj.GetStr('to', '') = '' then Result := By + ' unassigned ' + Tk
    else Result := By + ' assigned ' + Tk + ' to ' + Obj.GetStr('to', '');
  end
  else if Ev = 'start' then Result := By + ' started ' + Tk
  else if Ev = 'reopen' then Result := By + ' reopened ' + Tk
  else if Ev = 'status' then
    Result := By + ' moved ' + Tk + ' from ' + Obj.GetStr('from', '') + ' to ' +
              Obj.GetStr('to', '')
  else if Ev = 'claim' then Result := By + ' took ' + Tk
  else if Ev = 'submit' then
    Result := By + ' submitted ' + Tk + ' for review: ' + FeedLine(Obj.GetStr('evidence', ''))
  else if Ev = 'submit-refused' then
    Result := Tk + ' was not taken for review: ' + FeedLine(Obj.GetStr('reason', ''))
  else if Ev = 'accept' then Result := By + ' accepted ' + Tk
  else if Ev = 'reject' then
    Result := By + ' rejected ' + Tk + ': ' + FeedLine(Obj.GetStr('reason', ''))
  else if Ev = 'criteria' then Result := By + ' set the checks on ' + Tk
  else if Ev = 'waits' then Result := Tk + ' waits on ' + Obj.GetStr('on', '')
  else if Ev = 'expire' then Result := Tk + '''s claim ran out -- back to todo'
  else if Ev = 'rule' then Result := 'a check for "' + Obj.GetStr('cause', '') + '" was installed'
  else if Ev = 'rule-declined' then Result := 'the operator declined a check for "' + Obj.GetStr('cause', '') + '"'
  else if Ev = 'rule-failed' then Result := 'a check for "' + Obj.GetStr('cause', '') + '" could not be installed'
  else Result := Trim(By + ' ' + Ev + ' ' + Tk);
end;

type
  TFeedItem = record
    At, Kind, Who, Task, Event, Text: string;
  end;
  TFeedItemArray = array of TFeedItem;

procedure AddFeed(var Items: TFeedItemArray; const At, Kind, Who, Task, Event, Text: string);
begin
  SetLength(Items, Length(Items) + 1);
  Items[High(Items)].At := At;
  Items[High(Items)].Kind := Kind;
  Items[High(Items)].Who := Who;
  Items[High(Items)].Task := Task;
  Items[High(Items)].Event := Event;
  Items[High(Items)].Text := Text;
end;

function TeamFeedJSON(const Name: string; Limit: Integer; out Err: string): string;
var
  S: TTeamState;
  T: TTeamTemplate;
  Root, Item, Obj: TJsonObject;
  Arr: TJsonArray;
  Items: TFeedItemArray;
  Leads: TStringArray;
  Msgs: TAgentMessageArray;
  Lines: TStringArray;
  Decs: TDecisionInfoArray;
  Info: TAgentInfo;
  Tmp: TFeedItem;
  I, J, N, Start: Integer;
  Ev: string;
begin
  Result := '';
  Err := '';
  if not LoadTeamState(Name, S) then
  begin
    Err := 'no team called "' + Name + '" is up';
    Exit;
  end;
  T := Default(TTeamTemplate);
  if FindTeamTemplate(S.Name, T) then Leads := TeamLeads(T)
  else SetLength(Leads, 0);
  if Limit <= 0 then Limit := 200;
  SetLength(Items, 0);

  (* Collected in the order that breaks a tie right -- stamps are to the
     second, and one turn's work lands in one: what the operator said
     starts it, the board moves during it, the lead's reply ends it. *)
  for I := 0 to High(Leads) do
  begin
    Msgs := AgentMessages(Leads[I], 0);
    for J := 0 to High(Msgs) do
      if Msgs[J].From = 'operator' then
        AddFeed(Items, Msgs[J].At, 'you', Leads[I], '', '', Msgs[J].Text);
  end;
  if S.Project <> '' then
  begin
    Lines := ReadActivity(S.Project, '', 0);
    for I := 0 to High(Lines) do
    begin
      try
        Obj := TJsonObject.Parse(Lines[I]);
      except
        Continue;
      end;
      if Obj = nil then Continue;
      try
        AddFeed(Items, Obj.GetStr('at', ''), 'board', ActorLabel(Obj.GetStr('by', '')),
                Obj.GetStr('task', ''), Obj.GetStr('event', ''), BoardEventText(Obj));
      finally
        Obj.Free;
      end;
    end;
  end;
  for I := 0 to High(Leads) do
  begin
    Msgs := AgentReplies(Leads[I], 0);
    for J := 0 to High(Msgs) do
    begin
      if Msgs[J].Delivered = 'failed' then Ev := 'failed' else Ev := '';
      AddFeed(Items, Msgs[J].At, 'lead', Leads[I], '', Ev, Msgs[J].Text);
    end;
  end;
  { Oldest first; a stable insertion sort -- equal stamps keep the order
    collected above. }
  for I := 1 to High(Items) do
  begin
    Tmp := Items[I];
    J := I - 1;
    while (J >= 0) and (Items[J].At > Tmp.At) do
    begin
      Items[J + 1] := Items[J];
      Dec(J);
    end;
    Items[J + 1] := Tmp;
  end;

  Root := TJsonObject.Create;
  try
    Root.PutStr('team', S.Name);
    if T.Title <> '' then Root.PutStr('title', T.Title)
    else Root.PutStr('title', S.Name);
    Root.PutStr('project', S.Project);
    Root.PutStr('goal', S.Goal);
    Root.PutBool('enabled', S.Enabled);
    Root.PutBool('auto_parked', S.AutoParked);
    Root.PutBool('paused', AgentsPaused);
    Arr := TJsonArray.Create;
    for I := 0 to High(Leads) do Arr.AddStr(Leads[I]);
    Root.PutArray('leads', Arr);
    Arr := TJsonArray.Create;
    for I := 0 to High(S.WakeWho) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('name', S.WakeWho[I]);
      if GetAgent(S.WakeWho[I], Info) then
      begin
        Item.PutStr('title', Info.Title);
        Item.PutStr('run_state', Info.RunState);
      end;
      Item.PutBool('busy', AgentIsBusy(S.WakeWho[I]));
      Item.PutInt('pending', AgentPending(S.WakeWho[I]));
      Arr.AddObject(Item);
    end;
    Root.PutArray('members', Arr);
    { What waits on the operator from this team: its open questions. }
    Arr := TJsonArray.Create;
    Decs := ListDecisions(True);
    for I := 0 to High(Decs) do
      if (S.Project <> '') and (Decs[I].Project = S.Project) then
      begin
        Item := TJsonObject.Create;
        Item.PutStr('id', Decs[I].Id);
        Item.PutStr('kind', Decs[I].Kind);
        Item.PutStr('asked_by', Decs[I].AskedBy);
        Item.PutStr('question', Decs[I].Question);
        Arr.AddObject(Item);
      end;
    Root.PutArray('asks', Arr);
    Arr := TJsonArray.Create;
    N := Length(Items);
    Start := 0;
    if N > Limit then Start := N - Limit;
    for I := Start to N - 1 do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('at', Items[I].At);
      Item.PutStr('kind', Items[I].Kind);
      Item.PutStr('who', Items[I].Who);
      if Items[I].Task <> '' then Item.PutStr('task', Items[I].Task);
      if Items[I].Event <> '' then Item.PutStr('event', Items[I].Event);
      Item.PutStr('text', Items[I].Text);
      Arr.AddObject(Item);
    end;
    Root.PutArray('feed', Arr);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function RouteTeams(const Method, Doc, Query, Body: string;
  out Resp: TDesktopResponse): Boolean;
var
  Root, Obj, Item: TJsonObject;
  Arr, Lead: TJsonArray;
  T: TTeamTemplate;
  S: TTeamState;
  States: TTeamStateArray;
  Created, Skipped, Leads: TStringArray;
  Tasks: TTaskInfoArray;
  Name_, Goal, Project, Err, Delivered, Kick: string;
  I, J, OpenN: Integer;
  Parked: Boolean;
begin
  Result := True;

  if (Method = 'GET') and (Doc = '/v1/teams') then
  begin
    Root := TJsonObject.Create;
    try
      Arr := TJsonArray.Create;
      for T in TeamTemplates do
      begin
        Item := TeamJSONFor(T);
        Arr.AddObject(Item);
      end;
      Root.PutArray('teams', Arr);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  if (Method = 'GET') and (Doc = '/v1/teams/status') then
  begin
    Root := TJsonObject.Create;
    try
      Arr := TJsonArray.Create;
      States := ListTeamStates;
      for I := 0 to High(States) do
      begin
        Item := TJsonObject.Create;
        Item.PutStr('name', States[I].Name);
        Item.PutStr('project', States[I].Project);
        Item.PutStr('goal', States[I].Goal);
        Item.PutBool('enabled', States[I].Enabled);
        Item.PutBool('auto_parked', States[I].AutoParked);
        { Who to talk to: the leads, by the template. }
        Lead := TJsonArray.Create;
        if FindTeamTemplate(States[I].Name, T) then
        begin
          Item.PutStr('title', T.Title);
          Leads := TeamLeads(T);
          for J := 0 to High(Leads) do Lead.AddStr(Leads[J]);
        end;
        Item.PutArray('leads', Lead);
        Item.PutInt('wake_minutes', States[I].WakeMinutes);
        Item.PutStr('last_tick', States[I].LastTick);
        if States[I].Project <> '' then
        begin
          Tasks := ListTasks(States[I].Project);
          OpenN := 0;
          for J := 0 to High(Tasks) do
            if Tasks[J].Status <> tsDone then Inc(OpenN);
          Item.PutInt('tasks', Length(Tasks));
          Item.PutInt('open_tasks', OpenN);
        end;
        Arr.AddObject(Item);
      end;
      Root.PutArray('teams', Arr);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  { GET /v1/teams/<name>/feed -- the Software Factory's view of a team. }
  if (Method = 'GET') and HasPrefix(Doc, '/v1/teams/') and
     (Length(Doc) > Length('/v1/teams//feed')) and
     (Copy(Doc, Length(Doc) - Length('/feed') + 1, MaxInt) = '/feed') then
  begin
    Name_ := Copy(Doc, Length('/v1/teams/') + 1,
                  Length(Doc) - Length('/v1/teams/') - Length('/feed'));
    Kick := TeamFeedJSON(Name_, StrToIntDef(QueryValue(Query, 'limit'), 0), Err);
    if Kick = '' then ReplyErr(Resp, 404, Err)
    else ReplyJSON(Resp, 200, Kick);
    Exit;
  end;

  if (Method = 'POST') and (Doc = '/v1/teams/up') then
  begin
    Obj := BodyObj(Body);
    try
      if Obj = nil then
      begin
        ReplyErr(Resp, 400, 'expected a JSON body with "template"');
        Exit;
      end;
      Name_   := Obj.GetStr('template', 'software-team');
      Goal    := Trim(Obj.GetStr('goal', ''));
      Project := Trim(Obj.GetStr('project', ''));
      Parked  := Obj.GetBool('parked', False);
    finally
      Obj.Free;
    end;

    if not FindTeamTemplate(Name_, T) then
    begin
      { Name them: the desktop's team_up reaches here with a name the
        model chose ("marketing"), and it cannot GET /v1/teams to look. }
      ReplyErr(Resp, 404, 'no team template called "' + Name_ +
               '" -- the templates are: ' + TeamTemplateNames);
      Exit;
    end;
    if (Project <> '') and not ProjectExists(Project) then
    begin
      ReplyErr(Resp, 404, 'no project called "' + Project + '"');
      Exit;
    end;
    if (Goal = '') and (Project = '') then
    begin
      ReplyErr(Resp, 400, 'point the team at work: pass "goal" (the team ' +
               'plans it) or "project" (the team works that board)');
      Exit;
    end;

    if not SeedTeam(T, Created, Skipped, Err) then
    begin
      ReplyErr(Resp, 400, Err);
      Exit;
    end;

    { Goal mode: the goal's project is created NOW, so the board exists
      before anyone runs and the kickoff can name it. }
    if Project = '' then
    begin
      { The goal SENTENCE is the description; a short title off the
        front of it is the name -- the same derivation the desktop's
        Ask path uses, so a team and a hand-built app name things
        alike instead of leaving a 60-character slug in every path. }
      Project := CreateProject(GoalToTitle(Goal), '',
                               'Team ' + T.Name + ': ' + Goal, Err);
      if Project = '' then
      begin
        ReplyErr(Resp, 500, 'seeded the agents but could not create the ' +
                 'goal project: ' + Err);
        Exit;
      end;
    end;

    { The team's rules on its board -- review, and who gives verdicts --
      whether the team made the project or was pointed at it. }
    if not BindTeamBoard(T, Project, Err) then
    begin
      ReplyErr(Resp, 500, 'could not set review on ' + Project + ': ' + Err);
      Exit;
    end;

    { Up again on the board it already works (a parked team resumed):
      the goal it was started on stays its goal. Read before the state is
      rebuilt below. }
    if (Goal = '') and LoadTeamState(T.Name, S) and (S.Project = Project) then
      Goal := S.Goal;

    { The state file is what the tick loop reads; parked = everything
      except the wake. }
    S := Default(TTeamState);
    S.Name        := T.Name;
    S.Project     := Project;
    S.Goal        := Goal;
    S.Enabled     := not Parked;
    S.WakeMinutes := T.WakeMinutes;
    S.WakeWho     := T.WakeWho;
    if Length(S.WakeWho) = 0 then S.WakeWho := TeamWakeList(T);
    if not SaveTeamState(S, Err) then
    begin
      ReplyErr(Resp, 500, Err);
      Exit;
    end;

    { Kickoff to every lead, then the first run -- something visibly
      happens within seconds of the command. }
    Kick := TeamKickoffText(T, Goal, Project);
    Leads := TeamLeads(T);
    for I := 0 to High(Leads) do
      AgentSend(Leads[I], 'operator', Kick, Delivered, Err);
    if (not Parked) and (not AgentsPaused) and Assigned(GAgentRunner) then
      for I := 0 to High(Leads) do
        if not GAgentRunner(Leads[I], '', Err) then
          LogInfo('team %s: lead %s not started (%s) -- the tick will ' +
                  'retry', [T.Name, Leads[I], Err]);


    Root := TJsonObject.Create;
    try
      Root.PutStr('team', T.Name);
      Root.PutStr('title', T.Title);
      Root.PutStr('project', Project);
      Root.PutBool('enabled', S.Enabled);
      Arr := TJsonArray.Create;
      for I := 0 to High(Leads) do Arr.AddStr(Leads[I]);
      Root.PutArray('leads', Arr);
      Arr := TJsonArray.Create;
      for I := 0 to High(Created) do Arr.AddStr(Created[I]);
      Root.PutArray('created', Arr);
      Arr := TJsonArray.Create;
      for I := 0 to High(Skipped) do Arr.AddStr(Skipped[I]);
      Root.PutArray('skipped', Arr);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  (* DELETE /v1/teams/<name> -- retire the team: its agents and its
     state go, the sessions and the project stay. *)
  if (Method = 'DELETE') and HasPrefix(Doc, '/v1/teams/') then
  begin
    Name_ := Copy(Doc, Length('/v1/teams/') + 1, MaxInt);
    if not RemoveTeam(Name_, Created, Err) then
    begin
      { Two different refusals, and a client that retries should be able
        to tell them apart: no such team is 404 and will never work,
        while a member mid-turn is 409 and works the moment the turn
        stops. Sending 404 for both told the caller to give up on a
        request that was only early. }
      if Pos('still working', Err) > 0 then ReplyErr(Resp, 409, Err)
                                       else ReplyErr(Resp, 404, Err);
      Exit;
    end;
    Root := TJsonObject.Create;
    try
      Root.PutStr('team', Name_);
      Arr := TJsonArray.Create;
      for I := 0 to High(Created) do Arr.AddStr(Created[I]);
      Root.PutArray('removed', Arr);
      Root.PutStr('note', 'conversations and the project were left alone');
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  if (Method = 'POST') and (Doc = '/v1/teams/down') then
  begin
    Obj := BodyObj(Body);
    try
      Name_ := '';
      if Obj <> nil then Name_ := Obj.GetStr('team', '');
    finally
      Obj.Free;
    end;
    if not LoadTeamState(Name_, S) then
    begin
      ReplyErr(Resp, 404, 'no team called "' + Name_ + '" is up');
      Exit;
    end;
    { Parking, not deleting: agents, conversations and the board all
      stay; only the clock stops. The operator's park: new work on the
      board does not undo it. }
    S.Enabled := False;
    S.AutoParked := False;
    if not SaveTeamState(S, Err) then
    begin
      ReplyErr(Resp, 500, Err);
      Exit;
    end;
    ReplyJSON(Resp, 200, '{ "team": "' + JsonEscape(S.Name) +
              '", "enabled": false }');
    Exit;
  end;

  ReplyErr(Resp, 404, 'no such teams route: ' + Method + ' ' + Doc);
end;

(* ---- the wake loop ---- *)

procedure TeamTickPass;
var
  States: TTeamStateArray;
  S: TTeamState;
  T: TTeamTemplate;
  Verdicts: TAgentVerdictArray;
  Wakes: TWakeReasonArray;
  Stalls: TStringArray;
  I, J: Integer;
  Cadence: Boolean;
  Err: string;
begin
  { The brake, checked once at the top: a paused system starts nothing,
    including the supervisor's restarts. }
  if AgentsPaused then Exit;
  States := ListTeamStates;
  for I := 0 to High(States) do
  begin
    S := States[I];
    (* Two clocks, deliberately. The cadence throttles "still working
       on the same task"; waiting MAIL skips it, because a colleague
       is blocked on the answer and nothing about the delay makes the
       answer better. *)
    Cadence := TeamTickDue(S);
    if not (Cadence or TeamHasWaitingMail(S)) then Continue;
    if not FindTeamTemplate(S.Name, T) then
    begin
      LogInfo('team %s: template gone -- parking', [S.Name]);
      S.Enabled := False;
      SaveTeamState(S, Err);
      Continue;
    end;

    { 1. Supervision, scoped to THIS TEAM's members. The operator's
        supervise button sweeps the whole roster; a team's tick must
        not, or a team existing at all restarts an unrelated personal
        agent -- and goes on restarting it every cadence. }
    Verdicts := TeamSupervise(S);
    for J := 0 to High(Verdicts) do
      if Verdicts[J].Action = 'restart' then
      begin
        NotifyParent(Verdicts[J].Name,
          'Supervisor restarted you: ' + Verdicts[J].Why);
        if Assigned(GAgentRunner) then
          GAgentRunner(Verdicts[J].Name, '', Err);
      end;

    { 2. Stalls go to the lead, not back to the stuck worker -- and a
        claim a dead run was holding is handed back first, so the lead
        hears "it is free" rather than "it is stuck". }
    Stalls := TeamExpireLeases(T, S);
    for J := 0 to High(Stalls) do
      LogInfo('team %s: lease expired %s', [S.Name, Stalls[J]]);
    (* Reports ride the cadence, never the mail. A stall report is itself
       mail, and mail makes the team due -- so a report sent on every due
       pass was sent again on the next one, and the next, for as long as
       the lead had not acted on it. *)
    if Cadence then
    begin
      Stalls := TeamStallMessages(T, S);
      for J := 0 to High(Stalls) do
        LogDebug('team %s: stall %s', [S.Name, Stalls[J]]);
    end;

    { 3. Wake agents that have a reason to run -- at most one run each
        per tick; the runner's own cap bounds the total. }
    Wakes := TeamWakeDecisions(S);
    for J := 0 to High(Wakes) do
      if Wakes[J].Wake and Assigned(GAgentRunner) then
      begin
        if GAgentRunner(Wakes[J].Agent, '', Err) then
          LogDebug('team %s: woke %s (%s)', [S.Name, Wakes[J].Agent, Wakes[J].Why])
        else
          LogDebug('team %s: could not wake %s: %s', [S.Name, Wakes[J].Agent, Err]);
      end;

    { 4. A board that stays done parks the team. Counted, like the
        cadence itself, on cadence passes only: a pass that mail brought
        forward is not a tick, and must not push the next one back. }
    if Cadence then
    begin
      if TeamBoardDone(S.Project) then
      begin
        Inc(S.DoneTicks);
        if S.DoneTicks >= 2 then
        begin
          LogInfo('team %s: board done for %d ticks -- parking', [S.Name, S.DoneTicks]);
          S.Enabled := False;
          S.AutoParked := True;   { new work on the board puts it back on }
        end;
      end
      else
        S.DoneTicks := 0;
      S.LastTick := NowIsoUtc;
      SaveTeamState(S, Err);
    end;
  end;
end;

{ ---- /v1/agents ---- }

(* The HTTP face of PasClaw.Agents. Same shape as the `agent` tool and
   deliberately so: an operator at a desktop, a script, and the model
   itself are all addressing the same roster, and a message that
   arrived over HTTP should be indistinguishable from one an agent
   sent -- both land in the same queue and the same record.

   Note this surface is NOT behind agent_tools_enabled. That flag
   answers "may the MODEL create colleagues and message them"; a person
   driving their own gateway is a different actor asking a different
   question, and gating the operator behind a switch meant for the
   agent would be the same category error the calendar's cron button
   documents. *)
function AgentJSONFor(const Info: TAgentInfo): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr('name',    Info.Name);
  Result.PutStr('title',   Info.Title);
  Result.PutStr('role',    Info.Role);
  if Info.Model  <> '' then Result.PutStr('model',  Info.Model);
  if Info.Parent <> '' then Result.PutStr('parent', Info.Parent);
  Result.PutStr('session', AgentSessionId(Info.Name));
  Result.PutStr('created', Info.Created);
  Result.PutStr('updated', Info.Updated);
  Result.PutBool('busy',    AgentIsBusy(Info.Name));
  Result.PutInt ('pending', AgentPending(Info.Name));
  { Run state: what the runner last wrote, plus how long ago -- the two
    numbers a roster (and a supervisor) actually reads. }
  Result.PutStr('run_state', Info.RunState);
  if Info.RunStart <> '' then Result.PutStr('run_start', Info.RunStart);
  if Info.RunEnd   <> '' then Result.PutStr('run_end',   Info.RunEnd);
  if Info.RunNote  <> '' then Result.PutStr('run_note',  Info.RunNote);
  Result.PutInt ('idle_minutes', AgentIdleMinutes(Info.Name));
end;

function DecisionJSON(const D: TDecisionInfo): TJsonObject;
var
  Arr: TJsonArray;
  P: TJsonObject;
  I: Integer;
begin
  Result := TJsonObject.Create;
  Result.PutStr('id', D.Id);
  Result.PutStr('kind', D.Kind);
  Result.PutStr('asked_by', D.AskedBy);
  Result.PutStr('question', D.Question);
  Arr := TJsonArray.Create;
  for I := 0 to High(D.Choices) do Arr.AddStr(D.Choices[I]);
  Result.PutArray('choices', Arr);
  Result.PutStr('project', D.Project);
  Result.PutStr('task', D.Task);
  Result.PutStr('status', D.Status);
  Result.PutStr('answer', D.Answer);
  Result.PutStr('answered_by', D.AnsweredBy);
  Result.PutStr('created', D.Created);
  Result.PutStr('answered_at', D.AnsweredAt);
  if D.Payload <> '' then
  begin
    P := TJsonObject.Parse(D.Payload);
    if P <> nil then Result.PutObject('payload', P);
  end;
end;

(* /v1/decisions -- the operator's queue (PasClaw.Decisions).

     GET  /v1/decisions[?open=1]          every decision, or the open ones
     GET  /v1/decisions/<id>
     POST /v1/decisions/<id>/answer        {"answer": "..."}

   The operator's surface, like /v1/agents: not behind agent_tools_enabled,
   and an answer here is recorded as the operator's. *)
function RouteDecisions(const Method, Doc, Query, Body: string;
  out Resp: TDesktopResponse): Boolean;
var
  Segs: TStringList;
  Root, Item, Obj: TJsonObject;
  Arr: TJsonArray;
  List: TDecisionInfoArray;
  D: TDecisionInfo;
  I: Integer;
  Err: string;
begin
  Result := True;
  Segs := PathSegments(Doc);
  try
    if (Segs.Count = 2) and (Method = 'GET') then
    begin
      List := ListDecisions(QueryValue(Query, 'open') = '1');
      Root := TJsonObject.Create;
      try
        Arr := TJsonArray.Create;
        for I := 0 to High(List) do
        begin
          Item := DecisionJSON(List[I]);
          Arr.AddObject(Item);
        end;
        Root.PutArray('decisions', Arr);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;
    if (Segs.Count >= 3) and not GetDecision(Segs[2], D) then
    begin
      ReplyErr(Resp, 404, 'no such decision');
      Exit;
    end;
    if (Segs.Count = 3) and (Method = 'GET') then
    begin
      Item := DecisionJSON(D);
      try
        ReplyJSON(Resp, 200, Item.ToJSON);
      finally
        Item.Free;
      end;
      Exit;
    end;
    if (Segs.Count = 4) and (LowerCase(Segs[3]) = 'answer') and (Method = 'POST') then
    begin
      Obj := BodyObj(Body);
      try
        if (Obj = nil) or (Trim(Obj.GetStr('answer', '')) = '') then
        begin
          ReplyErr(Resp, 400, 'expected {"answer": "..."}');
          Exit;
        end;
        if not AnswerDecision(D.Id, Obj.GetStr('answer', ''), 'operator', Err) then
        begin
          { Already answered, or not one of the choices: a conflict with
            the decision's state, not a malformed request. }
          ReplyErr(Resp, 409, Err);
          Exit;
        end;
      finally
        Obj.Free;
      end;
      { Through a copy of the id: D is the OUT parameter, and an out
        record is cleared before the call reads D.Id. }
      Err := D.Id;
      GetDecision(Err, D);
      Item := DecisionJSON(D);
      try
        ReplyJSON(Resp, 200, Item.ToJSON);
      finally
        Item.Free;
      end;
      Exit;
    end;
    ReplyErr(Resp, 404, 'no such decisions route');
  finally
    Segs.Free;
  end;
end;

(* GET /v1/needs-you -- everything on this workspace's boards waiting on
   a person: open decisions, and tasks in review that no agent can give
   the verdict on (TaskReviewers is empty -- a top-level agent's own
   work, say), so the verdict is yours. The gateway's pending permission
   asks are /v1/permissions; the desktop shows all three in one window. *)
function RouteNeedsYou(out Resp: TDesktopResponse): Boolean;
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  List: TDecisionInfoArray;
  Projects: TProjectInfoArray;
  Tasks: TTaskInfoArray;
  Live: TMCPServerStatusArray;
  SignIn: TMCPSignIn;
  I, J: Integer;
begin
  Result := True;
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;
    List := ListDecisions(True);
    for I := 0 to High(List) do
    begin
      Item := DecisionJSON(List[I]);
      Arr.AddObject(Item);
    end;
    Root.PutArray('decisions', Arr);
    Arr := TJsonArray.Create;
    Projects := ListProjects;
    for I := 0 to High(Projects) do
    begin
      if Projects[I].ReviewTasks = 0 then Continue;
      Tasks := ListTasks(Projects[I].Name);
      for J := 0 to High(Tasks) do
        if (Tasks[J].Status = tsReview) and
           (Length(TaskReviewers(Projects[I].Name, Tasks[J])) = 0) then
        begin
          Item := TaskJSONOn(Tasks[J], Tasks);
          Arr.AddObject(Item);
        end;
    end;
    Root.PutArray('reviews', Arr);
    (* MCP servers that are configured but wait for the person to sign in
       (OAuth): the desktops show them here with Sign in, which starts the
       sign-in (POST /v1/mcp/auth) and opens the server's login page. *)
    Arr := TJsonArray.Create;
    Live := MCPServerStatuses;
    for I := 0 to High(Live) do
      if Live[I].NeedsAuth then
      begin
        Item := TJsonObject.Create;
        Item.PutStr('name', Live[I].Name);
        SignIn := MCPSignInInfo(Live[I].Name);
        Item.PutStr('state', MCPSignInStateName(SignIn.State));
        if SignIn.Error <> '' then Item.PutStr('error', SignIn.Error);
        Arr.AddObject(Item);
      end;
    Root.PutArray('sign_ins', Arr);
    ReplyJSON(Resp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function RouteAgents(const Method, Doc, Body: string;
  out Resp: TDesktopResponse): Boolean;
var
  Root, Obj, Item: TJsonObject;
  Arr: TJsonArray;
  List: TAgentInfoArray;
  Msgs: TAgentMessageArray;
  Info: TAgentInfo;
  Verdicts: TAgentVerdictArray;
  Segs: TStringList;
  Name_, Err, Delivered, Tail: string;
  Told: TStringArray;
  I, Limit, Stall, Idle, Acted: Integer;
  Dry, Paused: Boolean;
begin
  Result := True;

  if (Method = 'GET') and (Doc = '/v1/agents') then
  begin
    Root := TJsonObject.Create;
    try
      Arr := TJsonArray.Create;
      List := ListAgents;
      for I := 0 to High(List) do
      begin
        Item := AgentJSONFor(List[I]);
        Arr.AddObject(Item);
      end;
      Root.PutArray('agents', Arr);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  if (Method = 'POST') and (Doc = '/v1/agents') then
  begin
    Obj := BodyObj(Body);
    try
      if Obj = nil then
      begin
        ReplyErr(Resp, 400, 'expected a JSON body with "name"');
        Exit;
      end;
      Info.Name   := Obj.GetStr('name', '');
      Info.Title  := Obj.GetStr('title', Info.Name);
      Info.Role   := Obj.GetStr('role', '');
      Info.Model  := Obj.GetStr('model', '');
      Info.Parent := Obj.GetStr('parent', '');
      Name_ := SaveAgent(Info, Err);
      if Name_ = '' then
      begin
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      if not GetAgent(Name_, Info) then
      begin
        ReplyErr(Resp, 500, 'wrote ' + Name_ + ' but cannot read it back');
        Exit;
      end;
      Root := AgentJSONFor(Info);
      try
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      Obj.Free;
    end;
    Exit;
  end;

  (* GET/POST /v1/agents/pause -- the operator's brake.

     Pausing starts no new turns anywhere: the team tick, the run
     route and `team up` all check it. Work already in flight is NOT
     killed -- the tool loop has no cancellation hook, and a turn
     killed between a file write and the board update leaves exactly
     the half-finished state someone hitting stop wants to avoid.
     Every busy agent is instead SENT the wind-down instruction, which
     it reads between tool calls. The reply says who was told, so the
     answer is "these three were asked to stop", not a claim that
     everything halted at once. *)
  if (Method = 'GET') and (Doc = '/v1/agents/pause') then
  begin
    Root := TJsonObject.Create;
    try
      Root.PutBool('paused', AgentsPaused);
      Root.PutStr('note', AgentsPausedNote);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  if (Method = 'POST') and (Doc = '/v1/agents/pause') then
  begin
    Obj := BodyObj(Body);
    try
      Paused := True;
      Tail := '';
      if Obj <> nil then
      begin
        Paused := Obj.GetBool('paused', True);
        Tail   := Obj.GetStr('note', '');
      end;
    finally
      Obj.Free;
    end;
    if not SetAgentsPaused(Paused, Tail, Told, Err) then
    begin
      ReplyErr(Resp, 500, Err);
      Exit;
    end;
    Root := TJsonObject.Create;
    try
      Root.PutBool('paused', Paused);
      Arr := TJsonArray.Create;
      for I := 0 to High(Told) do Arr.AddStr(Told[I]);
      Root.PutArray('told_to_wind_down', Arr);
      if Paused then
        Root.PutStr('note', 'no new turns will start, and turns already ' +
                    'running stop at their next safe point -- between ' +
                    'tool calls, never mid-write. Whoever was working is ' +
                    'listed in told_to_wind_down.')
      else
        Root.PutStr('note', 'resumed');
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  (* POST /v1/agents/supervise -- one supervision pass, on demand.

     Phase 4 as a ROUTE rather than only a timer, for two reasons: it is
     how the sweep is tested without waiting out an interval, and it is
     how one agent supervises another (a lead's turn can call it) rather
     than supervision being a privilege only the process has.

     `dry` reports the verdicts and starts nothing -- the same list the
     acting pass works from, which is what makes "what would you do"
     answerable without doing it. *)
  if (Method = 'POST') and (Doc = '/v1/agents/supervise') then
  begin
    Obj := BodyObj(Body);
    try
      Stall := 0; Idle := 0; Dry := False;
      if Obj <> nil then
      begin
        Stall := Integer(Obj.GetInt('stall_minutes', 0));
        Idle  := Integer(Obj.GetInt('idle_minutes', 0));
        Dry   := Obj.GetBool('dry', False);
      end;
    finally
      Obj.Free;
    end;
    (* Paused means paused here too. This route restarts agents, and
       restarting is starting a turn -- the run route and the team tick
       both refuse while the brake is on, and a sweep that started
       twelve turns anyway would make a liar of every one of them. The
       cancel hook would stop those turns at their first boundary, but
       only after each had been created, published a run state and
       persisted a cancelled transcript: noise that reads like the
       system ignoring the operator. (Codex P2 on #591.)

       Reporting is not acting, so a dry pass still answers -- "what
       would you do when I resume" is a fair question to ask of a
       stopped system. *)
    if AgentsPaused and (not Dry) then
    begin
      ReplyJSON(Resp, 409,
        '{"error":"the agent system is paused -- nothing will be ' +
        'restarted. POST /v1/agents/pause {\"paused\":false} to resume, ' +
        'or pass {\"dry\":true} to see the verdicts without acting"}');
      Exit;
    end;
    Verdicts := SuperviseAgents(Stall, Idle);
    Root := TJsonObject.Create;
    try
      Arr := TJsonArray.Create;
      Acted := 0;
      for I := 0 to High(Verdicts) do
      begin
        Item := TJsonObject.Create;
        Item.PutStr('name',    Verdicts[I].Name);
        Item.PutStr('state',   Verdicts[I].State);
        Item.PutInt('minutes', Verdicts[I].Minutes);
        Item.PutStr('action',  Verdicts[I].Action);
        Item.PutStr('why',     Verdicts[I].Why);
        if (not Dry) and (Verdicts[I].Action = 'restart') then
        begin
          (* Tell the parent BEFORE restarting. A restart that works is
             still news -- the whole point of two leads watching each
             other is that the other one knows -- and a restart that
             fails to start would otherwise be silent. *)
          NotifyParent(Verdicts[I].Name,
            'Supervisor restarted you: ' + Verdicts[I].Why);
          if Assigned(GAgentRunner) and
             GAgentRunner(Verdicts[I].Name, '', Err) then
          begin
            Item.PutBool('restarted', True);
            Inc(Acted);
          end
          else
          begin
            Item.PutBool('restarted', False);
            if Err <> '' then Item.PutStr('error', Err)
            else Item.PutStr('error', 'no agent runner attached');
          end;
        end;
        Arr.AddObject(Item);
      end;
      Root.PutArray('verdicts', Arr);
      Root.PutInt('restarted', Acted);
      Root.PutBool('dry', Dry);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  { /v1/agents/<name>[/send|/messages]. PathSegments, not a raw split:
    it drops the empty leading segment and URL-decodes, which is what
    every other route here expects of its indices. }
  Segs := PathSegments(Doc);
  try
    if Segs.Count < 3 then
    begin
      ReplyErr(Resp, 404, 'no such route');
      Exit;
    end;
    Name_ := Segs[2];
    Tail := '';
    if Segs.Count >= 4 then Tail := LowerCase(Segs[3]);
  finally
    Segs.Free;
  end;

  if not GetAgent(Name_, Info) then
  begin
    ReplyErr(Resp, 404, 'no such agent: ' + Name_);
    Exit;
  end;

  if (Method = 'POST') and (Tail = 'send') then
  begin
    Obj := BodyObj(Body);
    try
      if Obj = nil then
      begin
        ReplyErr(Resp, 400, 'expected a JSON body with "text"');
        Exit;
      end;
      if not AgentSend(Info.Name, Obj.GetStr('from', 'operator'),
                       Obj.GetStr('text', ''), Delivered, Err) then
      begin
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      { The operator writing to a member of a team its finished board
        parked is new work for that team -- the factory's composer is
        exactly this call. A team the operator parked stays parked. }
      if Obj.GetStr('from', 'operator') = 'operator' then
        ResumeTeamsOf(Info.Name);
      Root := TJsonObject.Create;
      try
        Root.PutStr('to', Info.Name);
        Root.PutStr('delivered', Delivered);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      Obj.Free;
    end;
    Exit;
  end;

  (* POST /v1/agents/<name>/run -- give the agent the floor.

     Phase 2 delivered messages; this is what makes one ACT on them. The
     body's "prompt" is optional and usually absent: an agent woken with
     nothing to say is told to check its messages and carry on, and the
     messages themselves arrive through the steering queue like any
     other -- one delivery path, so a woken agent cannot be shown the
     same instruction twice. *)
  if (Method = 'POST') and (Tail = 'run') then
  begin
    if AgentsPaused then
    begin
      ReplyErr(Resp, 409, 'the agent system is paused -- POST ' +
               '/v1/agents/pause {"paused":false} to resume');
      Exit;
    end;
    if not Assigned(GAgentRunner) then
    begin
      ReplyErr(Resp, 503,
        'this gateway has no agent attached, so it cannot run agents');
      Exit;
    end;
    Obj := BodyObj(Body);
    try
      Name_ := '';
      if Obj <> nil then Name_ := Obj.GetStr('prompt', '');
    finally
      Obj.Free;
    end;
    if not GAgentRunner(Info.Name, Name_, Err) then
    begin
      { 409, not 400: "already running" and "too many in flight" are
        states that pass on their own, and a caller that can distinguish
        them from a bad request can retry rather than give up. }
      ReplyErr(Resp, 409, Err);
      Exit;
    end;
    Root := TJsonObject.Create;
    try
      Root.PutStr('agent', Info.Name);
      Root.PutStr('started', 'true');
      Root.PutStr('session', AgentSessionId(Info.Name));
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  if (Method = 'GET') and (Tail = 'messages') then
  begin
    Limit := 50;
    Msgs := AgentMessages(Info.Name, Limit);
    Root := TJsonObject.Create;
    try
      Arr := TJsonArray.Create;
      for I := 0 to High(Msgs) do
      begin
        Item := TJsonObject.Create;
        Item.PutStr('at',        Msgs[I].At);
        Item.PutStr('from',      Msgs[I].From);
        Item.PutStr('text',      Msgs[I].Text);
        Item.PutStr('delivered', Msgs[I].Delivered);
        Arr.AddObject(Item);
      end;
      Root.PutArray('messages', Arr);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  if (Method = 'GET') and (Tail = '') then
  begin
    Root := AgentJSONFor(Info);
    try
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  if (Method = 'DELETE') and (Tail = '') then
  begin
    if not DeleteAgent(Info.Name, Err) then
    begin
      ReplyErr(Resp, 400, Err);
      Exit;
    end;
    ReplyOK(Resp);
    Exit;
  end;

  ReplyErr(Resp, 405, 'method not allowed');
end;

{ ---- /v1/workspaces ---- }

function RouteWorkspaces(const Method, Doc, Body: string;
  out Resp: TDesktopResponse): Boolean;
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  List: TWorkspaceInfoArray;
  I: Integer;
  Obj: TJsonObject;
  Name_, Err: string;
  Ok: Boolean;
begin
  Result := True;

  if (Method = 'GET') and (Doc = '/v1/workspaces') then
  begin
    Root := TJsonObject.Create;
    try
      Arr := TJsonArray.Create;
      List := ListWorkspaces;
      for I := 0 to High(List) do
      begin
        Item := WorkspaceJSON(List[I]);
        Arr.AddObject(Item);
      end;
      Root.PutArray('workspaces', Arr);
      Root.PutStr('active', ActiveWorkspaceName);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  if (Method = 'POST') and (Doc = '/v1/workspaces') then
  begin
    Obj := BodyObj(Body);
    try
      Name_ := '';
      if Obj <> nil then Name_ := Obj.GetStr('label', '');
      Name_ := CreateWorkspace(Name_);
      Root := TJsonObject.Create;
      try
        Root.PutStr('name', Name_);
        Root.PutStr('label', WorkspaceLabel(Name_));
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      Obj.Free;
    end;
    Exit;
  end;

  if (Method = 'POST') and (Doc = '/v1/workspaces/activate') then
  begin
    Obj := BodyObj(Body);
    try
      if Obj = nil then
      begin
        ReplyErr(Resp, 400, 'expected a JSON body with "name"');
        Exit;
      end;
      Name_ := Obj.GetStr('name', '');
      (* Not while a conversation runs. A chat turn is not pinned to a
         workspace: its memory writes, its file tools and the transcript
         saved at its end all go through the ACTIVE one, so a switch under
         it splits the turn across two worlds. Board jobs, standing agents
         (teams) and cron pin their own and carry on. Refused rather than
         waited for, as a restore is -- the turn may take minutes -- and
         409 so a client can tell "later" from "never". New turns wait
         out the switch itself, which is a config write. *)
      if not TryHoldWorkspaceSwitch then
      begin
        ReplyJSON(Resp, 409, '{"error":"a conversation is running; switch ' +
          'workspaces when it has finished","busy":"turn"}');
        Exit;
      end;
      try
        Ok := SetActiveWorkspace(Name_, Err);
      finally
        ReleaseWorkspaceSwitch;
      end;
      if not Ok then
      begin
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      Root := TJsonObject.Create;
      try
        Root.PutStr('active', ActiveWorkspaceName);
        { A non-fatal warning (the env var outranks config) still needs to
          reach the user, or the switch looks like it silently failed. }
        if Err <> '' then Root.PutStr('warning', Err);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      Obj.Free;
    end;
    Exit;
  end;

  Result := False;
end;

{ ---- /v1/projects... ---- }

function RouteProjectCollection(const Method, Doc, Query, Body: string;
  out Resp: TDesktopResponse): Boolean;
var
  Root: TJsonObject;
  Arr, Names: TJsonArray;
  Item: TJsonObject;
  List: TProjectInfoArray;
  I, NArchived: Integer;
  IncArchived: Boolean;
  Obj: TJsonObject;
  Slug, Err: string;
begin
  Result := True;

  if (Method = 'GET') and (Doc = '/v1/projects') then
  begin
    (* Archived projects are OUT by default.

       Default-exclude rather than default-include with a filter,
       because the list is what the dock paints and a dock that shows
       everything forever is the problem being fixed. Anything that
       genuinely wants the lot -- the archive view, an export, an agent
       looking for prior work -- asks for it. `archived` counts them
       either way, so a UI can offer "Show archived (3)" without a
       second request. *)
    IncArchived := QueryValue(Query, 'archived') = '1';
    Root := TJsonObject.Create;
    try
      Arr := TJsonArray.Create;
      List := ListProjects;
      NArchived := 0;
      for I := 0 to High(List) do
      begin
        if List[I].Archived then Inc(NArchived);
        if List[I].Archived and not IncArchived then Continue;
        Item := ProjectJSON(List[I]);
        Arr.AddObject(Item);
      end;
      Root.PutArray('projects', Arr);
      Root.PutInt('archived', NArchived);
      (* Every project's NAME, archived ones included.

         Filtering the list gave clients a new way to be wrong: code
         that answers "does this project exist?" by looking in the list
         it was handed would start saying no about a project that is
         merely filed away. The desktop's edit_app guard is exactly
         that shape. Names are cheap; a client that needs existence can
         have it without a second request or a wrong answer. *)
      Names := TJsonArray.Create;
      for I := 0 to High(List) do Names.AddStr(List[I].Name);
      Root.PutArray('names', Names);
      Root.PutStr('workspace', ActiveWorkspaceName);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  if (Method = 'POST') and (Doc = '/v1/projects') then
  begin
    Obj := BodyObj(Body);
    try
      if Obj = nil then
      begin
        ReplyErr(Resp, 400, 'expected a JSON body with "title"');
        Exit;
      end;
      Slug := CreateProject(Obj.GetStr('title', ''), Obj.GetStr('name', ''),
                            Obj.GetStr('description', ''), Err);
      if Slug = '' then
      begin
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      Root := TJsonObject.Create;
      try
        Root.PutStr('name', Slug);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      Obj.Free;
    end;
    Exit;
  end;

  if (Method = 'POST') and (Doc = '/v1/projects/import') then
  begin
    Obj := BodyObj(Body);
    try
      if Obj = nil then
      begin
        ReplyErr(Resp, 400, 'expected a JSON body with "blueprint"');
        Exit;
      end;
      { The blueprint may arrive as an object or as a JSON string holding
        one -- both are natural for a client pasting an export. }
      Slug := Obj.GetStr('blueprint', '');
      if Slug = '' then
      begin
        ReplyErr(Resp, 400, 'body needs a "blueprint" string');
        Exit;
      end;
      Slug := ImportBlueprint(Slug, Obj.GetStr('name', ''), Err);
      if Slug = '' then
      begin
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      Root := TJsonObject.Create;
      try
        Root.PutStr('name', Slug);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      Obj.Free;
    end;
    Exit;
  end;

  Result := False;
end;

function RouteJobs(const Method, Project, TaskId: string; Segs: TStringList;
  const Body: string; out Resp: TDesktopResponse): Boolean;
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  List: TJobInfoArray;
  I: Integer;
  Obj: TJsonObject;
  JobId, Err, Status, Summary, Session: string;
  Info: TJobInfo;
begin
  Result := True;

  { /v1/projects/<p>/tasks/<t>/jobs -- segments:
      0:v1 1:projects 2:<project> 3:tasks 4:<taskid> 5:jobs 6:<jobid> 7:log }
  if Segs.Count = 6 then
  begin
    if Method = 'GET' then
    begin
      Root := TJsonObject.Create;
      try
        Arr := TJsonArray.Create;
        List := ListJobs(Project, TaskId);
        for I := 0 to High(List) do
        begin
          Item := JobJSON(List[I]);
          Arr.AddObject(Item);
        end;
        Root.PutArray('jobs', Arr);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;
    if Method = 'POST' then
    begin
      Obj := BodyObj(Body);
      try
        if Obj <> nil then Session := Obj.GetStr('session_id', '') else Session := '';
        JobId := CreateJob(Project, TaskId, Session, Err);
        if JobId = '' then
        begin
          ReplyErr(Resp, 400, Err);
          Exit;
        end;
        Root := TJsonObject.Create;
        try
          Root.PutStr('id', JobId);
          ReplyJSON(Resp, 200, Root.ToJSON);
        finally
          Root.Free;
        end;
      finally
        Obj.Free;
      end;
      Exit;
    end;
    ReplyErr(Resp, 405, 'method not allowed');
    Exit;
  end;

  { /v1/projects/<p>/tasks/<t>/jobs/<j>[/log] }
  if Segs.Count >= 7 then
  begin
    JobId := Segs[6];
    if (Segs.Count = 8) and (LowerCase(Segs[7]) = 'log') and (Method = 'GET') then
    begin
      Root := TJsonObject.Create;
      try
        Root.PutStr('log', ReadJobLog(Project, TaskId, JobId));
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;
    if Segs.Count <> 7 then
    begin
      ReplyErr(Resp, 404, 'no such route');
      Exit;
    end;
    if Method = 'GET' then
    begin
      if not GetJob(Project, TaskId, JobId, Info) then
      begin
        ReplyErr(Resp, 404, 'no such job');
        Exit;
      end;
      Item := JobJSON(Info);
      try
        ReplyJSON(Resp, 200, Item.ToJSON);
      finally
        Item.Free;
      end;
      Exit;
    end;
    if Method = 'PATCH' then
    begin
      Obj := BodyObj(Body);
      try
        Status := ''; Summary := '-';
        if Obj <> nil then
        begin
          Status := Obj.GetStr('status', '');
          if Obj.Has('summary') then Summary := Obj.GetStr('summary', '');
        end;
        if not UpdateJob(Project, TaskId, JobId, Status, Summary, '-', Err) then
        begin
          ReplyErr(Resp, 400, Err);
          Exit;
        end;
        ReplyOK(Resp);
      finally
        Obj.Free;
      end;
      Exit;
    end;
    ReplyErr(Resp, 405, 'method not allowed');
    Exit;
  end;

  Result := False;
end;

{ A JSON array of strings under Key, as an array; empty when absent. }
function BodyIds(Obj: TJsonObject; const Key: string): TStringArray;
var
  Arr: TJsonArray;
  I: Integer;
begin
  SetLength(Result, 0);
  Arr := Obj.ChildArray(Key);
  if Arr = nil then Exit;
  try
    SetLength(Result, Arr.Count);
    for I := 0 to Arr.Count - 1 do Result[I] := Arr.ItemStr(I);
  finally
    Arr.Free;
  end;
end;

function RouteTasks(const Method, Project: string; Segs: TStringList;
  const Body: string; out Resp: TDesktopResponse): Boolean;
var
  Root: TJsonObject;
  Arr: TJsonArray;
  Item: TJsonObject;
  List: TTaskInfoArray;
  I: Integer;
  Obj: TJsonObject;
  TaskId, Err, Title, Notes, Status, Assignee, JobId, Prompt, Criteria,
    Verdict: string;
  Info: TTaskInfo;
  NoReviewers: TStringArray;
begin
  Result := True;

  { /v1/projects/<p>/tasks }
  if Segs.Count = 4 then
  begin
    if Method = 'GET' then
    begin
      Root := TJsonObject.Create;
      try
        Arr := TJsonArray.Create;
        List := ListTasks(Project);
        for I := 0 to High(List) do
        begin
          Item := TaskJSONOn(List[I], List);
          Arr.AddObject(Item);
        end;
        Root.PutArray('tasks', Arr);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;
    if Method = 'POST' then
    begin
      Obj := BodyObj(Body);
      try
        if Obj = nil then
        begin
          ReplyErr(Resp, 400, 'expected a JSON body with "title"');
          Exit;
        end;
        { "cause" files it as a finding, the same as the task tool's. }
        TaskId := CreateTask(Project, Obj.GetStr('title', ''),
                             Obj.GetStr('notes', ''), Err,
                             Obj.GetStr('criteria', ''), ActorOperator,
                             Obj.GetStr('cause', ''));
        if TaskId = '' then
        begin
          ReplyErr(Resp, 400, Err);
          Exit;
        end;
        if Obj.Has('waits_on') and
           not SetTaskWaitsOn(Project, TaskId, BodyIds(Obj, 'waits_on'),
                              ActorOperator, Err) then
        begin
          { The task exists; the edge did not take. Say both. }
          ReplyErr(Resp, 400, 'created ' + TaskId + ', but its waits_on was ' +
                   'refused: ' + Err);
          Exit;
        end;
        { After the edge, so an owner is told "it is yours" only when it can
          start (NotifyAssignee reads waits_on). }
        Assignee := Trim(Obj.GetStr('assignee', ''));
        if (Assignee <> '') and
           not UpdateTask(Project, TaskId, '', '-', '', Err, Assignee, '-',
                          ActorOperator) then
        begin
          ReplyErr(Resp, 400, 'created ' + TaskId + ', but its assignee was ' +
                   'refused: ' + Err);
          Exit;
        end;
        (* A task the operator adds is work for the team on this board --
           now, not at the next stall report. Except the desktop's own
           checklist mirror: those are the chat agent's steps, already being
           done, and handing them to a team would do them twice. *)
        if Obj.GetStr('source', '') <> 'checklist' then
          AnnounceNewTask(Project, TaskId, ActorOperator);
        Root := TJsonObject.Create;
        try
          Root.PutStr('id', TaskId);
          ReplyJSON(Resp, 200, Root.ToJSON);
        finally
          Root.Free;
        end;
      finally
        Obj.Free;
      end;
      Exit;
    end;
    ReplyErr(Resp, 405, 'method not allowed');
    Exit;
  end;

  TaskId := Segs[4];

  { /v1/projects/<p>/tasks/<t>/jobs... }
  if (Segs.Count >= 6) and (LowerCase(Segs[5]) = 'jobs') then
  begin
    Result := RouteJobs(Method, Project, TaskId, Segs, Body, Resp);
    Exit;
  end;

  (* /v1/projects/<p>/tasks/<t>/verdict -- the operator's verdict on a
     submitted task: {"verdict":"accept"|"reject","reason":"..."}.

     The same store call the task tool makes, as the operator: no
     reviewer list to satisfy and the submitter rule does not bind a
     person. A reject still needs its reason -- the builder reads it --
     and a task not in review is still refused, so a click on a stale
     board says what happened instead of reopening finished work. *)
  if (Segs.Count = 6) and (LowerCase(Segs[5]) = 'verdict') and (Method = 'POST') then
  begin
    Obj := BodyObj(Body);
    try
      if Obj = nil then
      begin
        ReplyErr(Resp, 400, 'expected {"verdict":"accept"} or ' +
                 '{"verdict":"reject","reason":"..."}');
        Exit;
      end;
      Verdict := LowerCase(Trim(Obj.GetStr('verdict', '')));
      if (Verdict <> 'accept') and (Verdict <> 'reject') then
      begin
        ReplyErr(Resp, 400, 'verdict must be "accept" or "reject"');
        Exit;
      end;
      { A malformed request is 400; everything the store refuses after
        this is about the task's state, and is 409. }
      if (Verdict = 'reject') and
         (Trim(Obj.GetStr('reason', Obj.GetStr('note', ''))) = '') then
      begin
        ReplyErr(Resp, 400, 'a reject needs a "reason" the builder can act on');
        Exit;
      end;
      SetLength(NoReviewers, 0);
      if not VerdictTask(Project, TaskId, ActorOperator, Verdict = 'accept',
                         Obj.GetStr('reason', Obj.GetStr('note', '')),
                         NoReviewers, Err, Obj.GetStr('cause', '')) then
      begin
        ReplyErr(Resp, 409, Err);
        Exit;
      end;
    finally
      Obj.Free;
    end;
    if not GetTask(Project, TaskId, Info) then
    begin
      ReplyErr(Resp, 404, 'no such task');
      Exit;
    end;
    Item := TaskJSON(Info);
    try
      ReplyJSON(Resp, 200, Item.ToJSON);
    finally
      Item.Free;
    end;
    Exit;
  end;

  { /v1/projects/<p>/tasks/<t>/run -- start an agent turn on this task. }
  if (Segs.Count = 6) and (LowerCase(Segs[5]) = 'run') and (Method = 'POST') then
  begin
    if not Assigned(GJobRunner) then
    begin
      ReplyErr(Resp, 503,
        'this gateway has no agent attached, so it cannot run jobs');
      Exit;
    end;
    Obj := BodyObj(Body);
    try
      Prompt := '';
      if Obj <> nil then Prompt := Obj.GetStr('prompt', '');
    finally
      Obj.Free;
    end;
    if not GJobRunner(Project, TaskId, Prompt, JobId, Err) then
    begin
      ReplyErr(Resp, 400, Err);
      Exit;
    end;
    Root := TJsonObject.Create;
    try
      Root.PutStr('job', JobId);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;

  { /v1/projects/<p>/tasks/<t> }
  if Segs.Count = 5 then
  begin
    if Method = 'GET' then
    begin
      if not GetTask(Project, TaskId, Info) then
      begin
        ReplyErr(Resp, 404, 'no such task');
        Exit;
      end;
      Item := TaskJSON(Info);
      try
        ReplyJSON(Resp, 200, Item.ToJSON);
      finally
        Item.Free;
      end;
      Exit;
    end;
    if Method = 'PATCH' then
    begin
      Obj := BodyObj(Body);
      try
        Title := ''; Notes := '-'; Status := ''; Assignee := '-'; Criteria := '-';
        if Obj <> nil then
        begin
          Title  := Obj.GetStr('title', '');
          Status := Obj.GetStr('status', '');
          if Obj.Has('notes') then Notes := Obj.GetStr('notes', '');
          { Same two-sentinel contract as notes: absent = leave alone,
            "" = explicitly unassign. }
          if Obj.Has('assignee') then Assignee := Obj.GetStr('assignee', '');
          if Obj.Has('criteria') then Criteria := Obj.GetStr('criteria', '');
        end;
        { The dependency edge first, so a refused cycle leaves the rest of
          the edit unapplied. }
        if (Obj <> nil) and Obj.Has('waits_on') and
           not SetTaskWaitsOn(Project, TaskId, BodyIds(Obj, 'waits_on'),
                              ActorOperator, Err) then
        begin
          ReplyErr(Resp, 400, Err);
          Exit;
        end;
        (* As the OPERATOR. This route is a person at the desktop (or a
           script of theirs): the authority review exists for, so a task
           in review can be closed or sent back from here and frozen
           criteria can be edited -- recorded in the activity log as
           theirs, which is what makes the override visible. *)
        if not UpdateTask(Project, TaskId, Title, Notes, Status, Err, Assignee,
                          Criteria, ActorOperator) then
        begin
          ReplyErr(Resp, 400, Err);
          Exit;
        end;
        ReplyOK(Resp);
      finally
        Obj.Free;
      end;
      Exit;
    end;
    ReplyErr(Resp, 405, 'method not allowed');
    Exit;
  end;

  ReplyErr(Resp, 404, 'no such route');
end;

function RouteProjectItem(const Method, Doc, Query, Body: string;
  out Resp: TDesktopResponse): Boolean;
var
  Segs: TStringList;
  Project, Err, StopErr, Blueprint: string;
  Info: TProjectInfo;
  Item, Obj, Root: TJsonObject;
  Lines, Revs: TStringArray;
  Arr, RevArr: TJsonArray;
  I: Integer;
begin
  Result := True;
  Segs := PathSegments(Doc);
  try
    { segments: v1 / projects / <name> / ... }
    if Segs.Count < 3 then
    begin
      Result := False;
      Exit;
    end;
    Project := Segs[2];

    { A name that isn't a safe slug can never match anything on disk; say so
      as a 404 rather than letting it reach a path join. }
    if not IsSafeName(Project) then
    begin
      ReplyErr(Resp, 404, 'no such project');
      Exit;
    end;

    (* POST /v1/projects/<name>/archive {"archived":true|false}

       Its own route rather than a field on the PATCH, because it is
       its own gesture: the PATCH is "edit this project" and this is
       "put it away". A client that files something by accident should
       be able to see one call to undo, and an agent reading the route
       list should not have to infer that a metadata edit can make a
       project disappear from the dock. *)
    if (Segs.Count = 4) and (LowerCase(Segs[3]) = 'archive')
       and (Method = 'POST') then
    begin
      if not ProjectExists(Project) then
      begin
        ReplyErr(Resp, 404, 'no such project');
        Exit;
      end;
      (* An empty body means "archive this" -- the common call. A body
         that was SENT and could not be parsed means nothing at all,
         and must not be read as the default.

         BodyObj answers nil for both, so the two have to be told apart
         before it is called. Without that, `{` archived the project
         and returned 200: a truncated request quietly mutating state
         while every other project route would have answered 400.
         (Codex P2 on #593.) *)
      if Trim(Body) <> '' then
      begin
        Obj := BodyObj(Body);
        if Obj = nil then
        begin
          ReplyErr(Resp, 400, 'body is not valid JSON -- send ' +
                   '{"archived":true} or {"archived":false}, or no body ' +
                   'at all to archive');
          Exit;
        end;
      end
      else
        Obj := nil;
      try
        { Default true: the common call is "archive this". Un-archiving
          says so explicitly. }
        if not SetProjectArchived(Project,
                 (Obj = nil) or Obj.GetBool('archived', True), Err) then
        begin
          ReplyErr(Resp, 400, Err);
          Exit;
        end;
      finally
        Obj.Free;
      end;
      if not GetProject(Project, Info) then
      begin
        ReplyErr(Resp, 404, 'no such project');
        Exit;
      end;
      Item := ProjectJSON(Info);
      try
        ReplyJSON(Resp, 200, Item.ToJSON);
      finally
        Item.Free;
      end;
      Exit;
    end;

    if (Segs.Count = 4) and (LowerCase(Segs[3]) = 'blueprint') and (Method = 'GET') then
    begin
      Blueprint := ExportBlueprint(Project, Err);
      if Blueprint = '' then
      begin
        ReplyErr(Resp, 404, Err);
        Exit;
      end;
      ReplyJSON(Resp, 200, Blueprint);
      Exit;
    end;

    (* GET /v1/projects/<name>/activity[?task=T0004&limit=50] -- the
       receipts: who moved which task, when, and why, oldest first. *)
    if (Segs.Count = 4) and (LowerCase(Segs[3]) = 'activity') and (Method = 'GET') then
    begin
      if not ProjectExists(Project) then
      begin
        ReplyErr(Resp, 404, 'no such project');
        Exit;
      end;
      Lines := ReadActivity(Project, QueryValue(Query, 'task'),
                            StrToIntDef(QueryValue(Query, 'limit'), 0));
      Root := TJsonObject.Create;
      try
        Arr := TJsonArray.Create;
        { ReadActivity only returns lines that parsed, so each one can go
          into the array as it is. }
        for I := 0 to High(Lines) do Arr.AddRaw(Lines[I]);
        Root.PutArray('events', Arr);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;

    (* /v1/projects/<name>/rules

         GET   the project's rules, rule/declined causes and cause counts
         POST  {"cause","script","name"} -- the operator's own rule

       The operator's rule is proven like any other (it must fail on the
       rejected submission and pass on the accepted fix) and then goes
       straight in: there is nobody above the operator to approve it. *)
    if (Segs.Count = 4) and (LowerCase(Segs[3]) = 'rules') then
    begin
      if not ProjectExists(Project) then
      begin
        ReplyErr(Resp, 404, 'no such project');
        Exit;
      end;
      if Method = 'GET' then
      begin
        ReplyJSON(Resp, 200, RulesJSON(Project));
        Exit;
      end;
      if Method = 'POST' then
      begin
        Obj := BodyObj(Body);
        try
          if Obj = nil then
          begin
            ReplyErr(Resp, 400, 'expected {"cause":"...","script":"..."}');
            Exit;
          end;
          if not ProposeRule(Project, Obj.GetStr('cause', ''), Obj.GetStr('name', ''),
                             Obj.GetStr('script', ''), ActorOperator, True,
                             Blueprint, Err) then
          begin
            ReplyErr(Resp, 422, Err);
            Exit;
          end;
        finally
          Obj.Free;
        end;
        Root := TJsonObject.Create;
        try
          Root.PutStr('report', Blueprint);
          ReplyJSON(Resp, 200, Root.ToJSON);
        finally
          Root.Free;
        end;
        Exit;
      end;
      ReplyErr(Resp, 405, 'method not allowed');
      Exit;
    end;

    (* POST /v1/projects/<name>/review {"review":true,"reviewers":["qa"]}

       Its own gesture, like archive: turning review on changes what
       every agent on the board may do, and should not ride along on a
       metadata edit. `team up` sets it for a team's board; this is how
       a person sets it on one of their own, or turns it off. *)
    if (Segs.Count = 4) and (LowerCase(Segs[3]) = 'review') and (Method = 'POST') then
    begin
      Obj := BodyObj(Body);
      try
        if Obj = nil then
        begin
          ReplyErr(Resp, 400, 'expected {"review":true|false, "reviewers":[...]}');
          Exit;
        end;
        SetLength(Revs, 0);
        RevArr := Obj.ChildArray('reviewers');
        if RevArr <> nil then
        try
          SetLength(Revs, RevArr.Count);
          for I := 0 to RevArr.Count - 1 do Revs[I] := RevArr.ItemStr(I);
        finally
          RevArr.Free;
        end;
        if not SetProjectReview(Project, Obj.GetBool('review', True), Revs, Err) then
        begin
          ReplyErr(Resp, 404, Err);
          Exit;
        end;
      finally
        Obj.Free;
      end;
      if not GetProject(Project, Info) then
      begin
        ReplyErr(Resp, 404, 'no such project');
        Exit;
      end;
      Item := ProjectJSON(Info);
      try
        ReplyJSON(Resp, 200, Item.ToJSON);
      finally
        Item.Free;
      end;
      Exit;
    end;

    if (Segs.Count >= 4) and (LowerCase(Segs[3]) = 'tasks') then
    begin
      if not ProjectExists(Project) then
      begin
        ReplyErr(Resp, 404, 'no such project');
        Exit;
      end;
      Result := RouteTasks(Method, Project, Segs, Body, Resp);
      Exit;
    end;

    if Segs.Count <> 3 then
    begin
      ReplyErr(Resp, 404, 'no such route');
      Exit;
    end;

    if Method = 'GET' then
    begin
      if not GetProject(Project, Info) then
      begin
        ReplyErr(Resp, 404, 'no such project');
        Exit;
      end;
      Item := ProjectJSON(Info);
      try
        ReplyJSON(Resp, 200, Item.ToJSON);
      finally
        Item.Free;
      end;
      Exit;
    end;

    if Method = 'PATCH' then
    begin
      Obj := BodyObj(Body);
      try
        Root := nil;
        if Obj = nil then
        begin
          ReplyErr(Resp, 400, 'expected a JSON body');
          Exit;
        end;
        if not UpdateProject(Project, Obj.GetStr('title', ''),
             FieldOrKeep(Obj, 'description'),
             FieldOrKeep(Obj, 'icon'), Err) then
        begin
          ReplyErr(Resp, 404, Err);
          Exit;
        end;
        ReplyOK(Resp);
      finally
        Obj.Free;
      end;
      Exit;
    end;

    if Method = 'DELETE' then
    begin
      (* Stop the app FIRST.

         DeleteProject removes a directory. It knows nothing about the
         runner -- it cannot, since the runner is built on top of it -- so
         deleting a project whose process app was running left the child
         alive: a program the agent wrote, still executing, with its project
         gone and no entry left in any UI to stop it. The only way to end it
         was to find it in a process list.

         Here rather than in the client that noticed it: the desktop's
         Delete button is one of three ways to reach this route, and a rule
         about not leaking processes belongs on the route, not on whichever
         button remembered.

         The result is deliberately ignored: "nothing was running" is the
         usual answer and is not a failure, and a project the user asked to
         delete should go either way. *)
      StopApp(Project, StopErr);

      if not DeleteProject(Project, Err) then
      begin
        ReplyErr(Resp, 404, Err);
        Exit;
      end;
      ReplyOK(Resp);
      Exit;
    end;

    ReplyErr(Resp, 405, 'method not allowed');
  finally
    Segs.Free;
  end;
end;

{ ---- /v1/apps + /apps ---- }

(* Open the fact store the AGENT uses and hand back its active facts.

   Note the path: DefaultFactsDbPath(GetHome), which resolves to
   <home>/workspace/memory/facts.db regardless of the active workspace.
   That is a pre-existing wart -- distilled facts are the one part of the
   agent's state that Phase 1 did not make workspace-scoped -- and Brain
   deliberately inherits it rather than routing through WorkspaceSubdir.
   Showing workspace2's facts while the model is primed with workspace1's
   would be a prettier lie than the one we are here to fix. When facts
   become per-workspace, this follows for free. *)
function ActiveFacts_(const Today: string): TStoredFactArray;
var
  Store: IFactStore;
begin
  SetLength(Result, 0);
  Store := NewFactStore;
  { No store yet is the normal state of a fresh install, not an error: the
    file appears the first time distillation runs. Brain shows an empty
    Rolodex and says so. }
  if not Store.Open(DefaultFactsDbPath(GetHome)) then Exit;
  try
    Result := Store.ActiveFacts(Today);
  finally
    Store.Close;
  end;
end;

{ Forget one. Supersede rather than Delete: the fact stops being active (so
  it leaves the prompt, which is what the user asked for) but the row
  survives, so "why did it stop knowing that" is answerable later. }
function ForgetFact(Id: Int64): Boolean;
var
  Store: IFactStore;
begin
  Result := False;
  Store := NewFactStore;
  if not Store.Open(DefaultFactsDbPath(GetHome)) then Exit;
  try
    Result := Store.Supersede(Id);
  finally
    Store.Close;
  end;
end;

(* Remember one, typed by the user rather than distilled from a transcript.

   scope=user, kind=static, confidence=1.0: the user said it themselves, so
   it is not a guess about them and it does not decay. Distillation's job is
   inferring facts; this is the user stating one, and the store should not
   treat the two the same. *)
function RememberFact(const Text: string): Boolean;
var
  Store: IFactStore;
  F: TFact;
begin
  Result := False;
  Store := NewFactStore;
  if not Store.Open(DefaultFactsDbPath(GetHome)) then Exit;
  try
    F.Text          := Text;
    F.Kind          := 'static';
    F.Scope         := 'user';
    F.Confidence    := 1.0;
    F.EventDate     := '';
    F.Expires       := '';
    F.SourceSession := 'brain';
    Result := Store.Add(F, DateTimeToUnix(Now, False)) > 0;
  finally
    Store.Close;
  end;
end;

(* The allowlisted read surfaces. Each is a small projection built here from
   a store this unit already depends on -- deliberately NOT a proxy to the
   gateway's own handlers, because a proxy would inherit whatever those
   handlers ever start returning. Adding a surface has to be a deliberate
   edit to this function. *)
function ReadSurface(const Project, Surface, Query: string;
  out Resp: TDesktopResponse): Boolean;
var
  Root, Item: TJsonObject;
  Arr: TJsonArray;
  Cfg: TConfig;
  I: Integer;
  Metas: TSessionMetaArray;
  Pages_: TPageInfoArray;
  Projs: TProjectInfoArray;
  Facts: TStoredFactArray;
  Notes_: TNoteInfoArray;
  Skills_: TSkillSpecArray;
  Tasks_: TTaskInfoArray;
  KB: IKBIndex;
  Hits: TKBHitArray;
  Srcs: TKBSourceArray;
  Q: string;
  OldestTurn, NewestTurn: Integer;
begin
  Result := True;
  Root := TJsonObject.Create;
  try
    Arr := TJsonArray.Create;

    if Surface = 'cron' then
    begin
      Cfg := LoadConfig;
      for I := 0 to High(Cfg.Crons) do
      begin
        Item := TJsonObject.Create;
        Item.PutStr ('id',      Cfg.Crons[I].Id);
        Item.PutStr ('spec',    Cfg.Crons[I].Spec);
        Item.PutStr ('skill',   Cfg.Crons[I].Skill);
        Item.PutStr ('args',    Cfg.Crons[I].Args);
        Item.PutBool('enabled', Cfg.Crons[I].Enabled);
        Arr.AddObject(Item);
      end;
    end
    else if Surface = 'sessions' then
    begin
      Metas := ListSessions(False);
      for I := 0 to High(Metas) do
      begin
        Item := TJsonObject.Create;
        Item.PutStr('id',       Metas[I].Id);
        Item.PutStr('title',    Metas[I].Title);
        Item.PutStr('model',    Metas[I].Model);
        Item.PutStr('provider', Metas[I].Provider);
        Item.PutInt('updated',  Metas[I].UpdatedAt);
        Arr.AddObject(Item);
      end;
    end
    else if Surface = 'providers' then
    begin
      { Names and models only. An api_key must never leave the server, and
        the surface that cannot carry it is the one that never will. }
      Cfg := LoadConfig;
      for I := 0 to High(Cfg.Providers) do
      begin
        Item := TJsonObject.Create;
        Item.PutStr ('name',  Cfg.Providers[I].Name);
        Item.PutStr ('kind',  Cfg.Providers[I].Kind);
        Item.PutStr ('model', Cfg.Providers[I].Model);
        Item.PutBool('has_key', Trim(Cfg.Providers[I].APIKey) <> '');
        Arr.AddObject(Item);
      end;
      Root.PutStr('default', Cfg.DefaultProvider);
      Root.PutStr('default_model', Cfg.DefaultModel);
    end
    else if Surface = 'pages' then
    begin
      Pages_ := ListPages;
      for I := 0 to High(Pages_) do
      begin
        Item := PageJSON(Pages_[I]);
        Arr.AddObject(Item);
      end;
    end
    else if Surface = 'projects' then
    begin
      Projs := ListProjects;
      for I := 0 to High(Projs) do
      begin
        Item := ProjectJSON(Projs[I]);
        Arr.AddObject(Item);
      end;
    end
    (* memory -- the distilled facts the agent carries into every turn.

       This is what makes the Brain app honest. Without it Brain shows what
       you typed into Brain, which is a notepad wearing the word "memory".
       With it, the cards on screen ARE the block the model is primed with,
       so tearing one up changes what the assistant knows.

       Active facts only: a superseded or expired fact is not in the prompt,
       so showing it would misrepresent what PasClaw currently believes. *)
    else if Surface = 'memory' then
    begin
      Facts := ActiveFacts_(FormatDateTime('yyyy-mm-dd', Now));
      for I := 0 to High(Facts) do
      begin
        Item := TJsonObject.Create;
        Item.PutInt('id',         Facts[I].Id);
        Item.PutStr('text',       Facts[I].Text);
        Item.PutStr('kind',       Facts[I].Kind);
        Item.PutStr('scope',      Facts[I].Scope);
        Item.PutStr('event_date', Facts[I].EventDate);
        Item.PutStr('expires',    Facts[I].Expires);
        Item.PutStr('source',     Facts[I].SourceSession);
        Arr.AddObject(Item);
      end;
    end
    (* notes -- markdown files under <workspace>/memory/notes.

       Deliberately a surface rather than app state: a note written here is
       a file in the directory the memory index walks, so it is searchable
       by the agent the moment it is saved. That is the entire point of
       moving Notes out of the state store. *)
    else if Surface = 'notes' then
    begin
      Notes_ := ListNotes;
      for I := 0 to High(Notes_) do
      begin
        Item := TJsonObject.Create;
        Item.PutStr('name',     Notes_[I].Name);
        Item.PutStr('title',    Notes_[I].Title);
        Item.PutStr('body',     Notes_[I].Body);
        Item.PutStr('modified', Notes_[I].Modified);
        Arr.AddObject(Item);
      end;
    end
    (* skills -- what can actually be scheduled.

       Calendar needs this to offer a choice rather than a text box: a cron
       entry naming a skill that isn't installed is an entry that silently
       never fires, and a normal person has no way to find that out. Name
       and description only; the shell command and prompt body stay out of
       an app's reach. *)
    else if Surface = 'skills' then
    begin
      Skills_ := LoadSkillManifests(GetHome);
      for I := 0 to High(Skills_) do
      begin
        Item := TJsonObject.Create;
        Item.PutStr('name',        Skills_[I].Name);
        Item.PutStr('description', Skills_[I].Description);
        Item.PutStr('kind',        Skills_[I].Kind);
        Arr.AddObject(Item);
      end;
    end
    (* tasks -- the board, scoped to the app that asked.

       Note the Project argument: unlike the other surfaces this one is not
       global, and a to-do app must not be able to read another project's
       task list by naming it. The scoping comes from the route, which knows
       which app is calling; the app never gets to say. *)
    else if Surface = 'tasks' then
    begin
      Tasks_ := ListTasks(Project);
      for I := 0 to High(Tasks_) do
      begin
        Item := TaskJSONOn(Tasks_[I], Tasks_);
        Arr.AddObject(Item);
      end;
    end
    (* kb -- the knowledgebase, searched.

       The only surface that takes an argument, because a knowledgebase
       listing is useless and a knowledgebase search is the whole point.
       Empty query returns the sources and the counts, which is what the
       Library shows before you type anything. *)
    else if Surface = 'kb' then
    begin
      Q := Trim(QueryValue(Query, 'q'));
      KB := NewKBIndex;
      if KB.Open(DefaultKBDbPath) then
      try
        if Q <> '' then
        begin
          Hits := KB.Search(Q, 20);
          for I := 0 to High(Hits) do
          begin
            Item := TJsonObject.Create;
            Item.PutStr('path',  Hits[I].Path);
            Item.PutStr('text',  Copy(Hits[I].Snippet, 1, 600));
            Item.PutInt('chunk', Hits[I].ChunkNo);
            Arr.AddObject(Item);
          end;
        end
        else
        begin
          Srcs := KB.GetSources;
          for I := 0 to High(Srcs) do
          begin
            Item := TJsonObject.Create;
            Item.PutStr('path', Srcs[I].Root);
            Item.PutStr('text', Format('%d file(s), %d chunk(s) indexed',
                                       [Srcs[I].Files, Srcs[I].Chunks]));
            Item.PutInt('chunk', 0);
            Arr.AddObject(Item);
          end;
        end;
      finally
        KB.Close;
      end;
      { No kb.db is the normal state of an install that has never run
        `pasclaw kb add`, so an empty list is the honest answer, not a 500. }
    end
    (* checkpoints -- how far back the undo goes.

       Not a file list: checkpoints are per-turn snapshots, so what a person
       wants to know is "can I still get back to before this went wrong",
       and that is a range and a backend, not rows. *)
    else if Surface = 'checkpoints' then
    begin
      Item := TJsonObject.Create;
      Item.PutBool('enabled', CheckpointsEnabled);
      Item.PutInt ('turns',   CountSnapshottedTurns(OldestTurn, NewestTurn));
      Item.PutInt ('oldest',  OldestTurn);
      Item.PutInt ('newest',  NewestTurn);
      Item.PutBool('can_redo', CanRedo);
      Arr.AddObject(Item);
    end
    else
    begin
      Arr.Free;
      ReplyErr(Resp, 404, 'no such surface: ' + Surface +
               ' (cron, sessions, providers, pages, projects, memory, notes,' +
               ' skills, tasks, kb, checkpoints)');
      Exit;
    end;

    Root.PutArray('items', Arr);
    Root.PutStr('surface', Surface);
    ReplyJSON(Resp, 200, Root.ToJSON);
  finally
    Root.Free;
  end;
end;

(* The allowlisted actions: how a sandboxed app asks for a side effect.

   Every entry is a pair -- an action name AND the project allowed to run
   it. The pairing is the security property, not the name list: without it
   any app could drive `memory-forget` or `note-save` and edit what the
   assistant remembers. Widening this is a deliberate edit, never an
   emergent one.

   Body is the raw request body, so an action can take an argument. It is
   attacker-controlled text from a sandboxed frame; each handler parses
   what it needs and validates it itself. *)
function RunAppAction(const Project, Action, Body: string;
  out Resp: TDesktopResponse): Boolean;
var
  Root, Arg: TJsonObject;
  Filed, Status: Integer;
  Err, Slug, Out_: string;
begin
  Result := True;

  (* An app made from a workflow (pasclaw workflow app): run THAT workflow.

     The pairing here is the app's own manifest. The workflow is the one
     app.json names -- which only the operator's "make app" writes; the
     `project` tool keeps the field but cannot set it -- and nothing in the
     request can name another or send steps: the body carries the inputs
     (or asks for the workflow's inputs) and is handed on as data. The run
     itself goes through the same dispatch and gates as the gateway's run
     route, bounded in time, one at a time per workflow (RunWorkflowForApp). *)
  if Action = 'workflow' then
  begin
    Slug := AppWorkflowId(Project);
    if Slug = '' then
    begin
      ReplyErr(Resp, 404, 'workflow belongs to an app made from a workflow ' +
               '(this app''s app.json names none)');
      Exit;
    end;
    if not Assigned(GWorkflowAppRunner) then
    begin
      ReplyErr(Resp, 503, 'this gateway does not run workflows');
      Exit;
    end;
    GWorkflowAppRunner(Slug, Body, Status, Out_);
    ReplyJSON(Resp, Status, Out_);
    Exit;
  end;

  (* Brain: forget a fact. The premise of the Rolodex metaphor is that
     tearing up a card actually does something, so this has to reach the
     store the model is primed from -- not a copy of it. *)
  if (Action = 'memory-forget') or (Action = 'memory-remember') then
  begin
    if Project <> 'brain' then
    begin
      ReplyErr(Resp, 404, Action + ' belongs to the brain app');
      Exit;
    end;
    if Action = 'memory-remember' then
    begin
      Arg := BodyObj(Body);
      try
        if (Arg = nil) or (Trim(Arg.GetStr('text', '')) = '') then
        begin
          ReplyErr(Resp, 400, 'remember what? send {"text": "..."}');
          Exit;
        end;
        if not RememberFact(Trim(Arg.GetStr('text', ''))) then
        begin
          { No fact store means memory has never been provisioned here.
            Say that rather than "failed" -- it is a setup state with a
            known fix, not a malfunction. }
          ReplyErr(Resp, 503, 'no fact store yet (run: pasclaw memory provision)');
          Exit;
        end;
        ReplyOK(Resp);
      finally
        Arg.Free;
      end;
      Exit;
    end;
    Arg := BodyObj(Body);
    try
      if (Arg = nil) or (Arg.GetInt('id', 0) <= 0) then
      begin
        ReplyErr(Resp, 400, 'which fact? send {"id": <n>}');
        Exit;
      end;
      if not ForgetFact(Arg.GetInt('id', 0)) then
      begin
        ReplyErr(Resp, 404, 'no such fact');
        Exit;
      end;
      ReplyOK(Resp);
    finally
      Arg.Free;
    end;
    Exit;
  end;

  (* Notes: write and delete markdown under <workspace>/memory/notes.

     This is the only action that puts app-authored text on disk in the
     directory the memory index walks, which is exactly the point -- and
     exactly why the slug is derived server-side by SaveNote rather than
     taken from the request. The app names a note; it never names a file. *)
  if (Action = 'note-save') or (Action = 'note-delete') then
  begin
    if Project <> 'notes' then
    begin
      ReplyErr(Resp, 404, Action + ' belongs to the notes app');
      Exit;
    end;
    Arg := BodyObj(Body);
    try
      if Arg = nil then
      begin
        ReplyErr(Resp, 400, 'expected a JSON body');
        Exit;
      end;
      if Action = 'note-delete' then
      begin
        if not DeleteNote(Arg.GetStr('name', ''), Err) then
        begin
          ReplyErr(Resp, 400, Err);
          Exit;
        end;
        ReplyOK(Resp);
        Exit;
      end;
      Slug := SaveNote(Arg.GetStr('name', ''), Arg.GetStr('title', ''),
                       Arg.GetStr('body', ''), Err);
      if Slug = '' then
      begin
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      Root := TJsonObject.Create;
      try
        Root.PutStr('name', Slug);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      Arg.Free;
    end;
    Exit;
  end;

  (* Calendar: schedule and unschedule agent work.

     This delegates to Tool_Cron -- the same handler the model's `cron` tool
     uses -- rather than editing config.json here. One implementation means
     the spec validation, the skill-must-exist check, and the raw-JSON edit
     (which deliberately avoids baking an active profile's resolved values
     into the file) are the ones already tested by test-cron-tool.

     Note it calls the HANDLER, not the registered tool. `cron_tool_enabled`
     gates whether the MODEL may schedule work unprompted; a person clicking
     a button in their own calendar is a different actor asking a different
     question, and gating the user behind a switch meant for the agent would
     be a category error. *)
  if (Action = 'cron-add') or (Action = 'cron-remove') then
  begin
    if Project <> 'calendar' then
    begin
      ReplyErr(Resp, 404, Action + ' belongs to the calendar app');
      Exit;
    end;
    Arg := BodyObj(Body);
    try
      if Arg = nil then
      begin
        ReplyErr(Resp, 400, 'expected a JSON body');
        Exit;
      end;
      { Rebuild the tool's argument object rather than forwarding the body:
        the app names three fields and gets exactly three fields, so it
        cannot smuggle a fourth (a channel target, say) into a handler that
        would honour it. }
      Root := TJsonObject.Create;
      try
        if Action = 'cron-add' then
        begin
          Root.PutStr('action', 'add');
          Root.PutStr('spec',   Arg.GetStr('spec', ''));
          Root.PutStr('skill',  Arg.GetStr('skill', ''));
          Root.PutStr('args',   Arg.GetStr('args', ''));
        end
        else
        begin
          Root.PutStr('action', 'remove');
          Root.PutStr('id',     Arg.GetStr('id', ''));
        end;
        Out_ := Tool_Cron(Root.ToJSON, Err);
      finally
        Root.Free;
      end;
      if Err <> '' then
      begin
        { The tool's own message names what was wrong -- a malformed spec, a
          skill that isn't installed. Pass it through rather than replacing
          it with something vaguer. }
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      Root := TJsonObject.Create;
      try
        Root.PutStr('result', Out_);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      Arg.Free;
    end;
    Exit;
  end;

  (* To Do: the user's list and the agent's board are the same board.

     A task created here is an ordinary task in the todo project -- it shows
     in the desktop tree, the agent can see it, and closing it closes the
     same record. That unification is the plan's point; a private list in
     app state would have been easier and would have meant nothing. *)
  if (Action = 'task-add') or (Action = 'task-done') then
  begin
    if Project <> 'todo' then
    begin
      ReplyErr(Resp, 404, Action + ' belongs to the to-do app');
      Exit;
    end;
    Arg := BodyObj(Body);
    try
      if Arg = nil then
      begin
        ReplyErr(Resp, 400, 'expected a JSON body');
        Exit;
      end;
      if Action = 'task-add' then
      begin
        Slug := CreateTask('todo', Arg.GetStr('title', ''),
                           Arg.GetStr('notes', ''), Err);
        if Slug = '' then
        begin
          ReplyErr(Resp, 400, Err);
          Exit;
        end;
        Root := TJsonObject.Create;
        try
          Root.PutStr('id', Slug);
          ReplyJSON(Resp, 200, Root.ToJSON);
        finally
          Root.Free;
        end;
        Exit;
      end;
      if not UpdateTask('todo', Arg.GetStr('id', ''), '-', '-',
                        Arg.GetStr('status', 'done'), Err) then
      begin
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      ReplyOK(Resp);
    finally
      Arg.Free;
    end;
    Exit;
  end;

  (* Mail: summarise a message and draft a reply.

     The half of Mail that was missing. Triage is a keyword pass and costs
     nothing; this costs a model call, so it is per-message and on demand --
     a button, not a timer.

     NOTHING IS SENT. The draft lands in the app for the user to read, edit
     and send themselves from their own mail client. Sending would need SMTP
     credentials, a consent gesture, and an undo -- and a feature that
     quietly acquires the ability to email people on your behalf is not a
     feature anyone asked for. The email channel is where "PasClaw answers
     your mail" lives, deliberately behind its own configuration. *)
  if Action = 'mail-draft' then
  begin
    if Project <> MailProject then
    begin
      ReplyErr(Resp, 404, 'mail-draft belongs to the mail app');
      Exit;
    end;
    if not Assigned(GTextGen) then
    begin
      ReplyErr(Resp, 503, 'this gateway has no model configured');
      Exit;
    end;
    Arg := BodyObj(Body);
    try
      if Arg = nil then
      begin
        ReplyErr(Resp, 400, 'expected a JSON body');
        Exit;
      end;
      Slug := Trim(Arg.GetStr('subject', ''));
      if Slug = '' then
      begin
        ReplyErr(Resp, 400, 'which message? send its subject');
        Exit;
      end;
      if not GTextGen(
        'You are helping someone work through their inbox. Answer in ' +
        'exactly two parts and nothing else:'#10 +
        'SUMMARY: one sentence saying what this message wants.'#10 +
        'DRAFT: a short reply they could send, in their voice, plain text, ' +
        'no greeting boilerplate beyond what a colleague would write.'#10#10 +
        'If the message does not warrant a reply, say so in the DRAFT ' +
        'rather than inventing one. If the excerpt is too thin to work ' +
        'from, say that too -- a confident draft written from a subject ' +
        'line is worse than an admission.',
        'From: ' + Arg.GetStr('from', '') + #10 +
        'Subject: ' + Slug + #10#10 +
        Arg.GetStr('excerpt', '(no body text was captured)'),
        Out_, Err) then
      begin
        ReplyErr(Resp, 502, Err);
        Exit;
      end;
      Root := TJsonObject.Create;
      try
        Root.PutStr('text', Out_);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
    finally
      Arg.Free;
    end;
    Exit;
  end;

  if Action = 'mail-sync' then
  begin
    { Scoped to the Mail app: any other project asking to fill the mail store
      would be writing into somebody else's app. }
    if Project <> MailProject then
    begin
      ReplyErr(Resp, 404, 'mail-sync belongs to the mail app');
      Exit;
    end;
    Root := TJsonObject.Create;
    try
      if not SyncMail(Filed, Err) then
      begin
        Root.PutStr('error', Err);
        Root.PutBool('configured', MailConfigured);
        { Neither failure is the caller's fault, so neither is a 4xx. No IMAP
          credentials is a service that isn't set up yet (503); credentials
          that fail at the far end is an upstream that let us down (502). The
          app shows the message either way, but the status is what a proxy or
          a log reads, and mislabelling this as a bad request would send
          anyone debugging it to look at the wrong side. }
        if not MailConfigured then
          ReplyJSON(Resp, 503, Root.ToJSON)
        else
          ReplyJSON(Resp, 502, Root.ToJSON);
        Exit;
      end;
      Root.PutInt ('filed', Filed);
      Root.PutBool('configured', True);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit;
  end;
  ReplyErr(Resp, 404, 'no such action: ' + Action);
end;

{ Serialise a run record for the clients. }
function RunJSON(const R: TRunInfo): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr('project',  R.Project);
  Result.PutStr('state',    RunStateToStr(R.State));
  Result.PutInt('port',     R.Port);
  Result.PutStr('started',  R.Started);
  Result.PutInt('exit_code', R.ExitCode);
  Result.PutStr('command',  R.Command);
  Result.PutStr('backend',  R.Backend);
  if R.Error <> '' then Result.PutStr('error', R.Error);
  { An app that serves HTTP is reachable directly; the desktop points a
    window at this. }
  if (R.State = rsRunning) and (R.Port > 0) then
    Result.PutStr('url', 'http://127.0.0.1:' + IntToStr(R.Port) + '/');
end;

function RouteAppAPI(const Method, Doc, Query, Body: string;
  out Resp: TDesktopResponse): Boolean;
var
  Segs: TStringList;
  Project, Key, Val, Err, Path: string;
  App: TAppInfo;
  Root: TJsonObject;
  Obj: TJsonObject;
  Arr: TJsonArray;
  Keys: TStringList;
  I: Integer;
  Consented, Dirty: Boolean;
  Run: TRunInfo;
begin
  Result := True;
  Segs := PathSegments(Doc);
  try
    { v1 / apps / <project> [ / state [ / <key> ] ] }
    if Segs.Count < 3 then
    begin
      Result := False;
      Exit;
    end;
    Project := Segs[2];
    if not IsSafeName(Project) then
    begin
      ReplyErr(Resp, 404, 'no such project');
      Exit;
    end;

    if Segs.Count = 3 then
    begin
      if Method <> 'GET' then
      begin
        ReplyErr(Resp, 405, 'method not allowed');
        Exit;
      end;
      { One builder for this answer and the `project` tool's (AppStatusJSON,
        PasClaw.Apps.Runner), so the two cannot drift apart -- but here
        `url` is the keyed one the operator's UI frames the app from
        (AppFrameURL). This route is behind the gateway's own checks (the
        token, or with none the refusal of other sites), so no other page
        can read the key from it. }
      Val := AppStatusJSON(Project, True);
      if Val = '' then
      begin
        ReplyErr(Resp, 404, 'no such project');
        Exit;
      end;
      ReplyJSON(Resp, 200, Val);
      Exit;
    end;

    { /v1/apps/<p>/run|stop|runlog -- the process kinds. }
    if LowerCase(Segs[3]) = 'run' then
    begin
      if Method <> 'POST' then
      begin
        ReplyErr(Resp, 405, 'method not allowed');
        Exit;
      end;
      Obj := BodyObj(Body);
      try
        Consented := (Obj <> nil) and Obj.GetBool('confirm', False);
      finally
        Obj.Free;
      end;
      if not Consented then
      begin
        { Answer with the command the user is being asked to approve, so a
          client can show it verbatim before asking again with confirm. }
        Root := TJsonObject.Create;
        try
          Root.PutStr('error', 'running this app needs explicit confirmation');
          Root.PutStr('command', PlannedCommand(Project, Err));
          if Err <> '' then Root.PutStr('detail', Err);
          Root.PutBool('needs_confirm', True);
          ReplyJSON(Resp, 409, Root.ToJSON);
        finally
          Root.Free;
        end;
        Exit;
      end;
      if not StartApp(Project, True, Run, Err) then
      begin
        { A launch that never got off the ground is a terminal state like any
          other, and the stream is how every OTHER client finds out. Only the
          caller sees this 400; without the event, a second desktop watching
          the same workspace would sit on "stopped" with no idea a start had
          been attempted and failed. }
        PublishApp(Project, 'failed', 0);
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      PublishApp(Project, RunStateToStr(Run.State), Run.Port);
      Root := RunJSON(Run);
      try
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;

    if LowerCase(Segs[3]) = 'stop' then
    begin
      if Method <> 'POST' then
      begin
        ReplyErr(Resp, 405, 'method not allowed');
        Exit;
      end;
      if not StopApp(Project, Err) then
      begin
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      PublishApp(Project, 'stopped', 0);
      ReplyOK(Resp);
      Exit;
    end;

    if LowerCase(Segs[3]) = 'runlog' then
    begin
      if Method <> 'GET' then
      begin
        ReplyErr(Resp, 405, 'method not allowed');
        Exit;
      end;
      Root := TJsonObject.Create;
      try
        Root.PutStr('log', AppRunLog(Project));
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;

    { /v1/apps/<p>/read/<surface> -- a NARROW, ALLOWLISTED read window onto
      the agent's own surfaces.

      The suite apps (Calendar over cron, Library over sessions and pages,
      Cookbook over the provider catalog) are ordinary sandboxed apps, and a
      sandboxed app cannot call /v1/* itself. Rather than punching a general
      hole, this route exposes a fixed set of read-only projections and
      nothing else -- no /v1/config, no secrets, no writes. The allowlist is
      enforced HERE, server-side, so it holds however the app is opened. }
    (* /v1/apps/<p>/action/<name> -- the ALLOWLISTED write counterpart to the
       read window. An app cannot call the API, so this is how the Mail app
       asks for a sync. Same rule as the read surface: the names are listed
       here and nothing else resolves, so widening the surface is a
       deliberate edit rather than an emergent property. *)
    (* /v1/apps/<p>/errors -- what the running app threw since it last
       loaded (PasClaw.Apps.Errors). POST is its SDK reporting a load or an
       error: a framed app's through the page it sits in, which forwards it
       with its bearer, a standalone one's (the FMX desktop's app windows)
       straight here on the apps origin. GET lists them -- the agent reads
       the same list through `project action="errors"` and, in a project
       chat, in its prompt -- and DELETE clears it. App-scoped like state:
       the most an app can do is describe itself. *)
    if LowerCase(Segs[3]) = 'errors' then
    begin
      if Segs.Count <> 4 then
      begin
        ReplyErr(Resp, 404, 'no such route');
        Exit;
      end;
      if not GetApp(Project, App) or not App.Exists then
      begin
        ReplyErr(Resp, 404, 'no app');
        Exit;
      end;
      if Method = 'GET' then
        ReplyJSON(Resp, 200, AppErrorsJSON(Project))
      else if Method = 'POST' then
      begin
        if not AppErrorsReportJSON(Project, Body, Err) then
        begin
          ReplyErr(Resp, 400, Err);
          Exit;
        end;
        ReplyOK(Resp);
      end
      else if Method = 'DELETE' then
      begin
        AppErrorsClear(Project);
        ReplyOK(Resp);
      end
      else
        ReplyErr(Resp, 405, 'method not allowed');
      Exit;
    end;

    (* PUT /v1/apps/<p>/dirty -- "1": the app has unsaved work; "0": it no
       longer has. From the SDK of an app that is not in a frame (the FMX
       desktop's app windows, a tab), which has no parent page to tell.
       Nothing is stored: it goes out as an app-dirty event, and a desktop
       showing the app holds a reload over the work rather than throwing
       it away. App-scoped like state -- the most it can do is delay a
       reload. *)
    if LowerCase(Segs[3]) = 'dirty' then
    begin
      if (Method <> 'PUT') and (Method <> 'POST') then
      begin
        ReplyErr(Resp, 405, 'method not allowed');
        Exit;
      end;
      if Segs.Count <> 4 then
      begin
        ReplyErr(Resp, 404, 'no such route');
        Exit;
      end;
      if not GetApp(Project, App) or not App.Exists then
      begin
        ReplyErr(Resp, 404, 'no app');
        Exit;
      end;
      Val := Trim(Body);
      if (Val = '1') or SameText(Val, 'true') then Dirty := True
      else if (Val = '0') or SameText(Val, 'false') then Dirty := False
      else
      begin
        ReplyErr(Resp, 400, 'send 1 (unsaved work) or 0 (saved)');
        Exit;
      end;
      PublishAppDirty(Project, Dirty);
      ReplyOK(Resp);
      Exit;
    end;

    if LowerCase(Segs[3]) = 'action' then
    begin
      if Method <> 'POST' then
      begin
        ReplyErr(Resp, 405, 'method not allowed');
        Exit;
      end;
      if Segs.Count < 5 then
      begin
        ReplyErr(Resp, 404, 'name an action');
        Exit;
      end;
      Result := RunAppAction(Project, LowerCase(Segs[4]), Body, Resp);
      Exit;
    end;

    (* PUT /v1/apps/<p>/entry -- put an earlier version of the app back.

       The chat keeps an artifact card per turn, so scrolling back through a
       conversation is scrolling back through versions; this is what makes an
       old card actionable rather than decorative.

       Deliberately narrow. It writes ONE file -- the entry the manifest
       already declares -- resolved through the same two-barrier resolver
       that serves it, so this cannot become a way to write anywhere in the
       project. And it is NOT app-scoped: an app must not be able to rewrite
       itself, only the desktop may hand it a previous body. *)
    if LowerCase(Segs[3]) = 'entry' then
    begin
      if Method <> 'PUT' then
      begin
        ReplyErr(Resp, 405, 'method not allowed');
        Exit;
      end;
      if not GetApp(Project, App) or not App.Exists then
      begin
        ReplyErr(Resp, 404, 'no app');
        Exit;
      end;
      if Length(Body) > MaxEntryBytes then
      begin
        ReplyErr(Resp, 413, 'that is too large for an app entry');
        Exit;
      end;
      Path := ResolveAssetPath(Project, App.Entry);
      if Path = '' then
      begin
        ReplyErr(Resp, 400, 'the manifest entry does not resolve');
        Exit;
      end;
      try
        WriteFileText(Path, Body);
      except
        on E: Exception do
        begin
          ReplyErr(Resp, 500, 'could not write the entry: ' + E.Message);
          Exit;
        end;
      end;
      PublishApp(Project, 'updated', 0);
      ReplyOK(Resp);
      Exit;
    end;

    if LowerCase(Segs[3]) = 'read' then
    begin
      if Method <> 'GET' then
      begin
        ReplyErr(Resp, 405, 'method not allowed');
        Exit;
      end;
      if Segs.Count < 5 then
      begin
        ReplyErr(Resp, 404, 'name a surface: cron, sessions, providers, pages, projects');
        Exit;
      end;
      Result := ReadSurface(Project, LowerCase(Segs[4]), Query, Resp);
      Exit;
    end;

    if LowerCase(Segs[3]) <> 'state' then
    begin
      ReplyErr(Resp, 404, 'no such route');
      Exit;
    end;

    { /v1/apps/<p>/state -- list keys }
    if Segs.Count = 4 then
    begin
      if Method <> 'GET' then
      begin
        ReplyErr(Resp, 405, 'method not allowed');
        Exit;
      end;
      Root := TJsonObject.Create;
      try
        Arr := TJsonArray.Create;
        Keys := StateKeys(Project);
        try
          for I := 0 to Keys.Count - 1 do
            Arr.AddStr(Keys[I]);
        finally
          Keys.Free;
        end;
        Root.PutArray('keys', Arr);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;

    Key := Segs[4];
    if Method = 'GET' then
    begin
      { An unset key is a normal answer, not an error: every app's first run
        reads keys it has never written. Answering 404 made browsers log a
        console error on every cold start, which reads as a broken app. }
      Root := TJsonObject.Create;
      try
        Root.PutStr ('key', Key);
        if StateGet(Project, Key, Val) then
        begin
          Root.PutBool('exists', True);
          Root.PutStr ('value', Val);
        end
        else
          Root.PutBool('exists', False);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;
    if (Method = 'PUT') or (Method = 'POST') then
    begin
      { The value is the raw body -- an app storing JSON shouldn't have to
        double-encode it into a wrapper object. }
      if not StateSet(Project, Key, Body, Err) then
      begin
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      ReplyOK(Resp);
      Exit;
    end;
    if Method = 'DELETE' then
    begin
      if not StateDelete(Project, Key, Err) then
      begin
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      ReplyOK(Resp);
      Exit;
    end;
    ReplyErr(Resp, 405, 'method not allowed');
  finally
    Segs.Free;
  end;
end;

(* Warn -- once per file version -- when a served HTML document references
   off-origin scripts or stylesheets.

   Those references are dead on arrival: the CSP this unit serves apps
   under has no off-origin allowance, so a CDN script or stylesheet is
   dropped by the engine with nothing visible but the unstyled result.
   The same file opened directly in a browser (no CSP header) looks
   perfect, which makes the sandbox read as a rendering bug in PasClaw.

   Only <script src> and <link href> are scanned: those two LOAD. A plain
   <a href> to another site is navigation, not a resource, and must not
   warn. Keyed on path + mtime so a rebuilt app warns afresh and a
   reloaded one does not spam the log. *)
var
  GOffOriginWarned: TStringList = nil;
  GOffOriginLock: TCriticalSection = nil;

function OffOriginHosts(const Html: string): string;
var
  Lower, Tag: string;
  P, TagEnd, U, HEnd: Integer;

  { Record the host an attribute VALUE points at, when it points off the
    page. Anchored to the value rather than searched for anywhere in the
    tag, because the interesting shapes are exactly three and all sit at
    its front: http://host, https://host, and the scheme-relative //host
    -- which the browser resolves to the current scheme and the CSP
    blocks like any other off-origin load, so the scan must see it too. }
  procedure AddHostFromValue(const Value: string);
  var
    Q: Integer;
    Host: string;
  begin
    if Copy(Value, 1, 7) = 'http://' then Q := 8
    else if Copy(Value, 1, 8) = 'https://' then Q := 9
    else if Copy(Value, 1, 2) = '//' then Q := 3
    else Exit;
    HEnd := Q;
    while (HEnd <= Length(Value)) and
          not CharInSet(Value[HEnd], ['/', '"', '''', '?', ' ', '>']) do
      Inc(HEnd);
    Host := Copy(Value, Q, HEnd - Q);
    if Host = '' then Exit;
    if Pos(' ' + Host + ' ', ' ' + Result + ' ') = 0 then
    begin
      if Result <> '' then Result := Result + ' ';
      Result := Result + Host;
    end;
  end;

  { The attribute's value, quotes skipped, from the position after its
    equals sign. }
  function ValueAt(const InTag: string; VStart: Integer): string;
  begin
    while (VStart <= Length(InTag)) and
          CharInSet(InTag[VStart], [' ', '"', '''']) do
      Inc(VStart);
    Result := Copy(InTag, VStart, MaxInt);
  end;

begin
  Result := '';
  Lower := LowerCase(Html);
  P := 1;
  while True do
  begin
    P := PosEx('<', Lower, P);
    if P = 0 then Break;
    if (Copy(Lower, P, 7) = '<script') or (Copy(Lower, P, 5) = '<link') then
    begin
      TagEnd := PosEx('>', Lower, P);
      if TagEnd = 0 then Break;
      Tag := Copy(Lower, P, TagEnd - P + 1);
      U := Pos('src=', Tag);
      if U > 0 then AddHostFromValue(ValueAt(Tag, U + 4))
      else
      begin
        U := Pos('href=', Tag);
        if U > 0 then AddHostFromValue(ValueAt(Tag, U + 5));
      end;
      P := TagEnd + 1;
    end
    else
      Inc(P);
  end;
end;

procedure WarnOffOriginRefs(const Project, Path: string);
var
  Key, Hosts: string;
begin
  { Indy serves on worker threads; the warned-set is shared state. }
  Key := Path + '|' + FileTimeKey(Path);
  GOffOriginLock.Enter;
  try
    if GOffOriginWarned = nil then
    begin
      GOffOriginWarned := TStringList.Create;
      GOffOriginWarned.Sorted := True;
      GOffOriginWarned.Duplicates := dupIgnore;
    end;
    if GOffOriginWarned.IndexOf(Key) >= 0 then Exit;
    GOffOriginWarned.Add(Key);
  finally
    GOffOriginLock.Leave;
  end;

  Hosts := OffOriginHosts(ReadFileText(Path));
  if Hosts <> '' then
    LogWarn('apps: "%s" references off-origin scripts/styles (%s) -- the ' +
            'sandbox CSP blocks these, so they will not load and the app ' +
            'may render unstyled. Apps must be self-contained.',
            [Project, Hosts]);
end;

(* GET /apps/<project>/<path...> -- serve the app's own files.

   Also under /apps/<project>/~<key>/<path...>, the URL the operator's UI
   frames an app from (AppFrameURL): the same files, so the app's relative
   URLs resolve under the key and its own module scripts, imports and
   fetches can be told apart from another site's (IsAppFrameRequest, which
   the gateway checks before it gets here). A key that is not the
   project's is a 404, as an unknown file is. Keyed answers say they vary
   by Origin: the gateway adds Access-Control-Allow-Origin only for the
   frame's opaque one, and a cache must not hand that answer to anyone
   else, or the other answer to the frame. *)
function RouteAppAsset(const Method, Doc, Host: string;
  out Resp: TDesktopResponse): Boolean;
var
  Segs: TStringList;
  Project, Rel, Full, Vary, Html: string;
  I, First: Integer;
  Info: TAppInfo;
begin
  Result := True;
  if Method <> 'GET' then
  begin
    ReplyErr(Resp, 405, 'method not allowed');
    Exit;
  end;
  Segs := PathSegments(Doc);
  try
    if Segs.Count < 2 then
    begin
      ReplyErr(Resp, 404, 'not found');
      Exit;
    end;
    Project := Segs[1];
    if not IsSafeName(Project) then
    begin
      ReplyErr(Resp, 404, 'not found');
      Exit;
    end;
    First := 2;
    Vary := '';
    if (Segs.Count > 2) and IsAppFrameKeySegment(Segs[2]) then
    begin
      if not AppFrameKeyMatches(Project, Segs[2]) then
      begin
        ReplyErr(Resp, 404, 'not found');
        Exit;
      end;
      First := 3;
      Vary := #13#10'Vary: Origin';
    end;
    Rel := '';
    for I := First to Segs.Count - 1 do
    begin
      if Rel <> '' then Rel := Rel + '/';
      Rel := Rel + Segs[I];
    end;

    if not GetApp(Project, Info) then
    begin
      ReplyErr(Resp, 404, 'not found');
      Exit;
    end;
    if not AppIsServable(Info) then
    begin
      ReplyErr(Resp, 404,
        'this project has no servable app (kind must be page or html)');
      Exit;
    end;

    { pasclaw.js is virtual: generated per project rather than read from
      disk, so every app has the SDK without shipping a copy of it. A real
      file of that name in the app directory still wins, so an app can
      override it if it ever needs to. }
    Full := ResolveAssetPath(Project, Rel);
    { At any depth: a page in a folder (views/details.html) asks for
      views/pasclaw.js -- the script tag WithAppSDK adds, and one written
      by hand, are relative to the page. }
    if (Full = '') and (SameText(Rel, 'pasclaw.js') or
                        SameText(Copy(Rel, Length(Rel) - 10, 11), '/pasclaw.js')) then
    begin
      Resp.Status      := 200;
      Resp.ContentType := 'application/javascript; charset=utf-8';
      Resp.Body        := AppSDK(Project);
      Resp.FilePath    := '';
      Resp.Headers     := 'X-Content-Type-Options: nosniff' + Vary;
      Exit;
    end;
    if Full = '' then
    begin
      ReplyErr(Resp, 404, 'not found');
      Exit;
    end;

    Resp.Status      := 200;
    Resp.ContentType := AssetContentType(Full);
    Resp.Body        := '';
    Resp.FilePath    := Full;
    { Model-authored code: served under the tightest policy its kind allows,
      and never sniffed into something executable. }
    Resp.Headers     := 'Content-Security-Policy: ' +
                        AppContentSecurityPolicy(Info.Kind, Host) + #13#10 +
                        'X-Content-Type-Options: nosniff' + #13#10 +
                        'Referrer-Policy: no-referrer' + Vary;

    { The CSP above makes an off-origin reference FAIL SILENTLY: an app
      styled from a CDN just renders bare, in every PasClaw viewer, while
      the same file opened straight into a browser looks fine -- which
      reads as "PasClaw is broken" when it is the sandbox doing its job.
      Say so where the operator can see it (the Log window). }
    if Pos('text/html', Resp.ContentType) > 0 then
    begin
      WarnOffOriginRefs(Project, Full);
      { An html app's pages carry the SDK, which reports what the app
        throws to the agent building it -- added when the page does not
        include it (WithAppSDK). }
      if Info.Kind = akHtml then
      begin
        Html := ReadFileText(Full);
        if Pos('pasclaw.js', Html) = 0 then
        begin
          Resp.Body     := WithAppSDK(Html);
          Resp.FilePath := '';
        end;
      end;
    end;
  finally
    Segs.Free;
  end;
end;

{ ---- /v1/pages + /pages ---- }

function RoutePagesAPI(const Method, Doc, Body: string;
  out Resp: TDesktopResponse): Boolean;
var
  Segs: TStringList;
  Root, Obj, Item: TJsonObject;
  Arr: TJsonArray;
  List: TPageInfoArray;
  I: Integer;
  Id, Query, Err, Title, BodyHTML, SourcesJSON, Slug, Revise: string;
  Kind: TPageKind;
  Info, PriorInfo: TPageInfo;
  Sources: TPageSourceArray;
begin
  Result := True;
  Segs := PathSegments(Doc);
  try
    if (Method = 'GET') and (Segs.Count = 2) then
    begin
      Root := TJsonObject.Create;
      try
        Arr := TJsonArray.Create;
        List := ListPages;
        for I := 0 to High(List) do
        begin
          Item := PageJSON(List[I]);
          Arr.AddObject(Item);
        end;
        Root.PutArray('pages', Arr);
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      Exit;
    end;

    if (Method = 'POST') and (Segs.Count = 2) then
    begin
      Obj := BodyObj(Body);
      try
        if Obj = nil then
        begin
          ReplyErr(Resp, 400, 'expected a JSON body with "query"');
          Exit;
        end;
        Query := Trim(Obj.GetStr('query', ''));
        if Query = '' then
        begin
          ReplyErr(Resp, 400, '"query" is required');
          Exit;
        end;
        Kind := StrToPageKind(Obj.GetStr('kind', 'search'));
        (* "revise": "<page id>" -- this question continues that page.

           Validated here rather than trusted: an id naming a page that does
           not exist is treated as an ordinary new question, because
           refusing the whole request over a stale tab id would lose the
           user's actual question. *)
        Revise := Trim(Obj.GetStr('revise', ''));
        if (Revise <> '') and not GetPage(Revise, PriorInfo) then Revise := '';

        { A caller may supply the rendered body itself (the agent loop does
          exactly this once it has run the search), or ask us to generate. }
        if Obj.Has('body') then
        begin
          Title       := Obj.GetStr('title', Query);
          BodyHTML    := Obj.GetStr('body', '');
          SourcesJSON := '';
          if Obj.Has('sources') then
          begin
            Arr := Obj.ChildArray('sources');
            if Arr <> nil then SourcesJSON := Arr.ToJSON;
          end;
        end
        else
        begin
          if not Assigned(GPageGen) then
          begin
            ReplyErr(Resp, 503,
              'this gateway has no agent attached, so it cannot generate ' +
              'pages; POST a rendered "body" instead');
            Exit;
          end;
          if not GPageGen(Query, Kind, Revise, Title, BodyHTML,
                          SourcesJSON, Err) then
          begin
            ReplyErr(Resp, 500, Err);
            Exit;
          end;
        end;

        Sources := ParseSources(SourcesJSON);
        Id := SavePage(Title, Query, Kind, BodyHTML, Sources, Err);
        if Id = '' then
        begin
          ReplyErr(Resp, 500, Err);
          Exit;
        end;
        (* Announce it. PublishPage existed and nothing called it, so the one
           event on the whole stream that marks the END of the longest thing
           the gateway does -- a research turn, minutes of it -- was never
           emitted. The requesting client got its answer in the response and
           every other client learned nothing.

           Published before replying, deliberately: a subscriber that is also
           the requester should not be able to render the page and only then
           be told it exists. *)
        PublishPage(Id, Title, Length(Sources));
        Root := TJsonObject.Create;
        try
          Root.PutStr('id', Id);
          Root.PutStr('url', '/pages/' + Id + '/');
          Root.PutInt('source_count', Length(Sources));
          ReplyJSON(Resp, 200, Root.ToJSON);
        finally
          Root.Free;
        end;
      finally
        Obj.Free;
      end;
      Exit;
    end;

    (* POST /v1/pages/<id>/promote -- "make this interactive".

       The page is copied into a new project as an `html` app; the page
       itself stays in the history untouched, because it is the record of an
       answer at a time and editing it in place would falsify it. *)
    if (Method = 'POST') and (Segs.Count = 4) and
       (LowerCase(Segs[3]) = 'promote') then
    begin
      Obj := BodyObj(Body);
      try
        { "title" names the project and the app; without it the page's
          own title is used, which for a generated page is the question. }
        Slug := PromotePage(Segs[2],
                  IfEmpty(Obj, 'name'), IfEmpty(Obj, 'title'), Err);
      finally
        Obj.Free;
      end;
      if Slug = '' then
      begin
        ReplyErr(Resp, 400, Err);
        Exit;
      end;
      Root := TJsonObject.Create;
      try
        Root.PutStr('project', Slug);
        Root.PutStr('url', AppFrameURL(Slug) + 'index.html');
        ReplyJSON(Resp, 200, Root.ToJSON);
      finally
        Root.Free;
      end;
      PublishProjects;
      Exit;
    end;

    if Segs.Count = 3 then
    begin
      Id := Segs[2];
      if Method = 'GET' then
      begin
        if not GetPage(Id, Info) then
        begin
          ReplyErr(Resp, 404, 'no such page');
          Exit;
        end;
        Item := PageJSON(Info);
        try
          ReplyJSON(Resp, 200, Item.ToJSON);
        finally
          Item.Free;
        end;
        Exit;
      end;
      if Method = 'DELETE' then
      begin
        if not DeletePage(Id, Err) then
        begin
          ReplyErr(Resp, 404, Err);
          Exit;
        end;
        ReplyOK(Resp);
        Exit;
      end;
      ReplyErr(Resp, 405, 'method not allowed');
      Exit;
    end;

    ReplyErr(Resp, 404, 'no such route');
  finally
    Segs.Free;
  end;
end;

{ GET /pages/<id>/ -- serve the rendered document. }
function RoutePageDoc(const Method, Doc, Host: string;
  out Resp: TDesktopResponse): Boolean;
var
  Segs: TStringList;
  Info: TPageInfo;
begin
  Result := True;
  if Method <> 'GET' then
  begin
    ReplyErr(Resp, 405, 'method not allowed');
    Exit;
  end;
  Segs := PathSegments(Doc);
  try
    if Segs.Count < 2 then
    begin
      ReplyErr(Resp, 404, 'not found');
      Exit;
    end;
    if not GetPage(Segs[1], Info) then
    begin
      ReplyErr(Resp, 404, 'not found');
      Exit;
    end;
    if not FileExists(Info.Path) then
    begin
      ReplyErr(Resp, 404, 'not found');
      Exit;
    end;
    Resp.Status      := 200;
    Resp.ContentType := 'text/html; charset=utf-8';
    Resp.Body        := '';
    Resp.FilePath    := Info.Path;
    (* A page is a document: no scripts, no network, ever. The sandbox
       makes it an opaque origin as well, even opened in a tab of its own,
       so a page that somehow ran script still could not reach this
       origin's storage or API. Popups stay allowed, unsandboxed, because
       citations open with target="_blank". *)
    Resp.Headers     := 'Content-Security-Policy: ' +
                        AppContentSecurityPolicy(akPage, Host) +
                        '; sandbox allow-popups allow-popups-to-escape-sandbox' +
                        #13#10 +
                        'X-Content-Type-Options: nosniff' + #13#10 +
                        'Referrer-Policy: no-referrer';
  finally
    Segs.Free;
  end;
end;

{ ------------------------------------------------------------------ entry -- }

{ The machine app processes actually run on. The desktop shows this so a
  user opening a remote gateway knows a "local" app is not on their laptop. }
function LocalHostName: string;
begin
  Result := GetEnvironmentVariable('HOSTNAME');
  if Result = '' then Result := GetEnvironmentVariable('COMPUTERNAME');
  if Result = '' then Result := 'this host';
end;

function DesktopRoute(const Method, Doc, Query, Body: string;
  out Resp: TDesktopResponse; const Host: string): Boolean;
var
  M, StateBody, StateErr, SeedErr, AppsAt: string;
  ScrClient: string;
  ScrOn: Boolean;
  SeedSkipped: TStringArray;
  SkippedArr: TJsonArray;
  SI: Integer;
  CurDesk, CntDesk, NewDesk, N: Integer;
  Root: TJsonObject;
begin
  Reply(Resp, 404, 'application/json; charset=utf-8', '{"error":"not found"}');
  M := UpperCase(Trim(Method));

  (* POST /v1/desktop/screen/<id> -- the desktop's answer to a screen tool
     (ui_tree / ui_click / ui_type, PasClaw.Desktop.Screen): the call
     waiting on <id> gets the body. 404 once nobody waits on it. *)
  if (M = 'POST') and (Copy(Doc, 1, 19) = '/v1/desktop/screen/') then
  begin
    if ScreenAnswer(Copy(Doc, 20, MaxInt), Body) then
      ReplyJSON(Resp, 200, '{"ok":true}')
    else
      ReplyErr(Resp, 404, 'no screen request waits on that id (answered, timed out, or never asked)');
    Exit(True);
  end;
  (* POST /v1/desktop/computer/<id> -- a client computer's answer to a
     screen_* tool (PasClaw.Desktop.Computer): {"ok":true,...}, a
     screenshot inline as Base64. 404 once nobody waits on it. *)
  if (M = 'POST') and (Copy(Doc, 1, 21) = '/v1/desktop/computer/') then
  begin
    if ComputerAnswer(Copy(Doc, 22, MaxInt), Body) then
      ReplyJSON(Resp, 200, '{"ok":true}')
    else
      ReplyErr(Resp, 404, 'no computer request waits on that id (answered, timed out, or never asked)');
    Exit(True);
  end;
  (* POST /v1/desktop/screen-auto {"client":"d1","on":true} -- the desktop's
     "Agent clicks and typing" switch. On, a click or typing on that
     screen asks nobody; off, each asks. Held for the connection: the
     desktop says it again when it reconnects. *)
  if Doc = '/v1/desktop/screen-auto' then
  begin
    if M <> 'POST' then
    begin
      ReplyErr(Resp, 405, 'method not allowed');
      Exit(True);
    end;
    Root := BodyObj(Body);
    if Root = nil then
    begin
      ReplyErr(Resp, 400, 'expected {"client": "<id from hello>", "on": true|false}');
      Exit(True);
    end;
    try
      ScrClient := Trim(Root.GetStr('client', ''));
      ScrOn := Root.GetBool('on', False);
    finally
      Root.Free;
    end;
    if not DesktopSetScreenAuto(ScrClient, ScrOn) then
    begin
      ReplyErr(Resp, 404, 'no connected desktop offers its screen under that id');
      Exit(True);
    end;
    if ScrOn then ReplyJSON(Resp, 200, '{"ok":true,"on":true}')
    else ReplyJSON(Resp, 200, '{"ok":true,"on":false}');
    Exit(True);
  end;

  (* GET/PUT /v1/desktop/state -- the desktop's own layout.

     Server-side rather than localStorage, and per WORKSPACE rather than per
     browser, because the arrangement of windows belongs to the world you
     are working in. Switching to the "home" workspace should bring back the
     home desktop, from any browser, on any machine pointed at this gateway.

     The body is opaque to us: the client decides what a restorable window
     is, and a gateway that tried to schema it would have to be edited every
     time the client learned a new window kind. Bounded, though -- this is a
     layout, and anything megabyte-sized is a bug or an attempt. *)
  (* GET/POST /v1/desktop/desktops -- the pager. {current, count}; POST
     {"current": n} switches, growing count when n is the next number up.
     Bounded at MaxDesktops because a pager with 40 slots is not a pager. *)
  if Doc = '/v1/desktop/desktops' then
  begin
    ReadDesktopMeta(CurDesk, CntDesk);
    if M = 'GET' then
    begin
      ReplyJSON(Resp, 200, '{"current":' + IntToStr(CurDesk) +
                           ',"count":' + IntToStr(CntDesk) + '}');
      Exit(True);
    end;
    if M = 'POST' then
    begin
      Root := BodyObj(Body);
      if Root = nil then
      begin
        ReplyErr(Resp, 400, 'expected {"current": n}');
        Exit(True);
      end;
      try
        NewDesk := Integer(Root.GetInt('current', 0));
      finally
        Root.Free;
      end;
      if (NewDesk < 1) or (NewDesk > CntDesk + 1) or (NewDesk > MaxDesktops) then
      begin
        ReplyErr(Resp, 400, Format('desktop must be 1..%d (or %d to add one)',
                 [CntDesk, CntDesk + 1]));
        Exit(True);
      end;
      if NewDesk > CntDesk then CntDesk := NewDesk;
      WriteDesktopMeta(NewDesk, CntDesk);
      ReplyJSON(Resp, 200, '{"current":' + IntToStr(NewDesk) +
                           ',"count":' + IntToStr(CntDesk) + '}');
      Exit(True);
    end;
    ReplyErr(Resp, 405, 'method not allowed');
    Exit(True);
  end;

  if Doc = '/v1/desktop/state' then
  begin
    { ?desktop=N names a layout explicitly; without it, the current one.
      The default is what keeps old clients working: they save and restore
      "the layout" and never learn desktops exist. }
    NewDesk := StrToIntDef(QueryValue(Query, 'desktop'), 0);
    if M = 'GET' then
    begin
      if not ReadDesktopState(NewDesk, StateBody) then StateBody := '{}';
      ReplyJSON(Resp, 200, StateBody);
      Exit(True);
    end;
    if M = 'PUT' then
    begin
      if Length(Body) > MaxDesktopState then
      begin
        ReplyErr(Resp, 413, 'desktop state is too large');
        Exit(True);
      end;
      { Parse-check before writing: a truncated PUT must not leave a state
        file that makes every future load fail. }
      Root := BodyObj(Body);
      if Root = nil then
      begin
        ReplyErr(Resp, 400, 'desktop state must be a JSON object');
        Exit(True);
      end;
      Root.Free;
      if not WriteDesktopState(NewDesk, Body, StateErr) then
      begin
        ReplyErr(Resp, 500, StateErr);
        Exit(True);
      end;
      ReplyOK(Resp);
      Exit(True);
    end;
    ReplyErr(Resp, 405, 'method not allowed');
    Exit(True);
  end;

  { GET /v1/desktop/config -- what the client needs to know about THIS
    gateway before it renders: where apps are served from, and whether that
    is a separate origin. }
  if (Doc = '/v1/desktop/config') and (M = 'GET') then
  begin
    Root := TJsonObject.Create;
    try
      AppsAt := SiblingOrigin(Host, GAppsPort);
      if AppsAt = '' then AppsAt := GAppsOrigin;
      Root.PutStr ('apps_origin',   AppsAt);
      Root.PutBool('apps_isolated', AppsAt <> '');
      Root.PutStr ('host',          LocalHostName);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit(True);
  end;

  (* POST /v1/suite -- install the system suite (Notes, Calendar, Mail and
     the rest) into the active workspace. The suite always existed, but
     only behind `pasclaw project seed` -- a CLI command a desktop user
     has no reason to know about, which made the whole suite invisible
     from both desktop clients. Idempotent and additive, like the seeder
     it fronts: existing projects are never touched. *)
  if Doc = '/v1/suite' then
  begin
    if M <> 'POST' then
    begin
      ReplyErr(Resp, 405, 'method not allowed');
      Exit(True);
    end;
    N := SeedSuiteReporting(SeedErr, SeedSkipped);
    Root := TJsonObject.Create;
    try
      Root.PutInt('created', N);
      (* The half of the answer `created` alone was swallowing: which
         suite apps were NOT installed because a project already owns
         their name. The skip is correct -- a user who remade Notes
         keeps theirs -- but silent, a workspace with a plain project
         called "notes" answered {"created":1} and nothing said the
         suite's Notes app was being shadowed. *)
      if Length(SeedSkipped) > 0 then
      begin
        SkippedArr := TJsonArray.Create;
        for SI := 0 to High(SeedSkipped) do
          SkippedArr.AddStr(SeedSkipped[SI]);
        Root.PutArray('skipped', SkippedArr);
      end;
      if SeedErr <> '' then Root.PutStr('note', SeedErr);
      ReplyJSON(Resp, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
    Exit(True);
  end;

  if HasPrefix(Doc, '/v1/teams') then
    Exit(RouteTeams(M, Doc, Query, Body, Resp));

  if HasPrefix(Doc, '/v1/agents') then
    Exit(RouteAgents(M, Doc, Body, Resp));

  if (Doc = '/v1/decisions') or HasPrefix(Doc, '/v1/decisions/') then
    Exit(RouteDecisions(M, Doc, Query, Body, Resp));

  if (M = 'GET') and (Doc = '/v1/needs-you') then
    Exit(RouteNeedsYou(Resp));

  if HasPrefix(Doc, '/v1/workspaces') then
    Exit(RouteWorkspaces(M, Doc, Body, Resp));

  if HasPrefix(Doc, '/v1/projects') then
  begin
    if RouteProjectCollection(M, Doc, Query, Body, Resp) then Exit(True);
    Exit(RouteProjectItem(M, Doc, Query, Body, Resp));
  end;

  if HasPrefix(Doc, '/v1/apps') then
    Exit(RouteAppAPI(M, Doc, Query, Body, Resp));

  if HasPrefix(Doc, '/v1/pages') then
    Exit(RoutePagesAPI(M, Doc, Body, Resp));

  if HasPrefix(Doc, '/apps/') then
    Exit(RouteAppAsset(M, Doc, Host, Resp));

  if HasPrefix(Doc, '/pages/') then
    Exit(RoutePageDoc(M, Doc, Host, Resp));

  Result := False;
end;

initialization
  GOffOriginLock := TCriticalSection.Create;

finalization
  FreeAndNil(GOffOriginWarned);
  FreeAndNil(GOffOriginLock);

end.
