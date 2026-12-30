(*
  PasClaw.Shell.Procs - the processes an agent's shell started.

  shell_exec, shell_background and execute_code start their command with
  PASCLAW_AGENT_PROC=<this process's tag> in its environment, and every
  program the command starts inherits it -- a server started with
  `cmd &`, `(cmd &)` or `nohup cmd &` too, though it has left the shell's
  process tree. On Linux the processes carrying the tag are found in
  /proc; elsewhere the shells PasClaw started itself are remembered
  (NoteAgentProcess) and their trees are what can be stopped.

  What uses it:
    - the shell_processes tool (PasClaw.Tools.Shell): list them, stop
      one by pid or every one whose command line holds some text -- the
      agent's own `kill` / `pkill`, limited to what it started;
    - the shell denylist (PasClaw.Tools.Sandbox): `kill <pid>` is let
      through when every pid is one of these (SetShellOwnedPidCheck);
    - gateway shutdown (PasClaw.Cmd.Gateway, PasClaw.Cmd.Serve):
      StopAllAgentProcesses, so a dev server a turn left running does not
      outlive the gateway that started it.

  A process started by a shell_background job, or with `&`, outlives the
  turn and the chat on purpose (a server the next turn tests against);
  it is listed here until it exits or is stopped, and stopped at the
  latest when the gateway stops.
*)
unit PasClaw.Shell.Procs;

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
  AgentProcEnvName = 'PASCLAW_AGENT_PROC';

type
  TAgentProcess = record
    Pid:     Integer;
    PPid:    Integer;   { 0 when unknown }
    Command: string;    { '' when it cannot be read }
  end;
  TAgentProcessArray = array of TAgentProcess;

