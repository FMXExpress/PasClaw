(*
  PasClaw.Tools.CodeLang -- which language execute_code writes in.

  execute_code used to pick by platform alone: PowerShell on Windows, bash
  everywhere else (and bash inside a non-local shell backend, whose Linux
  image has no PowerShell). config.json's execute_code.default_lang lets
  the operator say otherwise:

    auto        Python when a working Python is here (the default); else
                the platform pick above. With the local backend and
                sandbox.restrict_to_workspace on: always the platform pick
    python      python3, then python, then the Windows launcher `py -3`
    bash        bash
    powershell  pwsh, else Windows PowerShell 5.1
    node        node
    php         php (php.exe)
    pascal      instantfpc, which needs fpc (Free Pascal) on PATH too

  One setting, read in one place, so the tool's description, the run
  itself, the code-mode hints in the system prompt, the doctor check and
  the Settings pages all say the same thing. Process-global, set by
  ApplyConfigGlobals at load and again by PUT /v1/config.

  A default whose interpreter is not here falls back to auto rather than
  failing every call: FallbackNote says so, execute_code puts it on its
  first result, and `pasclaw doctor` warns.

  Automatic is Python when Python works where scripts run: on this host,
  python3 / python / `py -3` found on PATH (never the WindowsApps Store
  alias) and answering `-c "print(1)"` -- run once per interpreter path,
  cached for the process, and forgotten when the setting changes or a
  run says the interpreter is gone (ForgetPythonProbe); in a non-local
  backend, python3 in its image (since #722), until a run there answers
  "not found" (NoteBackendPythonMissing). Otherwise it is what it always
  was: the shell (ShellAutoCodeLang).

  The three cases (2026-12-22). The shell denylist and the workspace shell
  rules read shell text; a Python, node, PHP or Pascal script is not read
  by them. So:
    a non-local backend (Docker)       Python when found there, else the
                                       shell; the container is the boundary
    local, restrict_to_workspace off   Python when found, else the shell
    local, restrict_to_workspace on    the shell, and the other languages
                                       ask the operator first
                                       (InterpretersGated; the question is
                                       PasClaw.Tools.Sandbox.InterpreterGate)
  The restriction is told to this unit by ConfigureSandbox
  (SetCodeLangWorkspaceRestricted), so this stays a leaf.

  Leaf unit on purpose (SysUtils, SyncObjs, Utils, Shell.Backend): PasClaw.Config
  and PasClaw.Doctor use it, and neither may pull in the tool registry.
*)
unit PasClaw.Tools.CodeLang;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  PasClaw.Utils;   { TStringArray }

const
  { What the setting accepts, in the order the Settings pages list them. }
  CodeLangChoices: array[0..6] of string =
    ('auto', 'python', 'bash', 'powershell', 'node', 'php', 'pascal');

var
  (* Where interpreters are looked for: '' is $PATH. A test points it at an
     empty directory to see the "not installed" fallback. *)
  CodeLangSearchPath: string = '';

(* Canonical name for a language word: auto, python, bash, powershell,
   node, php or pascal. '' and 'auto' are 'auto'; the aliases a model or an
   operator writes (sh, pwsh, ps, py, python3, js, javascript, nodejs,
   instantfpc, ifpc, fpc, pas) map to their language. Anything else is ''. *)
{ True for bash and powershell: the languages whose body is shell. }
function IsShellCodeLang(const Lang: string): Boolean;
function NormalizeCodeLang(const S: string): string;

{ The configured default, canonical ('auto' when unset or unknown). }
procedure SetExecuteCodeDefaultLang(const Lang: string);
function  ExecuteCodeDefaultLang: string;

(* What auto means where scripts run: python when a working Python is
   there (PythonWorksForAuto), else ShellAutoCodeLang -- and always
   ShellAutoCodeLang while InterpretersGated. *)
function AutoCodeLang: string;

(* sandbox.restrict_to_workspace as it is in force, told by
   PasClaw.Tools.Sandbox.ConfigureSandbox every time the policy is set. *)
procedure SetCodeLangWorkspaceRestricted(Restricted: Boolean);

(* True with the local backend while restrict_to_workspace is on: a script
   in a language other than the shell (IsGatedCodeLang) is not read by the
   shell rules or held to the workspace, so it asks the operator first, and
   Automatic is the shell. False under a non-local backend, whose container
   is the boundary. *)
function InterpretersGated: Boolean;

{ python, node, php and pascal: the languages InterpretersGated is about. }
function IsGatedCodeLang(const Lang: string): Boolean;

{ Those languages, comma-separated, while InterpretersGated; '' otherwise. }
function GatedCodeLangs: string;

(* Why Automatic is what it is, for programs: docker_python,
   docker_no_python (any non-local backend), local_python, local_no_python,
   local_restricted. *)
function AutoCodeLangReason: string;

{ The shell auto falls back to: bash under a non-local shell backend (its
  image has no PowerShell), else PowerShell on Windows, bash elsewhere. }
function ShellAutoCodeLang: string;

(* Is there a Python that runs, where scripts run? Local: the first of
   python3, python, `py -3` on PATH that prints 1 for -c "print(1)",
   probed once per path and cached. Another backend: python3, assumed in
   its image until NoteBackendPythonMissing. *)
function PythonWorksForAuto: Boolean;

{ Forget the cached probes (and a backend's missing python3): the next
  look runs them again. }
procedure ForgetPythonProbe;

{ A run in the active non-local backend said python3 is not there (and a
  probe there agreed): auto is the shell in that backend from now on. A
  python asked for by name still runs; when it starts, the mark goes (ClearBackendPythonMissing). }
procedure NoteBackendPythonMissing;

{ A python3 run in the backend started after all: forget that mark. }
procedure ClearBackendPythonMissing;

(* What a non-local backend's image holds. Nothing is known until one
   command has looked there (ProbeBackendInterpreters, run by execute_code
   before its first script in that backend): until then python3 and bash
   are taken as there and the rest as not, as before. Afterwards every
   answer in this unit about that backend is what the probe found: which
   languages run, what Automatic is, what the model is told.

   Two things are kept, because a backend gives each session its own
   container and a session can install or remove things in its own:
     the image   what the first look at a session's new container found,
                 per backend and image (the backend's Name and Describe,
                 which carries the image). It is what the model is told
                 (the tool description, the `lang` list, the system note),
                 since those are shared by every session, and what a
                 session that has not looked yet is taken to have.
     a session   what the last look in THAT session's container found. It
                 decides what execute_code does for that session, and is
                 never another session's answer: node installed in one
                 container is not offered or accepted in another, python3
                 removed from one is not gone from the others.
   Which of the two answers is the thread's scope (SetBackendProbeScope):
   execute_code sets it to its session for the length of a call; everywhere
   else it is unset and the image answers. A session's answer is dropped
   when its container is started or stopped (ForgetBackendSession, through
   ShellSessionContainerHook), and the table is bounded (BackendSeenMax). *)
const
  { Looked for there: the interpreters, then what scripts reach for. }
  BackendProbeNames: array[0..12] of string =
    ('bash', 'python3', 'node', 'php', 'pwsh', 'instantfpc', 'fpc',
     'perl', 'curl', 'wget', 'git', 'jq', 'sqlite3');

{ The one command the probe runs (sh): a line "pc-has:<name>" for each of
  BackendProbeNames found, then "pc-probe-done". }
function BackendProbeCommand: string;
{ Its output to the names found, space-separated. False when the output is
  not a finished probe's (the backend failed: nothing is learned). Pure. }
function ParseBackendProbe(const Output: string; out Found: string): Boolean;
const
  BackendSeenMax = 64;     { answers kept; the oldest session's goes first }

{ Run it in SessionId's container and keep the answer as that session's.
  True when what is known of the IMAGE changed by it (it was not known:
  this was the first look at a new container), so what the model is told
  has to be rebuilt. Does nothing (False) with the local backend. With no
  SessionId there is one container and its answer is the image's. }
function ProbeBackendInterpreters(const SessionId: string): Boolean;
{ Has SessionId's own container been looked at (since it was started)? }
function BackendSessionProbed(const SessionId: string): Boolean;
{ Whose answer this thread gets: a session's ('' = the image's). }
procedure SetBackendProbeScope(const SessionId: string);
function BackendProbeScope: string;
{ SessionId's container is new or gone: forget what was found in it. }
procedure ForgetBackendSession(const SessionId: string);
{ How many answers are kept (a test's view of the bound). }
function BackendSeenCount: Integer;
function BackendInterpretersKnown: Boolean;
{ False while nothing is known. }
function BackendHasCommand(const Name: string): Boolean;
(* One sentence for the model, once known: "In the docker shell backend's
   image (python:3.12-slim-bookworm): bash, python3, perl are installed;
   node, php, curl, git, jq, sqlite3 are not." '' until then. *)
function BackendToolsNote: string;
(* Why Lang cannot run in the active non-local backend, and what to do:
   "execute_code: no node interpreter in the docker shell backend's image
   (python:3.12-slim-bookworm). Use ..., or set shell_backend_docker.image
   to an image that has it (e.g. node:22-bookworm-slim) and restart
   PasClaw." *)
function BackendLangMissingMessage(const Lang: string): string;

{ True for the WindowsApps App Execution Alias (the Store's python.exe
  stub), which opens the Store instead of running. Pure. }
function IsStorePythonAlias(const Path: string): Boolean;

(* What Automatic is here, for people, in a few words: "python (python3
   was found; without it, bash)" or "bash (no working Python found)". *)
function AutoCodeLangDetail: string;

{ That, for the local backend under restrict_to_workspace -- what
  AutoCodeLangDetail answers while InterpretersGated. For `pasclaw doctor`,
  which reads a config that is not in force in its own process. }
function RestrictedAutoCodeLangDetail: string;

(* Is Lang's interpreter there for scripts? Looked up on this host's PATH
   with the local backend. With another backend nothing is known about its
   image: bash and python (python3) are taken as there, node and PowerShell
   as not -- a missing python3 then fails with the shell's own "not found",
   which execute_code explains. *)
function CodeLangAvailable(const Lang: string): Boolean;

(* The command that runs Lang, as argv words before the script path:
   ['python3'], ['py', '-3'], ['node'], ... False when it is not here. *)
function CodeLangCommand(const Lang: string; out Words: TStringArray): Boolean;

{ The interpreter, for people: "python3", "py -3", "pwsh". '' when none. }
function CodeLangInterpreter(const Lang: string): string;

(* The language a script with no `lang` runs as: the configured default
   when its interpreter is here, else auto. Note is '' unless that fell
   back, and then says so in one sentence. *)
function EffectiveCodeLang(out Note: string): string;

{ True once per fallback (per setting): the first result to carry the note. }
function TakeFallbackNote: Boolean;

{ The languages execute_code can run here, comma-separated, default first. }
function AvailableCodeLangs: string;
{ The same list with Eff first. }
function AvailableCodeLangsAfter(const Eff: string): string;

(* How a script calls back into the tools, in Lang: `tool x '<json>'` in a
   shell, `tool("x", {...})` in Python and JavaScript. *)
function CodeLangToolCall(const Lang: string): string;

{ For the Settings pages: the setting, what auto means, what runs, and each
  language with whether it is here. One JSON object. }
function CodeLangStatusJSON: string;

implementation

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.Platform,       { RunOneShot -- the Python probe }
  PasClaw.Shell.Backend;

var
  GLock: TCriticalSection = nil;
  GDefault: string = 'auto';
  GFallbackNoted: Boolean = False;
  GProbes: TStringList = nil;         { interpreter path=1|0; under GLock }
type
  TBackendSeen = record
    Key: string;         { the backend and its image (BackendKey) }
    Session: string;     { whose container; '' = the image itself }
    Found: string;       { ' bash python3 ': what a look found; '' = not looked }
    NoPython: Boolean;   { a run there said python3 is not installed }
  end;

var
  GSeen: array of TBackendSeen;       { under GLock; oldest first }

threadvar
  GProbeScope: string;                { the session this thread answers for }

var
  GRestricted: Boolean = False;       { sandbox.restrict_to_workspace, as in force }

function NormalizeCodeLang(const S: string): string;
var
  L: string;
begin
  L := LowerCase(Trim(S));
  if (L = '') or (L = 'auto') then Exit('auto');
  if (L = 'bash') or (L = 'sh') then Exit('bash');
  if (L = 'powershell') or (L = 'pwsh') or (L = 'ps') then Exit('powershell');
  if (L = 'python') or (L = 'python3') or (L = 'py') then Exit('python');
  if (L = 'node') or (L = 'nodejs') or (L = 'js') or (L = 'javascript') then Exit('node');
  if L = 'php' then Exit('php');
  if (L = 'pascal') or (L = 'instantfpc') or (L = 'ifpc') or (L = 'fpc') or
     (L = 'pas') or (L = 'freepascal') then Exit('pascal');
  Result := '';
end;

function IsShellCodeLang(const Lang: string): Boolean;
begin
  Result := (Lang = 'bash') or (Lang = 'powershell');
end;

procedure SetExecuteCodeDefaultLang(const Lang: string);
var
  L: string;
  i: Integer;
begin
  L := NormalizeCodeLang(Lang);
  if L = '' then L := 'auto';
  GLock.Acquire;
  try
    if L <> GDefault then
    begin
      GFallbackNoted := False;
      { The setting changed (PUT /v1/config): look at Python afresh. Not on
        every load -- LoadConfig applies the same value again and again. }
      GProbes.Clear;
      for i := 0 to High(GSeen) do GSeen[i].NoPython := False;
    end;
    GDefault := L;
  finally
    GLock.Release;
  end;
end;

function BackendKey: string;
var
  B: IShellBackend;
begin
  B := GetActiveShellBackend;
  if (B = nil) or ShellBackendIsLocal then Exit('');
  Result := B.Name + '|' + B.Describe;
end;

procedure SetBackendProbeScope(const SessionId: string);
begin
  GProbeScope := SessionId;
end;

function BackendProbeScope: string;
begin
  Result := GProbeScope;
end;

{ Under GLock. -1 when there is none. }
function SeenIndex(const Key, Session: string): Integer;
var
  i: Integer;
begin
  for i := 0 to High(GSeen) do
    if (GSeen[i].Session = Session) and (GSeen[i].Key = Key) then Exit(i);
  Result := -1;
end;

procedure SeenDelete(Idx: Integer);
var
  i: Integer;
begin
  for i := Idx to High(GSeen) - 1 do GSeen[i] := GSeen[i + 1];
  SetLength(GSeen, Length(GSeen) - 1);
end;

(* Under GLock. The entry for Key and Session, made when it is not there.
   At the bound the oldest session's answer goes (an image's only when
   there is nothing else): the session is looked at again when it next
   runs a script. *)
function SeenEnsure(const Key, Session: string): Integer;
var
  i, Drop: Integer;
begin
  Result := SeenIndex(Key, Session);
  if Result >= 0 then Exit;
  if Length(GSeen) >= BackendSeenMax then
  begin
    Drop := 0;
    for i := 0 to High(GSeen) do
      if GSeen[i].Session <> '' then begin Drop := i; Break; end;
    SeenDelete(Drop);
  end;
  SetLength(GSeen, Length(GSeen) + 1);
  Result := High(GSeen);
  GSeen[Result].Key := Key;
  GSeen[Result].Session := Session;
  UniqueString(GSeen[Result].Key);
  UniqueString(GSeen[Result].Session);
  GSeen[Result].Found := '';
  GSeen[Result].NoPython := False;
end;

procedure ForgetBackendSession(const SessionId: string);
var
  i: Integer;
begin
  if SessionId = '' then Exit;
  GLock.Acquire;
  try
    for i := High(GSeen) downto 0 do
      if GSeen[i].Session = SessionId then SeenDelete(i);
  finally
    GLock.Release;
  end;
end;

function BackendSeenCount: Integer;
begin
  GLock.Acquire;
  try
    Result := Length(GSeen);
  finally
    GLock.Release;
  end;
end;

(* The "python3 is not installed there" mark of the container this thread
   answers for: its session's, or the image's where there is no session. *)
procedure SetNoPythonMark(Value: Boolean);
var
  Key: string;
  Idx: Integer;
begin
  Key := BackendKey;
  if Key = '' then Exit;
  GLock.Acquire;
  try
    if Value then
    begin
      { the index first: SeenEnsure may move the array }
      Idx := SeenEnsure(Key, GProbeScope);
      GSeen[Idx].NoPython := True;
    end
    else
    begin
      Idx := SeenIndex(Key, GProbeScope);
      if Idx >= 0 then GSeen[Idx].NoPython := False;
    end;
  finally
    GLock.Release;
  end;
end;

procedure ForgetPythonProbe;
begin
  GLock.Acquire;
  try
    GProbes.Clear;
  finally
    GLock.Release;
  end;
  SetNoPythonMark(False);
end;

function BackendProbeCommand: string;
var
  i: Integer;
begin
  Result := 'for c in';
  for i := Low(BackendProbeNames) to High(BackendProbeNames) do
    Result := Result + ' ' + BackendProbeNames[i];
  Result := Result + '; do command -v "$c" >/dev/null 2>&1 && echo "pc-has:$c"; done; ' +
            'echo pc-probe-done';
end;

function ParseBackendProbe(const Output: string; out Found: string): Boolean;
var
  Lines: TStringList;
  i, j: Integer;
  L: string;
begin
  Found := ' ';
  Result := False;
  Lines := TStringList.Create;
  try
    Lines.Text := Output;
    for i := 0 to Lines.Count - 1 do
    begin
      L := Trim(Lines[i]);
      if L = 'pc-probe-done' then Result := True
      else if Copy(L, 1, 7) = 'pc-has:' then
      begin
        L := Copy(L, 8, MaxInt);
        { only a name that was asked about }
        for j := Low(BackendProbeNames) to High(BackendProbeNames) do
          if (BackendProbeNames[j] = L) and (Pos(' ' + L + ' ', Found) = 0) then
            Found := Found + L + ' ';
      end;
    end;
  finally
    Lines.Free;
  end;
  if not Result then Found := '';
end;

function ProbeBackendInterpreters(const SessionId: string): Boolean;
var
  Key, Out_, Found: string;
  Code, Idx, Base: Integer;
begin
  Result := False;
  Key := BackendKey;
  if Key = '' then Exit;
  try
    Code := RunOneShotWithEnvViaBackend(SessionId, BackendProbeCommand, '', nil, Out_);
  except
    Exit;
  end;
  if (Code <> 0) or not ParseBackendProbe(Out_, Found) then Exit;
  GLock.Acquire;
  try
    Idx := SeenEnsure(Key, SessionId);
    if SessionId = '' then Result := GSeen[Idx].Found <> Found;
    GSeen[Idx].Found := Found;
    UniqueString(GSeen[Idx].Found);
    { what the probe saw replaces what a failed run suggested }
    GSeen[Idx].NoPython := False;
    (* The image's answer is set once, by the first look there is (a
       session's new container), and not rewritten: a later look, in this
       session or another, is of a container somebody has worked in. *)
    if SessionId <> '' then
    begin
      Base := SeenIndex(Key, '');
      if (Base < 0) or (GSeen[Base].Found = '') then
      begin
        Base := SeenEnsure(Key, '');
        GSeen[Base].Found := Found;
        UniqueString(GSeen[Base].Found);
        GSeen[Base].NoPython := False;
        Result := True;
      end;
    end;
  finally
    GLock.Release;
  end;
end;

function BackendSessionProbed(const SessionId: string): Boolean;
var
  Key: string;
  Idx: Integer;
begin
  Result := False;
  Key := BackendKey;
  if Key = '' then Exit;
  GLock.Acquire;
  try
    Idx := SeenIndex(Key, SessionId);
    Result := (Idx >= 0) and (GSeen[Idx].Found <> '');
  finally
    GLock.Release;
  end;
end;

(* What is known of where this thread's commands run: its session's own
   container when the thread answers for one that has been looked at, else
   the image. '' when nothing is known. *)
function BackendFound: string;
var
  Key: string;
  Idx: Integer;
begin
  Result := '';
  Key := BackendKey;
  if Key = '' then Exit;
  GLock.Acquire;
  try
    Idx := -1;
    if GProbeScope <> '' then
    begin
      Idx := SeenIndex(Key, GProbeScope);
      if (Idx >= 0) and (GSeen[Idx].Found = '') then Idx := -1;
    end;
    if Idx < 0 then Idx := SeenIndex(Key, '');
    if Idx >= 0 then
    begin
      Result := GSeen[Idx].Found;
      UniqueString(Result);
    end;
  finally
    GLock.Release;
  end;
end;

function BackendInterpretersKnown: Boolean;
begin
  Result := BackendFound <> '';
end;

function BackendHasCommand(const Name: string): Boolean;
begin
  Result := Pos(' ' + Name + ' ', BackendFound) > 0;
end;

function BackendToolsNote: string;
var
  Found, Have, Lack, Img: string;
  i: Integer;
begin
  Result := '';
  Found := BackendFound;
  if Found = '' then Exit;
  Have := '';
  Lack := '';
  for i := Low(BackendProbeNames) to High(BackendProbeNames) do
    if Pos(' ' + BackendProbeNames[i] + ' ', Found) > 0 then
    begin
      if Have <> '' then Have := Have + ', ';
      Have := Have + BackendProbeNames[i];
    end
    else
    begin
      if Lack <> '' then Lack := Lack + ', ';
      Lack := Lack + BackendProbeNames[i];
    end;
  Img := ShellBackendImage;
  Result := 'Commands run in the ' + GetActiveShellBackend.Name + ' shell backend';
  if Img <> '' then Result := Result + ' (image ' + Img + ')';
  Result := Result + ', not on this host. Installed there: ';
  if Have = '' then Result := Result + 'none of the usual tools' else Result := Result + Have;
  if Lack <> '' then Result := Result + '; not installed: ' + Lack;
  Result := Result + '.';
end;

function BackendLangMissingMessage(const Lang: string): string;
var
  Img, Eg, Shell: string;
begin
  Img := ShellBackendImage;
  Result := 'execute_code: no ' + Lang + ' interpreter in the ' +
            GetActiveShellBackend.Name + ' shell backend''s image';
  if Img <> '' then Result := Result + ' (' + Img + ')';
  if Lang = 'python' then Eg := 'python:3.12-slim-bookworm'
  else if Lang = 'node' then Eg := 'node:22-bookworm-slim'
  else if Lang = 'php' then Eg := 'php:8.3-cli-bookworm'
  else Eg := '';
  Shell := 'Use "lang":"bash"';
  if (Lang <> 'python') and BackendHasCommand('python3') then
    Shell := Shell + ' or "lang":"python"';
  Result := Result + '. ' + Shell + ', or set shell_backend_docker.image in ' +
            'config.json to an image that has it';
  if Eg <> '' then Result := Result + ' (e.g. ' + Eg + ')';
  Result := Result + ' and restart PasClaw.';
end;

procedure NoteBackendPythonMissing;
begin
  SetNoPythonMark(True);
end;

procedure ClearBackendPythonMissing;
begin
  SetNoPythonMark(False);
end;

function BackendLacksPython: Boolean;
var
  Key: string;
  Idx: Integer;
begin
  Result := False;
  Key := BackendKey;
  if Key = '' then Exit;
  { looked: what was found decides }
  if BackendInterpretersKnown then Exit(not BackendHasCommand('python3'));
  GLock.Acquire;
  try
    Idx := SeenIndex(Key, GProbeScope);
    Result := (Idx >= 0) and GSeen[Idx].NoPython;
  finally
    GLock.Release;
  end;
end;

function IsStorePythonAlias(const Path: string): Boolean;
begin
  Result := Pos('\WINDOWSAPPS\', UpperCase(Path)) > 0;
end;

function ExecuteCodeDefaultLang: string;
begin
  GLock.Acquire;
  try
    Result := GDefault;
    UniqueString(Result);
  finally
    GLock.Release;
  end;
end;

function ShellAutoCodeLang: string;
begin
  if not ShellBackendIsLocal then Exit('bash');
  {$IFDEF MSWINDOWS}
  Result := 'powershell';
  {$ELSE}
  Result := 'bash';
  {$ENDIF}
end;

{ Where Exe is on this host's PATH, '' when not. On Windows the .exe name
  too, and never the WindowsApps "python3" stub that opens the Store
  instead of running. }
function PythonRuns(const Path, Arg: string): Boolean; forward;

(* With Probe, only a Python that runs (PythonRuns with Arg) counts, so a
   stub early on PATH -- the Store alias, or a broken python3 -- does not
   hide a working one later on it. *)
function FindOnPath(const Exe: string; Probe: Boolean = False;
                    const Arg: string = ''): string;
var
  P, Dir: string;
  Dirs: TStringList;
  I: Integer;
begin
  Result := '';
  P := CodeLangSearchPath;
  if P = '' then P := GetEnvironmentVariable('PATH');
  { Directory by directory, so a Store alias early on PATH does not hide
    a real python.exe later on it. }
  Dirs := TStringList.Create;
  try
    Dirs.Delimiter := PathSep;
    Dirs.StrictDelimiter := True;
    Dirs.DelimitedText := P;
    for I := 0 to Dirs.Count - 1 do
    begin
      Dir := Trim(Dirs[I]);
      if Dir = '' then Continue;
      Result := FileSearch(Exe, Dir);
      {$IFDEF MSWINDOWS}
      if Result = '' then Result := FileSearch(Exe + '.exe', Dir);
      if IsStorePythonAlias(Result) then Result := '';
      {$ENDIF}
      if Result = '' then Continue;
      Result := ExpandFileName(Result);
      if (not Probe) or PythonRuns(Result, Arg) then Exit;
      Result := '';
    end;
  finally
    Dirs.Free;
  end;
end;

function OnPath(const Exe: string): Boolean;
begin
  Result := FindOnPath(Exe) <> '';
end;

(* Does the Python at Path (with Arg, '-3' for the launcher) run? Asked
   once per path: `"<path>" [-3] -c "print(1)"` must exit 0 with 1 as its
   last line. A Store stub that slipped past the path test, a broken
   install or a launcher with no Python 3 behind it all fail it. Ten
   seconds at most -- a first start after install can be slow. *)
function PythonRuns(const Path, Arg: string): Boolean;
var
  Key, Out_, Cmd, Last: string;
  Idx, Prev, Code, I: Integer;
  Sl: TStringList;
begin
  Key := Path + '|' + Arg;
  GLock.Acquire;
  try
    Idx := GProbes.IndexOfName(Key);
    if Idx >= 0 then Exit(GProbes.ValueFromIndex[Idx] = '1');
  finally
    GLock.Release;
  end;
  {$IFDEF FREEPASCALOS}
  Result := True;
  {$ELSE}
  Cmd := '"' + Path + '"';
  if Arg <> '' then Cmd := Cmd + ' ' + Arg;
  Cmd := Cmd + ' -c "print(1)"';
  Prev := ShellTimeoutOverrideMs;
  SetShellTimeoutOverrideMs(10000);
  try
    try
      Code := RunOneShot(Cmd, Out_);
    except
      Code := -1;
      Out_ := '';
    end;
  finally
    if Prev > 0 then SetShellTimeoutOverrideMs(Prev) else SetShellTimeoutOverrideMs(-1);
  end;
  Last := '';
  Sl := TStringList.Create;
  try
    Sl.Text := Out_;
    for I := Sl.Count - 1 downto 0 do
      if Trim(Sl[I]) <> '' then
      begin
        Last := Trim(Sl[I]);
        Break;
      end;
  finally
    Sl.Free;
  end;
  Result := (Code = 0) and (Last = '1');
  {$ENDIF}
  GLock.Acquire;
  try
    if GProbes.IndexOfName(Key) < 0 then
      GProbes.Add(Key + '=' + IntToStr(Ord(Result)));
  finally
    GLock.Release;
  end;
end;

(* The first Python on PATH that runs: its command words, the FULL PATH
   of the executable that passed the probe (and '-3' for the launcher).
   The bare name would be looked up again when the script is spawned, and
   on Windows that can find the WindowsApps Store alias FindOnPath skipped
   (Codex P2 on #780). False, ['python3'], when none runs. *)
function FindWorkingPython(out A, B: string): Boolean;
begin
  Result := True;
  B := '';
  A := FindOnPath('python3', True);
  if A <> '' then Exit;
  A := FindOnPath('python', True);
  if A <> '' then Exit;
  {$IFDEF MSWINDOWS}
  B := '-3';
  A := FindOnPath('py', True, '-3');
  if A <> '' then Exit;
  B := '';
  {$ENDIF}
  A := 'python3';
  Result := False;
end;

function PythonWorksForAuto: Boolean;
var
  A, B: string;
begin
  if not ShellBackendIsLocal then Exit(not BackendLacksPython);
  Result := FindWorkingPython(A, B);
end;

procedure SetCodeLangWorkspaceRestricted(Restricted: Boolean);
begin
  GLock.Acquire;
  try
    GRestricted := Restricted;
  finally
    GLock.Release;
  end;
end;

function InterpretersGated: Boolean;
begin
  if not ShellBackendIsLocal then Exit(False);
  GLock.Acquire;
  try
    Result := GRestricted;
  finally
    GLock.Release;
  end;
end;

function IsGatedCodeLang(const Lang: string): Boolean;
begin
  Result := (Lang = 'python') or (Lang = 'node') or (Lang = 'php') or (Lang = 'pascal');
end;

function GatedCodeLangs: string;
begin
  if InterpretersGated then Result := 'python, node, php, pascal'
  else Result := '';
end;

function AutoCodeLang: string;
begin
  { Row 3: the shell rules do not read a Python script, so Automatic does
    not send the model there. Before the probe: no Python is started. }
  if InterpretersGated then Exit(ShellAutoCodeLang);
  if PythonWorksForAuto then Result := 'python'
  else Result := ShellAutoCodeLang;
end;

function AutoCodeLangReason: string;
begin
  if not ShellBackendIsLocal then
  begin
    if BackendLacksPython then Result := 'docker_no_python'
    else Result := 'docker_python';
  end
  else if InterpretersGated then Result := 'local_restricted'
  else if PythonWorksForAuto then Result := 'local_python'
  else Result := 'local_no_python';
end;

function RestrictedAutoCodeLangDetail: string;
begin
  Result := ShellAutoCodeLang + ' (restrict_to_workspace is on: the shell safety ' +
    'rules do not read Python scripts, so Python is not the automatic choice ' +
    'and asks first)';
end;

function AutoCodeLangDetail: string;
var
  A, B: string;
begin
  if not ShellBackendIsLocal then
  begin
    if BackendLacksPython then
      Result := ShellAutoCodeLang + ' (python3 was not found in the ' +
        GetActiveShellBackend.Name + ' shell backend)'
    else
      Result := 'python (python3 in the ' + GetActiveShellBackend.Name +
        ' shell backend; without it, ' + ShellAutoCodeLang + ')';
    Exit;
  end;
  if InterpretersGated then Exit(RestrictedAutoCodeLangDetail);
  if FindWorkingPython(A, B) then
  begin
    if B <> '' then A := A + ' ' + B;
    Result := 'python (' + A + ' was found; without Python, ' + ShellAutoCodeLang + ')';
  end
  else
    Result := ShellAutoCodeLang + ' (no working Python was found)';
end;

function CodeLangCommand(const Lang: string; out Words: TStringArray): Boolean;
var
  L, PyA, PyB: string;

  procedure Put(const A: string; const B: string = '');
  begin
    if B = '' then SetLength(Words, 1) else SetLength(Words, 2);
    Words[0] := A;
    if B <> '' then Words[1] := B;
  end;

begin
  Words := nil;
  Result := True;
  L := NormalizeCodeLang(Lang);
  if L = 'auto' then L := AutoCodeLang;
  if not ShellBackendIsLocal then
  begin
    if L = 'python' then
    begin
      { Until a probe has looked: always, since the mark
        NoteBackendPythonMissing leaves only steers Automatic. Once one
        has: what it found. }
      Put('python3');
      if BackendInterpretersKnown then Result := BackendHasCommand('python3');
    end
    else if L = 'bash' then Put('bash')
    else
    begin
      { node, php, instantfpc and PowerShell: not in the backend's stock
        Linux image, so there only when a probe found them }
      if L = 'node' then begin Put('node'); Result := BackendHasCommand('node'); end
      else if L = 'php' then begin Put('php'); Result := BackendHasCommand('php'); end
      else if L = 'pascal' then
      begin
        Put('instantfpc');
        Result := BackendHasCommand('instantfpc') and BackendHasCommand('fpc');
      end
      else begin Put('pwsh'); Result := BackendHasCommand('pwsh'); end;
    end;
    Exit;
  end;
  if L = 'bash' then
  begin
    {$IFDEF FREEPASCALOS}
    Put('sh');
    {$ELSE}
    Put('bash');
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    Result := OnPath('bash');
    {$ENDIF}
  end
  else if L = 'powershell' then
  begin
    if OnPath('pwsh') then Put('pwsh')
    else
    begin
      Put('powershell');
      {$IFNDEF MSWINDOWS}
      Result := False;
      {$ENDIF}
    end;
  end
  else if L = 'python' then
  begin
    { One that runs, not merely one on PATH (PythonRuns). }
    Result := FindWorkingPython(PyA, PyB);
    Put(PyA, PyB);
  end
  else if L = 'node' then
  begin
    Put('node');
    Result := OnPath('node');
  end
  else if L = 'php' then
  begin
    Put('php');
    Result := OnPath('php');
  end
  else if L = 'pascal' then
  begin
    { instantfpc compiles with the fpc it finds on PATH: both or neither }
    Put('instantfpc');
    Result := OnPath('instantfpc') and OnPath('fpc');
  end
  else
    Result := False;
end;

function CodeLangAvailable(const Lang: string): Boolean;
var
  W: TStringArray;
begin
  Result := CodeLangCommand(Lang, W);
end;

function CodeLangInterpreter(const Lang: string): string;
var
  W: TStringArray;
  i: Integer;
begin
  Result := '';
  if not CodeLangCommand(Lang, W) then Exit;
  for i := 0 to High(W) do
  begin
    if Result <> '' then Result := Result + ' ';
    Result := Result + W[i];
  end;
end;

function LangTitle(const L: string): string;
begin
  if L = 'python' then Result := 'Python'
  else if L = 'powershell' then Result := 'PowerShell'
  else if L = 'node' then Result := 'JavaScript (node)'
  else if L = 'php' then Result := 'PHP'
  else if L = 'pascal' then Result := 'Pascal (instantfpc and fpc)'
  else Result := L;
end;

function EffectiveCodeLang(out Note: string): string;
var
  D: string;
begin
  Note := '';
  D := ExecuteCodeDefaultLang;
  if D = 'auto' then Exit(AutoCodeLang);
  if CodeLangAvailable(D) then Exit(D);
  Result := AutoCodeLang;
  Note := 'execute_code.default_lang is "' + D + '" but no ' + LangTitle(D) +
          ' interpreter was found here';
  if D = 'python' then Note := Note + ' (looked for python3, python' +
    {$IFDEF MSWINDOWS}' and py -3' +{$ENDIF} ')';
  Note := Note + ', so scripts without "lang" run as ' + Result + ' (auto).';
end;

function TakeFallbackNote: Boolean;
begin
  GLock.Acquire;
  try
    Result := not GFallbackNoted;
    GFallbackNoted := True;
  finally
    GLock.Release;
  end;
end;

function AvailableCodeLangs: string;
var
  Note: string;
begin
  Result := AvailableCodeLangsAfter(EffectiveCodeLang(Note));
end;

function AvailableCodeLangsAfter(const Eff: string): string;
var
  i: Integer;
begin
  Result := Eff;
  for i := 1 to High(CodeLangChoices) do
    if (CodeLangChoices[i] <> Eff) and CodeLangAvailable(CodeLangChoices[i]) then
      Result := Result + ', ' + CodeLangChoices[i];
end;

function CodeLangToolCall(const Lang: string): string;
begin
  if (Lang = 'python') or (Lang = 'node') then
    Result := '`tool("<name>", {...})` (returns the result text)'
  else if Lang = 'php' then
    Result := '`tool(''<name>'', [...])` (an array or a JSON string; returns the result text)'
  else if Lang = 'pascal' then
    Result := '`tool(''<name>'', ''<json>'')` (returns the result as a string)'
  else
    Result := '`tool <name> ''<json-args>''`';
end;

function JStr(const S: string): string;
var
  i: Integer;
begin
  Result := '"';
  for i := 1 to Length(S) do
    case S[i] of
      '"':  Result := Result + '\"';
      '\':  Result := Result + '\\';
      #10:  Result := Result + '\n';
      #13:  Result := Result + '\r';
      #9:   Result := Result + '\t';
    else
      if Ord(S[i]) < 32 then Result := Result + ' ' else Result := Result + S[i];
    end;
  Result := Result + '"';
end;

function CodeLangStatusJSON: string;
var
  Note, Eff: string;
  i: Integer;
  Avail: Boolean;
  Gated: string;
begin
  Eff := EffectiveCodeLang(Note);
  Gated := '';
  if InterpretersGated then
    for i := 1 to High(CodeLangChoices) do
      if IsGatedCodeLang(CodeLangChoices[i]) then
      begin
        if Gated <> '' then Gated := Gated + ',';
        Gated := Gated + JStr(CodeLangChoices[i]);
      end;
  Result := '{"default":' + JStr(ExecuteCodeDefaultLang) +
            ',"auto":' + JStr(AutoCodeLang) +
            ',"auto_detail":' + JStr(AutoCodeLangDetail) +
            ',"auto_reason":' + JStr(AutoCodeLangReason) +
            ',"restricted":' + LowerCase(BoolToStr(InterpretersGated, True)) +
            ',"gated_langs":[' + Gated + ']' +
            ',"effective":' + JStr(Eff) +
            ',"note":' + JStr(Note) +
            ',"local":' + LowerCase(BoolToStr(ShellBackendIsLocal, True)) +
            ',"langs":[';
  for i := 1 to High(CodeLangChoices) do
  begin
    if i > 1 then Result := Result + ',';
    Avail := CodeLangAvailable(CodeLangChoices[i]);
    Result := Result + '{"id":' + JStr(CodeLangChoices[i]) +
              ',"available":' + LowerCase(BoolToStr(Avail, True)) +
              ',"interpreter":' + JStr(CodeLangInterpreter(CodeLangChoices[i])) + '}';
  end;
  Result := Result + ']}';
end;

initialization
  GLock := TCriticalSection.Create;
  GProbes := TStringList.Create;
  ShellBackendToolsNoteHook := BackendToolsNote;
  ShellSessionContainerHook := ForgetBackendSession;

finalization
  ShellSessionContainerHook := nil;
  ShellBackendToolsNoteHook := nil;
  FreeAndNil(GProbes);
  FreeAndNil(GLock);

end.
