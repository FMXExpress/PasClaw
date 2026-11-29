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
    - the rules every chat gets are in the tool's description and name
      what the gateway enforces (the CSP, pasclaw.js).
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

procedure TestRules;
var
  R: TToolRegistry;
  T: TTool;
begin
  WriteLn('-- every chat has the rules: in the project tool''s description');
  R := TToolRegistry.Create;
  try
    RegisterProjectTools(R, True);
    Ok(R.Find('project', T) and not T.AskOutsideAgents, 'project is an ordinary tool, not asked outside agents');
    Ok(Has(T.Description, AppAuthoringRules), 'its description carries the app rules');
    Ok(R.Find('task', T) and T.AskOutsideAgents, 'task still asks outside a standing agent');
  finally
    R.Free;
  end;
  Ok(Has(AppAuthoringRules, 'pasclaw.js') and Has(AppAuthoringRules, 'pasclaw.getJSON') and
     Has(AppAuthoringRules, 'another origin') and Has(AppAuthoringRules, 'projects/<name>/app/'),
     'the rules name the SDK, the CSP''s one-origin rule and where an app lives');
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
  TestKindsAndCreate;
  TestRules;
  if Failures > 0 then
  begin
    WriteLn(IntToStr(Failures) + ' failure(s)');
    Halt(1);
  end;
  WriteLn('project app tests: all passed');
end.
