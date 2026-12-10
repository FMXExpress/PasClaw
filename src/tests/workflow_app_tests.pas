program workflow_app_tests;
(*
  A workflow made into an app (PasClaw.Workflow.App), without a network or
  a gateway:

    - the generator's output for each kind: html (index.html with one field
      per declared input that calls the app action `workflow`, nothing from
      another origin, the workflow's text escaped; app.json kind html, entry,
      "workflow"), python (workflow.py, main.py, the same page posting to
      main.py; app.json run `python3 main.py --port {port}`, permissions:
      the provider's and the HTTP MCP server's host:port, Replicate's API,
      and the NAMES of the keys), fpc and delphi (the Pascal export as the
      entry, inputs.json with every input empty, build.sh / build.bat naming
      PASCLAW_SRC and the source tree, a run line with --inputs-file);
    - no secret from the config is in any file of any kind;
    - MakeWorkflowApp: a free project name when the name is taken (name-2,
      name-3), never a suite app's name, the existing project untouched; an
      unknown workflow or kind refused; the files on disk, app.json read
      back by GetApp / AppWorkflowId;
    - RunWorkflowForApp's refusals and describe, and a body that names
      another workflow still describing its own;
    - RunWorkflowBounded: a run that finishes in time, and one that does
      not (answered at the bound, not when the run ends); a run keeps the
      file tools' workspace it was started in when the sandbox is
      repointed mid-run (a workspace switch);
    - CreateNewProject refuses a taken name, saying it is taken; eight
      MakeWorkflowApp calls at once for one name get eight projects.

  The python app's files are also written to $PASCLAW_HOME/pyapp, which the
  Makefile target compiles with python3 -m py_compile. The live half --
  the action and main.py running against a fake provider -- is
  src/tests/workflow_app_e2e.py.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF FPC}{$IFDEF UNIX}cthreads,{$ENDIF}{$ENDIF}
  SysUtils, Classes, DateUtils, SyncObjs,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Config,
  PasClaw.Tools.Sandbox,
  PasClaw.Projects.Store,
  PasClaw.Apps,
  PasClaw.Workflow,
  PasClaw.Workflow.Store,
  PasClaw.Workflow.Export,
  PasClaw.Workflow.App;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Why: string);
begin
  if not Cond then begin WriteLn('FAIL: ', Why); Inc(Failures); end;
end;

procedure CheckEq(const Got, Want, Why: string);
begin
  if Got <> Want then
  begin
    WriteLn('FAIL: ', Why);
    WriteLn('   got:  ', Got);
    WriteLn('   want: ', Want);
    Inc(Failures);
  end;
end;

function Has(const Needle, Hay: string): Boolean;
begin
  Result := Pos(Needle, Hay) > 0;
end;

function Count(const Needle, Hay: string): Integer;
var
  P: Integer;
  S: string;
begin
  Result := 0;
  S := Hay;
  P := Pos(Needle, S);
  while P > 0 do
  begin
    Inc(Result);
    S := Copy(S, P + Length(Needle), MaxInt);
    P := Pos(Needle, S);
  end;
end;

const
  SECRETS: array[0..3] of string = ('sk-UNIT-SECRET', 'ENV-UNIT-SECRET', 'HTTP-UNIT-SECRET', 'GW-UNIT-SECRET');

function NewCfg: TConfig;
begin
  Result := TConfig.Create;
  SetLength(Result.Providers, 1);
  Result.Providers[0].Name := 'fake';
  Result.Providers[0].Kind := 'openai';
  Result.Providers[0].APIBase := 'http://127.0.0.1:9/v1';
  Result.Providers[0].APIKey := 'sk-UNIT-SECRET';
  Result.Providers[0].Model := 'm1';
  Result.DefaultProvider := 'fake';
  Result.DefaultModel := 'm1';
  Result.Gateway.Token := 'GW-UNIT-SECRET';
  SetLength(Result.MCPServers, 2);
  Result.MCPServers[0].Name := 'fk';
  Result.MCPServers[0].Cmd := 'python3';
  Result.MCPServers[0].Args := 'server.py';
  Result.MCPServers[0].Env := 'FAKE_TOKEN=ENV-UNIT-SECRET;OTHER=x';
  Result.MCPServers[0].Enabled := True;
  Result.MCPServers[1].Name := 'remote';
  Result.MCPServers[1].Cmd := 'https://mcp.example.com/mcp';
  Result.MCPServers[1].Args := 'Bearer HTTP-UNIT-SECRET';
  Result.MCPServers[1].Enabled := True;
