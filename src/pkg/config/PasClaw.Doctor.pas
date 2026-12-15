(*
  PasClaw.Doctor - the install checks behind `pasclaw doctor` and the
  Doctor suite app, and the repairs PasClaw can make for some of them.

  Moved out of PasClaw.Cmd.Doctor so the gateway can run the same checks
  for the Doctor app (GET /v1/apps/doctor/read/doctor) without a second
  copy that drifts. The command still prints them; the app shows them with
  a button beside each one that has a Fix.

  A fix is only offered where the repair is certain and harmless: creating
  a directory that is missing, starting an empty MEMORY.md. A broken
  config, a missing compiler or a TLS library is the operator's to fix,
  and the reason says how.
*)
unit PasClaw.Doctor;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Config;

type
  TCheckLevel = (clPass, clWarn, clFail);

  TCheckResult = record
    Name:   string;
    Level:  TCheckLevel;
    Reason: string;
    { A repair PasClaw can make itself: DoctorFix's argument, and the
      words for its button. '' when the fix is the operator's. }
    Fix:      string;
    FixLabel: string;
  end;
  TCheckResultArray = array of TCheckResult;

function LevelName(L: TCheckLevel): string;

{ Every check, in the order the command prints them. }
function RunDoctorChecks(const Cfg: TConfig): TCheckResultArray;

(* [{check, level, reason, fix, fix_label}] *)
function DoctorChecksJSON(const Arr: TCheckResultArray): string;

{ Make the repair a check offered (its Fix). False, with Msg saying why,
  for an unknown fix or one that could not be made; Msg says what was done
  otherwise. }
function DoctorFix(const Fix: string; out Msg: string): Boolean;

implementation

uses
  PasClaw.Config.Profile,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Workspaces,
  {$IF DEFINED(FPC) AND DEFINED(LINUX)}PasClaw.Net.TLS,{$IFEND}
  PasClaw.Session.Store;

function LevelName(L: TCheckLevel): string;
begin
  case L of
    clPass: Result := 'PASS';
    clWarn: Result := 'WARN';
  else
    Result := 'FAIL';
  end;
end;

procedure AddResult(var Arr: TCheckResultArray; const Name: string;
                    Level: TCheckLevel; const Reason: string);
begin
  SetLength(Arr, Length(Arr) + 1);
  Arr[High(Arr)].Name   := Name;
  Arr[High(Arr)].Level  := Level;
  Arr[High(Arr)].Reason := Reason;
  Arr[High(Arr)].Fix := '';
  Arr[High(Arr)].FixLabel := '';
end;

procedure AddFixable(var Arr: TCheckResultArray; const Name: string;
                     Level: TCheckLevel; const Reason, Fix, FixLabel: string);
begin
  AddResult(Arr, Name, Level, Reason);
  Arr[High(Arr)].Fix := Fix;
  Arr[High(Arr)].FixLabel := FixLabel;
end;

{ Is Dir writable? Probing with a real file beats checking mode bits --
  a read-only mount and a root-owned directory both look fine in the
  metadata and fail at the first write the agent attempts. }
function DirIsWritable(const Dir: string): Boolean;
var
  Probe: string;
  F: TextFile;
begin
  Result := False;
  if not DirectoryExists(Dir) then Exit;
  Probe := JoinPath(Dir, '.pasclaw-doctor-probe');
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

procedure CheckConfig(var Arr: TCheckResultArray; const Cfg: TConfig);
var
  Path: string;
  i: Integer;
  Found: Boolean;
begin
  Path := JoinPath(GetHome, 'config.json');
  if not FileExists(Path) then
  begin
    { Not a failure: a fresh install runs on TConfig.Create's defaults. }
    AddResult(Arr, 'config', clWarn,
              'no config.json at ' + Path + ' -- running on built-in defaults');
    Exit;
  end;
  if Trim(Cfg.DefaultProvider) = '' then
  begin
    AddResult(Arr, 'config', clFail, 'config.json names no default provider');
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
    AddResult(Arr, 'config', clFail,
              'default provider "' + Cfg.DefaultProvider +
              '" has no matching entry in providers[]')
  else
    AddResult(Arr, 'config', clPass,
              'parsed; default provider "' + Cfg.DefaultProvider + '" resolves');
end;

procedure CheckWorkspace(var Arr: TCheckResultArray);
var
  Dir: string;
begin
  Dir := JoinPath(GetHome, ActiveWorkspaceName);
  if not DirectoryExists(Dir) then
  begin
    AddFixable(Arr, 'workspace', clFail, 'missing: ' + Dir, 'workspace',
               'Create the workspace');
    Exit;
  end;
  if not DirIsWritable(Dir) then
    AddResult(Arr, 'workspace', clFail, 'not writable: ' + Dir)
  else
    AddResult(Arr, 'workspace', clPass, Dir);
end;

procedure CheckMemory(var Arr: TCheckResultArray);
var
  Dir, Note: string;
  HasMem, HasScars: Boolean;
begin
  Dir := JoinPath(JoinPath(GetHome, ActiveWorkspaceName), 'memory');
  if not DirectoryExists(Dir) then
  begin
    AddFixable(Arr, 'memory', clWarn, 'no memory directory yet: ' + Dir,
               'memory', 'Create memory/ and MEMORY.md');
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
    AddResult(Arr, 'memory', clPass, Note)
  else
    AddFixable(Arr, 'memory', clWarn, Note, 'memory', 'Start MEMORY.md');
end;

procedure CheckProfile(var Arr: TCheckResultArray; const Cfg: TConfig);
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
    AddResult(Arr, 'profile', clPass, 'none named -- stock defaults');
    Exit;
  end;
  { A name that does not resolve is the gap worth reporting: the operator
    believes they are running under `security` and they are not. }
  if ResolveProfileBodies(GetHome, Named, Bodies, PErr) then
    AddResult(Arr, 'profile', clPass,
              Named + ' resolves (' + IntToStr(Length(Bodies)) + ' layer(s))')
  else
    AddResult(Arr, 'profile', clFail,
              'profile "' + Named + '" is named but does not resolve: ' + PErr);
end;

procedure CheckToolchain(var Arr: TCheckResultArray);
var
  P: string;
begin
  P := WhichExecutable('fpc');
  if P = '' then
    AddResult(Arr, 'toolchain', clWarn,
              'fpc not on PATH -- skills that build code will fail')
  else
    AddResult(Arr, 'toolchain', clPass, 'fpc at ' + P);
end;

procedure CheckSessions(var Arr: TCheckResultArray);
var
  Metas: TSessionMetaArray;
  Newest: TSession;
  Dir: string;
begin
  Dir := SessionsDir;
  if not DirectoryExists(Dir) then
  begin
    AddFixable(Arr, 'sessions', clWarn, 'no sessions directory yet: ' + Dir,
               'sessions', 'Create the sessions folder');
    Exit;
  end;
  Metas := ListSessions;
  if Length(Metas) = 0 then
  begin
    AddResult(Arr, 'sessions', clPass, '0 saved');
    Exit;
  end;
  { ListSessions returns newest first; re-open it to prove the file still
    parses rather than trusting the listing, which reads only meta. }
  Newest := TSession.Create(Metas[0].Id);
  try
    if not Newest.MetaExists then
      AddResult(Arr, 'sessions', clFail,
                IntToStr(Length(Metas)) + ' saved, but the newest (' +
                Metas[0].Id + ') does not parse')
    else
      AddResult(Arr, 'sessions', clPass,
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
procedure CheckTLS(var Arr: TCheckResultArray);
var
  Err, Note: string;
begin
  if not TLSAvailable(Err) then
  begin
    AddResult(Arr, 'tls', clWarn,
              'no TLS backend loads, so https fails (' + TLSFailures +
              ') -- install OpenSSL 3 or libcurl; see docs/troubleshooting.md');
    Exit;
  end;
  Note := TLSBackendDescription;
  if TLSIndyBackend = tlsNone then
    Note := Note + '; relay, agent --attach and email need OpenSSL 3 or 1.0.2';
  AddResult(Arr, 'tls', clPass, Note);
end;
{$IFEND}

function RunDoctorChecks(const Cfg: TConfig): TCheckResultArray;
begin
  SetLength(Result, 0);
  CheckConfig(Result, Cfg);
  CheckWorkspace(Result);
  CheckMemory(Result);
  CheckProfile(Result, Cfg);
  CheckToolchain(Result);
  CheckSessions(Result);
  {$IF DEFINED(FPC) AND DEFINED(LINUX)}
  CheckTLS(Result);
  {$IFEND}
end;

function DoctorChecksJSON(const Arr: TCheckResultArray): string;
var
  A: TJsonArray;
  O: TJsonObject;
  i: Integer;
begin
  A := TJsonArray.Create;
  try
    for i := 0 to High(Arr) do
    begin
      O := TJsonObject.Create;
      O.PutStr('check',  Arr[i].Name);
      O.PutStr('level',  LevelName(Arr[i].Level));
      O.PutStr('reason', Arr[i].Reason);
      if Arr[i].Fix <> '' then
      begin
        O.PutStr('fix',       Arr[i].Fix);
        O.PutStr('fix_label', Arr[i].FixLabel);
      end;
      A.AddObject(O);
    end;
    Result := A.ToJSON;
  finally
    A.Free;
  end;
end;

function DoctorFix(const Fix: string; out Msg: string): Boolean;
var
  Root, Mem: string;
begin
  Result := False;
  Msg := '';
  try
    Root := JoinPath(GetHome, ActiveWorkspaceName);
    if Fix = 'workspace' then
    begin
      ForceDirectories(Root);
      EnsureWorkspaceLayout(Root);
      Result := DirectoryExists(Root);
      if Result then Msg := 'created ' + Root
      else Msg := 'could not create ' + Root;
    end
    else if Fix = 'memory' then
    begin
      ForceDirectories(Root);
      EnsureWorkspaceLayout(Root);
      Mem := JoinPath(Root, 'memory');
      ForceDirectories(Mem);
      { Never over an existing one: this starts a file, it does not reset it. }
      if not FileExists(JoinPath(Mem, 'MEMORY.md')) then
        WriteFileText(JoinPath(Mem, 'MEMORY.md'),
          '# Memory' + #10#10 +
          'Durable notes PasClaw reads at the start of every turn. Write ' +
          'what it should always know: who you are, how you like to work, ' +
          'the projects that matter.' + #10);
      Result := FileExists(JoinPath(Mem, 'MEMORY.md'));
      if Result then Msg := 'memory ready: ' + JoinPath(Mem, 'MEMORY.md')
      else Msg := 'could not write ' + JoinPath(Mem, 'MEMORY.md');
    end
    else if Fix = 'sessions' then
    begin
      ForceDirectories(SessionsDir);
      Result := DirectoryExists(SessionsDir);
      if Result then Msg := 'created ' + SessionsDir
      else Msg := 'could not create ' + SessionsDir;
    end
    else
      Msg := 'no such fix: ' + Fix + ' (workspace, memory, sessions)';
  except
    on E: Exception do
    begin
      Result := False;
      Msg := E.Message;
    end;
  end;
end;

end.
