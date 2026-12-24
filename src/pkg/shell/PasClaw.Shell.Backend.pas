(*
  PasClaw.Shell.Backend - the abstraction shell_exec and execute_code
  go through to actually run a command. Today there's exactly one
  implementation (local: spawn /bin/sh -c or cmd.exe /c in the host
  process via PasClaw.Platform.RunOneShot); this PR adds the Docker
  backend (docker exec into a per-session container) behind the same
  IShellBackend interface.

  Why an interface and not just a switch inside Tool_Shell:

    - shell_exec, execute_code, and a future SSH backend all share
      the same dispatch shape (Cmd + WorkDir + ExtraEnv -> Output +
      ExitCode); a switch would duplicate that shape per caller.
    - Container lifecycle (StartSession / CloseSession) only makes
      sense if the dispatcher knows about sessions. Adding it to
      the interface keeps Tool_Shell / Tool_ExecuteCode unaware of
      WHICH backend is active -- they just call Exec.
    - Mock backends for tests (record what was asked of them, return
      scripted responses) drop in cleanly.

  Lifecycle: every entry point that runs a session (pasclaw agent,
  pasclaw tui, pasclaw heartbeat, pasclaw serve, pasclaw gateway)
  calls StartShellSession(SessionId) before the first RunToolLoop
  and CloseShellSession(SessionId) when the session ends. Local
  backends ignore both -- per-process state is the session. Docker
  backends spawn a container at Start and stop it at Close.

  Selection: SetActiveShellBackend installs the process-wide active
  backend. PasClaw.Shell.Backend.Factory builds the right one from
  Cfg.ShellBackend + an optional CLI override and calls
  SetActiveShellBackend at command startup.
*)
unit PasClaw.Shell.Backend;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes;

const
  (* The image the Docker shell backend runs when the config names none.
     Debian bookworm with Python 3.12: bash, coreutils and python3, which is
     what a model writes scripts in when it sees Linux. It has no curl,
     wget, git, jq, sqlite3 command, node or php. (Until 2026-12-24 the
     default was debian:bookworm-slim, which has no python3 either.)
     PasClaw.Config and the app runner read this one constant. *)
  DefaultDockerShellImage = 'python:3.12-slim-bookworm';