end;

{ A one-step llm workflow with a required and an optional input; its name
  and description carry HTML and a template mark. }
function SummSpec: TWorkflowSpec;
var
  Err: string;
begin
  if not ParseWorkflow(
    '{"id":"summ","name":"Summarize <b>It</b> @@FIELDS@@","description":"A \"topic\" & more",' +
    '"inputs":[{"name":"topic","type":"string","required":true},{"name":"count","type":"number"},' +
    '{"name":"loud","type":"boolean"}],' +
    '"outputs":[{"name":"summary","value":"{{nodes.ask}}"}],' +
    '"nodes":[{"id":"ask","tool":"llm","args":{"prompt":"Summarize {{inputs.topic}}"}}],"edges":[]}',
    Result, Err) then
    raise Exception.Create('SummSpec: ' + Err);
end;

{ Every kind a step can be: llm, an MCP tool on a stdio server and on an
  HTTP one, and replicate. }
function WideSpec: TWorkflowSpec;
var
  Err: string;
begin
  if not ParseWorkflow(
    '{"id":"wide","name":"wide","inputs":[{"name":"q","type":"string","required":true}],' +
    '"nodes":[{"id":"ask","tool":"llm","args":{"prompt":"{{inputs.q}}"}},' +
    '{"id":"echo","tool":"fk__echo","args":{"text":"{{nodes.ask}}"}},' +
    '{"id":"far","tool":"remote__lookup","args":{"q":"{{nodes.ask}}"}},' +
    '{"id":"pic","tool":"replicate","args":{"model":"owner/flux","input":{"prompt":"x"}}}],"edges":[]}',
    Result, Err) then
    raise Exception.Create('WideSpec: ' + Err);
end;

function FileOf(const Files: TWorkflowAppFiles; const Path: string; out Body: string): Boolean;
var
  i: Integer;
begin
  Body := '';
  for i := 0 to High(Files) do
    if Files[i].Path = Path then
    begin
      Body := Files[i].Body;
      Exit(True);
    end;
  Result := False;
end;

function Paths(const Files: TWorkflowAppFiles): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(Files) do
  begin
    if Result <> '' then Result := Result + ' ';
    Result := Result + Files[i].Path;
  end;
end;

procedure NoSecrets(const Files: TWorkflowAppFiles; const Kind: string);
var
  i, k: Integer;
begin
  for i := 0 to High(Files) do
    for k := Low(SECRETS) to High(SECRETS) do
      Check(not Has(SECRETS[k], Files[i].Body),
            Kind + ': ' + Files[i].Path + ' holds the secret ' + SECRETS[k]);
end;

function Manifest(const Files: TWorkflowAppFiles): TJsonObject;
var
  S: string;
begin
  Result := nil;
  if FileOf(Files, 'app.json', S) then Result := JsonTryParse(S);
  if Result = nil then Result := TJsonObject.Create;
end;

function ListText(O: TJsonObject; const Key: string): string;
var
  A: TJsonArray;
  i: Integer;
begin
  Result := '';
  A := O.ChildArray(Key);
  if A = nil then Exit;
  try
    for i := 0 to A.Count - 1 do
    begin
      if Result <> '' then Result := Result + ',';
      Result := Result + A.ItemStr(i, '');
    end;
  finally
    A.Free;
  end;
end;

function PermList(M: TJsonObject; const Key: string): string;
var
  P: TJsonObject;
begin
  Result := '';
  P := M.ChildObject('permissions');
  if P = nil then Exit;
  try
    Result := ListText(P, Key);
  finally
    P.Free;
  end;
end;

