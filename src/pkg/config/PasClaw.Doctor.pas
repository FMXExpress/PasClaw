unit PasClaw.Doctor;
(*
  PasClaw.Doctor -- the install diagnostic behind `pasclaw doctor` and the
  gateway's GET /v1/doctor.

  Seven checks (eight on Linux FPC builds), each PASS / WARN / FAIL plus a
  one-line reason:

    config      config.json exists, parses, and names a resolvable
                default provider
    workspace   the active workspace directory exists and is writable
    memory      the memory directory, and whether MEMORY.md / SCARS.md
                are present
    profile     the profile this process resolved, and whether it applied
    toolchain   fpc on PATH -- skills may build code
    code        execute_code's language: what a script with no `lang`
                runs as, and WARN when execute_code.default_lang names one
                that is not installed (it then falls back to auto)
    sessions    how many sessions are saved, and whether the newest parses
    tls         (Linux FPC builds only) the TLS backend https uses in this
                process -- openssl3, openssl10 or curl, with the library's
                version -- or WARN when none loads

  A WARN never fails: it is the level for "works, but you are missing
  something optional" (no SCARS.md yet, no compiler when you may never
  build). The CLI prints and exits on these; the gateway hands them to the
  web UI and Studio as JSON, so a check written here shows up in all three.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  PasClaw.Config;

type
  TDoctorLevel = (dlPass, dlWarn, dlFail);

  TDoctorCheck = record
    Name:   string;
    Level:  TDoctorLevel;
    Reason: string;
  end;
  TDoctorChecks = array of TDoctorCheck;

{ Every check, in the order the CLI prints them. Cfg is the loaded config
  (the CLI's LoadConfig, the gateway's own); the paths come from GetHome. }
function RunDoctorChecks(const Cfg: TConfig): TDoctorChecks;

{ PASS / WARN / FAIL. }
function DoctorLevelName(L: TDoctorLevel): string;

{ True when no check FAILs. }
function DoctorOK(const Checks: TDoctorChecks): Boolean;