type
  TShellBackendKind = (sbLocal, sbDocker);

  IShellBackend = interface
    ['{B7C0F5B3-2DCB-4A5F-9E40-7F2C6DBE1A11}']
    { Identifier for status output / log lines. e.g. 'local',
      'docker (image=python:3.12-slim-bookworm)'. Never empty. }
    function Name: string;

    { Human-readable backend descriptor for the shell_exec tool
      description -- the model reads this to know where its
      commands run, so a "wget X && make install" doesn't expect
      host persistence. }
    function Describe: string;

    { Per-session lifecycle. Local impl is a no-op. Docker impl
      spawns a long-running idle container at Start (image pull may
      block on first use) and stops it at Close. Multiple calls
      with the same SessionId are idempotent. SessionId can be ''
      for one-shot paths where a session-scoped container isn't
      worth spinning -- backend impls may either spin a per-call
      container or fall back to the legacy local behaviour
      (documented per-impl). }
    procedure StartSession(const SessionId: string);
    procedure CloseSession(const SessionId: string);

    { Run a command. WorkDir = '' uses the backend's default cwd.
      ExtraEnv = nil means no extra env. Returns the process's
      exit code; -1 on spawn failure. Output captures combined
      stdout+stderr. Mirrors RunOneShotWithEnv's contract so the
      local backend is a thin wrapper. }
    function Exec(const SessionId, Cmd, WorkDir: string;
                  ExtraEnv: TStringList;
                  out Output: string): Integer;
  end;

  { Optional capability. A backend that runs commands in a DIFFERENT
    filesystem namespace than the host (docker: a Linux container, and
    on Windows the host path can't even exist inside it) implements this
    so a caller that bakes an absolute HOST path into a command --
    notably execute_code's `bash <script>` -- can translate it to the
    path the command will actually see. Queried with Supports(), so
    host-namespace backends (local) simply don't implement it and the
    path is used unchanged. }
  IShellPathMapper = interface
    ['{3F2A9C84-1B6E-4D7A-9C2F-8E5B0A1D6F33}']
    function HostToContainerPath(const HostPath: string): string;
  end;

  (* Optional capability, the NETWORK counterpart of IShellPathMapper. A
     backend whose commands run in a different network namespace than the
     host (docker on a bridge network) implements this so execute_code's
     tool-RPC server can still be reached from inside it.

     Without it the callback was simply broken under the Docker backend:
     the server binds 127.0.0.1 and `pasclaw __tool` dialled 127.0.0.1,
     which inside a container is the CONTAINER -- nothing listening. Every
     `tool ...` and `tool --catalog` call failed with a connection error,
     which with code mode on means the MCP tools are unreachable, since
     code mode is the only way they are exposed. (Codex P1 on #609.)

     Queried with Supports(), so host-namespace backends (local) don't
     implement it and the server keeps its loopback-only binding. *)
  IShellHostRPC = interface
    ['{5E1C7A42-9B38-4C6D-A7F1-3D08B2E95C47}']
    { Host address the RPC server should listen on INSTEAD of 127.0.0.1 so
      a command in the backend's namespace can reach it. '' = loopback is
      reachable already, bind nothing extra. A non-empty address that
      cannot be bound is not fatal -- the server logs it and keeps
      loopback (that is the Docker Desktop case, where the bridge gateway
      lives in the daemon's VM and host.docker.internal already forwards
      to the host's loopback). }
    function RpcBindIP: string;

    { Host the contained command should dial. '' = 127.0.0.1. Written into
      the discovery file so `pasclaw __tool` connects there. }
    function RpcConnectHost: string;
  end;

  { Optional: the image a container backend runs, for messages that have
    to name it ("no node in image X"). }
  IShellBackendImage = interface
    ['{8C4D2E19-6A57-4B0E-9F33-21D7C5A0E6B4}']
    function ImageName: string;
  end;

{ Process-wide active backend. nil until set; helpers below treat
  nil as "use the local fallback" so a caller who never called
  SetActiveShellBackend (test harnesses, scripts that didn't go
  through a command bootstrap) still works. }
procedure SetActiveShellBackend(Backend: IShellBackend);
function  GetActiveShellBackend: IShellBackend;

{ True when tool commands run on this host: the local backend, or none set. }
function ShellBackendIsLocal: Boolean;

(* What the model is told about script interpreters. With commands run here,
   the host's PATH (PasClaw.Utils.InterpretersNote). With another backend
   they run in its container, whose PATH the host's says nothing about: say
   so, and to check there first. It told the model the host's list under the
   Docker backend too, so Python only in the container read as "do not call
   it" (Codex review on #722). *)
function ScriptInterpretersNote: string;

var
  (* Set by PasClaw.Tools.CodeLang: what is known to be in a non-local
     backend's image once a command there has looked ('' until then, and
     ScriptInterpretersNote says to check). A hook because that unit uses
     this one. *)
  ShellBackendToolsNoteHook: function: string = nil;

(* A session's container was made or is gone: whatever was learned by
   looking inside it (PasClaw.Tools.CodeLang's probe) no longer holds. A
   backend that gives each session its own container calls
   NotifyShellSessionContainer when it starts one and when it stops one;
   CloseShellSession calls it for every backend. *)
var
  ShellSessionContainerHook: procedure(const SessionId: string) = nil;
procedure NotifyShellSessionContainer(const SessionId: string);

{ The active backend's image ('' with the local backend, or one that has
  none). }
function ShellBackendImage: string;

{ True when Name is known to be there for tool commands: on the host's PATH
  with the local backend; never known with another. }
function ScriptInterpreterKnown(const Name: string): Boolean;

{ Convenience wrappers that dispatch through the active backend.
  Tool_Shell and Tool_ExecuteCode call these instead of the
  Platform.RunOneShot* primitives directly. SessionId carries
  through so the Docker backend can pick the right container. }
(* The wall-clock bound a tool's shell command gets on this thread: the
   per-call override when one is set, else the configured shell timeout,
   else the process default. What RunOneShotViaBackend applies, for a
   caller that runs the command itself. 0 = no bound. *)
function ToolShellTimeoutMs: Integer;

function RunOneShotViaBackend(const SessionId, Cmd, WorkDir: string;
                              out Output: string): Integer;
function RunOneShotWithEnvViaBackend(const SessionId, Cmd, WorkDir: string;
                                     ExtraEnv: TStringList;
                                     out Output: string): Integer;

{ Translate a host path to the path the active backend's commands will
  see. Identity unless the active backend implements IShellPathMapper
  (docker). execute_code uses this for the script path it embeds in the
  command it runs, so `bash <script>` resolves inside the container. }
function HostToContainerPathViaBackend(const HostPath: string): string;

{ Where execute_code's tool-RPC server should listen, and what a command
  running under the active backend should dial to reach it. Both '' unless
  the active backend implements IShellHostRPC (docker). Tool_ExecuteCode
  hands them to TToolRPCServer before Start. }
function ShellBackendRpcBindIP: string;
function ShellBackendRpcConnectHost: string;

{ Convenience: lifecycle for the CURRENT (active) backend. Safe
  to call when no backend is set -- both are no-ops. }
procedure StartShellSession(const SessionId: string);
procedure CloseShellSession(const SessionId: string);

{ The "current session" the next Exec should dispatch through.
  Tool_Shell and Tool_ExecuteCode read this via GetCurrentSessionId
  so they don't need a TToolLoopConfig handle just to find the
  backend container. The command bootstrap sets it after
  StartShellSession; one process at a time (gateway concurrency
  across sessions is a follow-up). Empty when no session is active
  -- backends fall back to a per-call execution path in that case
  (see TDockerShellBackend.Exec for the documented contract). }
procedure SetCurrentSessionId(const SessionId: string);
function  GetCurrentSessionId: string;

{ The session id for THIS THREAD, over the process-wide one above: a
  process that runs several sessions at once (`pasclaw acp`) and the
  background jobs they start each need their own, held past the turn
  that set it. GetCurrentSessionId returns it when set. The tool loop
  sets it around each dispatch from TToolLoopConfig.ShellSessionId, so
  parallel workers see it too; a background job sets it on its own
  thread from the id captured when it was spawned. '' clears. }
procedure SetThreadShellSessionId(const SessionId: string);
function  ThreadShellSessionId: string;

{ The directory a session works in when it is not under the workspace:
  the editor's project, for a session of `pasclaw acp`. A backend that
  isolates commands has to make it visible to that session -- the docker
  backend mounts it at the same path when it starts the session's
  container. '' forgets it. }
procedure SetShellSessionDir(const SessionId, Dir: string);
function  ShellSessionDir(const SessionId: string): string;

implementation

uses
  SyncObjs,
  PasClaw.Utils,      { InterpretersNote / InterpreterInstalled -- the host's PATH }
  PasClaw.Platform;   { used by the local-fallback path when no
                        backend is installed at call time -- keeps
                        legacy test paths working without changes }

var
  GActive:           IShellBackend = nil;
  GCurrentSessionId: string = '';

threadvar
  GThreadSessionId: string;

var
  GSessionDirs: TStringList = nil;   { SessionId=Dir; under GSessionDirsLock }
  GSessionDirsLock: TCriticalSection = nil;

procedure SetActiveShellBackend(Backend: IShellBackend);
begin
  GActive := Backend;
end;

function GetActiveShellBackend: IShellBackend;
begin
  Result := GActive;
end;

function ShellBackendIsLocal: Boolean;
begin
  Result := (GActive = nil) or SameText(GActive.Name, 'local');
end;

function ScriptInterpretersNote: string;
begin
  if ShellBackendIsLocal then
    Result := InterpretersNote
  else
  begin
    Result := '';
    if Assigned(ShellBackendToolsNoteHook) then Result := ShellBackendToolsNoteHook();
    if Result = '' then
      Result := 'Commands run in the ' + GActive.Name + ' shell backend, not on ' +
        'this host: check an interpreter there (command -v python3) before ' +
        'relying on it.';
  end;
end;

function ShellBackendImage: string;
var
  Img: IShellBackendImage;
begin
  if (GActive <> nil) and Supports(GActive, IShellBackendImage, Img) then
    Result := Img.ImageName
  else
    Result := '';
end;

function ScriptInterpreterKnown(const Name: string): Boolean;
begin
  Result := ShellBackendIsLocal and InterpreterInstalled(Name);
end;

(* The configured shell timeout is applied HERE, not in RunOneShot.

   These two wrappers are what the tool shells run through -- shell_exec
   (PasClaw.Tools.Shell), execute_code (PasClaw.Tools.ExecuteCode) and
   shell skills (PasClaw.Skills.Loader), each passing
   GetCurrentSessionId -- and nothing else does. Putting the bound in
   RunOneShot instead made it a process-wide default that every caller
   of that primitive inherited, including the ones that are not tool
   commands: PasClaw.Apps.Runner builds an app through it and
   PasClaw.Cmd.Profile runs a whole benchmark agent through it, so a
   600 s shell default killed a long build or a long experiment and
   reported it as that job failing. (Codex P2 on #608.)

   An explicit per-call override wins: shell_exec's own timeout_sec has
   already set one by the time we are called, and a caller who asked for
   30 s does not want the config's 600. The previous value is restored
   on the way out so one tool call cannot leak its bound into the next
   thing this thread runs. *)
function ApplyToolTimeout(out Prev: Integer): Boolean;
begin
  Prev := ShellTimeoutOverrideMs;
  Result := (Prev <= 0) and (ShellToolTimeoutMs > 0);
  if Result then SetShellTimeoutOverrideMs(ShellToolTimeoutMs);
end;

procedure RestoreToolTimeout(Applied: Boolean; Prev: Integer);
begin
  if not Applied then Exit;
  if Prev > 0 then SetShellTimeoutOverrideMs(Prev)
  else SetShellTimeoutOverrideMs(-1);   { -1 clears }
end;

function ToolShellTimeoutMs: Integer;
var
  Prev: Integer;
  Applied: Boolean;
begin
  Applied := ApplyToolTimeout(Prev);
  try
    Result := EffectiveShellTimeoutMs;
  finally
    RestoreToolTimeout(Applied, Prev);
  end;
end;

function RunOneShotViaBackend(const SessionId, Cmd, WorkDir: string;
                              out Output: string): Integer;
var
  Prev: Integer;
  Applied: Boolean;
begin
  Applied := ApplyToolTimeout(Prev);
  try
    if GActive <> nil then
      Result := GActive.Exec(SessionId, Cmd, WorkDir, nil, Output)
    else
      Result := RunOneShot(Cmd, WorkDir, Output);
  finally
    RestoreToolTimeout(Applied, Prev);
  end;
end;

function RunOneShotWithEnvViaBackend(const SessionId, Cmd, WorkDir: string;
                                     ExtraEnv: TStringList;
                                     out Output: string): Integer;
var
  Prev: Integer;
  Applied: Boolean;
begin
  Applied := ApplyToolTimeout(Prev);
  try
    if GActive <> nil then
      Result := GActive.Exec(SessionId, Cmd, WorkDir, ExtraEnv, Output)
    else
      Result := RunOneShotWithEnv(Cmd, WorkDir, ExtraEnv, Output);
  finally
    RestoreToolTimeout(Applied, Prev);
  end;
end;

function HostToContainerPathViaBackend(const HostPath: string): string;
var
  Mapper: IShellPathMapper;
begin
  if (GActive <> nil) and Supports(GActive, IShellPathMapper, Mapper) then
    Result := Mapper.HostToContainerPath(HostPath)
  else
    Result := HostPath;
end;

function ShellBackendRpcBindIP: string;
var
  Host: IShellHostRPC;
begin
  if (GActive <> nil) and Supports(GActive, IShellHostRPC, Host) then
    Result := Host.RpcBindIP
  else
    Result := '';
end;

function ShellBackendRpcConnectHost: string;
var
  Host: IShellHostRPC;
begin
  if (GActive <> nil) and Supports(GActive, IShellHostRPC, Host) then
    Result := Host.RpcConnectHost
  else
    Result := '';
end;

procedure StartShellSession(const SessionId: string);
begin
  if GActive <> nil then GActive.StartSession(SessionId);
end;

procedure CloseShellSession(const SessionId: string);
begin
  if GActive <> nil then GActive.CloseSession(SessionId);
  NotifyShellSessionContainer(SessionId);
end;

procedure NotifyShellSessionContainer(const SessionId: string);
begin
  if Assigned(ShellSessionContainerHook) then ShellSessionContainerHook(SessionId);
end;

procedure SetCurrentSessionId(const SessionId: string);
begin
  GCurrentSessionId := SessionId;
end;

function GetCurrentSessionId: string;
begin
  if GThreadSessionId <> '' then
    Result := GThreadSessionId
  else
    Result := GCurrentSessionId;
end;

procedure SetThreadShellSessionId(const SessionId: string);
begin
  GThreadSessionId := SessionId;
end;

function ThreadShellSessionId: string;
begin
  Result := GThreadSessionId;
end;

procedure SetShellSessionDir(const SessionId, Dir: string);
var
  i: Integer;
begin
  if SessionId = '' then Exit;
  GSessionDirsLock.Enter;
  try
    i := GSessionDirs.IndexOfName(SessionId);
    if Dir = '' then
    begin
      if i >= 0 then GSessionDirs.Delete(i);
    end
    else if i >= 0 then
      GSessionDirs.ValueFromIndex[i] := Dir
    else
      GSessionDirs.Add(SessionId + '=' + Dir);
  finally
    GSessionDirsLock.Leave;
  end;
end;

function ShellSessionDir(const SessionId: string): string;
var
  i: Integer;
begin
  Result := '';
  if SessionId = '' then Exit;
  GSessionDirsLock.Enter;
  try
    i := GSessionDirs.IndexOfName(SessionId);
    if i >= 0 then Result := GSessionDirs.ValueFromIndex[i];
  finally
    GSessionDirsLock.Leave;
  end;
end;

initialization
  GSessionDirsLock := TCriticalSection.Create;
  GSessionDirs := TStringList.Create;

finalization
  FreeAndNil(GSessionDirs);
  FreeAndNil(GSessionDirsLock);

end.