procedure TestKinds;
begin
  CheckEq(WorkflowAppKind(''), 'html', 'no kind is html');
  CheckEq(WorkflowAppKind('HTML'), 'html', 'kinds ignore case');
  CheckEq(WorkflowAppKind('python'), 'python', 'python');
  CheckEq(WorkflowAppKind('fpc'), 'fpc', 'fpc');
  CheckEq(WorkflowAppKind('delphi'), 'delphi', 'delphi');
  CheckEq(WorkflowAppKind('page'), '', 'page is not a kind a workflow makes');
  CheckEq(WorkflowAppKind('cobol'), '', 'an unknown kind');
end;

procedure TestHtml;
var
  Cfg: TConfig;
  Files: TWorkflowAppFiles;
  Err, Page: string;
  M: TJsonObject;
begin
  Cfg := NewCfg;
  try
    Check(WorkflowToApp(SummSpec, 'html', Cfg, '', Files, Err), 'html: ' + Err);
    CheckEq(Paths(Files), 'index.html app.json README.md', 'html: its files');
    NoSecrets(Files, 'html');
    Check(FileOf(Files, 'index.html', Page), 'html: index.html');
    CheckEq(IntToStr(Count(' data-input="', Page)), '3', 'html: one field per declared input');
    Check(Has('<textarea rows="2" id="in-0" name="topic" data-input="topic" data-type="string" required>', Page),
          'html: a required string input is a required text area');
    Check(Has('<input type="number" step="any" id="in-1" name="count" data-input="count" data-type="number">', Page),
          'html: a number input is a number field, not required');
    Check(Has('<input type="checkbox" id="in-2" name="loud" data-input="loud" data-type="boolean">', Page),
          'html: a boolean input is a checkbox');
    Check(Has('<script src="pasclaw.js"></script>', Page), 'html: loads the app SDK');
    Check(Has('var BACKEND = "pasclaw";', Page), 'html: runs through PasClaw');
    Check(Has('window.pasclaw.action("workflow", body)', Page), 'html: Run calls the app action "workflow"');
    Check(Has('call({ inputs: c.inputs })', Page), 'html: Run sends the inputs');
    Check(Has('call({ describe: true })', Page), 'html: the page asks for the workflow''s inputs when it opens');
    Check(not Has('@@', StringReplace(Page, 'fills the @@ marks', '', [])), 'html: every template mark is filled');
    Check(Has('<h1 id="wf-title">Summarize &lt;b&gt;It&lt;/b&gt; &#64;&#64;FIELDS&#64;&#64;</h1>', Page),
          'html: the workflow''s name is escaped text, and cannot form a mark');
    Check(Has('A &quot;topic&quot; &amp; more', Page), 'html: the description is escaped text');
    Check(not Has('src="http', Page) and not Has('href="http', Page) and not Has('url(http', Page) and
          not Has('@import', Page), 'html: nothing is loaded from another origin');
    M := Manifest(Files);
    try
      CheckEq(M.GetStr('kind', ''), 'html', 'html: app.json kind');
      CheckEq(M.GetStr('entry', ''), 'index.html', 'html: app.json entry');
      CheckEq(M.GetStr('workflow', ''), 'summ', 'html: app.json names the workflow');
      CheckEq(M.GetStr('name', ''), 'Summarize <b>It</b> @@FIELDS@@', 'html: app.json name');
      Check(not M.Has('run') and not M.Has('build') and not M.Has('permissions'),
            'html: nothing to run, nothing to declare');
    finally
      M.Free;
    end;
  finally
    Cfg.Free;
  end;
end;

procedure TestPython;
var
  Cfg: TConfig;
  Files: TWorkflowAppFiles;
  Err, S, Dir: string;
  M: TJsonObject;
  i: Integer;