(* The CLI's --json: [{"check","level":"PASS|WARN|FAIL","reason"}]. *)
function DoctorChecksToCliJSON(const Checks: TDoctorChecks): string;

(* GET /v1/doctor: {"ok":bool,"checks":[{"name","level":"pass|warn|fail","reason"}]}. *)
function DoctorReportJSON(const Checks: TDoctorChecks): string;

implementation

uses
  SysUtils, Classes,
  PasClaw.Config.Profile,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Workspaces,
  PasClaw.Tools.CodeLang,   { execute_code.default_lang -- what runs here }
  PasClaw.Shell.Backend,    { sbLocal, ShellBackendIsLocal }
  {$IF DEFINED(FPC) AND DEFINED(LINUX)}PasClaw.Net.TLS,{$IFEND}
  PasClaw.Session.Store;

function DoctorLevelName(L: TDoctorLevel): string;
begin
  case L of
    dlPass: Result := 'PASS';
    dlWarn: Result := 'WARN';
  else
    Result := 'FAIL';
  end;
end;

procedure AddResult(var Arr: TDoctorChecks; const Name: string;
                    Level: TDoctorLevel; const Reason: string);
begin
  SetLength(Arr, Length(Arr) + 1);
  Arr[High(Arr)].Name   := Name;
  Arr[High(Arr)].Level  := Level;
  Arr[High(Arr)].Reason := Reason;
end;

{ Is Dir writable? Probing with a real file beats checking mode bits --
  a read-only mount and a root-owned directory both look fine in the
  metadata and fail at the first write the agent attempts. The probe name
  carries the thread id so two runs at once (the gateway serves requests
  on several threads) never delete each other's probe. }
function DirIsWritable(const Dir: string): Boolean;
var
  Probe: string;
  F: TextFile;
begin
  Result := False;
  if not DirectoryExists(Dir) then Exit;
  Probe := JoinPath(Dir, '.pasclaw-doctor-probe-' + IntToStr(UInt64(TThread.CurrentThread.ThreadID)));
  try
    AssignFile(F, Probe);
    Rewrite(F);
    WriteLn(F, 'probe');
    CloseFile(F);
    Result := True;
  except
    Exit;
  end;
  try DeleteFile(Probe); except end;
end;

{ First directory on PATH holding an executable called Name, or ''. }
function WhichExecutable(const Name: string): string;
var
  Dirs: TStringList;
  i: Integer;
  P: string;
begin
  Result := '';
  Dirs := TStringList.Create;
  try
    Dirs.Delimiter := {$IFDEF MSWINDOWS}';'{$ELSE}':'{$ENDIF};
    Dirs.StrictDelimiter := True;
    Dirs.DelimitedText := GetEnvironmentVariable('PATH');
    for i := 0 to Dirs.Count - 1 do
    begin
      if Dirs[i] = '' then Continue;
      P := JoinPath(Dirs[i], Name);
      if FileExists(P) then Exit(P);
      {$IFDEF MSWINDOWS}
      if FileExists(P + '.exe') then Exit(P + '.exe');
      {$ENDIF}
    end;
  finally
    Dirs.Free;
  end;
end;

procedure CheckConfig(var Arr: TDoctorChecks; const Cfg: TConfig);
var
  Path: string;
  i: Integer;
  Found: Boolean;
begin
  Path := JoinPath(GetHome, 'config.json');
  if not FileExists(Path) then
  begin
    { Not a failure: a fresh install runs on TConfig.Create's defaults. }
    AddResult(Arr, 'config', dlWarn,
              'no config.json at ' + Path + ' -- running on built-in defaults');
    Exit;
  end;
  if Trim(Cfg.DefaultProvider) = '' then
  begin
    AddResult(Arr, 'config', dlFail, 'config.json names no default provider');
    Exit;
  end;
  Found := False;
  for i := 0 to High(Cfg.Providers) do
    if SameText(Cfg.Providers[i].Name, Cfg.DefaultProvider) then
    begin
      Found := True;
      Break;
    end;
  if not Found then
    AddResult(Arr, 'config', dlFail,
              'default provider "' + Cfg.DefaultProvider +
              '" has no matching entry in providers[]')
  else
    AddResult(Arr, 'config', dlPass,
              'parsed; default provider "' + Cfg.DefaultProvider + '" resolves');
end;

procedure CheckWorkspace(var Arr: TDoctorChecks);
var
  Dir: string;
begin
  Dir := JoinPath(GetHome, ActiveWorkspaceName);
  if not DirectoryExists(Dir) then
  begin
    AddResult(Arr, 'workspace', dlFail, 'missing: ' + Dir);
    Exit;
  end;
  if not DirIsWritable(Dir) then
    AddResult(Arr, 'workspace', dlFail, 'not writable: ' + Dir)
  else
    AddResult(Arr, 'workspace', dlPass, Dir);
end;

procedure CheckMemory(var Arr: TDoctorChecks);
var
  Dir, Note: string;
  HasMem, HasScars: Boolean;
begin
  Dir := JoinPath(JoinPath(GetHome, ActiveWorkspaceName), 'memory');
  if not DirectoryExists(Dir) then
  begin
    AddResult(Arr, 'memory', dlWarn, 'no memory directory yet: ' + Dir);
    Exit;
  end;
  HasMem   := FileExists(JoinPath(Dir, 'MEMORY.md'));
  HasScars := FileExists(JoinPath(Dir, 'SCARS.md'));
  if HasMem then Note := 'MEMORY.md present' else Note := 'no MEMORY.md';
  if HasScars then
    Note := Note + ', SCARS.md present'
  else
    Note := Note + ', no SCARS.md (run `pasclaw learn --write-scars`)';
  if HasMem then
    AddResult(Arr, 'memory', dlPass, Note)
  else
    AddResult(Arr, 'memory', dlWarn, Note);
end;

procedure CheckProfile(var Arr: TDoctorChecks);
var
  Raw, Named, PErr: string;
  Bodies: TProfileBodyArray;
begin
  Raw := '';
  if FileExists(JoinPath(GetHome, 'config.json')) then
    Raw := ReadFileText(JoinPath(GetHome, 'config.json'));
  Named := ResolveProfileName(Raw, '');
  if Named = '' then
  begin
    AddResult(Arr, 'profile', dlPass, 'none named -- stock defaults');
    Exit;
  end;
  { A name that does not resolve is the gap worth reporting: the operator
    believes they are running under `security` and they are not. }
  if ResolveProfileBodies(GetHome, Named, Bodies, PErr) then
    AddResult(Arr, 'profile', dlPass,
              Named + ' resolves (' + IntToStr(Length(Bodies)) + ' layer(s))')
  else
    AddResult(Arr, 'profile', dlFail,
              'profile "' + Named + '" is named but does not resolve: ' + PErr);
end;

procedure CheckToolchain(var Arr: TDoctorChecks);
var
  P: string;
begin
  P := WhichExecutable('fpc');
  if P = '' then
    AddResult(Arr, 'toolchain', dlWarn,
              'fpc not on PATH -- skills that build code will fail')
  else
    AddResult(Arr, 'toolchain', dlPass, 'fpc at ' + P);
end;

procedure CheckExecuteCode(var Arr: TDoctorChecks; const Cfg: TConfig);
var
  D: string;

  { Local backend under restrict_to_workspace, by the config being checked
    (this process may not have it in force): Automatic is the shell, and
    another default asks each time. }
  function Gated: Boolean;
  begin
    Result := InterpretersGated or
      ((Cfg <> nil) and Cfg.Sandbox.RestrictToWorkspace and (Cfg.ShellBackend = sbLocal) and
       ShellBackendIsLocal);
  end;

  function GatedNote(const Lang: string): string;
  begin
    if Gated and IsGatedCodeLang(Lang) then
      Result := '; asks the operator before each script: restrict_to_workspace is on'
    else
      Result := '';
  end;

begin
  D := 'auto';
  if Cfg <> nil then D := NormalizeCodeLang(Cfg.ExecuteCodeDefaultLang);
  if D = '' then D := 'auto';
  if (D = 'auto') and Gated then
    AddResult(Arr, 'code', dlPass,
              'default auto: ' + RestrictedAutoCodeLangDetail + '; languages here: ' +
              AvailableCodeLangsAfter(ShellAutoCodeLang))
  else if D = 'auto' then
    AddResult(Arr, 'code', dlPass,
              'default auto: ' + AutoCodeLangDetail + '; languages here: ' + AvailableCodeLangs)
  else if CodeLangAvailable(D) then
    AddResult(Arr, 'code', dlPass,
              'default ' + D + ' (' + CodeLangInterpreter(D) + GatedNote(D) +
              '); languages here: ' + AvailableCodeLangs)
  else
    AddResult(Arr, 'code', dlWarn,
              'execute_code.default_lang is ' + D + ' but no ' + D + ' interpreter ' +
              'was found -- scripts without "lang" run as ' + AutoCodeLang +
              ' (auto). Install it, or set the default to auto.');
end;

procedure CheckSessions(var Arr: TDoctorChecks);
var
  Metas: TSessionMetaArray;
  Newest: TSession;
  Dir: string;
begin
  Dir := SessionsDir;
  if not DirectoryExists(Dir) then
  begin
    AddResult(Arr, 'sessions', dlWarn, 'no sessions directory yet: ' + Dir);
    Exit;
  end;
  Metas := ListSessions;
  if Length(Metas) = 0 then
  begin
    AddResult(Arr, 'sessions', dlPass, '0 saved');
    Exit;
  end;
  { ListSessions returns newest first; re-open it to prove the file still
    parses rather than trusting the listing, which reads only meta. }
  Newest := TSession.Create(Metas[0].Id);
  try
    if not Newest.MetaExists then
      AddResult(Arr, 'sessions', dlFail,
                IntToStr(Length(Metas)) + ' saved, but the newest (' +
                Metas[0].Id + ') does not parse')
    else
      AddResult(Arr, 'sessions', dlPass,
                IntToStr(Length(Metas)) + ' saved, newest ' + Metas[0].Id +
                ' parses');
  finally
    Newest.Free;
  end;
end;

{$IF DEFINED(FPC) AND DEFINED(LINUX)}
{ The backend this process would use for https, decided here as it would
  be at the first https request (PasClaw.Net.TLS). A WARN, not a FAIL: a
  local provider over http needs none. }
procedure CheckTLS(var Arr: TDoctorChecks);
var
  Err, Note: string;
begin
  if not TLSAvailable(Err) then
  begin
    AddResult(Arr, 'tls', dlWarn,
              'no TLS backend loads, so https fails (' + TLSFailures +
              ') -- install OpenSSL 3 or libcurl; see docs/troubleshooting.md');
    Exit;
  end;
  Note := TLSBackendDescription;
  if TLSIndyBackend = tlsNone then
    Note := Note + '; relay, agent --attach and email need OpenSSL 3 or 1.0.2';
  AddResult(Arr, 'tls', dlPass, Note);
end;
{$IFEND}

function RunDoctorChecks(const Cfg: TConfig): TDoctorChecks;
begin
  SetLength(Result, 0);
  CheckConfig(Result, Cfg);
  CheckWorkspace(Result);
  CheckMemory(Result);
  CheckProfile(Result);
  CheckToolchain(Result);
  CheckExecuteCode(Result, Cfg);
  CheckSessions(Result);
  {$IF DEFINED(FPC) AND DEFINED(LINUX)}
  CheckTLS(Result);
  {$IFEND}
end;

function DoctorOK(const Checks: TDoctorChecks): Boolean;
var
  i: Integer;
begin
  Result := True;
  for i := 0 to High(Checks) do
    if Checks[i].Level = dlFail then Exit(False);
end;

function DoctorChecksToCliJSON(const Checks: TDoctorChecks): string;
var
  A: TJsonArray;
  O: TJsonObject;
  i: Integer;
begin
  A := TJsonArray.Create;
  try
    for i := 0 to High(Checks) do
    begin
      O := TJsonObject.Create;
      O.PutStr('check',  Checks[i].Name);
      O.PutStr('level',  DoctorLevelName(Checks[i].Level));
      O.PutStr('reason', Checks[i].Reason);
      A.AddObject(O);
    end;
    Result := A.ToJSON;
  finally
    A.Free;
  end;
end;

function DoctorReportJSON(const Checks: TDoctorChecks): string;
var
  Root, O: TJsonObject;
  A: TJsonArray;
  i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Root.PutBool('ok', DoctorOK(Checks));
    A := TJsonArray.Create;
    for i := 0 to High(Checks) do
    begin
      O := TJsonObject.Create;
      O.PutStr('name',   Checks[i].Name);
      O.PutStr('level',  LowerCase(DoctorLevelName(Checks[i].Level)));
      O.PutStr('reason', Checks[i].Reason);
      A.AddObject(O);
    end;
    Root.PutArray('checks', A);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

end.
