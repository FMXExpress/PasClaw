(*
  PasClaw.Workflow.App - a saved workflow made into an app: a PasClaw project
  whose app (projects/<name>/app/) runs that workflow, opened on the desktop
  like any other app.

    html     (the default) index.html: a form built from the workflow's
             declared inputs and a Run button that calls the app action
             `workflow` (PasClaw.Gateway.Desktop). That action runs the
             workflow app.json names -- the saved one, as it is now -- through
             the same dispatch and gates as the gateway's run route, bounded
             in time (RunWorkflowForApp). The app holds no copy of the steps:
             edit the workflow and the app runs the new version, and the page
             asks for the workflow's inputs when it opens.
    python   workflow.py (the Python export) and main.py, which serves the
             same page on 127.0.0.1:{port} and runs the workflow in its own
             process. app.json declares the hosts the steps call
             (permissions.network) and the NAMES of the keys they read
             (permissions.env).
    fpc      the Object Pascal export (wf_<id>.dpr) as the entry; build.sh or
    delphi   build.bat compiles it against PasClaw's own SOURCE tree
             (PASCLAW_SRC, else the checkout this binary was built in); run
             starts the console program with its inputs from inputs.json.

  Every app's app.json names the workflow it was made from ("workflow").
  Nothing secret is written: the exports name environment variables, never
  values (PasClaw.Workflow.Export), and .env.example lists names only.

  MakeWorkflowApp picks a project name no project has (name, name-2, ...),
  because CreateProject returns an existing project of the same name as it
  is -- writing into it would overwrite someone's app. It claims the name
  with CreateNewProject, so two requests at once cannot both get it.

  A run for an app keeps the workspace it was asked in, both the store's
  (SetThreadWorkspace) and the file tools' (SetThreadSandboxWorkspace):
  the operator switching workspace meanwhile must not send its reads and
  writes, or its output files, into the other one.
*)
unit PasClaw.Workflow.App;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Config,
  PasClaw.Workflow;

type
  TWorkflowAppFile = record
    Path: string;    { inside the app folder, '/'-separated }
    Body: string;
  end;
  TWorkflowAppFiles = array of TWorkflowAppFile;

const
  { How long the app action `workflow` waits for a run. }
  WORKFLOW_APP_RUN_TIMEOUT_MS = 10 * 60 * 1000;

{ The kind the generator makes for Kind: html (also for ''), python, fpc or
  delphi; '' for any other. }
function WorkflowAppKind(const Kind: string): string;

{ The PasClaw source tree the fpc and delphi kinds compile against:
  $PASCLAW_SRC when it holds PasClaw's sources, else the checkout this
  binary was built in (<tree>/build/pasclaw), else ''. }
function PasClawSourceDir: string;

{ The app folder's files for Spec as Kind, app.json among them. SrcDir is
  the source tree the fpc / delphi build scripts default to ('' = unknown:
  they then need PASCLAW_SRC). False with Err for an unknown kind. }
function WorkflowToApp(const Spec: TWorkflowSpec; const Kind: string; Cfg: TConfig;
  const SrcDir: string; out Files: TWorkflowAppFiles; out Err: string): Boolean;

{ What an app of Spec as Kind declares: the hosts (host:port) its steps
  call and, for the python kind, the NAMES of the environment variables its
  keys come from. Never a value. }
procedure WorkflowAppPermissions(const Spec: TWorkflowSpec; const Kind: string;
  Cfg: TConfig; Network, Env: TStrings);

{ A project slug no project has, and not one of the suite's apps (their
  names carry app actions of their own): Base, else Base-2, Base-3, ...
  N is the number used (1 for Base itself). }
function FreeProjectSlug(const Base: string; out N: Integer): string;