begin
  Cfg := NewCfg;
  try
    Check(WorkflowToApp(SummSpec, 'python', Cfg, '', Files, Err), 'python: ' + Err);
    CheckEq(Paths(Files), 'workflow.py main.py index.html app.json .env.example README.md', 'python: its files');
    NoSecrets(Files, 'python');
    Check(FileOf(Files, 'workflow.py', S) and (S = ExportWorkflowPython(SummSpec, Cfg)),
          'python: workflow.py is the Python export');
    Check(FileOf(Files, 'main.py', S) and Has('import workflow', S) and Has('workflow.run_repeated(spec, clean)', S) and
          Has('ThreadingHTTPServer', S) and Has('"127.0.0.1"', S), 'python: main.py serves and runs the export');
    Check(FileOf(Files, 'index.html', S) and Has('var BACKEND = "http";', S) and not Has('pasclaw.js"></script>', S) and
          (Count(' data-input="', S) = 3), 'python: the same form, posting to main.py');
    Check(FileOf(Files, '.env.example', S) and Has('FAKE_API_KEY=' + sLineBreak, S), 'python: .env.example names the key');
    M := Manifest(Files);
    try
      CheckEq(M.GetStr('kind', ''), 'python', 'python: app.json kind');
      CheckEq(M.GetStr('entry', ''), 'main.py', 'python: app.json entry');
      CheckEq(M.GetStr('run', ''), 'python3 main.py --port {port}', 'python: app.json run, on a port PasClaw claims');
      CheckEq(M.GetStr('workflow', ''), 'summ', 'python: app.json names the workflow');
      CheckEq(PermList(M, 'network'), '127.0.0.1:9', 'python: declares the provider''s host');
      CheckEq(PermList(M, 'env'), 'FAKE_API_KEY', 'python: declares the name of the provider''s key');
    finally
      M.Free;
    end;

    { the python app's files for the Makefile's py_compile }
    Dir := JoinPath(GetHome, 'pyapp');
    ForceDirectories(Dir);
    for i := 0 to High(Files) do
      WriteFileText(JoinPath(Dir, Files[i].Path), Files[i].Body);

    { every kind of step: the hosts and the names it needs }
    Check(WorkflowToApp(WideSpec, 'python', Cfg, '', Files, Err), 'python wide: ' + Err);
    NoSecrets(Files, 'python wide');
    M := Manifest(Files);
    try
      CheckEq(PermList(M, 'network'), '127.0.0.1:9,api.replicate.com:443,mcp.example.com:443',
              'python: the provider, Replicate''s API and the HTTP MCP server');
      CheckEq(PermList(M, 'env'), 'FAKE_API_KEY,REPLICATE_API_TOKEN,FAKE_TOKEN,OTHER,MCP_REMOTE_AUTH',
              'python: key names -- provider, Replicate, the stdio server''s env, the HTTP server''s auth');
    finally
      M.Free;
    end;
  finally
    Cfg.Free;
  end;
end;

procedure TestPascalKinds;
var
  Cfg: TConfig;
  Files: TWorkflowAppFiles;
  Err, S: string;
  M: TJsonObject;
