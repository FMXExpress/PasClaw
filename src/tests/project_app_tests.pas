program project_app_tests;
(*
  Pins the `project` tool's action="app" (PasClaw.Projects.Tools) and the
  conversation <-> project link it makes (PasClaw.Projects.Links):

    - it writes the files into projects/<p>/app/ and writes app.json, and
      answers with the app's state as GET /v1/apps/<p> reports it
      (servable, ready, url /apps/<p>/, runnable);
    - a later call MERGES into the existing app.json: one file, or one
      window field, changes that and nothing else;
    - it refuses paths that leave the app folder -- "../", absolute, a drive
      letter, a backslash, and a symbolic link inside the folder -- an
      unknown kind, a new app with no kind, and an entry that is not
      there; and a refused call writes nothing;
    - a project that does not exist yet is made;
    - in a conversation, `project app` and a file tool writing into the
      app folder link the conversation to the project (a session's file
      carries it after its next save) and publish session-project and
      app-updated on the desktop feed; a passive reader of that feed is
      not counted as a desktop;
    - the tool is in every chat's list with a short description; the app
      rules -- which name what the gateway enforces (the CSP, pasclaw.js)
      -- come back from it when needed: an app call with only a name, a
      create, a new app's first write, once per conversation.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF FPC}{$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}{$ENDIF}
  SysUtils, Classes,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Config,
  PasClaw.Workspaces,
  PasClaw.Session.Store,
  PasClaw.Projects.Store,
  PasClaw.Projects.Tools,
  PasClaw.Projects.Links,
  PasClaw.Apps,
  PasClaw.Desktop.Events,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop,
  PasClaw.Tools.Sandbox,
  PasClaw.Tools.FS,
  PasClaw.Agent.Mode;

var
  Failures: Integer = 0;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Inc(Failures);
end;

procedure Ok(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok: ' + Msg) else Fail_(Msg);
end;

function Has(const Hay, Needle: string): Boolean;
begin
  Result := Pos(Needle, Hay) > 0;
end;

function AppFile(const Project, Rel: string): string;
begin
  Result := JoinPath(ProjectAppDir(Project), Rel);
end;

function Manifest(const Project: string): TJsonObject;
begin
  Result := JsonTryParse(ReadFileText(AppFile(Project, 'app.json')));
  if Result = nil then Result := TJsonObject.Create;
end;

function Call(const Args: string; out Err: string): string;
begin
  Result := Tool_Project(Args, Err);
end;

{ One field of the answer's "app" object (AppStatusJSON), as JSON text. }
function AppField(const Answer, Key: string): string;
var
  Root, App: TJsonObject;
begin
  Result := '';
  Root := JsonTryParse(Answer);
  if Root = nil then Exit;
  try
    App := Root.ChildObject('app');
    if App <> nil then
      try
        Result := App.GetRaw(Key, '');
        if (Result <> '') and (Result[1] = '"') then Result := App.GetStr(Key, '');
      finally
        App.Free;
      end;
  finally
    Root.Free;
  end;
end;

{ Every event queued for Sub, one JSON object per line. }
function DrainAll(Sub: TEventSubscriber): string;
var
  L: TStringList;
begin
  L := Sub.Drain(256);
  try
    Result := L.Text;
  finally
    L.Free;
  end;
end;

procedure TestWriteAndAnswer;
var
  Out_, Err: string;
  M, W: TJsonObject;
begin
  WriteLn('-- action="app" writes the files and app.json, and answers with the app''s state');
  CreateProject('Notes', 'notes-app', '', Err);
  Out_ := Call('{"action":"app","name":"notes-app","kind":"html","title":"Notes",' +
               '"files":{"index.html":"<!doctype html><p>v1</p><script src=\"pasclaw.js\"></script>",' +
               '"css/app.css":"body{margin:0}"},' +
               '"window":{"width":500,"height":400},"icon":"Notes"}', Err);
  Ok(Err = '', 'a new html app is accepted: ' + Err);
  Ok(Has(ReadFileText(AppFile('notes-app', 'index.html')), '<p>v1</p>') and
     (ReadFileText(AppFile('notes-app', 'css/app.css')) = 'body{margin:0}'),
     'its files land in projects/notes-app/app/, a subfolder included');
  M := Manifest('notes-app');
  try
    W := M.ChildObject('window');
    try
      Ok((M.GetStr('kind', '') = 'html') and (M.GetStr('entry', '') = 'index.html') and
         (M.GetStr('name', '') = 'Notes') and (W <> nil) and
         (W.GetInt('width', 0) = 500) and (W.GetInt('height', 0) = 400) and
         (W.GetStr('icon', '') = 'Notes'),
         'app.json names the kind, the default entry, the title, the window and icon: ' + M.ToJSON);
    finally
      W.Free;
    end;
  finally
    M.Free;
  end;
  Ok((AppField(Out_, 'servable') = 'true') and (AppField(Out_, 'ready') = 'true') and
     (AppField(Out_, 'url') = '/apps/notes-app/') and (AppField(Out_, 'kind') = 'html'),
     'the answer is the app''s state: servable, ready, its url');
  { The keyed URL the operator's UI frames an app from is not the model's
    business, and would not outlive the gateway process anyway. }
  Ok(not Has(Out_, AppFrameKey('notes-app')),
     'the url is the plain one -- the frame key stays out of the tool answer');
  Ok((AppField(Out_, 'runnable') = 'false') and Has(Out_, '"written"') and Has(Out_, 'app.css'),
     'and says what was written, and that a page app is not run: ' + Copy(Out_, 1, 300));
end;

procedure TestMerge;
var
  Out_, Err: string;
  M, W, P: TJsonObject;
  A: TJsonArray;
begin
  WriteLn('-- a later call merges: one file, or one field, changes that and nothing else');
  { What the desktop or a person may have put in the manifest by hand. }
  M := Manifest('notes-app');
  try
    M.PutStr('build', 'echo built');
    M.PutRaw('permissions', '{"network":["api.example.com:443"],"env":["NOTES_KEY"]}');
    WriteFileText(AppFile('notes-app', 'app.json'), M.ToJSON);
  finally
    M.Free;
  end;
  Out_ := Call('{"action":"app","name":"notes-app","files":{"index.html":"<p>v2</p>"}}', Err);
  Ok(Err = '', 'a call with only a file is accepted: ' + Err);
  Ok(ReadFileText(AppFile('notes-app', 'index.html')) = '<p>v2</p>', 'that file changes');
  Ok(ReadFileText(AppFile('notes-app', 'css/app.css')) = 'body{margin:0}', 'a file it did not name stays');
  Out_ := Call('{"action":"app","name":"notes-app","window":{"height":600}}', Err);
  Ok(Err = '', 'a call with only a window field is accepted: ' + Err);
  M := Manifest('notes-app');
  try
    W := M.ChildObject('window');
    P := M.ChildObject('permissions');
    try
      Ok((M.GetStr('kind', '') = 'html') and (M.GetStr('name', '') = 'Notes') and
         (M.GetStr('build', '') = 'echo built'),
         'the kind, the name and a hand-written build line survive: ' + M.ToJSON);
      Ok((W <> nil) and (W.GetInt('height', 0) = 600) and (W.GetInt('width', 0) = 500) and
         (W.GetStr('icon', '') = 'Notes'), 'the height changes, the width and icon stay');
      A := nil;
      if P <> nil then A := P.ChildArray('network');
      Ok((A <> nil) and (A.Count = 1) and (A.ItemStr(0, '') = 'api.example.com:443'),
         'the declared permissions stay');
      A.Free;
    finally
      W.Free;
      P.Free;
    end;
  finally
    M.Free;
  end;
  Out_ := Call('{"action":"app","name":"notes-app","permissions":{"env":["OTHER"]}}', Err);
  M := Manifest('notes-app');
  try
    Ok(Has(M.ToJSON, 'OTHER') and not Has(M.ToJSON, 'NOTES_KEY') and Has(M.ToJSON, 'api.example.com:443'),
       'a permissions list it names replaces that list only: ' + M.ToJSON);
  finally
    M.Free;
  end;
end;

procedure ExpectRefused(const Args, Why, Msg: string);
var
  Out_, Err: string;
begin
  Out_ := Call(Args, Err);
  if (Err = '') or ((Why <> '') and not Has(Err, Why)) then
    Fail_(Msg + ' -- err "' + Err + '", out ' + Copy(Out_, 1, 200))
  else
    WriteLn('  ok: ' + Msg);
end;

{ A lane that keeps the agent out of projects/, as a team agent's would. }
function NoProjectsLane(const CanonPath: string; out Reason: string): Boolean;
begin
  Result := Pos(PathDelim + 'projects' + PathDelim, CanonPath) = 0;
  if Result then Reason := '' else Reason := 'refused: outside this agent''s lane';
end;

procedure TestRefusalsLeaveNoProject;
begin
  WriteLn('-- a refused call for a new project leaves no project behind');
  ExpectRefused('{"action":"app","name":"ghost-kind","kind":"webapp"}',
                'unknown app kind', 'an unknown kind, for a new project, is refused');
  Ok(not ProjectExists('ghost-kind') and not DirectoryExists(ProjectDir('ghost-kind')),
     'and no project was made');
  ExpectRefused('{"action":"app","name":"ghost-path","kind":"html","files":{"../x.html":"x"}}',
                'inside the app folder', 'a path out of the folder, for a new project, is refused');
  Ok(not ProjectExists('ghost-path') and not DirectoryExists(ProjectDir('ghost-path')),
     'and no project was made');
  ExpectRefused('{"action":"app","name":"ghost-entry","kind":"html","files":{"other.html":"x"}}',
                'is not in the app folder', 'a missing entry, for a new project, is refused');
  Ok(not ProjectExists('ghost-entry'), 'and no project was made');
  OnLaneCheck := NoProjectsLane;
  try
    ExpectRefused('{"action":"app","name":"ghost-lane","kind":"html","files":{"index.html":"<p>x</p>"}}',
                  'lane', 'an agent whose lane keeps it out of projects/ is refused');
    Ok(not ProjectExists('ghost-lane') and not DirectoryExists(ProjectDir('ghost-lane')),
       'and no project record was made outside its lane');
  finally
    OnLaneCheck := nil;
  end;
end;

procedure TestRefusals;
var
  Before, Outside, Link, Err: string;
begin
  WriteLn('-- paths out of the folder, unknown kinds and a missing entry are refused, and write nothing');
  Before := ReadFileText(AppFile('notes-app', 'app.json'));
  ExpectRefused('{"action":"app","name":"notes-app","files":{"ok.txt":"x","../escape.html":"x"}}',
                'inside the app folder', '"../" is refused');
  Ok(not FileExists(AppFile('notes-app', 'ok.txt')) and
     not FileExists(JoinPath(ProjectDir('notes-app'), 'escape.html')),
     'and nothing of that call was written, the good file included');
  ExpectRefused('{"action":"app","name":"notes-app","files":{"/tmp/abs.html":"x"}}',
                'inside the app folder', 'an absolute path is refused');
  ExpectRefused('{"action":"app","name":"notes-app","files":{"a/../../x.html":"x"}}',
                'inside the app folder', 'a ".." in the middle is refused');
  ExpectRefused('{"action":"app","name":"notes-app","files":{"C:/x.html":"x"}}',
                'inside the app folder', 'a drive letter is refused');
  ExpectRefused('{"action":"app","name":"notes-app","files":{"a\\\\..\\\\x.html":"x"}}',
                'inside the app folder', 'a backslash path is refused');
  ExpectRefused('{"action":"app","name":"notes-app","entry":"../index.html"}',
                'inside the app folder', 'an entry outside the folder is refused');
  ExpectRefused('{"action":"app","name":"notes-app","kind":"webapp"}',
                'unknown app kind', 'an unknown kind is refused');
  ExpectRefused('{"action":"app","name":"notes-app","files":{"app.json":"{}"}}',
                'leave app.json out', 'app.json sent as a file is refused');
  ExpectRefused('{"action":"app","name":"notes-app","files":{"state.json":"{}"}}',
                'the user', 'the app''s saved data is not the model''s to write');
  ExpectRefused('{"action":"app","name":"notes-app","files":{"x.html":{"not":"text"}}}',
                'as a string', 'a file whose content is not text is refused');
  ExpectRefused('{"action":"app","name":"Bad Name","kind":"html"}',
                'not a project slug', 'a name that is not a slug is refused');
  Ok(ReadFileText(AppFile('notes-app', 'app.json')) = Before, 'none of those touched app.json');

  CreateProject('Bare', 'bare-app', '', Err);
  ExpectRefused('{"action":"app","name":"bare-app","files":{"index.html":"<p>x</p>"}}',
                'needs a "kind"', 'a new app with no kind is refused');
  ExpectRefused('{"action":"app","name":"bare-app","kind":"html","files":{"other.html":"<p>x</p>"}}',
                'is not in the app folder', 'a missing entry is refused');
  ExpectRefused('{"action":"app","name":"bare-app","kind":"fpc","entry":"main.pas","files":{"main.pas":"begin end."}}',
                'needs a "run"', 'a compiled app with no run command is refused');
  Ok(not FileExists(AppFile('bare-app', 'app.json')) and not FileExists(AppFile('bare-app', 'other.html')),
     'and the refused new app has no files');

{$IFDEF UNIX}
  { A link inside the app folder to a directory outside it: the path text
    is innocent, the place it lands is not. }
  Outside := JoinPath(GetHome, 'outside-target');
  ForceDirectories(Outside);
  ForceDirectories(ProjectAppDir('notes-app'));
  Link := AppFile('notes-app', 'out');
  if fpSymlink(PChar(Outside), PChar(Link)) <> 0 then
    Fail_('could not make the test link')
  else
  begin
    ExpectRefused('{"action":"app","name":"notes-app","files":{"out/x.html":"x"}}',
                  'through a link', 'a path through a symbolic link is refused');
    Ok(not FileExists(JoinPath(Outside, 'x.html')), 'and nothing landed where the link points');
    DeleteFile(Link);
  end;
{$ENDIF}
end;

procedure TestKindsAndCreate;
var
  Out_, Err: string;
begin
  WriteLn('-- a process app is runnable, not servable; a missing project is made');
  Out_ := Call('{"action":"app","name":"tally-app","title":"Tally","kind":"python",' +
               '"files":{"main.py":"print(1)"},"permissions":{"network":["example.com:443"]}}', Err);
  Ok(Err = '', 'a python app for a project that does not exist yet: ' + Err);
  Ok(ProjectExists('tally-app'), 'the project is made');
  Ok((AppField(Out_, 'servable') = 'false') and (AppField(Out_, 'runnable') = 'true') and
     (AppField(Out_, 'network') = 'example.com:443') and
     (AppField(Out_, 'run_command') = 'python3 main.py'),
     'its state: runnable, with its permissions and the command it would run: ' + Copy(Out_, 1, 400));
end;

procedure TestLinks;
var
  Sub, Watcher: TEventSubscriber;
  Ev, Err, Out_: string;
  S: TSession;
  R: TToolRegistry;
  Cfg: TToolLoopConfig;
  Disp: IToolDispatcher;
  Policy: TSandboxPolicy;
begin
  WriteLn('-- the conversation that builds an app is linked to its project, and the feed says so');
  Watcher := DesktopSubscribe(True);
  Sub := DesktopSubscribe;
  try
    Ok(DesktopSubscriberCount = 1, 'a passive reader is not counted as a desktop');
    Ok(DesktopPrimaryClient = Sub.ClientId, 'nor can it be the desktop a command names');
    Ok(Watcher.ClientId = '', 'and has no client id');

    { Through the tool loop, as a chat turn runs it: the session is the
      loop's SteeringKey. }
    R := TToolRegistry.Create;
    try
      RegisterProjectTools(R, True);
      RegisterFSTools(R);
      Cfg := Default(TToolLoopConfig);
      Cfg.Registry := R; Cfg.Mode := pmBuild; Cfg.Model := 'fake'; Cfg.MaxIterations := 1;
      Cfg.SteeringKey := 'chat-one';
      Disp := MakeLoopDispatcher(Cfg);
      Out_ := Disp.DispatchTool('project', '{"action":"app","name":"notes-app","files":{"index.html":"<p>v3</p>"}}', Err);
      Ok(Err = '', 'project app runs in an ordinary chat, unasked: ' + Err + ' ' + Copy(Out_, 1, 120));
      Ok(PendingSessionProject('chat-one') = 'notes-app', 'the chat is linked to the project');
      Ev := DrainAll(Watcher);
      Ok(Has(Ev, '"type":"session-project","project":"notes-app","session":"chat-one"'),
         'session-project is published: ' + Ev);
      Ok(Has(Ev, '"type":"app-updated","project":"notes-app","session":"chat-one"'),
         'app-updated is published, a passive reader gets it too');
      DrainAll(Sub);

      { A file tool writing into another project's app folder: the newest
        link wins. }
      Policy := Default(TSandboxPolicy);
      ConfigureSandbox(Policy, ActiveWorkspaceRoot);
      Out_ := Disp.DispatchTool('write_file',
        '{"path":"projects/tally-app/app/extra.py","content":"x = 1\n"}', Err);
      Ok(Err = '', 'write_file into an app folder: ' + Err);
      Ok(FileExists(AppFile('tally-app', 'extra.py')), 'the file is there');
      Ok(PendingSessionProject('chat-one') = 'tally-app', 'the newest project wins');
      Ev := DrainAll(Watcher);
      Ok(Has(Ev, '"type":"app-updated","project":"tally-app","session":"chat-one"'),
         'and its app-updated is published: ' + Ev);
      Out_ := Disp.DispatchTool('write_file', '{"path":"notes/plain.txt","content":"x"}', Err);
      Ev := DrainAll(Watcher);
      Ok((PendingSessionProject('chat-one') = 'tally-app') and not Has(Ev, 'app-updated'),
         'a file outside any app folder links nothing');
    finally
      R.Free;
    end;

    { The session file carries it from its next save. }
    S := TSession.Create('chat-one');
    try
      S.Save;
    finally
      S.Free;
    end;
    Ok(Has(ReadFileText(SessionPath('chat-one')), '"tally-app"'),
       'the session''s saved meta names the project');
    S := TSession.Create('chat-one');
    try
      Ok(S.Meta.Project = 'tally-app', 'and reads back');
    finally
      S.Free;
    end;
    Ok(ConversationProject('chat-one', '') = 'tally-app', 'ConversationProject reports the link');
    Ok(ConversationProject('desktop-notes-app', '') = 'notes-app',
       'a desktop-<project> chat is its project''s, implicitly');
    Ok((ConversationProject('desktop-shell', '') = '') and
       (ConversationProject('desktop-no-such-project', '') = '') and
       (ConversationProject('plain-chat', '') = ''),
       'the shell, a missing project and a plain chat have none');
    Ok(AppProjectOfPath('projects/notes-app/app') = 'notes-app', 'the app folder itself is the app''s');
    Ok(AppProjectOfPath('projects/notes-app/project.json') = '', 'the project''s manifest is not its app');
  finally
    DesktopUnsubscribe(Sub);
    DesktopUnsubscribe(Watcher);
  end;
end;

procedure TestRules;
var
  R: TToolRegistry;
  T: TTool;
  Cfg: TToolLoopConfig;
  Disp: IToolDispatcher;
  Out_, Err, Before: string;
  Ans: TJsonObject;
begin
  WriteLn('-- every chat has the project tool; the app rules come from it when needed');
  R := TToolRegistry.Create;
  try
    RegisterProjectTools(R, True);
    Ok(R.Find('project', T) and not T.AskOutsideAgents and not T.IsDeferred,
       'project is an ordinary tool in every chat''s list, not asked outside agents');
    { It rides in every model call of every chat: about 250 tokens, where
      carrying the rules made it about 1,000. 4 chars a token. }
    Ok(Length(T.Description) + Length(T.Schema) <= 1100,
       Format('its description and schema stay short: %d chars',
              [Length(T.Description) + Length(T.Schema)]));
    Ok(not Has(T.Description, 'pasclaw.getJSON') and not Has(T.Description, 'another origin'),
       'and leave the app rules out');
    Ok(Has(T.Description, 'action="app" with only "name"'),
       'it says how to get them: an app call with only a name');
    Ok(R.Find('task', T) and T.AskOutsideAgents, 'task still asks outside a standing agent');

    { As a chat runs it: the conversation is the loop's SteeringKey. }
    RegisterFSTools(R);
    Cfg := Default(TToolLoopConfig);
    Cfg.Registry := R; Cfg.Mode := pmBuild; Cfg.Model := 'fake'; Cfg.MaxIterations := 1;
    Cfg.SteeringKey := 'rules-chat';
    Disp := MakeLoopDispatcher(Cfg);

    Out_ := Disp.DispatchTool('project', '{"action":"app","name":"rules-demo"}', Err);
    Ok((Err = '') and Has(Out_, AppAuthoringRules),
       'an app call with only a name answers with the app rules: ' + Err + Copy(Out_, 1, 120));
    Ok(Has(Out_, 'no project "rules-demo" yet') and not ProjectExists('rules-demo'),
       'says there is no project yet, and makes none');

    Before := ReadFileText(AppFile('notes-app', 'app.json'));
    Out_ := Disp.DispatchTool('project', '{"action":"app","name":"notes-app"}', Err);
    Ok((Err = '') and Has(Out_, AppAuthoringRules) and Has(Out_, '"servable"'),
       'for an app that exists: its state, then the rules');
    Ok(ReadFileText(AppFile('notes-app', 'app.json')) = Before, 'and nothing is written');

    { Having had them, this conversation's first write is not sent them again. }
    Out_ := Disp.DispatchTool('project', '{"action":"app","name":"rules-demo","kind":"html",' +
      '"files":{"index.html":"<p>hi</p>"}}', Err);
    Ok((Err = '') and ProjectExists('rules-demo') and not Has(Out_, '"rules"'),
       'a conversation given the rules writes its new app without being sent them again: ' + Copy(Out_, 1, 200));

    { A conversation that skipped the rules call: its new app's first write
      brings them, once. }
    Cfg.SteeringKey := 'skipped-rules';
    Disp := MakeLoopDispatcher(Cfg);
    Out_ := Disp.DispatchTool('project', '{"action":"app","name":"rules-late","kind":"html",' +
      '"files":{"index.html":"<p>hi</p>"}}', Err);
    Ans := JsonTryParse(Out_);
    try
      Ok((Err = '') and (Ans <> nil) and Has(Ans.GetStr('rules', ''), AppAuthoringRules),
         'a conversation that skipped them gets the rules with its new app''s first write: ' + Copy(Out_, 1, 200));
      Ok((Ans <> nil) and (Ans.GetStr('project', '') = 'rules-late'),
         'and the answer is still the app''s JSON state');
    finally
      Ans.Free;
    end;
    Out_ := Disp.DispatchTool('project', '{"action":"app","name":"rules-late",' +
      '"files":{"index.html":"<p>hi again</p>"}}', Err);
    Ok((Err = '') and not Has(Out_, '"rules"'), 'but not with the next write');

    { create brings them too, to a conversation that has not had them. }
    Cfg.SteeringKey := 'create-chat';
    Disp := MakeLoopDispatcher(Cfg);
    Out_ := Disp.DispatchTool('project', '{"action":"create","title":"Rules Create"}', Err);
    Ok((Err = '') and Has(Out_, 'Created project') and Has(Out_, AppAuthoringRules),
       'a create answers with the app rules: ' + Copy(Out_, 1, 120));
    Out_ := Disp.DispatchTool('project', '{"action":"create","title":"Rules Create Two"}', Err);
    Ok((Err = '') and not Has(Out_, AppAuthoringRules), 'once per conversation');
  finally
    R.Free;
  end;

  { A call with no conversation of its own (a one-shot, MCP): always. }
  Out_ := Call('{"action":"app","name":"rules-nosession","kind":"html",' +
    '"files":{"index.html":"<p>x</p>"}}', Err);
  Ok((Err = '') and Has(Out_, '"rules"'), 'a call outside any conversation always gets them on a new app');
  Ok(Has(AppAuthoringRules, 'pasclaw.js') and Has(AppAuthoringRules, 'pasclaw.getJSON') and
     Has(AppAuthoringRules, 'another origin') and Has(AppAuthoringRules, 'projects/<name>/app/'),
     'the rules name the SDK, the CSP''s one-origin rule and where an app lives');
  Ok(Has(AppAuthoringRules, 'type="module"') and Has(AppAuthoringRules, 'import "./') and
     Has(AppAuthoringRules, 'fetch()'),
     'and say ES modules, imports and fetches of the app''s own files work');
end;


(* What gemini-3.5-flash sent, from a hosted gateway's transcript: the
   entry as "index_html" (and a stray "index": 1), then call after call
   with no "name" in the project's own desktop-<project> chat. *)
procedure TestForgiving;
var
  Out_, Err: string;
  R: TToolRegistry;
  Cfg: TToolLoopConfig;
  Disp: IToolDispatcher;
begin
  WriteLn('-- action="app" takes what a model actually sends');
  Out_ := Call('{"action":"app","name":"list-form","kind":"html","files":[' +
               '{"path":"index.html","content":"<p>list</p>"},' +
               '{"path":"js/app.js","content":"let a = `${1}`;"}]}', Err);
  Ok((Err = '') and (ReadFileText(AppFile('list-form', 'index.html')) = '<p>list</p>') and
     (ReadFileText(AppFile('list-form', 'js' + PathDelim + 'app.js')) = 'let a = `${1}`;'),
     'files as a list of {path, content} is written: ' + Err);

  Out_ := Call('{"action":"app","name":"gem-app","kind":"html","entry":"index.html",' +
               '"files":{"index":1,"index_html":"<p>gem</p>"}}', Err);
  Ok((Err = '') and (ReadFileText(AppFile('gem-app', 'index.html')) = '<p>gem</p>') and
     not FileExists(AppFile('gem-app', 'index')) and not FileExists(AppFile('gem-app', 'index_html')),
     'index_html is written as index.html, the stray "index": 1 dropped: ' + Err);
  Ok(Has(Out_, 'index_html -> index.html'), 'and the answer says so: ' + Copy(Out_, 1, 300));
  Out_ := Call('{"action":"app","name":"gem-app","files":{"read_me":"x","notes_txt":"n"}}', Err);
  Ok((Err = '') and FileExists(AppFile('gem-app', 'read_me')) and
     FileExists(AppFile('gem-app', 'notes.txt')),
     'only a known extension after the last "_" is put back: ' + Err);
  Out_ := Call('{"action":"app","name":"gem-app","files":{"style.css":"a{}","style_css":"b{}"}}', Err);
  Ok((Err = '') and (ReadFileText(AppFile('gem-app', 'style.css')) = 'a{}') and
     FileExists(AppFile('gem-app', 'style_css')),
     'nor one whose dotted name is sent too: ' + Err);

  (* And then "index" for index.html, the extension gone altogether (the
     same Gemini, the same app, once index_html was put right). *)
  Out_ := Call('{"action":"app","name":"bare-app","kind":"html","entry":"index.html",' +
               '"files":{"index":"<p>bare</p>"}}', Err);
  Ok((Err = '') and (ReadFileText(AppFile('bare-app', 'index.html')) = '<p>bare</p>') and
     not FileExists(AppFile('bare-app', 'index')),
     'the entry sent as "index" is written as index.html: ' + Err);
  Ok(Has(Out_, 'index -> index.html'), 'and the answer says so: ' + Copy(Out_, 1, 300));
  Out_ := Call('{"action":"app","name":"bare-app","files":{"index":"<p>two</p>","index.html":"<p>three</p>"}}', Err);
  Ok((Err = '') and (ReadFileText(AppFile('bare-app', 'index.html')) = '<p>three</p>') and
     FileExists(AppFile('bare-app', 'index')),
     'not when index.html is sent too: ' + Err);
  Out_ := Call('{"action":"app","name":"py-bare","kind":"python","files":{"main":"print(1)"}}', Err);
  Ok((Err = '') and FileExists(AppFile('py-bare', 'main.py')),
     'a python app''s "main" is its main.py: ' + Err);

  ExpectRefused('{"action":"app","name":"miss-app","kind":"html","files":{"app/index.html":"x"}}',
                'This call sent "app/index.html"', 'a missing entry names the paths the call sent');
  ExpectRefused('{"action":"app","name":"miss-app","kind":"html","files":{}}',
                'This call sent no files', 'and says when it sent none');
  ExpectRefused('{"action":"app","name":"miss-app","kind":"html","files":[{"path":"index.html"}]}',
                'needs a "path" and a "content"', 'a list entry with no content is refused');
  ExpectRefused('{"action":"app","name":"miss-app","kind":"html","files":"index.html"}',
                'is a list of', '"files" of another shape is refused');
  Ok(not ProjectExists('miss-app'), 'and the refusals made no project');

  ExpectRefused('{"action":"app","kind":"html","files":[{"path":"index.html","content":"x"}]}',
                'needs a "name"', 'outside a project''s conversation the name is still needed');

  R := TToolRegistry.Create;
  try
    RegisterProjectTools(R, True);
    Cfg := Default(TToolLoopConfig);
    Cfg.Registry := R; Cfg.Mode := pmBuild; Cfg.Model := 'fake'; Cfg.MaxIterations := 1;
    Cfg.SteeringKey := 'desktop-gem-app';
    Disp := MakeLoopDispatcher(Cfg);
    Out_ := Disp.DispatchTool('project', '{"action":"app","files":[{"path":"style.css","content":"c{}"}]}', Err);
    Ok((Err = '') and (ReadFileText(AppFile('gem-app', 'style.css')) = 'c{}'),
       'in desktop-gem-app a call with no name writes gem-app''s app: ' + Err);
    Out_ := Disp.DispatchTool('project', '{"action":"app","project":"list-form","files":[{"path":"b.txt","content":"b"}]}', Err);
    Ok((Err = '') and FileExists(AppFile('list-form', 'b.txt')),
       '"project" names the project too, over the conversation''s: ' + Err);
  finally
    R.Free;
  end;
end;

begin
  if GetEnvironmentVariable('PASCLAW_HOME') = '' then
  begin
    WriteLn('PASCLAW_HOME must point at a throwaway directory');
    Halt(2);
  end;
  ForceDirectories(ProjectsRoot);
  TestWriteAndAnswer;
  TestMerge;
  TestRefusals;
  TestRefusalsLeaveNoProject;
  TestKindsAndCreate;
  TestLinks;
  TestRules;
  TestForgiving;
  if Failures > 0 then
  begin
    WriteLn(IntToStr(Failures) + ' failure(s)');
    Halt(1);
  end;
  WriteLn('project app tests: all passed');
end.