{ 'PASCLAW_AGENT_PROC=<tag>': this process's tag, the same for its life. }
function AgentProcEnvLine: string;

{ Env (may be nil: a new list) with the tag added, for a spawn's ExtraEnv.
  Returns Env, or the new list the caller then frees. }
function WithAgentProcEnv(Env: TStringList): TStringList;

{ Remember a shell PasClaw started for the agent (its pid), for systems
  with no /proc to find the tag in. Forgotten once it has exited. }
procedure NoteAgentProcess(Pid: Integer);

{ Every live process the agent's shells started, sorted by pid. }
function ListAgentProcesses: TAgentProcessArray;
function IsAgentProcess(Pid: Integer): Boolean;

(* Stop one: SIGTERM, up to two seconds to exit, then its tree is killed
   (on Windows: taskkill /T /F at once). False when Pid is not one of the
   agent's -- nothing is signalled then. *)
function StopAgentProcess(Pid: Integer): Boolean;

{ Stop every one (gateway shutdown). Returns how many there were. }
function StopAllAgentProcesses: Integer;

{ One line per process: "pid=12 ppid=1 php -S 127.0.0.1:8080 ...". }
function FormatAgentProcesses(const L: TAgentProcessArray): string;

implementation

uses
  SyncObjs,
  {$IFDEF FPC}
    {$IFDEF UNIX}BaseUnix,{$ENDIF}
  {$ELSE}
    {$IFNDEF MSWINDOWS}Posix.Signal,{$ENDIF}
  {$ENDIF}
  PasClaw.Platform,
  PasClaw.Gateway.RunFile,   { ProcessAlive }
  PasClaw.Tools.Sandbox;     { SetShellOwnedPidCheck }

var
  GTag: string = '';
  GLock: TCriticalSection = nil;
  GNoted: TList = nil;

function AgentProcEnvLine: string;
begin
  if GTag = '' then
    GTag := IntToStr(CurrentPid) + '-' + FormatDateTime('hhnnsszzz', Now);
  Result := AgentProcEnvName + '=' + GTag;
end;

function WithAgentProcEnv(Env: TStringList): TStringList;
begin
  Result := Env;
  if Result = nil then Result := TStringList.Create;
  Result.Add(AgentProcEnvLine);
end;

procedure NoteAgentProcess(Pid: Integer);
begin
  if Pid <= 1 then Exit;
  GLock.Enter;
  try
    if GNoted.IndexOf(Pointer(NativeInt(Pid))) < 0 then
      GNoted.Add(Pointer(NativeInt(Pid)));
  finally
    GLock.Leave;
  end;
end;

function Running(Pid: Integer): Boolean;
begin
  Result := (Pid > 1) and ProcessAlive(Pid) and not ProcessIsZombie(Pid);
end;

function ListAgentProcesses: TAgentProcessArray;
var
  Pids: TList;
  i, j, Pid, Tmp, N: Integer;
begin
  SetLength(Result, 0);
  Pids := TList.Create;
  try
    ProcessesWithEnvLine(AgentProcEnvLine, Pids);
    GLock.Enter;
    try
      for i := GNoted.Count - 1 downto 0 do
      begin
        Pid := Integer(NativeInt(GNoted[i]));
        if not Running(Pid) then GNoted.Delete(i)
        else if Pids.IndexOf(GNoted[i]) < 0 then Pids.Add(GNoted[i]);
      end;
    finally
      GLock.Leave;
    end;
    { by pid: a stable order for the model and for tests }
    for i := 0 to Pids.Count - 1 do
      for j := i + 1 to Pids.Count - 1 do
        if Integer(NativeInt(Pids[j])) < Integer(NativeInt(Pids[i])) then
        begin
          Tmp := Integer(NativeInt(Pids[i]));
          Pids[i] := Pids[j];
          Pids[j] := Pointer(NativeInt(Tmp));
        end;
    N := 0;
    SetLength(Result, Pids.Count);
    for i := 0 to Pids.Count - 1 do
    begin
      Pid := Integer(NativeInt(Pids[i]));
      if (Pid = CurrentPid) or not Running(Pid) then Continue;
      Result[N].Pid := Pid;
      Result[N].PPid := ProcessParentPidOf(Pid);
      Result[N].Command := ProcessCommandLine(Pid);
      Inc(N);
    end;
    SetLength(Result, N);
  finally
    Pids.Free;
  end;
end;

function IsAgentProcess(Pid: Integer): Boolean;
var
  L: TAgentProcessArray;
  i: Integer;
begin
  Result := False;
  if Pid <= 1 then Exit;
  L := ListAgentProcesses;
  for i := 0 to High(L) do
    if L[i].Pid = Pid then Exit(True);
end;

procedure SendSig(Pid: Integer; Kill: Boolean);
begin
  if Pid <= 1 then Exit;
  {$IFDEF MSWINDOWS}
  TerminateProcessTree(Pid);
  {$ELSE}{$IFDEF FPC}{$IFDEF UNIX}
  if Kill then fpKill(Pid, SIGKILL) else fpKill(Pid, SIGTERM);
  {$ENDIF}{$ELSE}
  if Kill then kill(Pid, SIGKILL) else kill(Pid, SIGTERM);
  {$ENDIF}{$ENDIF}
end;

(* Stop the given pids and everything under them. The trees are taken
   first: `sh -c 'sleep 60 & wait'` dies of its SIGTERM and its sleep goes
   to init, out of the reach of a tree walk made afterwards. Each process
   of the captured set gets SIGTERM, children first; up to Ms is given
   for all to go; what is left gets SIGKILL. *)
procedure StopTrees(const Roots: array of Integer; Ms: Integer);
var
  Tree: TList;
  i, j, Waited, Pid: Integer;
  Left, Seen: Boolean;
  All: array of Integer;
begin
  SetLength(All, 0);
  Tree := TList.Create;
  try
    for i := 0 to High(Roots) do
    begin
      Tree.Clear;
      ProcessTreeOf(Roots[i], Tree);
      for j := 0 to Tree.Count - 1 do
      begin
        Pid := Integer(NativeInt(Tree[j]));
        Seen := False;
        for Waited := 0 to High(All) do
          if All[Waited] = Pid then begin Seen := True; Break; end;
        if (not Seen) and (Pid > 1) then
        begin
          SetLength(All, Length(All) + 1);
          All[High(All)] := Pid;
        end;
      end;
    end;
  finally
    Tree.Free;
  end;
  for i := High(All) downto 0 do SendSig(All[i], False);
  Waited := 0;
  repeat
    Left := False;
    for i := 0 to High(All) do
      if Running(All[i]) then begin Left := True; Break; end;
    if not Left then Exit;
    Sleep(50);
    Inc(Waited, 50);
  until Waited >= Ms;
  for i := High(All) downto 0 do
    if Running(All[i]) then SendSig(All[i], True);
end;

function StopAgentProcess(Pid: Integer): Boolean;
begin
  Result := IsAgentProcess(Pid);
  if not Result then Exit;
  StopTrees([Pid], 2000);
end;

function StopAllAgentProcesses: Integer;
var
  L: TAgentProcessArray;
  R: array of Integer;
  i: Integer;
begin
  L := ListAgentProcesses;
  Result := Length(L);
  if Result = 0 then Exit;
  SetLength(R, Length(L));
  for i := 0 to High(L) do R[i] := L[i].Pid;
  StopTrees(R, 2000);
end;

function FormatAgentProcesses(const L: TAgentProcessArray): string;
var
  i: Integer;
  C: string;
begin
  Result := '';
  for i := 0 to High(L) do
  begin
    C := L[i].Command;
    if C = '' then C := '(command line not readable)';
    if Length(C) > 200 then C := Copy(C, 1, 200) + '...';
    Result := Result + Format('pid=%d ppid=%d %s', [L[i].Pid, L[i].PPid, C]) + sLineBreak;
  end;
end;

function OwnedPid(Pid: Integer): Boolean;
begin
  Result := IsAgentProcess(Pid);
end;

initialization
  GLock := TCriticalSection.Create;
  GNoted := TList.Create;
  AgentProcEnvLine;   { the tag, fixed before any thread can race for it }
  SetShellOwnedPidCheck(OwnedPid);

finalization
  SetShellOwnedPidCheck(nil);
  FreeAndNil(GNoted);
  FreeAndNil(GLock);

end.