begin
  Cfg := NewCfg;
  try
    Check(WorkflowToApp(SummSpec, 'fpc', Cfg, '/src/pasclaw', Files, Err), 'fpc: ' + Err);
    CheckEq(Paths(Files), 'wf_summ.dpr inputs.json build.sh build.bat app.json README.md', 'fpc: its files');
    NoSecrets(Files, 'fpc');
    Check(FileOf(Files, 'wf_summ.dpr', S) and (S = ExportWorkflowPascal(SummSpec)), 'fpc: the entry is the Pascal export');
    Check(FileOf(Files, 'inputs.json', S), 'fpc: inputs.json');
    M := JsonTryParse(S);
    try
      Check((M <> nil) and M.Has('topic') and M.Has('count') and M.Has('loud') and (M.GetStr('topic', 'x') = ''),
            'fpc: inputs.json has every input, empty: ' + S);
    finally
      M.Free;
    end;
    Check(FileOf(Files, 'build.sh', S) and Has('SRC="${PASCLAW_SRC:-/src/pasclaw}"', S) and
          Has('-Fu"$SRC/src/pkg/*"', S) and Has('-FUunits -FE. wf_summ.dpr', S),
          'fpc: build.sh compiles against PASCLAW_SRC, else the source tree');
    Check(FileOf(Files, 'build.sh', S) and
          Has('-Fu"$SRC/vendor/TaurusTLS/Source" -Fu"$SRC/vendor/TaurusTLS/Source/Extra" -Fi"$SRC/vendor/TaurusTLS/Source"', S),
          'fpc: build.sh names TaurusTLS, so a TLS unit out of date in build/lib can be compiled again');
    Check(FileOf(Files, 'build.bat', S) and Has('set "PASCLAW_SRC=/src/pasclaw"', S) and Has('fpc -MDelphi', S),
          'fpc: build.bat for Windows');
    Check(FileOf(Files, 'README.md', S) and Has('Where the units come from', S) and Has('PASCLAW_SRC', S) and
          Has('/src/pasclaw', S) and Has('inputs.json', S), 'fpc: the README says where the units come from');
    M := Manifest(Files);
    try
      CheckEq(M.GetStr('kind', ''), 'fpc', 'fpc: app.json kind');
      CheckEq(M.GetStr('entry', ''), 'wf_summ.dpr', 'fpc: app.json entry');
      {$IFDEF MSWINDOWS}
      CheckEq(M.GetStr('build', ''), 'build.bat', 'fpc: app.json build');
      CheckEq(M.GetStr('run', ''), '"{dir}\wf_summ.exe" --inputs-file inputs.json', 'fpc: app.json run');
      {$ELSE}
      CheckEq(M.GetStr('build', ''), 'sh build.sh', 'fpc: app.json build');
      CheckEq(M.GetStr('run', ''), '"{dir}/wf_summ" --inputs-file inputs.json', 'fpc: app.json run');
      {$ENDIF}
      CheckEq(M.GetStr('workflow', ''), 'summ', 'fpc: app.json names the workflow');
      CheckEq(PermList(M, 'network'), '127.0.0.1:9', 'fpc: declares the provider''s host');
      CheckEq(PermList(M, 'env'), '', 'fpc: keys come from the PasClaw config, no env');
    finally
      M.Free;
    end;

    { no source tree known: the scripts need PASCLAW_SRC, and the README says so }
    Check(WorkflowToApp(SummSpec, 'fpc', Cfg, '', Files, Err), 'fpc, no tree: ' + Err);
    Check(FileOf(Files, 'build.sh', S) and Has('SRC="${PASCLAW_SRC:-}"', S) and Has('[ -z "$SRC" ]', S),
          'fpc: with no tree known, build.sh needs PASCLAW_SRC');
    Check(FileOf(Files, 'README.md', S) and Has('set PASCLAW_SRC', S), 'fpc: the README says to set PASCLAW_SRC');

    Check(WorkflowToApp(SummSpec, 'delphi', Cfg, 'C:\src\PasClaw', Files, Err), 'delphi: ' + Err);
    CheckEq(Paths(Files), 'wf_summ.dpr inputs.json build.bat app.json README.md', 'delphi: its files');
    NoSecrets(Files, 'delphi');
    Check(FileOf(Files, 'build.bat', S) and Has('dcc64 ', S) and Has('set "PASCLAW_SRC=C:\src\PasClaw"', S) and
          Has('%P%\workflow', S) and Has('wf_summ.dpr', S), 'delphi: build.bat compiles with dcc64 against the tree');
    M := Manifest(Files);
    try
      CheckEq(M.GetStr('kind', ''), 'delphi', 'delphi: app.json kind');
      CheckEq(M.GetStr('build', ''), 'build.bat', 'delphi: app.json build');
      CheckEq(M.GetStr('run', ''), '"{dir}' + PathDelim + 'wf_summ.exe" --inputs-file inputs.json', 'delphi: app.json run');
    finally
      M.Free;
    end;

    Check(not WorkflowToApp(SummSpec, 'cobol', Cfg, '', Files, Err) and Has('unknown app kind "cobol"', Err),
          'an unknown kind is refused');
  finally
    Cfg.Free;
  end;
end;

procedure TestMakeApp;
var
  Cfg: TConfig;
  Spec: TWorkflowSpec;
  Err, Project, Kind: string;
  Info: TAppInfo;
  N: Integer;
  Taken: Boolean;