{ Make workflow Id an app: load it, pick a free project name (ProjectName,
  else the workflow's name), create the project and write the app. Project
  is the slug made, AppKind the kind. Open desktops are told
  (PublishProjects by CreateNewProject, then PublishProject). }
function MakeWorkflowApp(const Id, Kind, ProjectName: string; Cfg: TConfig;
  out Project, AppKind, Err: string): Boolean;

(* What the app action `workflow` does for an app whose app.json names
   workflow Id. Body is the action's request body:

     {"inputs": {"name": "value", ...}}  runs the workflow through
         WorkflowDispatch -- the headless gate, as the gateway's run route
         -- on a thread of its own, waiting at most TimeoutMs. Declared
         outputs are written to the workspace as `pasclaw workflow run`
         writes them. One run of a workflow at a time: another is 429.
     {"describe": true}  its name, description, inputs and outputs.

   Nothing else in Body is read: the workflow is Id, never one the app
   names, and its steps are the saved ones. Status: 200 (it ran: "ok" says
   whether it succeeded), 400, 404, 429, 504 (not finished in time). Answer
   is JSON. *)
procedure RunWorkflowForApp(const Id, Body: string; TimeoutMs: Integer;
  out Status: Integer; out Answer: string);

{ Run Spec with Caller on a thread of its own and wait at most TimeoutMs.
  True when it finished in time (Ok, Results and Err are then the run's);
  False when it did not -- the run goes on in the background and its result
  is dropped. Exposed for tests. }
function RunWorkflowBounded(const Spec: TWorkflowSpec; const InputsJSON: string;
  Caller: TWorkflowToolCallerFn; TimeoutMs: Integer; out Ok: Boolean;
  out Results: TWorkflowNodeResultArray; out Err: string): Boolean;

implementation

uses
  SyncObjs,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Workspaces,          { a run keeps the workspace it was started in }
  PasClaw.Tools.Sandbox,       { ... and the file tools' workspace with it }
  PasClaw.Projects.Store,      { CreateNewProject, ProjectExists, SanitizeName }
  PasClaw.Apps,                { IsSafeAppRelPath }
  PasClaw.Suite,               { SuiteApps -- names that carry actions }
  PasClaw.Suite.Mail,          { MailProject }
  PasClaw.Desktop.Events,      { PublishProject }
  PasClaw.Workflow.Store,      { LoadWorkflow }
  PasClaw.Workflow.Export,
  PasClaw.Workflow.Dispatch,   { WorkflowDispatch }
  PasClaw.Workflow.Tools;      { WriteRunOutputs }

{ ---------- text ---------- }

{ HTML text: & < > " ' escaped, and @ too, so a value can never form one of
  the page template's @@ marks. }
function HtmlEsc(const S: string): string;
begin
  Result := StringReplace(S, '&', '&amp;', [rfReplaceAll]);
  Result := StringReplace(Result, '<', '&lt;', [rfReplaceAll]);
  Result := StringReplace(Result, '>', '&gt;', [rfReplaceAll]);
  Result := StringReplace(Result, '"', '&quot;', [rfReplaceAll]);
  Result := StringReplace(Result, '''', '&#39;', [rfReplaceAll]);
  Result := StringReplace(Result, '@', '&#64;', [rfReplaceAll]);
end;

{ A one-line text for a comment or a README: control characters as spaces. }
function OneLine(const S: string): string;
var
  i: Integer;
begin
  Result := S;
  for i := 1 to Length(Result) do
    if Ord(Result[i]) < 32 then Result[i] := ' ';
end;

{ Inside "..." in sh: \ " $ ` escaped. }
function ShQ(const S: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 1 to Length(S) do
  begin
    if CharInSet(S[i], ['\', '"', '$', '`']) then Result := Result + '\';
    Result := Result + S[i];
  end;
end;

{ Inside "..." in cmd: % doubled, and no quote or line break (neither can be
  in a path cmd would accept). }
function BatQ(const S: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 1 to Length(S) do
    if S[i] = '%' then Result := Result + '%%'
    else if not CharInSet(S[i], ['"', #10, #13]) then Result := Result + S[i];
end;

function ErrJSON(const Msg: string): string;
var
  O: TJsonObject;
begin
  O := TJsonObject.Create;
  try
    O.PutStr('error', Msg);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

procedure AddOnce(L: TStrings; const S: string);
begin
  if (S <> '') and (L.IndexOf(S) < 0) then L.Add(S);
end;

procedure AddFile(var Files: TWorkflowAppFiles; const Path, Body: string);
begin
  SetLength(Files, Length(Files) + 1);
  Files[High(Files)].Path := Path;
  Files[High(Files)].Body := Body;
end;

{ ---------- the embedded templates ---------- }

procedure AddAppMain(L: TStringList);
begin
  {$I PasClaw.Workflow.App.Main.inc}
end;

procedure AddAppPage(L: TStringList);
begin
  {$I PasClaw.Workflow.App.Page.inc}
end;

function WorkflowTitle(const Spec: TWorkflowSpec): string;
begin
  Result := Trim(Spec.Name);
  if Result = '' then Result := Spec.Id;
end;

{ One field per declared input; the page's script builds the same markup
  when the workflow's inputs have changed since (fieldFor). }
function InputFieldHTML(const Inp: TWorkflowInput; Index: Integer): string;
var
  T, Id, Attrs, Req, Ctl: string;
begin
  T := LowerCase(Trim(Inp.InputType));
  if T = '' then T := 'string';
  Id := 'in-' + IntToStr(Index);
  Attrs := ' id="' + Id + '" name="' + HtmlEsc(Inp.Name) + '" data-input="' + HtmlEsc(Inp.Name) +
           '" data-type="' + HtmlEsc(T) + '"';
  if Inp.Required then Attrs := Attrs + ' required';
  if (T = 'number') or (T = 'integer') then Ctl := '<input type="number" step="any"' + Attrs + '>'
  else if (T = 'boolean') or (T = 'bool') then Ctl := '<input type="checkbox"' + Attrs + '>'
  else if T = 'url' then Ctl := '<input type="url"' + Attrs + '>'
  else Ctl := '<textarea rows="2"' + Attrs + '></textarea>';
  if Inp.Required then Req := '<span class="req"> *</span>' else Req := '';
  Result := '<div class="field" data-field="' + HtmlEsc(Inp.Name) + '"><label for="' + Id + '">' +
            HtmlEsc(Inp.Name) + Req + '<span class="type">' + HtmlEsc(T) + '</span></label>' + Ctl + '</div>';
end;

{ The page: "pasclaw" runs through the app action (an html app), "http"
  posts to main.py (a python app). }
function AppPage(const Spec: TWorkflowSpec; const Backend: string): string;
var
  L: TStringList;
  Fields, SDK: string;
  i, N: Integer;
begin
  L := TStringList.Create;
  try
    AddAppPage(L);
    Result := L.Text;
  finally
    L.Free;
  end;
  Fields := '';
  N := 0;
  for i := 0 to High(Spec.Inputs) do
    if Trim(Spec.Inputs[i].Name) <> '' then
    begin
      if Fields <> '' then Fields := Fields + sLineBreak;
      Fields := Fields + InputFieldHTML(Spec.Inputs[i], N);
      Inc(N);
    end;
  if Fields = '' then Fields := '<p class="noinputs">This workflow takes no inputs.</p>';
  if Backend = 'pasclaw' then SDK := '<script src="pasclaw.js"></script>' else SDK := '';
  { The structural marks first, the user's text last and escaped (no @),
    so nothing inserted is ever read as a mark. }
  Result := StringReplace(Result, '@@SDK@@', SDK, [rfReplaceAll]);
  Result := StringReplace(Result, '@@BACKEND@@', Backend, [rfReplaceAll]);
  Result := StringReplace(Result, '@@FIELDS@@', Fields, [rfReplaceAll]);
  Result := StringReplace(Result, '@@TITLE@@', HtmlEsc(WorkflowTitle(Spec)), [rfReplaceAll]);
  Result := StringReplace(Result, '@@DESC@@', HtmlEsc(Spec.Description), [rfReplaceAll]);
end;

function AppMain: string;
var
  L: TStringList;
begin
  L := TStringList.Create;
  try
    AddAppMain(L);
    Result := L.Text;
  finally
    L.Free;
  end;
end;

{ ---------- kinds ---------- }

function WorkflowAppKind(const Kind: string): string;
var
  K: string;
begin
  K := LowerCase(Trim(Kind));
  if (K = '') or (K = 'html') then Result := 'html'
  else if (K = 'python') or (K = 'py') then Result := 'python'
  else if (K = 'fpc') or (K = 'freepascal') or (K = 'pascal') then Result := 'fpc'
  else if K = 'delphi' then Result := 'delphi'
  else Result := '';
end;

function IsPasClawSourceDir(const Dir: string): Boolean;
begin
  Result := (Dir <> '') and
    FileExists(JoinPath(JoinPath(JoinPath(JoinPath(Dir, 'src'), 'pkg'), 'workflow'),
                        'PasClaw.Workflow.Standalone.pas'));
end;

function PasClawSourceDir: string;
begin
  Result := Trim(GetEnvironmentVariable('PASCLAW_SRC'));
  if IsPasClawSourceDir(Result) then
    Exit(ExcludeTrailingPathDelimiter(ExpandFileName(Result)));
  { <tree>/build/pasclaw: the tree is two folders up from the binary }
  Result := ExtractFileDir(ExtractFileDir(ExpandFileName(ParamStr(0))));
  if IsPasClawSourceDir(Result) then Exit;
  Result := '';
end;

{ ---------- permissions ---------- }

{ host:port of an http(s) URL; the user part (user:password@) is never
  kept. '' when it is not a URL. }
function HostPortOf(const URL: string): string;
var
  S, Scheme, Host, Port: string;
  P: Integer;
begin
  Result := '';
  S := Trim(URL);
  P := Pos('://', S);
  if P = 0 then Exit;
  Scheme := LowerCase(Copy(S, 1, P - 1));
  S := Copy(S, P + 3, MaxInt);
  P := Pos('/', S);
  if P > 0 then S := Copy(S, 1, P - 1);
  P := Pos('?', S);
  if P > 0 then S := Copy(S, 1, P - 1);
  P := Pos('#', S);
  if P > 0 then S := Copy(S, 1, P - 1);
  P := Pos('@', S);
  while P > 0 do
  begin
    S := Copy(S, P + 1, MaxInt);
    P := Pos('@', S);
  end;
  if S = '' then Exit;
  Port := '';
  if S[1] = '[' then
  begin
    P := Pos(']', S);
    if P = 0 then Exit;
    Host := Copy(S, 1, P);
    if Copy(S, P + 1, 1) = ':' then Port := Copy(S, P + 2, MaxInt);
  end
  else
  begin
    P := Pos(':', S);
    if P > 0 then
    begin
      Host := Copy(S, 1, P - 1);
      Port := Copy(S, P + 1, MaxInt);
    end
    else
      Host := S;
  end;
  if Host = '' then Exit;
  if Port = '' then
  begin
    if Scheme = 'https' then Port := '443'
    else if Scheme = 'http' then Port := '80';
  end;
  Result := LowerCase(Host);
  if Port <> '' then Result := Result + ':' + Port;
end;

procedure WorkflowAppPermissions(const Spec: TWorkflowSpec; const Kind: string;
  Cfg: TConfig; Network, Env: TStrings);
var
  R: TWorkflowRequirements;
  Py: Boolean;
  Base: string;
  i, k: Integer;
begin
  R := CollectWorkflowRequirements(Spec, Cfg);
  Py := WorkflowAppKind(Kind) = 'python';
  if R.UsesLLM then
    for i := 0 to High(R.Providers) do
    begin
      { The endpoint the export calls: the provider's api_base, else (the
        Python export's own default) OpenAI's. The Pascal program asks
        PasClaw's provider factory, whose default is the kind's. }
      Base := R.Providers[i].BaseURL;
      if (Base = '') and Py then Base := 'https://api.openai.com';
      AddOnce(Network, HostPortOf(Base));
      if Py then
        if R.Providers[i].Name <> '' then
          AddOnce(Env, ExportEnvName(R.Providers[i].Name) + '_API_KEY')
        else
          AddOnce(Env, 'LLM_API_KEY');
    end;
  if R.UsesReplicate and Py then
  begin
    { the Python export calls Replicate's HTTP API itself }
    AddOnce(Network, 'api.replicate.com:443');
    AddOnce(Env, 'REPLICATE_API_TOKEN');
  end;
  for i := 0 to High(R.MCP) do
  begin
    if Py and R.MCP[i].SugarOnly then Continue;
    if R.MCP[i].Url <> '' then
    begin
      AddOnce(Network, HostPortOf(R.MCP[i].Url));
      if Py then AddOnce(Env, 'MCP_' + ExportEnvName(R.MCP[i].Name) + '_AUTH');
    end
    else if Py then
      for k := 0 to High(R.MCP[i].EnvNames) do
        AddOnce(Env, R.MCP[i].EnvNames[k]);
  end;
end;

{ ---------- the files ---------- }

function Manifest(const Spec: TWorkflowSpec; const Kind, Entry, Run, Build: string;
  Network, Env: TStrings): string;
var
  Root, Win, Perm: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('name', WorkflowTitle(Spec));
    Root.PutStr('kind', Kind);
    Root.PutStr('entry', Entry);
    if Run <> '' then Root.PutStr('run', Run);
    if Build <> '' then Root.PutStr('build', Build);
    { the workflow this app runs (html) or was made from (the others) }
    Root.PutStr('workflow', Spec.Id);
    Win := TJsonObject.Create;
    Win.PutInt('width', 720);
    Win.PutInt('height', 640);
    Root.PutObject('window', Win);
    if (Network.Count > 0) or (Env.Count > 0) then
    begin
      Perm := TJsonObject.Create;
      if Network.Count > 0 then
      begin
        Arr := TJsonArray.Create;
        for i := 0 to Network.Count - 1 do Arr.AddStr(Network[i]);
        Perm.PutArray('network', Arr);
      end;
      if Env.Count > 0 then
      begin
        Arr := TJsonArray.Create;
        for i := 0 to Env.Count - 1 do Arr.AddStr(Env[i]);
        Perm.PutArray('env', Arr);
      end;
      Root.PutObject('permissions', Perm);
    end;
    Result := PrettyJSON(Root.ToJSON) + sLineBreak;
  finally
    Root.Free;
  end;
end;

{ inputs.json: every declared input, empty, for a console run to fill in. }
function InputsFileText(const Spec: TWorkflowSpec): string;
var
  O: TJsonObject;
  i: Integer;
begin
  O := TJsonObject.Create;
  try
    for i := 0 to High(Spec.Inputs) do
      if Trim(Spec.Inputs[i].Name) <> '' then O.PutStr(Spec.Inputs[i].Name, '');
    Result := PrettyJSON(O.ToJSON) + sLineBreak;
  finally
    O.Free;
  end;
end;

function SrcNote(const SrcDir: string): string;
begin
  if SrcDir <> '' then Result := SrcDir
  else Result := '(unknown where this app was made: set PASCLAW_SRC)';
end;

{ build.sh: Free Pascal on a Unix host. }
function FpcBuildSh(const Spec: TWorkflowSpec; const Base, SrcDir: string): string;
var
  L: TStringList;
begin
  L := TStringList.Create;
  try
    L.Add('#!/bin/sh');
    L.Add('# build.sh -- compiles ' + Base + '.dpr, the PasClaw workflow "' + OneLine(WorkflowTitle(Spec)) +
          '", with Free Pascal (3.2+).');
    L.Add('#');
    L.Add('# The program runs the workflow with PasClaw''s own engine (the unit');
    L.Add('# PasClaw.Workflow.Standalone), so it compiles against PasClaw''s SOURCE tree,');
    L.Add('# which this folder does not carry:');
    L.Add('#   PASCLAW_SRC   a PasClaw source checkout; default: the one this app was made from');
    L.Add('#   LAZUTILS_DIR  Lazarus'' lazutils folder (the Masks unit)');
    L.Add('# After `make` in that checkout its compiled units (build/lib) are used as they');
    L.Add('# are; Indy and TaurusTLS come from its vendor/ (`make get-indy`, `make get-taurustls`).');
    L.Add('set -e');
    L.Add('SRC="${PASCLAW_SRC:-' + ShQ(SrcDir) + '}"');
    L.Add('LAZ="${LAZUTILS_DIR:-/usr/lib/lazarus/3.0/components/lazutils}"');
    L.Add('if [ -z "$SRC" ] || [ ! -f "$SRC/src/pkg/workflow/PasClaw.Workflow.Standalone.pas" ]; then');
    L.Add('  echo "build.sh: no PasClaw source tree at ''$SRC'' -- set PASCLAW_SRC to a PasClaw checkout (see README.md)" >&2');
    L.Add('  exit 1');
    L.Add('fi');
    L.Add('mkdir -p units');
    L.Add('exec fpc -MDelphi -Sh -Fu"$SRC/build/lib" -Fu"$SRC/src/pkg/*" -Fu"$SRC/src/pkg/memory/localvector" \');
    L.Add('  -Fu"$SRC/src/pkg/vendor/zpaq" -Fu"$SRC/vendor/Indy/Lib/*" -Fi"$SRC/vendor/Indy/Lib/*" \');
    L.Add('  -Fu"$SRC/vendor/TaurusTLS/Source" -Fu"$SRC/vendor/TaurusTLS/Source/Extra" -Fi"$SRC/vendor/TaurusTLS/Source" \');
    L.Add('  -Fu"$LAZ" -FUunits -FE. ' + Base + '.dpr');
    Result := L.Text;
  finally
    L.Free;
  end;
end;

{ build.bat: Free Pascal on Windows. }
function FpcBuildBat(const Spec: TWorkflowSpec; const Base, SrcDir: string): string;
var
  L: TStringList;
begin
  L := TStringList.Create;
  try
    L.Add('@echo off');
    L.Add('setlocal');
    L.Add('rem build.bat -- compiles ' + Base + '.dpr, the PasClaw workflow "' +
          BatQ(OneLine(WorkflowTitle(Spec))) + '", with Free Pascal (3.2+).');
    L.Add('rem It compiles against PasClaw''s SOURCE tree (see README.md):');
    L.Add('rem   PASCLAW_SRC   a PasClaw source checkout; default: the one this app was made from');
    L.Add('rem   LAZUTILS_DIR  Lazarus'' lazutils folder (the Masks unit)');
    L.Add('if "%PASCLAW_SRC%"=="" set "PASCLAW_SRC=' + BatQ(SrcDir) + '"');
    L.Add('if "%LAZUTILS_DIR%"=="" set "LAZUTILS_DIR=C:\lazarus\components\lazutils"');
    L.Add('if not exist "%PASCLAW_SRC%\src\pkg\workflow\PasClaw.Workflow.Standalone.pas" (');
    L.Add('  echo build.bat: no PasClaw source tree at "%PASCLAW_SRC%" -- set PASCLAW_SRC to a PasClaw checkout 1>&2');
    L.Add('  exit /b 1');
    L.Add(')');
    L.Add('if not exist units mkdir units');
    L.Add('fpc -MDelphi -Sh -Fu"%PASCLAW_SRC%\build\lib" -Fu"%PASCLAW_SRC%\src\pkg\*" ' +
          '-Fu"%PASCLAW_SRC%\src\pkg\memory\localvector" -Fu"%PASCLAW_SRC%\src\pkg\vendor\zpaq" ' +
          '-Fu"%PASCLAW_SRC%\vendor\Indy\Lib\*" -Fi"%PASCLAW_SRC%\vendor\Indy\Lib\*" ' +
          '-Fu"%LAZUTILS_DIR%" -FUunits -FE. ' + Base + '.dpr');
    Result := L.Text;
  finally
    L.Free;
  end;
end;

{ build.bat: Delphi (dcc64) on Windows, the unit folders of PasClaw.dproj. }
function DelphiBuildBat(const Spec: TWorkflowSpec; const Base, SrcDir: string): string;
const
  Dirs: array[0..41] of string = (
    'cliui', 'utils', 'logger', 'config', 'json', 'providers', 'stream', 'tokenizer',
    'tools', 'db', 'mcp', 'workflow', 'gateway', 'channels', 'crypto', 'net', 'search',
    'cron', 'skills', 'checkpoints', 'condense', 'session', 'identity', 'agent', 'memory',
    'memory\localvector', 'kb', 'updater', 'membench', 'tui', 'platform', 'hashline',
    'component', 'markdown', 'projects', 'acp', 'bridge', 'shell', 'otel',
    'vendor\dmvcframework', 'vendor\zpaq', '..\cmd');
var
  L: TStringList;
  U: string;
  i: Integer;
begin
  U := '';
  for i := Low(Dirs) to High(Dirs) do
  begin
    if U <> '' then U := U + ';';
    U := U + '%P%\' + Dirs[i];
  end;
  L := TStringList.Create;
  try
    L.Add('@echo off');
    L.Add('setlocal');
    L.Add('rem build.bat -- compiles ' + Base + '.dpr, the PasClaw workflow "' +
          BatQ(OneLine(WorkflowTitle(Spec))) + '", with Delphi (dcc64).');
    L.Add('rem Needs RAD Studio (dcc64.exe on PATH -- run rsvars.bat first; Indy ships with it)');
    L.Add('rem and PasClaw''s SOURCE tree (see README.md):');
    L.Add('rem   PASCLAW_SRC            a PasClaw source checkout; default: the one this app was made from');
    L.Add('rem   PASCLAW_DELPHI_SEARCH  more ;-separated unit folders (optional)');
    L.Add('if "%PASCLAW_SRC%"=="" set "PASCLAW_SRC=' + BatQ(SrcDir) + '"');
    L.Add('if not exist "%PASCLAW_SRC%\src\pkg\workflow\PasClaw.Workflow.Standalone.pas" (');
    L.Add('  echo build.bat: no PasClaw source tree at "%PASCLAW_SRC%" -- set PASCLAW_SRC to a PasClaw checkout 1>&2');
    L.Add('  exit /b 1');
    L.Add(')');
    L.Add('set "P=%PASCLAW_SRC%\src\pkg"');
    L.Add('set "U=' + U + ';%PASCLAW_DELPHI_SEARCH%"');
    L.Add('if not exist units mkdir units');
    L.Add('dcc64 -B -CC -E. -N0units -U"%U%" -NSSystem;System.Net;System.Win;Xml;Data;Datasnap;Web;Soap;Winapi ' +
          '-DPASCLAW_NETHTTP ' + Base + '.dpr');
    Result := L.Text;
  finally
    L.Free;
  end;
end;

function EnvExample(Env: TStrings): string;
var
  L: TStringList;
  i: Integer;
begin
  L := TStringList.Create;
  try
    L.Add('# The names app.json declares in permissions.env -- what main.py reads its');
    L.Add('# keys from. PasClaw passes them to it from a file named .env in this folder,');
    L.Add('# which you write: copy this file to .env and fill in the values. No value is');
    L.Add('# written here.');
    for i := 0 to Env.Count - 1 do L.Add(Env[i] + '=');
    Result := L.Text;
  finally
    L.Free;
  end;
end;

function Readme(const Spec: TWorkflowSpec; const Kind, Base, SrcDir: string;
  Network, Env: TStrings): string;
var
  L: TStringList;
  T: string;
begin
  T := WorkflowTitle(Spec);
  L := TStringList.Create;
  try
    L.Add('# ' + OneLine(T));
    L.Add('');
    L.Add('An app made from the PasClaw workflow `' + Spec.Id + '` (`pasclaw workflow app ' + Spec.Id +
          ' --kind ' + Kind + '`).');
    if Spec.Description <> '' then
    begin
      L.Add('');
      L.Add(OneLine(Spec.Description));
    end;
    L.Add('');
    if Kind = 'html' then
    begin
      L.Add('`index.html` is the whole app: a form with the workflow''s inputs and a Run');
      L.Add('button. Run asks PasClaw to run the workflow `app.json` names (its "workflow"),');
      L.Add('as it is saved now, through the same permission rules as');
      L.Add('`pasclaw workflow run` (an `ask` rule is refused: there is nobody to ask), and');
      L.Add('shows the outputs. Declared outputs are also written to the workspace, as');
      L.Add('`pasclaw workflow run` writes them.');
      L.Add('');
      L.Add('The app holds no copy of the steps. Edit the workflow in the Workflow tab and');
      L.Add('the app runs the new version; when it opens, the form follows the workflow''s');
      L.Add('inputs.');
      L.Add('');
      L.Add('What the page can do: run that one workflow with the inputs it sends, and read');
      L.Add('its inputs. It cannot name another workflow or send steps, and it never sees');
      L.Add('a key. A run waits at most 10 minutes for its answer, and one run of the');
      L.Add('workflow from an app goes at a time.');
    end
    else if Kind = 'python' then
    begin
      L.Add('- `workflow.py` -- the workflow''s Python export (`pasclaw workflow export ' + Spec.Id +
            ' --lang python`): its steps and the runtime. Standard library only.');
      L.Add('- `main.py` -- serves `index.html`, a form for the inputs, on');
      L.Add('  `127.0.0.1:<port>` and runs the workflow in its own process.');
      L.Add('- `app.json` -- kind python, run `python3 main.py --port {port}`, and what it');
      L.Add('  declares: `permissions.network` (the hosts the steps call) and');
      L.Add('  `permissions.env` (the names of the keys they read).');
      L.Add('');
      if Env.Count > 0 then
      begin
        L.Add('Keys: put each name from `permissions.env` (' + Env.CommaText + ') in a file named');
        L.Add('`.env` in this folder, as `NAME=value` lines; `.env.example` lists them. PasClaw');
        L.Add('passes those names, and no others, to `main.py`. No key is in these files.');
        L.Add('');
      end;
      if Network.Count > 0 then
      begin
        L.Add('Network: ' + Network.CommaText + '. Each provider''s endpoint is the one in');
        L.Add('your PasClaw config when the app was made; `LLM_BASE_URL` and `LLM_MODEL`');
        L.Add('override it (see the top of `workflow.py`).');
        L.Add('');
      end;
      L.Add('This is a copy of the workflow as it was when the app was made: after editing');
      L.Add('the workflow, make the app again. The outputs are shown, not written to files.');
      L.Add('');
      L.Add('Outside PasClaw: `python3 main.py --port 8700`, then open http://127.0.0.1:8700/.');
    end
    else
    begin
      L.Add('`' + Base + '.dpr` is the workflow''s Object Pascal export (`pasclaw workflow export ' +
            Spec.Id + ' --lang pascal`): a console program that runs the workflow with');
      L.Add('PasClaw''s own engine -- the same permission rules, and the providers, keys and');
      L.Add('MCP servers of your PasClaw config (`$PASCLAW_HOME/config.json`). No key is in');
      L.Add('these files.');
      L.Add('');
      L.Add('## Where the units come from');
      L.Add('');
      L.Add('The program uses `PasClaw.Workflow.Standalone` and every unit it needs, and');
      L.Add('those are PasClaw''s own sources: this folder does not carry them. The build');
      L.Add('compiles against the PasClaw source checkout named by `PASCLAW_SRC`, else');
      L.Add('`' + SrcNote(SrcDir) + '` (where this app was made). Set `PASCLAW_SRC` in the');
      L.Add('environment PasClaw runs in, or edit the default in the build script.');
      L.Add('');
      if Kind = 'fpc' then
      begin
        L.Add('Build: `build.sh` (`build.bat` on Windows), Free Pascal 3.2+. After `make` in');
        L.Add('that checkout its compiled units (`build/lib`) are used as they are. It also');
        L.Add('needs Indy in the checkout''s `vendor/Indy` (`make get-indy`) and Lazarus''');
        L.Add('lazutils (`LAZUTILS_DIR`).');
      end
      else
      begin
        L.Add('Build: `build.bat`, on Windows with RAD Studio (`dcc64` on PATH; run');
        L.Add('`rsvars.bat` first). Indy ships with RAD Studio. A Delphi app does not build on');
        L.Add('a Linux or macOS PasClaw host.');
      end;
      L.Add('');
      L.Add('## Inputs');
      L.Add('');
      L.Add('`inputs.json`, next to the program: one entry per input, empty to begin with.');
      L.Add('Fill it in before Run; a required input left empty stops the run with its');
      L.Add('name. Run prints the outputs in the app''s log, and declared outputs are written');
      L.Add('to the workspace as `pasclaw workflow run` writes them.');
      L.Add('');
      L.Add('## Limits');
      L.Add('');
      L.Add('A console program: no form and no window -- it runs once per Run and exits. It');
      L.Add('is a copy of the workflow as it was when the app was made: after editing the');
      L.Add('workflow, make the app again.');
    end;
    Result := L.Text;
  finally
    L.Free;
  end;
end;

function WorkflowToApp(const Spec: TWorkflowSpec; const Kind: string; Cfg: TConfig;
  const SrcDir: string; out Files: TWorkflowAppFiles; out Err: string): Boolean;
var
  K, Base, Exe, Build: string;
  Network, Env: TStringList;
begin
  Result := False;
  SetLength(Files, 0);
  Err := '';
  K := WorkflowAppKind(Kind);
  if K = '' then
  begin
    Err := Format('unknown app kind "%s" (use html, python, fpc or delphi)', [Kind]);
    Exit;
  end;
  Base := ExportBaseName(Spec.Id);
  Network := TStringList.Create;
  Env := TStringList.Create;
  try
    if K <> 'html' then WorkflowAppPermissions(Spec, K, Cfg, Network, Env);
    if K = 'html' then
    begin
      AddFile(Files, 'index.html', AppPage(Spec, 'pasclaw'));
      AddFile(Files, 'app.json', Manifest(Spec, 'html', 'index.html', '', '', Network, Env));
    end
    else if K = 'python' then
    begin
      AddFile(Files, 'workflow.py', ExportWorkflowPython(Spec, Cfg));
      AddFile(Files, 'main.py', AppMain);
      AddFile(Files, 'index.html', AppPage(Spec, 'http'));
      AddFile(Files, 'app.json', Manifest(Spec, 'python', 'main.py', 'python3 main.py --port {port}', '',
                                          Network, Env));
      if Env.Count > 0 then AddFile(Files, '.env.example', EnvExample(Env));
    end
    else
    begin
      AddFile(Files, Base + '.dpr', ExportWorkflowPascal(Spec));
      AddFile(Files, 'inputs.json', InputsFileText(Spec));
      if K = 'fpc' then
      begin
        AddFile(Files, 'build.sh', FpcBuildSh(Spec, Base, SrcDir));
        AddFile(Files, 'build.bat', FpcBuildBat(Spec, Base, SrcDir));
        {$IFDEF MSWINDOWS}
        Build := 'build.bat';
        Exe := Base + '.exe';
        {$ELSE}
        Build := 'sh build.sh';
        Exe := Base;
        {$ENDIF}
      end
      else
      begin
        AddFile(Files, 'build.bat', DelphiBuildBat(Spec, Base, SrcDir));
        Build := 'build.bat';
        Exe := Base + '.exe';
      end;
      (* run is spawned with no shell, in the app folder, and the runner
         puts that folder's path for {dir} *)
      AddFile(Files, 'app.json', Manifest(Spec, K, Base + '.dpr',
        '"{dir}' + PathDelim + Exe + '" --inputs-file inputs.json', Build, Network, Env));
    end;
    AddFile(Files, 'README.md', Readme(Spec, K, Base, SrcDir, Network, Env));
  finally
    Network.Free;
    Env.Free;
  end;
  Result := True;
end;

{ ---------- the project ---------- }

function IsReservedAppName(const Slug: string): Boolean;
var
  Apps: TSuiteApps;
  i: Integer;
begin
  Result := Slug = MailProject;
  if Result then Exit;
  Apps := SuiteApps;
  for i := 0 to High(Apps) do
    if Apps[i].Name = Slug then Exit(True);
end;

{ Base with number N: Base itself for 1, else Base-N }
function NumberedSlug(const Base: string; N: Integer): string;
var
  Suffix, B: string;
begin
  if N <= 1 then Exit(Base);
  Suffix := '-' + IntToStr(N);
  B := Base;
  { a slug is at most 64 characters (SanitizeName); keep the suffix }
  if Length(B) + Length(Suffix) > 64 then SetLength(B, 64 - Length(Suffix));
  while (B <> '') and (B[Length(B)] = '-') do SetLength(B, Length(B) - 1);
  Result := B + Suffix;
end;

{ The first free slug numbered From or after; N says which }
function FreeSlugFrom(const Base: string; From: Integer; out N: Integer): string;
begin
  if From < 1 then N := 1 else N := From;
  Result := NumberedSlug(Base, N);
  while (Result = '') or ProjectExists(Result) or IsReservedAppName(Result) do
  begin
    Inc(N);
    Result := NumberedSlug(Base, N);
  end;
end;

function FreeProjectSlug(const Base: string; out N: Integer): string;
begin
  Result := FreeSlugFrom(Base, 1, N);
end;

function MakeWorkflowApp(const Id, Kind, ProjectName: string; Cfg: TConfig;
  out Project, AppKind, Err: string): Boolean;
var
  Spec: TWorkflowSpec;
  Files: TWorkflowAppFiles;
  Base, Slug, Title, Named, Desc, AppDir, Full: string;
  N, Next, i, Tries: Integer;
  Taken: Boolean;
begin
  Result := False;
  Project := '';
  Err := '';
  AppKind := WorkflowAppKind(Kind);
  if AppKind = '' then
  begin
    Err := Format('unknown app kind "%s" (use html, python, fpc or delphi)', [Kind]);
    Exit;
  end;
  if not LoadWorkflow(Id, Spec, Err) then Exit;
  Spec.Id := Id;
  if not WorkflowToApp(Spec, AppKind, Cfg, PasClawSourceDir, Files, Err) then Exit;

  Title := Trim(ProjectName);
  if Title = '' then Title := WorkflowTitle(Spec);
  Base := SanitizeName(Title);
  if Base = '' then Base := SanitizeName(Id);
  if Base = '' then Base := 'workflow-app';
  Desc := 'An app made from the workflow "' + WorkflowTitle(Spec) + '"';
  if Spec.Description <> '' then Desc := Desc + ': ' + OneLine(Spec.Description);
  { A free name, claimed. Two requests at once can both find the same name
    free; CreateNewProject lets only one of them have it, and the other
    goes on to the next number -- CreateProject would hand both the same
    project, and the second app's files would land on the first's. }
  Next := 1;
  Tries := 0;
  repeat
    Slug := FreeSlugFrom(Base, Next, N);
    if N > 1 then Named := Title + ' ' + IntToStr(N) else Named := Title;
    if CreateNewProject(Named, Slug, Desc, Taken, Err) <> '' then Break;
    if not Taken then Exit;
    Next := N + 1;
    Inc(Tries);
    if Tries >= 100 then
    begin
      Err := 'could not claim a free project name for "' + Base + '"';
      Exit;
    end;
  until False;

  AppDir := ProjectAppDir(Slug);
  try
    EnsureDir(AppDir);
    for i := 0 to High(Files) do
    begin
      if not IsSafeAppRelPath(Files[i].Path) then Continue;
      Full := JoinPath(AppDir, StringReplace(Files[i].Path, '/', PathDelim, [rfReplaceAll]));
      EnsureDir(ExtractFileDir(Full));
      WriteFileText(Full, Files[i].Body);
    end;
  except
    on E: Exception do
    begin
      Err := 'could not write the app: ' + E.Message;
      Exit;
    end;
  end;
  { CreateNewProject told the desktops about the project; this tells anything
    showing it that its app is there now. }
  PublishProject(Slug);
  Project := Slug;
  Result := True;
end;

{ ---------- running for an app ---------- }

type
  { What a run hands back, shared by the run's thread and the waiter: each
    holds a reference, and the last to let go frees it -- a waiter that gave
    up must not free what the thread still writes. }
  TWfRunBox = class
  private
    FLock: TCriticalSection;
    FRefs: Integer;
  public
    Done: TEvent;
    Ok: Boolean;
    Results: TWorkflowNodeResultArray;
    Err: string;
    constructor Create;
    destructor Destroy; override;
    procedure Release;
  end;

  TWfRunThread = class(TThread)
  private
    FBox: TWfRunBox;
    FSpec: TWorkflowSpec;
    FInputs: string;
    FCaller: TWorkflowToolCallerFn;
    FWorkspace: string;
    FSandbox: string;
    FBusyKey: string;
  protected
    procedure Execute; override;
  public
    constructor Create(ABox: TWfRunBox; const ASpec: TWorkflowSpec; const AInputs: string;
      ACaller: TWorkflowToolCallerFn; const ABusyKey: string);
  end;

var
  GBusyLock: TCriticalSection = nil;
  GBusy: TStringList = nil;        { workflow ids running for an app }

function StartBusy(const Key: string): Boolean;
begin
  GBusyLock.Enter;
  try
    Result := GBusy.IndexOf(Key) < 0;
    if Result then GBusy.Add(Key);
  finally
    GBusyLock.Leave;
  end;
end;

procedure EndBusy(const Key: string);
var
  i: Integer;
begin
  if Key = '' then Exit;
  GBusyLock.Enter;
  try
    i := GBusy.IndexOf(Key);
    if i >= 0 then GBusy.Delete(i);
  finally
    GBusyLock.Leave;
  end;
end;

constructor TWfRunBox.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FRefs := 2;                { the thread's and the waiter's }
  Done := TEvent.Create(nil, True, False, '');
end;

destructor TWfRunBox.Destroy;
begin
  Done.Free;
  FLock.Free;
  inherited;
end;

procedure TWfRunBox.Release;
var
  Last: Boolean;
begin
  FLock.Enter;
  try
    Dec(FRefs);
    Last := FRefs = 0;
  finally
    FLock.Leave;
  end;
  if Last then Free;
end;

constructor TWfRunThread.Create(ABox: TWfRunBox; const ASpec: TWorkflowSpec; const AInputs: string;
  ACaller: TWorkflowToolCallerFn; const ABusyKey: string);
begin
  inherited Create(True);
  FreeOnTerminate := True;
  FBox := ABox;
  FSpec := ASpec;
  FInputs := AInputs;
  FCaller := ACaller;
  FBusyKey := ABusyKey;
  { Captured on the caller's thread: the run reads and writes the workspace
    the request was for, whatever the operator switches to meanwhile. Both
    of them: the store's (tasks, workflows) and the sandbox's, which every
    file tool resolves a relative path against -- a switch repoints the
    sandbox for the whole process, and nothing else pins it on this thread:
    the headless dispatcher sets no workspace of its own. }
  FWorkspace := ActiveWorkspaceName;
  FSandbox := CurrentWorkspace;
end;

procedure TWfRunThread.Execute;
var
  Ok: Boolean;
  Res: TWorkflowNodeResultArray;
  Err: string;
begin
  SetThreadWorkspace(FWorkspace);
  SetThreadSandboxWorkspace(FSandbox);
  try
    Ok := False;
    Err := '';
    SetLength(Res, 0);
    try
      { No dispatcher entered on this thread: every node goes through the
        headless gate, as from the gateway's run route. }
      Ok := RunWorkflowRepeated(FSpec, FInputs, FCaller, Res, Err);
    except
      on E: Exception do
      begin
        Ok := False;
        Err := E.ClassName + ': ' + E.Message;
      end;
    end;
    FBox.Ok := Ok;
    FBox.Results := Res;
    FBox.Err := Err;
    FBox.Done.SetEvent;
  finally
    SetThreadWorkspace('');
    SetThreadSandboxWorkspace('');
    EndBusy(FBusyKey);
    FBox.Release;
  end;
end;

function RunBounded(const Spec: TWorkflowSpec; const InputsJSON: string;
  Caller: TWorkflowToolCallerFn; TimeoutMs: Integer; const BusyKey: string; out Ok: Boolean;
  out Results: TWorkflowNodeResultArray; out Err: string): Boolean;
var
  Box: TWfRunBox;
  T: TWfRunThread;
begin
  Ok := False;
  SetLength(Results, 0);
  Err := '';
  Box := TWfRunBox.Create;
  try
    T := TWfRunThread.Create(Box, Spec, InputsJSON, Caller, BusyKey);
  except
    Box.Free;
    EndBusy(BusyKey);
    raise;
  end;
  T.Start;
  try
    if TimeoutMs < 1 then TimeoutMs := 1;
    Result := Box.Done.WaitFor(Cardinal(TimeoutMs)) = wrSignaled;
    if Result then
    begin
      Ok := Box.Ok;
      Results := Copy(Box.Results);
      Err := Box.Err;
    end;
  finally
    Box.Release;
  end;
end;

function RunWorkflowBounded(const Spec: TWorkflowSpec; const InputsJSON: string;
  Caller: TWorkflowToolCallerFn; TimeoutMs: Integer; out Ok: Boolean;
  out Results: TWorkflowNodeResultArray; out Err: string): Boolean;
begin
  Result := RunBounded(Spec, InputsJSON, Caller, TimeoutMs, '', Ok, Results, Err);
end;

function DescribeJSON(const Spec: TWorkflowSpec): string;
var
  Root, O: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('id', Spec.Id);
    Root.PutStr('name', WorkflowTitle(Spec));
    Root.PutStr('description', Spec.Description);
    Arr := TJsonArray.Create;
    for i := 0 to High(Spec.Inputs) do
      if Trim(Spec.Inputs[i].Name) <> '' then
      begin
        O := TJsonObject.Create;
        O.PutStr('name', Spec.Inputs[i].Name);
        if Spec.Inputs[i].InputType <> '' then O.PutStr('type', Spec.Inputs[i].InputType)
        else O.PutStr('type', 'string');
        O.PutBool('required', Spec.Inputs[i].Required);
        Arr.AddObject(O);
      end;
    Root.PutArray('inputs', Arr);
    Arr := TJsonArray.Create;
    for i := 0 to High(Spec.Outputs) do
      if Trim(Spec.Outputs[i].Name) <> '' then Arr.AddStr(Spec.Outputs[i].Name);
    Root.PutArray('outputs', Arr);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

(* The inputs an app sent, as the engine takes them: an object of strings (a
   number or true/false as its JSON text; null, objects and arrays dropped).
   False with Err when Body is not {"inputs": {...}}. *)
function AppInputs(Req: TJsonObject; out InputsJSON, Err: string): Boolean;
var
  InObj, Inputs: TJsonObject;
  Keys: TStringList;
  V: string;
  i: Integer;
begin
  Result := False;
  InputsJSON := '{}';
  Err := '';
  if Req = nil then Exit(True);
  InObj := Req.ChildObject('inputs');
  if (InObj = nil) and Req.Has('inputs') then
  begin
    Err := '"inputs" must be an object: {"inputs": {"name": "value", ...}}';
    Exit;
  end;
  if InObj = nil then Exit(True);
  Inputs := TJsonObject.Create;
  try
    Keys := InObj.Keys;
    try
      for i := 0 to Keys.Count - 1 do
      begin
        V := InObj.GetRaw(Keys[i], '');
        if Copy(V, 1, 1) = '"' then Inputs.PutStr(Keys[i], InObj.GetStr(Keys[i], ''))
        else if (V <> '') and (V <> 'null') and (Copy(V, 1, 1) <> '{') and (Copy(V, 1, 1) <> '[') then
          Inputs.PutStr(Keys[i], V);
      end;
    finally
      Keys.Free;
    end;
    InputsJSON := Inputs.ToJSON;
  finally
    Inputs.Free;
    InObj.Free;
  end;
  Result := True;
end;

procedure ServeAppRun(const Id, Body: string; TimeoutMs: Integer;
  out Status: Integer; out Answer: string);
var
  Spec: TWorkflowSpec;
  Err, InputsJSON, Missing, OutJSON, OutErrs, Dir, DirErr, Text: string;
  Req, Inputs, Root, O: TJsonObject;
  Arr: TJsonArray;
  Res: TWorkflowNodeResultArray;
  Ok, Describe: Boolean;
  i: Integer;
begin
  Status := 500;
  Answer := '';
  if not LoadWorkflow(Id, Spec, Err) then
  begin
    Status := 404;
    Answer := ErrJSON('this app''s workflow "' + Id + '" is not a saved workflow here (' + Err + ')');
    Exit;
  end;
  Spec.Id := Id;

  Req := nil;
  if Trim(Body) <> '' then
  begin
    Req := JsonTryParse(Body);
    if Req = nil then
    begin
      Status := 400;
      Answer := ErrJSON('send {"inputs": {"name": "value", ...}}, or {"describe": true}');
      Exit;
    end;
  end;
  try
    Describe := (Req <> nil) and Req.GetBool('describe', False);
    if not Describe and not AppInputs(Req, InputsJSON, Err) then
    begin
      Status := 400;
      Answer := ErrJSON(Err);
      Exit;
    end;
  finally
    Req.Free;
  end;
  if Describe then
  begin
    Status := 200;
    Answer := DescribeJSON(Spec);
    Exit;
  end;

  Missing := '';
  Inputs := JsonTryParse(InputsJSON);
  try
    for i := 0 to High(Spec.Inputs) do
      if Spec.Inputs[i].Required and
         ((Inputs = nil) or (Trim(Inputs.GetStr(Spec.Inputs[i].Name, '')) = '')) then
      begin
        if Missing <> '' then Missing := Missing + ', ';
        Missing := Missing + Spec.Inputs[i].Name;
      end;
  finally
    Inputs.Free;
  end;
  if Missing <> '' then
  begin
    Status := 400;
    Answer := ErrJSON('missing required input(s): ' + Missing);
    Exit;
  end;

  if not StartBusy(Id) then
  begin
    Status := 429;
    Answer := ErrJSON('the workflow "' + Id + '" is already running for an app; wait for it to finish');
    Exit;
  end;
  if not RunBounded(Spec, InputsJSON, @WorkflowDispatch, TimeoutMs, Id, Ok, Res, Err) then
  begin
    Status := 504;
    Answer := ErrJSON(Format('the workflow "%s" did not finish within %d s; it goes on in the ' +
      'background and its result is dropped', [Id, TimeoutMs div 1000]));
    Exit;
  end;

  Root := TJsonObject.Create;
  try
    Root.PutBool('ok', Ok);
    Root.PutStr('workflow', Id);
    if not Ok then Root.PutStr('error', Err);
    Arr := TJsonArray.Create;
    for i := 0 to High(Res) do
    begin
      O := TJsonObject.Create;
      O.PutStr('node', Res[i].NodeId);
      O.PutStr('tool', Res[i].Tool);
      O.PutBool('ok', Res[i].Ok);
      if Res[i].Error <> '' then O.PutStr('error', Res[i].Error);
      Arr.AddObject(O);
    end;
    Root.PutArray('nodes', Arr);
    if Ok then
    begin
      if Length(Spec.Outputs) > 0 then
      begin
        OutJSON := ResolveWorkflowOutputs(Spec, InputsJSON, Res, OutErrs);
        Root.PutRaw('outputs', OutJSON);
        if OutErrs <> '' then Root.PutStr('output_errors', OutErrs);
        if WriteRunOutputs(Spec, OutJSON, FormatDateTime('yyyymmdd"T"hhnnss', Now), Dir, DirErr) then
          Root.PutStr('output_dir', Dir)
        else if DirErr <> '' then
          Root.PutStr('output_dir_error', DirErr);
      end
      else
      begin
        { no declared outputs: the text of the last step that produced one,
          as `pasclaw workflow run` prints }
        Text := '';
        for i := High(Res) downto 0 do
          if Res[i].Text <> '' then
          begin
            Text := Res[i].Text;
            Break;
          end;
        O := TJsonObject.Create;
        O.PutStr('output', Text);
        Root.PutObject('outputs', O);
      end;
    end;
    Status := 200;
    Answer := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

procedure RunWorkflowForApp(const Id, Body: string; TimeoutMs: Integer;
  out Status: Integer; out Answer: string);
var
  SavedWs, SavedSandbox: string;
begin
  { The workspace the request came in for, for all of it: loading the
    workflow, the run (whose thread takes these from here), and writing
    its outputs on this thread after the wait -- by when the operator may
    have switched. Saved and put back: this is a server thread that will
    serve other requests. }
  SavedWs := ThreadWorkspace;
  SavedSandbox := ThreadSandboxWorkspace;
  SetThreadWorkspace(ActiveWorkspaceName);
  SetThreadSandboxWorkspace(CurrentWorkspace);
  try
    ServeAppRun(Id, Body, TimeoutMs, Status, Answer);
  finally
    SetThreadWorkspace(SavedWs);
    SetThreadSandboxWorkspace(SavedSandbox);
  end;
end;

initialization
  GBusyLock := TCriticalSection.Create;
  GBusy := TStringList.Create;

  { No finalization: a run that outlived its wait may still be going when the
    process ends, and its thread calls EndBusy last of all. The process's
    exit returns both. }

end.
