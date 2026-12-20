(*
  PasClaw.Tools.CodeLang -- which language execute_code writes in.

  execute_code used to pick by platform alone: PowerShell on Windows, bash
  everywhere else (and bash inside a non-local shell backend, whose Linux
  image has no PowerShell). config.json's execute_code.default_lang lets
  the operator say otherwise:

    auto        the platform pick above (the default)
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

{ What auto means where scripts run: bash under a non-local shell backend
  (its image has no PowerShell), else PowerShell on Windows, bash elsewhere. }
function AutoCodeLang: string;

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

(* How a script calls back into the tools, in Lang: `tool x '<json>'` in a
   shell, `tool("x", {...})` in Python and JavaScript. *)
function CodeLangToolCall(const Lang: string): string;

{ For the Settings pages: the setting, what auto means, what runs, and each
  language with whether it is here. One JSON object. }
function CodeLangStatusJSON: string;

implementation

uses
  SysUtils, SyncObjs,
  PasClaw.Shell.Backend;

var
  GLock: TCriticalSection = nil;
  GDefault: string = 'auto';
  GFallbackNoted: Boolean = False;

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
begin
  L := NormalizeCodeLang(Lang);
  if L = '' then L := 'auto';
  GLock.Acquire;
  try
    if L <> GDefault then GFallbackNoted := False;
    GDefault := L;
  finally
    GLock.Release;
  end;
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

function AutoCodeLang: string;
begin
  if not ShellBackendIsLocal then Exit('bash');
  {$IFDEF MSWINDOWS}
  Result := 'powershell';
  {$ELSE}
  Result := 'bash';
  {$ENDIF}
end;

{ On this host's PATH. On Windows the .exe name too, and never the
  WindowsApps "python3" stub that opens the Store instead of running. }
function OnPath(const Exe: string): Boolean;
var
  Found, P: string;
begin
  P := CodeLangSearchPath;
  if P = '' then P := GetEnvironmentVariable('PATH');
  Found := FileSearch(Exe, P);
  {$IFDEF MSWINDOWS}
  if Found = '' then Found := FileSearch(Exe + '.exe', P);
  if Pos('\WindowsApps\', Found) > 0 then Found := '';
  {$ENDIF}
  Result := Found <> '';
end;

function CodeLangCommand(const Lang: string; out Words: TStringArray): Boolean;
var
  L: string;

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
    if L = 'python' then Put('python3')
    else if L = 'bash' then Put('bash')
    else
    begin
      { node, php, instantfpc and PowerShell: not in the backend's stock
        Linux image }
      if L = 'node' then Put('node')
      else if L = 'php' then Put('php')
      else if L = 'pascal' then Put('instantfpc')
      else Put('pwsh');
      Result := False;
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
    if OnPath('python3') then Put('python3')
    else if OnPath('python') then Put('python')
    {$IFDEF MSWINDOWS}
    else if OnPath('py') then Put('py', '-3')
    {$ENDIF}
    else
    begin
      Put('python3');
      Result := False;
    end;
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
  Note, Eff: string;
  i: Integer;
begin
  Eff := EffectiveCodeLang(Note);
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
begin
  Eff := EffectiveCodeLang(Note);
  Result := '{"default":' + JStr(ExecuteCodeDefaultLang) +
            ',"auto":' + JStr(AutoCodeLang) +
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

finalization
  FreeAndNil(GLock);

end.