begin
  Cfg := NewCfg;
  try
    Spec := SummSpec;
    Spec.Name := 'Summarize It';
    Check(SaveWorkflow(Spec, Err), 'save summ: ' + Err);
    { a project already has the name the workflow's would get }
    Check(CreateProject('Summarize It', 'summarize-it', '', Err) <> '', 'the taken project: ' + Err);
    WriteFileText(JoinPath(ProjectAppDir('summarize-it'), 'app.json'), '{"kind":"page","entry":"mine.html"}');

    CheckEq(FreeProjectSlug('summarize-it', N), 'summarize-it-2', 'a taken name gets -2');
    CheckEq(IntToStr(N), '2', 'and says which number');
    CheckEq(FreeProjectSlug('notes', N), 'notes-2', 'a suite app''s name is never taken for a workflow app');

    Check(MakeWorkflowApp('summ', '', '', Cfg, Project, Kind, Err), 'make the app: ' + Err);
    CheckEq(Project, 'summarize-it-2', 'the app gets a free project name');
    CheckEq(Kind, 'html', 'the default kind is html');
    CheckEq(ReadFileText(JoinPath(ProjectAppDir('summarize-it'), 'app.json')), '{"kind":"page","entry":"mine.html"}',
            'the project that had the name is untouched');
    Check(GetApp(Project, Info) and Info.Exists and (Info.Kind = akHtml) and Info.EntryExists,
          'the app reads back: an html app with its entry');
    CheckEq(AppWorkflowId(Project), 'summ', 'the app names its workflow');
    CheckEq(AppWorkflowId('summarize-it'), '', 'an app made otherwise names none');
    Check(FileExists(JoinPath(ProjectAppDir(Project), 'README.md')), 'its README is written');

    Check(MakeWorkflowApp('summ', 'python', '', Cfg, Project, Kind, Err), 'again, python: ' + Err);
    CheckEq(Project, 'summarize-it-3', 'and again: -3');
    Check(FileExists(JoinPath(ProjectAppDir(Project), 'main.py')) and
          FileExists(JoinPath(ProjectAppDir(Project), 'workflow.py')), 'the python app''s files are written');

    Check(MakeWorkflowApp('summ', 'fpc', 'My Pascal Tool', Cfg, Project, Kind, Err), 'named: ' + Err);
    CheckEq(Project, 'my-pascal-tool', 'a project name given is used');
    Check(MakeWorkflowApp('summ', 'html', 'Notes', Cfg, Project, Kind, Err), 'named notes: ' + Err);
    CheckEq(Project, 'notes-2', 'a suite app''s name given is moved on');

    Check(not MakeWorkflowApp('nope', 'html', '', Cfg, Project, Kind, Err) and (Project = ''),
          'an unknown workflow is refused');
    Check(not MakeWorkflowApp('summ', 'cobol', '', Cfg, Project, Kind, Err) and Has('unknown app kind', Err),
          'an unknown kind is refused');
    Check(not ProjectExists('summarize-it-5'), 'and a refusal makes no project');

    Check(CreateNewProject('Summarize It', 'summarize-it', '', Taken, Err) = '', 'a taken name is not claimed');
    Check(Taken and Has('already exists', Err), 'and says it is taken: ' + Err);
    CheckEq(CreateNewProject('Fresh One', '', '', Taken, Err), 'fresh-one', 'a free name is claimed');
    Check(not Taken and FileExists(JoinPath(ProjectDir('fresh-one'), 'project.json')),
          'with its manifest');
  finally
    Cfg.Free;
  end;
end;

type
  { One of several asking for the same project name at the same moment }
  TRacer = class(TThread)
  private
    FGo: TEvent;
  public
    Project, Err: string;
    Ok: Boolean;
    constructor Create(AGo: TEvent);
  protected
    procedure Execute; override;
  end;

constructor TRacer.Create(AGo: TEvent);
begin
  inherited Create(True);
  FGo := AGo;
end;

procedure TRacer.Execute;
var
  Cfg: TConfig;
  Kind: string;
begin
  Cfg := NewCfg;
  try
    FGo.WaitFor(10000);
    Ok := MakeWorkflowApp('summ', 'html', 'Race App', Cfg, Project, Kind, Err);
  finally
    Cfg.Free;
  end;
end;

procedure TestRaceForName;
const
  Count = 8;
var
  Go: TEvent;
  Racers: array[0..Count - 1] of TRacer;
  Seen: TStringList;
  i: Integer;
begin
  Go := TEvent.Create(nil, True, False, '');
  Seen := TStringList.Create;
  try
    for i := 0 to Count - 1 do
    begin
      Racers[i] := TRacer.Create(Go);
      Racers[i].Start;
    end;
    Go.SetEvent;
    for i := 0 to Count - 1 do
    begin
      Racers[i].WaitFor;
      Check(Racers[i].Ok, 'racer ' + IntToStr(i) + ' made its app: ' + Racers[i].Err);
      Check(Seen.IndexOf(Racers[i].Project) < 0,
            'racer ' + IntToStr(i) + ' got a project of its own, not ' + Racers[i].Project + ' again');
      Seen.Add(Racers[i].Project);
      Racers[i].Free;
    end;
    CheckEq(IntToStr(Seen.Count), IntToStr(Count), 'one project per request');
  finally
    Seen.Free;
    Go.Free;
  end;
end;

procedure TestRunForApp;
var
  Status: Integer;
  Answer: string;
  O, Step: TJsonObject;
  A: TJsonArray;
begin
  RunWorkflowForApp('nope', '{"inputs":{}}', 5000, Status, Answer);
  CheckEq(IntToStr(Status), '404', 'an app whose workflow is gone: 404');

  RunWorkflowForApp('summ', 'not json', 5000, Status, Answer);
  CheckEq(IntToStr(Status), '400', 'a body that is not JSON: 400');
  RunWorkflowForApp('summ', '{"inputs":"topic"}', 5000, Status, Answer);
  CheckEq(IntToStr(Status), '400', '"inputs" that is not an object: 400');
  RunWorkflowForApp('summ', '{"inputs":{"topic":"  "}}', 5000, Status, Answer);
  Check((Status = 400) and Has('missing required input(s): topic', Answer), 'a blank required input: 400, named');

  { describe: its own workflow, whatever the body names }
  RunWorkflowForApp('summ', '{"describe":true,"workflow":"other","id":"other"}', 5000, Status, Answer);
  CheckEq(IntToStr(Status), '200', 'describe: 200');
  O := JsonTryParse(Answer);
  try
    Check((O <> nil) and (O.GetStr('id', '') = 'summ') and (O.GetStr('name', '') = 'Summarize It'),
          'describe answers the app''s own workflow: ' + Answer);
    if O <> nil then
    begin
      A := O.ChildArray('inputs');
      try
        Step := nil;
        if (A <> nil) and (A.Count = 3) then Step := A.ItemObject(0);
        Check((Step <> nil) and (Step.GetStr('name', '') = 'topic') and Step.GetBool('required', False),
              'describe lists the inputs');
        Step.Free;
      finally
        A.Free;
      end;
      CheckEq(ListText(O, 'outputs'), 'summary', 'describe lists the outputs');
    end;
  finally
    O.Free;
  end;

  { It runs: this harness has no provider config, so the llm step fails --
    answered as a run that failed at that step, not as an error. }
  RunWorkflowForApp('summ', '{"inputs":{"topic":"cats"},"workflow":"other","nodes":[{"id":"x","tool":"shell_exec"}]}',
                    20000, Status, Answer);
  CheckEq(IntToStr(Status), '200', 'a run answers 200');
  O := JsonTryParse(Answer);
  try
    Check((O <> nil) and not O.GetBool('ok', True) and (O.GetStr('workflow', '') = 'summ') and
          not Has('shell_exec', Answer),
          'the run is the app''s own workflow and its own steps, never ones the body sends: ' + Answer);
    if O <> nil then
    begin
      A := O.ChildArray('nodes');
      try
        Step := nil;
        if (A <> nil) and (A.Count = 1) then Step := A.ItemObject(0);
        Check((Step <> nil) and (Step.GetStr('node', '') = 'ask') and not Step.GetBool('ok', True),
              'its one step ran and failed: ' + Answer);
        Step.Free;
      finally
        A.Free;
      end;
    end;
  finally
    O.Free;
  end;
end;

function FastCaller(const ToolName, ArgsJSON: string;
  out ResultText, ResultJSON, ErrMsg: string): Boolean;
begin
  ResultText := 'did ' + ToolName;
  ResultJSON := '';
  ErrMsg := '';
  Result := True;
end;

function SlowCaller(const ToolName, ArgsJSON: string;
  out ResultText, ResultJSON, ErrMsg: string): Boolean;
begin
  Sleep(1500);
  ResultText := 'late';
  ResultJSON := '';
  ErrMsg := '';
  Result := True;
end;

procedure TestBounded;
var
  Ok, Done: Boolean;
  Res: TWorkflowNodeResultArray;
  Err: string;
  T0: TDateTime;
  Ms: Int64;
begin
  Done := RunWorkflowBounded(SummSpec, '{"topic":"x"}', FastCaller, 5000, Ok, Res, Err);
  Check(Done and Ok and (Length(Res) = 1) and (Res[0].Text = 'did llm'), 'a quick run finishes in time: ' + Err);
  T0 := Now;
  Done := RunWorkflowBounded(SummSpec, '{"topic":"x"}', SlowCaller, 200, Ok, Res, Err);
  Ms := MilliSecondsBetween(Now, T0);
  Check(not Done and not Ok and (Length(Res) = 0), 'a run past its bound is reported as not finished');
  Check(Ms < 1200, 'and the answer comes at the bound (' + IntToStr(Ms) + ' ms), not when the run ends');
  Sleep(1600);    { let the slow run end before the process does }
end;

procedure PointSandboxAt(const Dir: string);
var
  Pol: TSandboxPolicy;
begin
  Pol.RestrictToWorkspace       := False;
  Pol.AllowReadOutsideWorkspace := True;
  Pol.Workspace                 := '';
  SetLength(Pol.AllowReadPaths, 0);
  SetLength(Pol.AllowWritePaths, 0);
  SetLength(Pol.CustomShellDeny, 0);
  Pol.ShellDenyEnabled          := False;
  Pol.BlockPrivateNetworks      := True;
  ForceDirectories(Dir);
  ConfigureSandbox(Pol, Dir);
end;

procedure PinWorkspaceToTestHome;
begin
  PointSandboxAt(JoinPath(GetHome, 'workspace'));
end;

var
  SeenBefore, SeenAfter: string;

{ A step that looks where its files would go, then has the operator switch
  workspace under it -- the sandbox repointed for the whole process, as
  the gateway does on a switch -- and looks again. }
function SwitchingCaller(const ToolName, ArgsJSON: string;
  out ResultText, ResultJSON, ErrMsg: string): Boolean;
begin
  SeenBefore := CurrentWorkspace;
  PointSandboxAt(JoinPath(GetHome, 'other-workspace'));
  SeenAfter := CurrentWorkspace;
  ResultText := 'switched';
  ResultJSON := '';
  ErrMsg := '';
  Result := True;
end;

procedure TestPinnedRun;
var
  Ok, Done: Boolean;
  Res: TWorkflowNodeResultArray;
  Err, Mine: string;
begin
  Mine := CurrentWorkspace;
  Done := RunWorkflowBounded(SummSpec, '{"topic":"x"}', SwitchingCaller, 5000, Ok, Res, Err);
  Check(Done and Ok, 'the switching run finishes: ' + Err);
  CheckEq(SeenBefore, Mine, 'the run starts in the workspace it was asked in');
  CheckEq(SeenAfter, Mine, 'and stays there when the workspace is switched under it');
  Check(CurrentWorkspace <> Mine, 'while the process did move (the test switched it)');
  PinWorkspaceToTestHome;
end;

begin
  PinWorkspaceToTestHome;
  TestKinds;
  TestHtml;
  TestPython;
  TestPascalKinds;
  TestMakeApp;
  TestRunForApp;
  TestRaceForName;
  TestBounded;
  TestPinnedRun;
  if Failures = 0 then WriteLn('workflow_app_tests: OK')
  else begin WriteLn('workflow_app_tests: ', Failures, ' failure(s)'); Halt(1); end;
end.
