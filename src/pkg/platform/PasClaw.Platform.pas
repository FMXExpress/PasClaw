(*
  PasClaw.Platform - cross-toolchain process primitives.

  Two surfaces:

    RunOneShot       Spawn a shell command, capture stdout+stderr, wait
                     for exit. Caps output at 1 MiB. Used by Tools.Shell
                     and Skills.Loader.

    TStdioProcess    Long-lived child process with bidirectional pipes.
                     Used by MCP.StdioClient. Write JSON-RPC frames in,
                     read responses out. Non-blocking-ish reads with a
                     small per-call buffer; ReadAvailable returns however
                     much is currently in the pipe.

  Three implementations selected at compile time:
    {$IFDEF FPC}                use fcl-process (works on every FPC target --
                                Windows, Linux, macOS, BSD, ...)
    {$ELSE} {$IFDEF MSWINDOWS}  CreateProcess + CreatePipe + ReadFile/WriteFile
    {$ELSE}                     Posix.Unistd pipe / fork / execvp / waitpid.
                                Covers every Delphi POSIX target: LINUX64,
                                MACOS64 (Intel + ARM), and the mobile
                                targets where fork is permitted.

  The interface is identical across all three so callers stay free of
  IFDEFs.
*)
unit PasClaw.Platform;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}            { Tag this unit's AnsiStrings as UTF-8 so
                                the UTF-8 bytes DecodeShellOutputBytes
                                builds survive the function return on
                                Windows. Without this, FPC implicitly
                                transcodes UTF-8 -> system ANSI
                                codepage (CP1252 on English Windows,
                                CP932 on Japanese, etc.) at the result
                                assignment, dropping characters that
                                aren't representable in the system CP
                                -- exactly the round-trip loss this
                                whole patch is trying to prevent. }
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes;

const
  OneShotMaxBytes = 1024 * 1024;  { 1 MiB cap on captured output }
  (* Past the cap a command keeps running and what it prints is read and
     thrown away (see AppendCapped). This is where that stops: a command
     that has printed this much is taken for a runaway and killed. *)
  OneShotHardStopBytes = 64 * 1024 * 1024;
  { What a command stopped by PasClaw reports: the wall clock, or
    OneShotHardStopBytes. The coreutils `timeout` convention. }
  OneShotStoppedExitCode = 124;
  (* BuildFlavour of the Free Pascal build for 32-bit Windows: the one
     made to load on Windows XP and shipped as pasclaw-<ver>-winxp-x86.zip
     (docs/windows-xp.md). *)
  WinXPBuildFlavour = 'winxp-x86';
  ReadBufferSize  = 4096;

type
  TStdioProcess = class
  private
    {$IFDEF FPC}
    FProcess: TObject;   { TProcess; declared as TObject to keep fcl-process
                           out of the public interface }
    {$ENDIF}
    {$IFNDEF FPC}{$IFDEF MSWINDOWS}
    FProcHandle: THandle;
    FWinPid:     Integer;   { PI.dwProcessId -- TerminateProcessTree wants
                              the pid, not the handle }
    FThreadHandle: THandle;
    FStdinWrite:  THandle;
    FStdoutRead:  THandle;
    {$ENDIF}{$ENDIF}
    {$IFNDEF FPC}{$IFNDEF MSWINDOWS}
    FPid:        Integer;
    FStdinFd:    Integer;   { write end of child stdin pipe }
    FStdoutFd:   Integer;   { read end of child stdout pipe }
    {$ENDIF}{$ENDIF}
    FStarted: Boolean;
    FExited:  Boolean;
    FExitCode: Integer;
  public
    constructor Create;
    destructor  Destroy; override;

    { Spawn Cmd with each entry of Args as a separate argv element. Returns
      True on successful spawn, False on failure (errno-style; check log).

      When MergeStderr is True the child's stderr is redirected into the
      same pipe as stdout, so ReadAvailable surfaces both streams. This
      is what shell-style "capture combined output" callers want -- git
      clone (progress + fatals on stderr) and RunOneShot rely on it.
      The default (False) leaves stderr inheriting from the parent
      process so a long-lived child's log lines reach the user's
      terminal instead of polluting the JSON-RPC stream on stdout --
      the contract MCP stdio servers expect.

      WorkingDir, when non-empty, becomes the child's current working
      directory. Set in the child only -- the parent's cwd is never
      touched. This matters because PasClaw's gateway may fan multiple
      shell_exec calls out concurrently, and earlier code used a
      parent-side ChDir + restore that raced under load. Implemented
      as CreateProcessW's lpCurrentDirectory on Windows, chdir() in
      the forked child on POSIX, and TProcess.CurrentDirectory on FPC. }
    function Spawn(const Cmd: string; Args: TStrings;
                    MergeStderr: Boolean = False;
                    const WorkingDir: string = '';
                    ExtraEnv: TStrings = nil): Boolean;

    { Send Buf to child stdin. Returns the byte count written. }
    function WriteBytes(const Buf; Count: Integer): Integer;
    function WriteLineUTF8(const S: string): Boolean;

    (* Close our end of the child's stdin: its reads get end-of-file at
       once. Every capture-only run calls this right after Spawn (the
       one-shot runners, RunArgvCapture, a background job): nothing will
       ever be written, and with the pipe left open a `cat`, a `read` or a
       sys.stdin.read() waited for input until the wall clock killed it.
       A caller that talks to the child (an MCP stdio server) does not. *)
    procedure CloseStdin;

    { Read up to BufSize bytes from child stdout. Returns the count actually
      read; 0 = no data available right now (or child has exited and pipe
      is drained). Does not block longer than ~50 ms. }
    function ReadAvailable(var Buf; BufSize: Integer): Integer;

    { True until the process has been reaped. }
    function Running: Boolean;

    procedure Terminate;

    { The OS process id, or 0 before a successful Spawn. Exposed so a
      caller enforcing a wall clock can reach TerminateProcessTree --
      signalling this pid alone leaves whatever the shell started
      running. }
    function ProcessId: Integer;

    property ExitCode: Integer read FExitCode;
  end;

(* The output cap, in one place for every capture loop here and the
   background runner's. Buf's N bytes go into M while there is room under
   OneShotMaxBytes; past it they are counted in Total and dropped. False
   once Total passes OneShotHardStopBytes: the caller kills the tree.

   Why a command over the cap keeps running: it was killed at the cap
   before, mid-script, so what it had and had not done depended on how
   much it happened to print, and it reported exit 0 with nothing said.
   Reading on and discarding lets it finish, with its own exit code and
   every side effect; the hard stop is for output that never ends. *)
function AppendCapped(M: TStream; const Buf; N: Integer; var Total: Int64): Boolean;

(* What a run's output ends with when it printed more than the cap: ''
   under it. Truncated (the command finished; the exit code is its own),
   or Stopped (killed at OneShotHardStopBytes, OneShotStoppedExitCode). *)
function ShellOutputCapNote(Total: Int64; Stopped: Boolean): string;

(* Run a shell command; capture combined stdout+stderr (UTF-8) up to
   OneShotMaxBytes. Returns the exit code; -1 on failure to spawn. A
   command that prints more keeps running, the rest discarded, and Output
   ends with ShellOutputCapNote. The child's stdin is closed: it reads
   end-of-file.

   WorkingDir is the directory the child process starts in. Pass an
   empty string to inherit the parent's cwd (legacy behaviour); pass
   an absolute path to bind the shell there -- Tool_Shell uses this
   to pin the shell to the sandbox workspace so a command can't
   reference relative paths above the boundary. *)
(* Which build this is, where the OS and CPU do not say: WinXPBuildFlavour
   for a Free Pascal build for 32-bit x86 Windows, '' for every other.
   Decided when the program is compiled, never by the Windows it runs on:
   that build on Windows 11 is still that build, and the Delphi build for
   32-bit Windows is not it. `pasclaw version`, `status` and the updater
   show and use it. *)
function BuildFlavour: string;

function RunOneShot   (const Cmd: string;                  out Output: string): Integer; overload;
function RunOneShot   (const Cmd, WorkingDir: string;      out Output: string): Integer; overload;

(* Same as RunOneShot, but adds ExtraEnv (a TStringList of
   "NAME=VALUE" lines) to the child process's environment on top
   of the parent's inherited env. The child sees ParentEnv +
   ExtraEnv with ExtraEnv winning on key collisions. Used by
   execute_code to pass PASCLAW_TOOL_RPC_INFO down to the spawned
   script -- a per-call temp value that mustn't leak into the
   parent process or any other concurrent RunOneShot. *)
function RunOneShotWithEnv(const Cmd, WorkingDir: string;
                            ExtraEnv: TStringList;
                            out Output: string): Integer;

(* Wall-clock bound on RunOneShot / RunOneShotWithEnv. Before this there
   was none: a command that never exited hung the turn, and the only limit
   was the 1 MiB output cap. On expiry the child is terminated, the exit
   code is 124 (the coreutils `timeout` convention) and Output ends with
   "(timed out after N s)".

   SetShellTimeoutMs is the process default (config shell_timeout_sec,
   applied by ApplyConfigGlobals; 0 = no bound). SetShellTimeoutOverrideMs
   is a per-thread override for one call -- shell_exec's `timeout_sec`
   argument -- and -1 clears it. EffectiveShellTimeoutMs is what a run
   actually uses: the override when set, else the default. *)
procedure SetShellToolTimeoutMs(Ms: Integer);
function  ShellToolTimeoutMs: Integer;
(* The Windows command line shell_exec (and every RunOneShot) hands
   CreateProcess for a command: `cmd.exe /S /C "<command>"`, the command
   verbatim between one outer pair of quotes. /S makes cmd's rule fixed:
   it strips exactly that first and last quote and runs the rest as
   typed, so `python -c "import os; print(1)"` reaches python with its
   own quotes. Quoting the command as one C-runtime argument instead
   (\" for each quote, a doubled trailing backslash) is wrong for cmd,
   which does not read \" -- python then got `"import` as its program and
   the rest split at spaces. Pure, for the unit test. *)
function  BuildWindowsShellCmdLine(const Command: string): string;

(* CmdExeCommandLine: BuildWindowsShellCmdLine for exactly the shape
   RunOneShot spawns (Cmd is cmd/cmd.exe, Args is /C plus one command);
   False, Line '', for anything else, which keeps the C-runtime quoting
   of each argument. Both the FPC and the Delphi spawn go through it. *)
function  CmdExeCommandLine(const Cmd: string; Args: TStrings;
                            out Line: string): Boolean;

(* The whole CreateProcess command line the Delphi Windows spawn
   (TStdioProcess.Spawn) builds for Cmd and Args: CmdExeCommandLine's for
   cmd.exe /C <command>, each argument quoted the C-runtime way
   (WindowsQuoteArg) otherwise. Pure, so the Linux tests pin what the
   Windows build sends. *)
function  WindowsSpawnCmdLine(const Cmd: string; Args: TStrings): string;

(* This process's id, on both compilers. FPC has SysUtils.GetProcessID;
   dcc64 does not (E2003), and goes through the platform RTL --
   GetCurrentProcessId on Windows, getpid on POSIX -- which this unit
   already uses. Here so a unit that needs a pid does not have to pull
   Winapi.Windows into its own scope, where Windows' DeleteFile and
   friends shadow SysUtils'. *)
function  CurrentPid: Integer;
procedure SetShellTimeoutOverrideMs(Ms: Integer);
function  ShellTimeoutOverrideMs: Integer;
function  EffectiveShellTimeoutMs: Integer;

(* Kill a process AND everything it started.

   Terminating the child alone does not bound anything: every shell
   command here runs as `/bin/sh -c <cmd>`, so the signal lands on the
   shell and the compiler, test runner or `sleep 100` underneath it
   keeps going -- with PasClaw already reporting exit=124. The wall
   clock has to stop the work, not just the wrapper.

   POSIX walks /proc for the descendants of Pid, signals deepest-first
   (so a parent cannot reap-and-respawn past us), SIGTERM, then SIGKILL
   whatever is still there after a short grace. Windows hands the job to
   `taskkill /T /F`, which is the documented tree kill and needs no
   snapshot API that differs between the two compilers.

   Best effort by construction: a process that exits between the walk
   and the signal is an ESRCH we ignore, and one that forks after the
   walk is missed -- the direct child is always signalled too, so the
   pipe closes and the caller is never left hanging. *)
procedure TerminateProcessTree(Pid: Integer);

(* Keep a long-lived handle -- a listening or accepted socket, a log
   file, a database -- out of every program PasClaw starts.

   A child inherits every descriptor that is not close-on-exec, and keeps
   it as long as it runs. A `php -S` the agent started through shell_exec
   held the gateway's listening socket (fd 3) after the gateway had
   exited, so the next `pasclaw gateway` on that port failed with
   "already serving". POSIX: FD_CLOEXEC. Windows: the handle is made
   non-inheritable (SetHandleInformation), since sockets are inheritable
   there by default. Best effort: an invalid handle is ignored. A no-op
   on Delphi POSIX and FreePascalOS.

   On FPC POSIX every child PasClaw spawns (shell_exec, shell_background,
   MCP servers, execute_code ...) also closes every descriptor above 2
   between fork and exec, so a descriptor nobody marked -- one Indy or
   SQLite opened, a sibling child's pipe -- does not get through either. *)
procedure SetHandleNoInherit(Handle: NativeUInt);

(* The processes whose environment holds the line NameEqValue
   ('NAME=value'), from /proc: what PasClaw.Shell.Procs uses to find
   every process an agent's shell started, those that left the shell's
   tree (`cmd &` in a subshell) included. False when there is no /proc
   to read (macOS, the BSDs, Windows); Pids is then left as it was. *)
function ProcessesWithEnvLine(const NameEqValue: string; Pids: TList): Boolean;

{ A process's command line, its arguments joined with spaces, from /proc;
  '' when it cannot be read (gone, another user's, no /proc). }
function ProcessCommandLine(Pid: Integer): string;

{ A process's parent pid from /proc (0 when unknown), and whether it is a
  zombie -- exited and not yet reaped, so nothing to stop. }
function ProcessParentPidOf(Pid: Integer): Integer;
function ProcessIsZombie(Pid: Integer): Boolean;

(* Pid and its descendants as they are now (/proc, else ps), parents
   before children; on Windows and FreePascalOS Pid alone. Taken before a
   stop signals anything, so a child its parent's death hands to init is
   still known. *)
procedure ProcessTreeOf(Pid: Integer; Tree: TList);

{ The procfs mount TerminateProcessTree reads the process table from.
  '/proc' in production; a test points it at a path that does not exist
  to exercise the `ps` fallback -- the path macOS and the BSDs take --
  on a box that does have /proc. POSIX only; a no-op on Windows. }
procedure SetProcFSRootForTests(const Path: string);

(* Run a program directly from its argv vector -- NO shell. Captures
   combined stdout+stderr (UTF-8) up to OneShotMaxBytes; returns the
   exit code, -1 on spawn failure, 124 on a timeout or when the child was
   killed at OneShotHardStopBytes. Output over the cap is discarded while
   the child runs on, as in RunOneShot, and noted the same way; the
   child's stdin is closed.

   Unlike RunOneShot there is no `/bin/sh -c` or `cmd.exe /C` wrapper,
   so Args reach the program verbatim: no word-splitting, no glob, no
   quote-stripping, and -- crucially on Windows -- no cmd.exe `%VAR%`
   percent-expansion of the arguments. Callers that assemble a command
   from model/untrusted text (the Docker backend) use this to keep that
   text out of a host shell entirely. *)
function RunArgvCapture(const Exe: string; Args: TStrings;
                        const WorkingDir: string;
                        out Output: string;
                        TimeoutMs: Integer = 0): Integer;

(* Decode a byte buffer captured from a child shell's stdout/stderr
   into a UTF-8-encoded Pascal string suitable for tool output. On
   Windows, cmd.exe writes its stdout in the SYSTEM OEM CODEPAGE
   (CP437 on US English, CP866 on Cyrillic, CP932 on Japanese,
   etc.) -- NOT UTF-8. Decoding those bytes as UTF-8 produces
   mojibake on any non-ASCII byte and was the documented cause of
   the "directory exists?" failures on D:/E:/F: drives with
   non-ASCII path components. We detect the OEM codepage via
   GetOEMCP and route through MultiByteToWideChar to UTF-16, then
   UTF-8 encode. POSIX shells already output UTF-8 so the POSIX
   path is a plain UTF-8 decode -- unchanged from the previous
   behaviour, just routed through one helper.

   Codepage parameter: 0 (default) means "auto-detect per platform"
   -- Windows uses GetOEMCP, POSIX is fixed UTF-8. Explicit
   non-zero values pin the codepage and are used by tests so a
   known CP437 byte sequence decodes the same way on Linux as it
   would on a Windows operator's box. ByteCount lets the caller
   pass only the prefix of a larger buffer; pass -1 for "all of
   Bytes". *)
function DecodeShellOutputBytes(const Bytes: TBytes;
                                ByteCount: Integer = -1;
                                Codepage: UInt32 = 0): string;

implementation

uses
  {$IFDEF FPC}
    Process
    {$IFDEF MSWINDOWS}, Windows {$ELSE}
    {$IFDEF FREEPASCALOS}, PasClaw.Platform.FreePascalOS {$ELSE}, BaseUnix
      {$IFDEF LINUX}, Syscall {$ENDIF} {$ENDIF}
    {$ENDIF}
                                           { Windows: GetOEMCP +
                                             MultiByteToWideChar for the
                                             cmd.exe output decode.
                                             Unix: fpKill + SIGTERM/SIGKILL
                                             for TerminateProcessTree. }
  {$ELSE}{$IFDEF MSWINDOWS}
    Winapi.Windows
  {$ELSE}
    Posix.Base, Posix.Unistd, Posix.Stdlib, Posix.SysWait,
    Posix.Signal, Posix.SysTypes, Posix.SysSelect,
    Posix.SysTime                  { timeval / Ptimeval for select() --
                                     NOT re-exported by Posix.SysSelect }
  {$ENDIF}{$ENDIF}
  , PasClaw.Utils   { WindowsQuoteArg (WindowsSpawnCmdLine, on every host for its test) }
  ;

var
  GShellToolTimeoutMs: Integer = 0;
threadvar
  GShellTimeoutOverrideMs: Integer;   { 0 = not set (threadvars start zeroed); -1 clears }

procedure SetShellToolTimeoutMs(Ms: Integer);
begin
  if Ms < 0 then Ms := 0;
  GShellToolTimeoutMs := Ms;
end;

function BuildFlavour: string;
begin
  {$IF DEFINED(FPC) AND DEFINED(MSWINDOWS) AND DEFINED(CPUI386)}
  Result := WinXPBuildFlavour;
  {$ELSE}
  Result := '';
  {$IFEND}
end;

function CmdExeCommandLine(const Cmd: string; Args: TStrings;
                           out Line: string): Boolean;
begin
  Line := '';
  Result := (Args <> nil) and (Args.Count = 2) and
            SameText(Args[0], '/C') and
            (SameText(Cmd, 'cmd.exe') or SameText(Cmd, 'cmd'));
  if Result then Line := BuildWindowsShellCmdLine(Args[1]);
end;

function BuildWindowsShellCmdLine(const Command: string): string;
begin
  Result := 'cmd.exe /S /C "' + Command + '"';
end;

function WindowsSpawnCmdLine(const Cmd: string; Args: TStrings): string;
var
  i: Integer;
begin
  if CmdExeCommandLine(Cmd, Args, Result) then Exit;
  Result := WindowsQuoteArg(Cmd);
  if Args <> nil then
    for i := 0 to Args.Count - 1 do Result := Result + ' ' + WindowsQuoteArg(Args[i]);
end;

function ShellToolTimeoutMs: Integer;
begin
  Result := GShellToolTimeoutMs;
end;

function CurrentPid: Integer;
begin
  {$IFDEF FPC}
  Result := Integer(GetProcessID);
  {$ELSE}{$IFDEF MSWINDOWS}
  Result := Integer(GetCurrentProcessId);
  {$ELSE}
  Result := Integer(getpid);
  {$ENDIF}{$ENDIF}
end;

procedure SetShellTimeoutOverrideMs(Ms: Integer);
begin
  if Ms < 0 then GShellTimeoutOverrideMs := 0
  else GShellTimeoutOverrideMs := Ms;
end;

function ShellTimeoutOverrideMs: Integer;
begin
  Result := GShellTimeoutOverrideMs;
end;

(* What a run actually uses: the per-thread override, and NOTHING else.

   The configured default deliberately does not reach here. It used to:
   SetShellTimeoutMs set a process-wide value and every RunOneShot
   inherited it -- including the callers that are not tool commands at
   all. PasClaw.Apps.Runner shells out to build an app and
   PasClaw.Cmd.Profile runs a whole benchmark agent through the same
   primitive, so a 600 s shell default silently killed a long build or a
   long experiment and reported it as that job failing. (Codex P2 on
   #608.)

   The default belongs to the three documented tool paths -- shell_exec,
   execute_code and shell skills -- and is applied there, by the
   *ViaBackend wrappers in PasClaw.Shell.Backend that all three go
   through. Everything else calling RunOneShot gets no bound unless it
   asks for one. *)
function EffectiveShellTimeoutMs: Integer;
begin
  Result := GShellTimeoutOverrideMs;
  if Result < 0 then Result := 0;
end;

function ShellTimeoutNote(Ms: Integer): string;
begin
  Result := Format(' (timed out after %d s)', [(Ms + 999) div 1000]);
end;

function AppendCapped(M: TStream; const Buf; N: Integer; var Total: Int64): Boolean;
var
  Room: Int64;
begin
  if N > 0 then
  begin
    Room := OneShotMaxBytes - Total;
    if Room >= N then M.WriteBuffer(Buf, N)
    else if Room > 0 then M.WriteBuffer(Buf, Integer(Room));
    Inc(Total, N);
  end;
  Result := Total <= OneShotHardStopBytes;
end;

function ShellOutputCapNote(Total: Int64; Stopped: Boolean): string;
begin
  if Stopped then
    Result := Format(#10'(stopped: the command printed more than %d bytes and ' +
      'was killed, exit %d. It did NOT finish: steps after that point did not ' +
      'run. Only the first %d bytes are shown. Write large output to a file ' +
      'and print a summary or the part you need.)',
      [OneShotHardStopBytes, OneShotStoppedExitCode, OneShotMaxBytes])
  else if Total > OneShotMaxBytes then
    Result := Format(#10'(output truncated: only the first %d of %d bytes are ' +
      'shown, the rest was discarded. The command kept running to its end and ' +
      'the exit code is its own. Write large output to a file and print a ' +
      'summary or the part you need.)', [OneShotMaxBytes, Total])
  else
    Result := '';
end;

{ ----------------------------------------------------- tree termination -- }

{$IFNDEF FPC}{$IFDEF MSWINDOWS}
{ Delphi/Windows: spawn `taskkill` detached, no pipes, no wait. The
  capture loop that called us notices the child's pipe close on its own,
  so there is nothing to read back and nothing to block on. }
procedure DetachedTaskkill(Pid: Integer);
var
  SI: TStartupInfoW;
  PI: TProcessInformation;
  Cmd: WideString;
begin
  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  SI.dwFlags := STARTF_USESHOWWINDOW;
  SI.wShowWindow := SW_HIDE;
  FillChar(PI, SizeOf(PI), 0);
  Cmd := WideString(Format('taskkill /PID %d /T /F', [Pid]));
  if CreateProcessW(nil, PWideChar(Cmd), nil, nil, False,
                    CREATE_NO_WINDOW, nil, nil, SI, PI) then
  begin
    CloseHandle(PI.hThread);
    CloseHandle(PI.hProcess);
  end;
end;
{$ENDIF}{$ENDIF}

{ Unconditional so the Windows build has the symbol too, where it does
  nothing: that arm kills the tree with `taskkill /T /F` and never reads
  a process table. }
var
  GProcFSRoot: string = '/proc';

procedure SetProcFSRootForTests(const Path: string);
begin
  if Path = '' then GProcFSRoot := '/proc' else GProcFSRoot := Path;
end;

{$IFNDEF MSWINDOWS}{$IFNDEF FREEPASCALOS}
{ /proc entries report size 0, so anything that stats first and reads
  that many bytes comes back empty. Read until EOF instead. }
function ReadProcFile(const Path: string): string;
var
  F: TFileStream;
  Buf: array[0..1023] of Byte;
  N: Integer;
  Bytes: TBytes;
  Total: Integer;
begin
  Result := '';
  SetLength(Bytes, 0);
  Total := 0;
  try
    F := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  except
    Exit;
  end;
  try
    repeat
      N := F.Read(Buf, SizeOf(Buf));
      if N > 0 then
      begin
        SetLength(Bytes, Total + N);
        Move(Buf, Bytes[Total], N);
        Inc(Total, N);
      end;
    until (N <= 0) or (Total > 64 * 1024);
  except
    { a process that exited mid-read: whatever we got is enough }
  end;
  F.Free;
  if Total > 0 then
    SetString(Result, PAnsiChar(@Bytes[0]), Total);
end;

(* The parent pid from /proc/<pid>/stat.

   Parsed from the LAST ')' rather than by splitting on spaces: field 2
   is the executable name in parentheses and it is attacker-controlled
   -- a process really can be called ") 1 (" and shift every field that
   a naive split would read. After the final ')' the layout is fixed:
   state, then ppid. *)
function ProcParentPid(Pid: Integer; out PPid: Integer): Boolean;
var
  S, Rest: string;
  i, Close_, Start_: Integer;
begin
  Result := False;
  PPid := 0;
  S := ReadProcFile(GProcFSRoot + '/' + IntToStr(Pid) + '/stat');
  if S = '' then Exit;
  Close_ := 0;
  for i := Length(S) downto 1 do
    if S[i] = ')' then begin Close_ := i; Break; end;
  if Close_ = 0 then Exit;
  Rest := Trim(Copy(S, Close_ + 1, Length(S)));
  { "R 1234 ..." -- skip the state letter, take the next token. }
  i := Pos(' ', Rest);
  if i = 0 then Exit;
  Rest := Trim(Copy(Rest, i + 1, Length(Rest)));
  Start_ := 1;
  i := Start_;
  while (i <= Length(Rest)) and (Rest[i] in ['0'..'9']) do Inc(i);
  if i = Start_ then Exit;
  PPid := StrToIntDef(Copy(Rest, Start_, i - Start_), 0);
  Result := PPid > 0;
end;

{ Signal one pid, ignoring "it already exited". }
procedure SignalPid(Pid, Sig: Integer);
begin
  if Pid <= 1 then Exit;   { never 0 (our whole group) and never init }
  {$IFDEF FPC}
  fpKill(Pid, Sig);
  {$ELSE}
  kill(Pid, Sig);
  {$ENDIF}
end;

function ProcessesWithEnvLine(const NameEqValue: string; Pids: TList): Boolean;
var
  SR: TSearchRec;
  Pid, Self_: Integer;
  Env, Want: string;
begin
  Result := False;
  if NameEqValue = '' then Exit;
  if ReadProcFile(GProcFSRoot + '/self/stat') = '' then Exit;
  Result := True;
  Self_ := CurrentPid;
  Want := #0 + NameEqValue + #0;
  if FindFirst(GProcFSRoot + '/*', faDirectory, SR) <> 0 then Exit;
  try
    repeat
      Pid := StrToIntDef(SR.Name, 0);
      if (Pid <= 1) or (Pid = Self_) then Continue;
      Env := ReadProcFile(GProcFSRoot + '/' + SR.Name + '/environ');
      if Env = '' then Continue;
      if Pos(Want, #0 + Env + #0) > 0 then
        Pids.Add(Pointer(NativeInt(Pid)));
    until FindNext(SR) <> 0;
  finally
    SysUtils.FindClose(SR);
  end;
end;

function ProcessCommandLine(Pid: Integer): string;
var
  i: Integer;
begin
  Result := ReadProcFile(GProcFSRoot + '/' + IntToStr(Pid) + '/cmdline');
  for i := 1 to Length(Result) do
    if Result[i] = #0 then Result[i] := ' ';
  Result := Trim(Result);
end;

function ProcessParentPidOf(Pid: Integer): Integer;
begin
  if not ProcParentPid(Pid, Result) then Result := 0;
end;

function ProcessIsZombie(Pid: Integer): Boolean;
var
  S: string;
  i: Integer;
begin
  Result := False;
  S := ReadProcFile(GProcFSRoot + '/' + IntToStr(Pid) + '/stat');
  for i := Length(S) downto 1 do
    if S[i] = ')' then
    begin
      Result := Copy(S, i + 2, 1) = 'Z';
      Exit;
    end;
end;

(* (pid, ppid) for every process this user can see, from whichever
   source the system has.

   /proc is read when it is there: no subprocess, and it is the only
   source in a stripped container that has no `ps`. It is NOT there on
   macOS or the BSDs, and the first cut of this walk read nothing else --
   so on those systems the snapshot came back empty, only the shell pid
   was signalled, and a cancelled or timed-out command left its compiler
   workers running while PasClaw reported the job stopped. (Codex P1 on
   #619.) `ps` is the portable second source: `-o pid=,ppid=` with the
   trailing `=` suppresses headers on BSD and procps alike.

   GInProcWalk stops the fallback recurring into itself: RunArgvCapture
   kills a timed-out child through TerminateProcessTree, which lands back
   here. One level deep the answer is "no table", which costs the
   descendants of a `ps` that hung -- there are none. *)
threadvar
  GInProcWalk: Boolean;

function ProcFSProcTable(Pids, PPids: TList): Boolean;
var
  SR: TSearchRec;
  Pid, PPid: Integer;
begin
  Result := False;
  if ReadProcFile(GProcFSRoot + '/self/stat') = '' then Exit;   { no procfs here }
  if FindFirst(GProcFSRoot + '/*', faDirectory, SR) <> 0 then Exit;
  try
    repeat
      Pid := StrToIntDef(SR.Name, 0);
      if (Pid > 1) and ProcParentPid(Pid, PPid) then
      begin
        Pids.Add(Pointer(NativeInt(Pid)));
        PPids.Add(Pointer(NativeInt(PPid)));
      end;
    until FindNext(SR) <> 0;
  finally
    SysUtils.FindClose(SR);
  end;
  Result := True;
end;

function PSProcTable(Pids, PPids: TList): Boolean;
var
  Args: TStringList;
  Out_, Line: string;
  i: Integer;

  (* Two integers per line; anything else is skipped. Every name here is
     local on purpose: a `const` string parameter is passed by reference,
     so a nested routine that cleared the caller's accumulator cleared
     its own argument with it -- which is how the first cut of this
     parsed nothing at all. *)
  procedure TakeLine(const L: string);
  var
    j, k, Pid, PPid: Integer;
    Tok: string;
    Nums: array[0..1] of Integer;
  begin
    k := 0;
    Tok := '';
    Nums[0] := -1;
    Nums[1] := -1;
    for j := 1 to Length(L) + 1 do
      if (j <= Length(L)) and (L[j] > ' ') then
        Tok := Tok + L[j]
      else
      begin
        if (Tok <> '') and (k < 2) then
        begin
          Nums[k] := StrToIntDef(Tok, -1);
          Inc(k);
        end;
        Tok := '';
      end;
    if k < 2 then Exit;
    Pid  := Nums[0];
    PPid := Nums[1];
    if (Pid > 1) and (PPid >= 0) then
    begin
      Pids.Add(Pointer(NativeInt(Pid)));
      PPids.Add(Pointer(NativeInt(PPid)));
    end;
  end;

begin
  Result := False;
  if GInProcWalk then Exit;
  GInProcWalk := True;
  try
    Args := TStringList.Create;
    try
      Args.Add('-axo');
      Args.Add('pid=,ppid=');
      { /bin/ps is where macOS and the BSDs keep it; the bare name is
        the fallback for anything that does not. }
      if RunArgvCapture('/bin/ps', Args, '', Out_, 4000) <> 0 then
        if RunArgvCapture('ps', Args, '', Out_, 4000) <> 0 then Exit;
    finally
      Args.Free;
    end;
  finally
    GInProcWalk := False;
  end;
  Line := '';
  for i := 1 to Length(Out_) + 1 do
    if (i <= Length(Out_)) and (Out_[i] <> #10) and (Out_[i] <> #13) then
      Line := Line + Out_[i]
    else
    begin
      if Trim(Line) <> '' then TakeLine(Line);
      Line := '';
    end;
  Result := Pids.Count > 0;
end;

{ Pid and every descendant, deepest last (so the caller signals the list
  in reverse and a parent cannot outlive a child it would re-spawn). }
procedure CollectTree(Root: Integer; Acc: TList);
var
  Pids, PPids: TList;
  i, Scan, Cur: Integer;
begin
  Acc.Add(Pointer(NativeInt(Root)));
  Pids  := TList.Create;
  PPids := TList.Create;
  try
    if not ProcFSProcTable(Pids, PPids) then
    begin
      Pids.Clear;
      PPids.Clear;
      if not PSProcTable(Pids, PPids) then Exit;   { root alone: all we know }
    end;
    { Breadth-first over the snapshot: for each pid already in Acc, add
      anything whose parent is it. Bounded by the snapshot, so a process
      table that changes under us cannot loop forever. }
    Scan := 0;
    while Scan < Acc.Count do
    begin
      Cur := Integer(NativeInt(Acc[Scan]));
      for i := 0 to Pids.Count - 1 do
        if (Pids[i] <> nil) and (Integer(NativeInt(PPids[i])) = Cur) then
        begin
          Acc.Add(Pids[i]);
          Pids[i] := nil;   { claimed -- a pid has one parent }
        end;
      Inc(Scan);
    end;
  finally
    PPids.Free;
    Pids.Free;
  end;
end;
{$ELSE}
{ No /proc here: nothing to find by environment, no command line to read. }
function ProcessesWithEnvLine(const NameEqValue: string; Pids: TList): Boolean;
begin
  Result := False;
end;

function ProcessCommandLine(Pid: Integer): string;
begin
  Result := '';
end;

function ProcessParentPidOf(Pid: Integer): Integer;
begin
  Result := 0;
end;

function ProcessIsZombie(Pid: Integer): Boolean;
begin
  Result := False;
end;
{$ENDIF}{$ELSE}
function ProcessesWithEnvLine(const NameEqValue: string; Pids: TList): Boolean;
begin
  Result := False;
end;

function ProcessCommandLine(Pid: Integer): string;
begin
  Result := '';
end;

function ProcessParentPidOf(Pid: Integer): Integer;
begin
  Result := 0;
end;

function ProcessIsZombie(Pid: Integer): Boolean;
begin
  Result := False;
end;
{$ENDIF}

procedure ProcessTreeOf(Pid: Integer; Tree: TList);
begin
  {$IFNDEF MSWINDOWS}{$IFNDEF FREEPASCALOS}
  CollectTree(Pid, Tree);
  {$ELSE}
  Tree.Add(Pointer(NativeInt(Pid)));
  {$ENDIF}{$ELSE}
  Tree.Add(Pointer(NativeInt(Pid)));
  {$ENDIF}
end;

procedure SetHandleNoInherit(Handle: NativeUInt);
{$IFDEF FPC}{$IFDEF UNIX}
const
  FD_CLOEXEC_ = 1;   { the same value on Linux, macOS and the BSDs }
var
  Flags: cint;
{$ENDIF}{$ENDIF}
begin
  {$IFDEF MSWINDOWS}
  if (Handle = 0) or (Handle = NativeUInt(not NativeUInt(0))) then Exit;
  SetHandleInformation(THandle(Handle), HANDLE_FLAG_INHERIT, 0);
  {$ELSE}{$IFDEF FPC}{$IFDEF UNIX}
  if Handle > NativeUInt(High(cint)) then Exit;
  Flags := fpFcntl(cint(Handle), F_GETFD);
  if Flags < 0 then Exit;
  fpFcntl(cint(Handle), F_SETFD, Flags or FD_CLOEXEC_);
  {$ENDIF}{$ENDIF}{$ENDIF}
end;

procedure TerminateProcessTree(Pid: Integer);
{$IFNDEF MSWINDOWS}{$IFNDEF FREEPASCALOS}
var
  Tree: TList;
  i: Integer;
{$ENDIF}{$ENDIF}
begin
  if Pid <= 1 then Exit;
  {$IFDEF FREEPASCALOS}
  { libsystem's process list gives the parents; see the unit. }
  FposTerminateProcessTree(Pid);
  Exit;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  (* taskkill rather than a Toolhelp32 walk: /T is the documented tree
     kill, and the snapshot API's declarations differ enough between
     FPC's Windows unit and Delphi's Winapi.Windows to be worth not
     betting on. Detached and not waited on -- the capture loop below
     notices the pipe close on its own. *)
  {$IFDEF FPC}
  with TProcess.Create(nil) do   { TInternalProcess is declared further down }
  try
    Executable := 'taskkill';
    Parameters.Add('/PID'); Parameters.Add(IntToStr(Pid));
    Parameters.Add('/T');   Parameters.Add('/F');
    Options := [poNoConsole];
    try Execute; except end;
  finally
    Free;
  end;
  {$ELSE}
  DetachedTaskkill(Pid);
  {$ENDIF}
  {$ELSE}{$IFNDEF FREEPASCALOS}
  Tree := TList.Create;
  try
    CollectTree(Pid, Tree);
    { Deepest first. }
    for i := Tree.Count - 1 downto 0 do
      SignalPid(Integer(NativeInt(Tree[i])), SIGTERM);
    Sleep(120);
    for i := Tree.Count - 1 downto 0 do
      SignalPid(Integer(NativeInt(Tree[i])), SIGKILL);
  finally
    Tree.Free;
  end;
  {$ENDIF}{$ENDIF}
end;

function DecodeShellOutputBytes(const Bytes: TBytes;
                                ByteCount: Integer;
                                Codepage: UInt32): string;
{$IFDEF MSWINDOWS}
const
  CP_UTF8_LOCAL              = 65001;
  MB_ERR_INVALID_CHARS_LOCAL = $00000008;
{$ENDIF}
var
  Len: Integer;
  {$IFDEF MSWINDOWS}
  WideLen: Integer;
  Wide: UnicodeString;
  CP: UInt32;
  {$ELSE}
  Enc: TEncoding;
  {$ENDIF}
begin
  Result := '';
  if ByteCount < 0 then Len := Length(Bytes) else Len := ByteCount;
  if Len <= 0 then Exit;
  if Len > Length(Bytes) then Len := Length(Bytes);

  {$IFDEF MSWINDOWS}
  if Codepage <> 0 then
    CP := Codepage
  else
  begin
    { Auto-detect between UTF-8 and OEM. PR #237's first attempt
      pinned GetConsoleOutputCP (wrong: returns OUR console's CP,
      not the spawned cmd.exe's piped-output CP). The revert to
      unconditional GetOEMCP was right for cmd.exe (which pipes
      OEM regardless of chcp) but wrong for pwsh -- PowerShell 6+
      defaults to UTF-8 stdout, so a `Write-Output 'résumé'` from
      execute_code's pwsh branch produces UTF-8 bytes that GetOEMCP
      would mojibake as CP437. Codex P2 on PR #239.

      Heuristic: try strict UTF-8 (MB_ERR_INVALID_CHARS) first.
      Valid UTF-8 -> use it (pwsh / chcp 65001 / Linux on Wine).
      Invalid sequence anywhere -> fall back to OEM (cmd.exe's
      piped output).

      This is robust because:
        - Pure ASCII (most output) is valid UTF-8 -> taken either way.
        - cmd's CP437 non-ASCII bytes (0x80-0xFF) are typically
          invalid UTF-8 lead bytes -- e.g. 0x82 (é in CP437) has
          binary 10000010 which is a UTF-8 continuation marker, not
          a lead byte, so it fails MB_ERR_INVALID_CHARS.
        - pwsh UTF-8 output (multi-byte sequences for é/résumé/etc.)
          parses cleanly.

      Edge case: OEM bytes that happen to coincide with a valid
      UTF-8 sequence (e.g. exactly a 2-byte CP437 pair that maps
      to a real Unicode codepoint via UTF-8 decoding). This is
      vanishingly unlikely for filename / dir output. }
    if MultiByteToWideChar(CP_UTF8_LOCAL, MB_ERR_INVALID_CHARS_LOCAL,
                            PAnsiChar(@Bytes[0]), Len, nil, 0) > 0 then
      CP := CP_UTF8_LOCAL
    else
      CP := GetOEMCP;
  end;
  { Pass 1: discover the wide-char buffer size we need. }
  WideLen := MultiByteToWideChar(CP, 0, PAnsiChar(@Bytes[0]), Len, nil, 0);
  if WideLen <= 0 then
  begin
    { Fall back to UTF-8 if the OEM decode failed -- better than
      returning empty. Catches the case where GetOEMCP returned an
      unsupported codepage on a weird locale. }
    Result := {$IFDEF FPC}UTF8Encode({$ENDIF}TEncoding.UTF8.GetString(Bytes, 0, Len){$IFDEF FPC}){$ENDIF};
    Exit;
  end;
  SetLength(Wide, WideLen);
  MultiByteToWideChar(CP, 0, PAnsiChar(@Bytes[0]), Len, PWideChar(Wide), WideLen);
  { Wide -> UTF-8. UTF8Encode is the cross-compiler explicit form;
    implicit assignment would go via DefaultSystemCodepage which on
    Windows is the ANSI codepage, not UTF-8 -- exactly the bug we're
    avoiding. }
  Result := {$IFDEF FPC}UTF8Encode(Wide){$ELSE}Wide{$ENDIF}; { Delphi: string is UTF-16 already }
  {$ELSE}
  { POSIX shells (bash, sh, zsh) output UTF-8 -- just decode as such.
    Codepage param is honoured for tests so a fixture exercising the
    Windows OEM path can call from Linux with an explicit CP. The
    runtime always passes 0 on POSIX so the test-only branch never
    fires in production. 65001 = CP_UTF8 (named constant lives in
    Windows.pas which isn't imported on POSIX). }
  if (Codepage = 0) or (Codepage = 65001) then
  begin
    Result := UTF8Encode(TEncoding.UTF8.GetString(Bytes, 0, Len));
    Exit;
  end;
  { TEncoding.GetEncoding hands back a freshly-allocated instance the
    caller must Free; route through UTF8Encode for the implicit
    UnicodeString -> string conversion so the bytes land as UTF-8
    regardless of DefaultSystemCodepage. }
  Enc := TEncoding.GetEncoding(Codepage);
  try
    Result := UTF8Encode(Enc.GetString(Bytes, 0, Len));
  finally
    Enc.Free;
  end;
  {$ENDIF}
end;

{$IFDEF FPC}
(* ----- FPC backend (fcl-process) ----- *)

type
  TInternalProcess = Process.TProcess;

{$IFDEF UNIX}{$IFNDEF FREEPASCALOS}
type
  (* Runs in the child between fork and exec (TProcess.OnForkEvent, after
     its pipes are on 0, 1 and 2): closes every other descriptor, so the
     program gets nothing of PasClaw's but its stdio -- not the gateway's
     listening socket, a client connection, a log file, a database, or a
     pipe of another child started at the same moment. See
     SetHandleNoInherit. Only close(2) and close_range(2) here: the child
     of a multi-threaded process may call nothing that takes a lock. *)
  TChildFdCloser = class
    procedure CloseInherited(Sender: TObject);
  end;

procedure TChildFdCloser.CloseInherited(Sender: TObject);
const
  CloseRangeNr = 436;   { close_range(2), Linux 5.9+, one number on every arch }
var
  Fd, Top: cint;
  Lim: TRLimit;
begin
  {$IFDEF LINUX}
  if Do_SysCall(CloseRangeNr, 3, TSysParam(High(LongWord)), 0) = 0 then Exit;
  {$ENDIF}
  Top := 4096;
  if fpGetRLimit(RLIMIT_NOFILE, @Lim) = 0 then
    if (Lim.rlim_cur > 0) and (Lim.rlim_cur < 65536) then Top := cint(Lim.rlim_cur)
    else if Lim.rlim_cur >= 65536 then Top := 65536;
  for Fd := 3 to Top - 1 do fpClose(Fd);
end;

var
  GChildFdCloser: TChildFdCloser = nil;
{$ENDIF}{$ENDIF}

{ Every TProcess this unit starts, made here so none is missed. }
function NewInternalProcess: TInternalProcess;
begin
  Result := TInternalProcess.Create(nil);
  {$IFDEF UNIX}{$IFNDEF FREEPASCALOS}
  if GChildFdCloser = nil then GChildFdCloser := TChildFdCloser.Create;
  Result.OnForkEvent := GChildFdCloser.CloseInherited;
  {$ENDIF}{$ENDIF}
end;

constructor TStdioProcess.Create;
begin
  inherited Create;
  FProcess := nil;
end;

destructor TStdioProcess.Destroy;
begin
  Terminate;
  if FProcess <> nil then begin TInternalProcess(FProcess).Free; FProcess := nil; end;
  inherited Destroy;
end;

function TStdioProcess.Spawn(const Cmd: string; Args: TStrings;
                              MergeStderr: Boolean;
                              const WorkingDir: string;
                              ExtraEnv: TStrings): Boolean;
var
  P: TInternalProcess;
  i, j, EqPos: Integer;
  Nm: string;
begin
  if FStarted then Exit(False);
  P := NewInternalProcess;
  (* A cmd.exe /C command keeps its quotes as written; see
     CmdExeCommandLine and the same workaround in RunOneShotWithEnv. *)
  {$IFDEF MSWINDOWS}
  if CmdExeCommandLine(Cmd, Args, Nm) then
    P.CommandLine := Nm
  else
  {$ENDIF}
  begin
    P.Executable := Cmd;
    for i := 0 to Args.Count - 1 do P.Parameters.Add(Args[i]);
  end;
  { ExtraEnv: setting TProcess.Environment REPLACES the inherited env, so
    seed it with the parent's env first, then layer ExtraEnv on top (each
    KEY=VAL drops any prior KEY= line so the override wins, not duplicates).
    Mirrors RunOneShotWithEnv's merge. Untouched when ExtraEnv is nil. }
  if ExtraEnv <> nil then
  begin
    for i := 0 to GetEnvironmentVariableCount - 1 do
      P.Environment.Add(GetEnvironmentString(i));
    for i := 0 to ExtraEnv.Count - 1 do
    begin
      EqPos := Pos('=', ExtraEnv[i]);
      if EqPos <= 0 then Continue;
      Nm := Copy(ExtraEnv[i], 1, EqPos - 1);
      for j := P.Environment.Count - 1 downto 0 do
        if (Pos('=', P.Environment[j]) > 0) and
           (Copy(P.Environment[j], 1, Length(Nm)) = Nm) and
           (P.Environment[j][Length(Nm) + 1] = '=') then
          P.Environment.Delete(j);
      P.Environment.Add(ExtraEnv[i]);
    end;
  end;
  if WorkingDir <> '' then P.CurrentDirectory := WorkingDir;
  if MergeStderr then
    P.Options := [poUsePipes, poStderrToOutPut]
  else
    P.Options := [poUsePipes];
  try
    P.Execute;
  except
    P.Free;
    Exit(False);
  end;
  FProcess := P;
  FStarted := True;
  Result := True;
end;

function TStdioProcess.WriteBytes(const Buf; Count: Integer): Integer;
begin
  Result := 0;
  if (FProcess = nil) or not TInternalProcess(FProcess).Running then Exit;
  try
    Result := TInternalProcess(FProcess).Input.Write(Buf, Count);
  except
    Result := 0;
  end;
end;

function TStdioProcess.WriteLineUTF8(const S: string): Boolean;
var
  Line: string;
begin
  Line := S + #10;
  Result := WriteBytes(Pointer(Line)^, Length(Line)) = Length(Line);
end;

procedure TStdioProcess.CloseStdin;
begin
  if FProcess = nil then Exit;
  (* Not on FreePascalOS: its pipes do not behave as POSIX ones do (see the
     Drained notes in RunOneShot) and this could not be tried there. *)
  {$IFNDEF FREEPASCALOS}
  try TInternalProcess(FProcess).CloseInput; except end;
  {$ENDIF}
end;

function TStdioProcess.ReadAvailable(var Buf; BufSize: Integer): Integer;
var
  P: TInternalProcess;
  Avail, Waited: Integer;
begin
  Result := 0;
  if FProcess = nil then Exit;
  P := TInternalProcess(FProcess);
  Waited := 0;
  while True do
  begin
    Avail := P.Output.NumBytesAvailable;
    if Avail > 0 then
    begin
      if Avail > BufSize then Avail := BufSize;
      Result := P.Output.Read(Buf, Avail);
      Exit;
    end;
    if (not P.Running) then Exit;
    Sleep(10);
    Inc(Waited, 10);
    if Waited >= 50 then Exit;
  end;
end;

function TStdioProcess.Running: Boolean;
begin
  if (FProcess = nil) or not FStarted then Exit(False);
  Result := TInternalProcess(FProcess).Running;
  if not Result and not FExited then
  begin
    FExited := True;
    (* ExitCode, NOT ExitStatus. FPC's TProcess only normalises ExitStatus
       when it reaps the child itself via poWaitOnExit; reaped through the
       Running poll -- which is what every caller here does, because they
       have to drain the pipe -- ExitStatus keeps the RAW waitpid status and
       ExitCode is the normalised one. So `exit 2` surfaced as 512, `exit 1`
       as 256 and `command not found` as 32512, and every prompt rule or
       retry heuristic keyed on a real exit code silently missed. *)
    try FExitCode := TInternalProcess(FProcess).ExitCode; except FExitCode := -1; end;
  end;
end;

procedure TStdioProcess.Terminate;
begin
  if (FProcess <> nil) and TInternalProcess(FProcess).Running then
    try TInternalProcess(FProcess).Terminate(0); except end;
end;

function TStdioProcess.ProcessId: Integer;
begin
  if FProcess = nil then Result := 0
  else Result := TInternalProcess(FProcess).ProcessID;
end;

function RunOneShot(const Cmd, WorkingDir: string; out Output: string): Integer;
var
  P: TInternalProcess;
  M: TMemoryStream;
  Buf: array[0..ReadBufferSize - 1] of Byte;
  Bytes: TBytes;
  N, TimeoutMs: Integer;
  Total: Int64;
  StartT: TDateTime;
  TimedOut, Stopped: Boolean;
  {$IFDEF FREEPASCALOS}Drained: Boolean;{$ENDIF}
begin
  Result := -1;
  Output := '';
  P := NewInternalProcess;
  M := TMemoryStream.Create;
  try
    {$IFDEF MSWINDOWS}
    (* cmd.exe quoting workaround. TProcess.Parameters builds the
       Windows lpCommandLine via FPC's MSVCRT-style escape pass --
       embedded `"` becomes `\"`. cmd.exe does NOT recognise `\"`;
       its escape for an embedded quote is `""` (doubled). When the
       model sends `python -c "..."` containing literal quotes, the
       FPC-escaped `\"` confuses cmd's parser, which splits the
       argument at the wrong boundary and Python receives a
       truncated `-c` value -- the well-known cmd.exe-vs-MSVCRT
       quoting mismatch.

       Bypass FPC's escape pass by setting CommandLine directly.
       cmd.exe's `cmd /C "<stuff>"` outer-quote-strip rule then
       handles the common case cleanly:

         CommandLine := 'cmd.exe /S /C "python -c "with open(...)""'
           (cmd strips the quote after /C and the last one)
         -> cmd executes: python -c "with open(...)"

       With /S (BuildWindowsShellCmdLine) cmd strips exactly the first
       and last quote whatever lies between them; without it a command
       with exactly two quotes and an unquoted operator could take cmd's
       other rule and keep them. *)
    P.CommandLine := BuildWindowsShellCmdLine(Cmd);
    {$ELSE}
    P.Executable := '/bin/sh';
    P.Parameters.Add('-c'); P.Parameters.Add(Cmd);
    {$ENDIF}
    if WorkingDir <> '' then P.CurrentDirectory := WorkingDir;
    P.Options := [poUsePipes, poStderrToOutPut];
    try P.Execute; except Exit; end;
    { Nothing is ever written to the command: its stdin reads end-of-file
      (see TStdioProcess.CloseStdin). }
    {$IFNDEF FREEPASCALOS}
    try P.CloseInput; except end;
    {$ENDIF}
    Total := 0;
    TimeoutMs := EffectiveShellTimeoutMs;
    StartT := Now;
    TimedOut := False;
    Stopped := False;
    {$IFDEF FREEPASCALOS}Drained := False;{$ENDIF}
    while (P.Running or (P.Output.NumBytesAvailable > 0))
          {$IFDEF FREEPASCALOS} and not Drained {$ENDIF} do
    begin
      while P.Output.NumBytesAvailable > 0 do
      begin
        N := P.Output.Read(Buf, SizeOf(Buf));
        {$IFDEF FREEPASCALOS}
        { FreePascalOS reports a pipe whose writer is gone as readable
          for good, and reading it gives 0: that is its end. }
        if N <= 0 then begin Drained := not P.Running; Break; end;
        {$ENDIF}
        if (N > 0) and not AppendCapped(M, Buf, N, Total) then
        begin
          { The tree here too: a command killed for flooding its output
            had started the flooders. #608 fixed the timeout exit and
            left this one signalling the shell alone. }
          Stopped := True;
          TerminateProcessTree(P.ProcessID);
          if P.Running then try P.Terminate(124); except end;
          Break;
        end;
      end;
      { Not back round the loop: a flooder that got away would keep the
        pipe readable for good. }
      if Stopped then Break;
      if (TimeoutMs > 0) and P.Running and
         (Trunc((Now - StartT) * 86400000.0) >= TimeoutMs) then
      begin
        TimedOut := True;
        { The tree, not just the shell: see TerminateProcessTree. }
        TerminateProcessTree(P.ProcessID);
        if P.Running then try P.Terminate(124); except end;
        Break;
      end;
      Sleep(20);
    end;
    { ExitCode, not ExitStatus -- see TStdioProcess.Running for why the
      polling path has to use the normalised one. }
    Result := P.ExitCode;
    if TimedOut or Stopped then Result := OneShotStoppedExitCode;
    if M.Size > 0 then
    begin
      { Hand the captured bytes to the shared decoder rather than
        copying them straight into the Pascal string. On Windows
        cmd.exe writes its stdout in the system OEM codepage, not
        UTF-8 or the system ANSI codepage -- without a proper
        decode any non-ASCII path or filename surfaces as mojibake.
        See DecodeShellOutputBytes for the full rationale. }
      SetLength(Bytes, M.Size);
      M.Position := 0;
      M.ReadBuffer(Bytes[0], M.Size);
      Output := DecodeShellOutputBytes(Bytes, Length(Bytes));
    end;
    Output := Output + ShellOutputCapNote(Total, Stopped);
    if TimedOut then Output := Output + ShellTimeoutNote(TimeoutMs);
  finally
    M.Free;
    P.Free;
  end;
end;

function RunOneShotWithEnv(const Cmd, WorkingDir: string;
                            ExtraEnv: TStringList;
                            out Output: string): Integer;
{ Same loop body as RunOneShot above, but composes an explicit
  Environment list (parent's env + ExtraEnv with ExtraEnv winning
  on name collisions) and hands it to TProcess.Environment. The
  child process sees exactly that env; the parent process and
  every other concurrent RunOneShot call stay untouched -- no
  global env-var mutation, no race. }
var
  P: TInternalProcess;
  M: TMemoryStream;
  Buf: array[0..ReadBufferSize - 1] of Byte;
  Bytes: TBytes;
  N, i, EqPos, TimeoutMs: Integer;
  Total: Int64;
  EnvList: TStringList;
  Name, Existing: string;
  StartT: TDateTime;
  TimedOut, Stopped: Boolean;
  {$IFDEF FREEPASCALOS}Drained: Boolean;{$ENDIF}
begin
  Result := -1;
  Output := '';
  P := NewInternalProcess;
  M := TMemoryStream.Create;
  EnvList := TStringList.Create;
  try
    { Inherit the parent's env first (TProcess.Environment, when
      set, REPLACES inherited env rather than augmenting it).
      GetEnvironmentVariableCount / GetEnvironmentString are FPC
      stdlib -- one process-wide snapshot at call time. }
    for i := 0 to GetEnvironmentVariableCount - 1 do
      EnvList.Add(GetEnvironmentString(i));
    { Layer ExtraEnv on top. For each KEY=VAL, drop any existing
      KEY= line so the new value wins instead of duplicating. }
    if ExtraEnv <> nil then
      for i := 0 to ExtraEnv.Count - 1 do
      begin
        EqPos := Pos('=', ExtraEnv[i]);
        if EqPos <= 0 then Continue;
        Name := Copy(ExtraEnv[i], 1, EqPos - 1);
        for N := EnvList.Count - 1 downto 0 do
        begin
          Existing := EnvList[N];
          if (Pos('=', Existing) > 0) and
             (Copy(Existing, 1, Length(Name)) = Name) and
             (Existing[Length(Name) + 1] = '=') then
            EnvList.Delete(N);
        end;
        EnvList.Add(ExtraEnv[i]);
      end;
    P.Environment := EnvList;
    {$IFDEF MSWINDOWS}
    (* cmd.exe quoting workaround. TProcess.Parameters builds the
       Windows lpCommandLine via FPC's MSVCRT-style escape pass --
       embedded `"` becomes `\"`. cmd.exe does NOT recognise `\"`;
       its escape for an embedded quote is `""` (doubled). When the
       model sends `python -c "..."` containing literal quotes, the
       FPC-escaped `\"` confuses cmd's parser, which splits the
       argument at the wrong boundary and Python receives a
       truncated `-c` value -- the well-known cmd.exe-vs-MSVCRT
       quoting mismatch.

       Bypass FPC's escape pass by setting CommandLine directly.
       cmd.exe's `cmd /C "<stuff>"` outer-quote-strip rule then
       handles the common case cleanly:

         CommandLine := 'cmd.exe /S /C "python -c "with open(...)""'
           (cmd strips the quote after /C and the last one)
         -> cmd executes: python -c "with open(...)"

       With /S (BuildWindowsShellCmdLine) cmd strips exactly the first
       and last quote whatever lies between them; without it a command
       with exactly two quotes and an unquoted operator could take cmd's
       other rule and keep them. *)
    P.CommandLine := BuildWindowsShellCmdLine(Cmd);
    {$ELSE}
    P.Executable := '/bin/sh';
    P.Parameters.Add('-c'); P.Parameters.Add(Cmd);
    {$ENDIF}
    if WorkingDir <> '' then P.CurrentDirectory := WorkingDir;
    P.Options := [poUsePipes, poStderrToOutPut];
    try P.Execute; except Exit; end;
    { Nothing is ever written to the command: its stdin reads end-of-file
      (see TStdioProcess.CloseStdin). }
    {$IFNDEF FREEPASCALOS}
    try P.CloseInput; except end;
    {$ENDIF}
    Total := 0;
    TimeoutMs := EffectiveShellTimeoutMs;
    StartT := Now;
    TimedOut := False;
    Stopped := False;
    {$IFDEF FREEPASCALOS}Drained := False;{$ENDIF}
    while (P.Running or (P.Output.NumBytesAvailable > 0))
          {$IFDEF FREEPASCALOS} and not Drained {$ENDIF} do
    begin
      while P.Output.NumBytesAvailable > 0 do
      begin
        N := P.Output.Read(Buf, SizeOf(Buf));
        {$IFDEF FREEPASCALOS}
        { FreePascalOS reports a pipe whose writer is gone as readable
          for good, and reading it gives 0: that is its end. }
        if N <= 0 then begin Drained := not P.Running; Break; end;
        {$ENDIF}
        if (N > 0) and not AppendCapped(M, Buf, N, Total) then
        begin
          { The tree here too: a command killed for flooding its output
            had started the flooders. #608 fixed the timeout exit and
            left this one signalling the shell alone. }
          Stopped := True;
          TerminateProcessTree(P.ProcessID);
          if P.Running then try P.Terminate(124); except end;
          Break;
        end;
      end;
      { Not back round the loop: a flooder that got away would keep the
        pipe readable for good. }
      if Stopped then Break;
      if (TimeoutMs > 0) and P.Running and
         (Trunc((Now - StartT) * 86400000.0) >= TimeoutMs) then
      begin
        TimedOut := True;
        { The tree, not just the shell: see TerminateProcessTree. }
        TerminateProcessTree(P.ProcessID);
        if P.Running then try P.Terminate(124); except end;
        Break;
      end;
      Sleep(20);
    end;
    { ExitCode, not ExitStatus -- see TStdioProcess.Running. }
    Result := P.ExitCode;
    if TimedOut or Stopped then Result := OneShotStoppedExitCode;
    if M.Size > 0 then
    begin
      { Same OEM-decode trick as RunOneShot above -- see the
        comment there and DecodeShellOutputBytes for the rationale. }
      SetLength(Bytes, M.Size);
      M.Position := 0;
      M.ReadBuffer(Bytes[0], M.Size);
      Output := DecodeShellOutputBytes(Bytes, Length(Bytes));
    end;
    Output := Output + ShellOutputCapNote(Total, Stopped);
    if TimedOut then Output := Output + ShellTimeoutNote(TimeoutMs);
  finally
    EnvList.Free;
    M.Free;
    P.Free;
  end;
end;

{$ELSE}
{$IFDEF MSWINDOWS}
(* ----- Delphi/Windows backend (Win32 API direct) ----- *)

function BuildUnicodeEnvBlock(ExtraEnv: TStrings): string;
{ A CREATE_UNICODE_ENVIRONMENT block: the parent's environment merged with
  ExtraEnv (KEY=VAL, ExtraEnv winning on a case-insensitive name collision),
  every entry #0-terminated and the whole block #0#0-terminated. Returns ''
  when there is nothing to inject so the caller passes nil (inherit, the
  historical behaviour). Unlike POSIX setenv, a non-nil lpEnvironment makes
  the child see EXACTLY this block -- so the parent's env must be folded in,
  or the child would lose PATH/SystemRoot/etc. }
var
  Merged: TStringList;
  EnvP, P: PWideChar;
  Entry, Nm: string;
  i, EqPos, j: Integer;
  SB: TStringBuilder;
begin
  Result := '';
  if (ExtraEnv = nil) or (ExtraEnv.Count = 0) then Exit;
  Merged := TStringList.Create;
  try
    Merged.CaseSensitive := False;
    { Snapshot the parent env. }
    EnvP := GetEnvironmentStringsW;
    if EnvP <> nil then
    try
      P := EnvP;
      while P^ <> #0 do
      begin
        Entry := P;                 { up to the next #0 }
        Merged.Add(Entry);
        Inc(P, Length(Entry) + 1);
      end;
    finally
      FreeEnvironmentStringsW(EnvP);
    end;
    { Layer ExtraEnv on top, dropping any prior KEY= line. }
    for i := 0 to ExtraEnv.Count - 1 do
    begin
      EqPos := Pos('=', ExtraEnv[i]);
      if EqPos <= 0 then Continue;
      Nm := Copy(ExtraEnv[i], 1, EqPos - 1);
      for j := Merged.Count - 1 downto 0 do
        if (Length(Merged[j]) > Length(Nm)) and
           (Merged[j][Length(Nm) + 1] = '=') and
           SameText(Copy(Merged[j], 1, Length(Nm)), Nm) then
          Merged.Delete(j);
      Merged.Add(ExtraEnv[i]);
    end;
    { Windows wants the block sorted (case-insensitive) by name. }
    Merged.Sort;
    SB := TStringBuilder.Create;
    try
      for i := 0 to Merged.Count - 1 do
      begin
        SB.Append(Merged[i]);
        SB.Append(#0);
      end;
      SB.Append(#0);                 { final terminator }
      Result := SB.ToString;
    finally
      SB.Free;
    end;
  finally
    Merged.Free;
  end;
end;

constructor TStdioProcess.Create;
begin
  inherited Create;
  FProcHandle   := 0;
  FThreadHandle := 0;
  FStdinWrite   := 0;
  FStdoutRead   := 0;
end;

destructor TStdioProcess.Destroy;
begin
  Terminate;
  if FStdinWrite  <> 0 then CloseHandle(FStdinWrite);
  if FStdoutRead  <> 0 then CloseHandle(FStdoutRead);
  if FProcHandle  <> 0 then CloseHandle(FProcHandle);
  if FThreadHandle <> 0 then CloseHandle(FThreadHandle);
  inherited Destroy;
end;

function TStdioProcess.Spawn(const Cmd: string; Args: TStrings;
                              MergeStderr: Boolean;
                              const WorkingDir: string;
                              ExtraEnv: TStrings): Boolean;
var
  SA: TSecurityAttributes;
  SI: TStartupInfoW;
  PI: TProcessInformation;
  ChildStdinRead, ChildStdoutWrite: THandle;
  CmdLine, CurDirW, EnvBlock: string;
  CurDirPtr: PWideChar;
  EnvPtr: Pointer;
  Flags: DWORD;
begin
  if FStarted then Exit(False);
  SA.nLength := SizeOf(SA);
  SA.bInheritHandle := True;
  SA.lpSecurityDescriptor := nil;

  { stdout pipe: parent reads, child writes }
  if not CreatePipe(FStdoutRead, ChildStdoutWrite, @SA, 0) then Exit(False);
  SetHandleInformation(FStdoutRead, HANDLE_FLAG_INHERIT, 0);
  { stdin pipe: parent writes, child reads }
  if not CreatePipe(ChildStdinRead, FStdinWrite, @SA, 0) then
  begin
    CloseHandle(FStdoutRead); CloseHandle(ChildStdoutWrite);
    Exit(False);
  end;
  SetHandleInformation(FStdinWrite, HANDLE_FLAG_INHERIT, 0);

  ZeroMemory(@SI, SizeOf(SI));
  SI.cb := SizeOf(SI);
  SI.dwFlags := STARTF_USESHOWWINDOW or STARTF_USESTDHANDLES;
  SI.wShowWindow := SW_HIDE;
  SI.hStdInput  := ChildStdinRead;
  SI.hStdOutput := ChildStdoutWrite;
  { stderr: merge into stdout pipe iff caller asked. Otherwise let it
    inherit from the parent process so the child's diagnostics reach
    the user's terminal instead of mixing with stdout (the contract
    MCP stdio servers expect for their JSON-RPC frames). }
  if MergeStderr then
    SI.hStdError := ChildStdoutWrite
  else
    SI.hStdError := GetStdHandle(STD_ERROR_HANDLE);

  (* cmd.exe /C <command>: the command as typed, inside one pair of
     quotes cmd strips. It went through QuoteArg like any argument, and
     cmd does not read the \" that makes: `python -c "import os"` reached
     python as `"import` and `os"`. Every other program still gets each
     argument quoted the C-runtime way. See WindowsSpawnCmdLine. *)
  CmdLine := WindowsSpawnCmdLine(Cmd, Args);

  { Pass WorkingDir via lpCurrentDirectory so the child's cwd is set
    by the kernel at CreateProcess time -- no need for a parent-side
    ChDir + restore, which would race under concurrent shell_exec. }
  if WorkingDir <> '' then
  begin
    CurDirW := WorkingDir;
    CurDirPtr := PWideChar(CurDirW);
  end
  else
    CurDirPtr := nil;

  { ExtraEnv: hand CreateProcessW a merged Unicode environment block (parent
    env + overrides). nil/empty keeps the historical inherit-everything path. }
  Flags  := CREATE_NO_WINDOW;
  EnvPtr := nil;
  EnvBlock := BuildUnicodeEnvBlock(ExtraEnv);
  if EnvBlock <> '' then
  begin
    EnvPtr := PWideChar(EnvBlock);
    Flags  := Flags or CREATE_UNICODE_ENVIRONMENT;
  end;

  if not CreateProcessW(nil, PWideChar(CmdLine), nil, nil, True,
                        Flags, EnvPtr, CurDirPtr, SI, PI) then
  begin
    CloseHandle(FStdoutRead); CloseHandle(ChildStdoutWrite);
    CloseHandle(ChildStdinRead); CloseHandle(FStdinWrite);
    FStdoutRead := 0; FStdinWrite := 0;
    Exit(False);
  end;

  { Close child-side ends in the parent }
  CloseHandle(ChildStdinRead);
  CloseHandle(ChildStdoutWrite);

  FProcHandle   := PI.hProcess;
  FWinPid       := Integer(PI.dwProcessId);
  FThreadHandle := PI.hThread;
  FStarted := True;
  Result := True;
end;

function TStdioProcess.WriteBytes(const Buf; Count: Integer): Integer;
var
  W: DWORD;
begin
  Result := 0;
  if FStdinWrite = 0 then Exit;
  if not WriteFile(FStdinWrite, Buf, Count, W, nil) then Exit(0);
  Result := Integer(W);
end;

function TStdioProcess.WriteLineUTF8(const S: string): Boolean;
var
  Line: UTF8String;
begin
  Line := UTF8String(S) + #10;
  Result := WriteBytes(Pointer(Line)^, Length(Line)) = Length(Line);
end;

procedure TStdioProcess.CloseStdin;
begin
  if FStdinWrite <> 0 then
  begin
    CloseHandle(FStdinWrite);
    FStdinWrite := 0;
  end;
end;

function TStdioProcess.ReadAvailable(var Buf; BufSize: Integer): Integer;
var
  Avail, R: DWORD;
  Waited: Integer;
begin
  Result := 0;
  if FStdoutRead = 0 then Exit;
  Waited := 0;
  while True do
  begin
    Avail := 0;
    if not PeekNamedPipe(FStdoutRead, nil, 0, nil, @Avail, nil) then Exit(0);
    if Avail > 0 then
    begin
      if Integer(Avail) > BufSize then Avail := DWORD(BufSize);
      if not ReadFile(FStdoutRead, Buf, Avail, R, nil) then Exit(0);
      Exit(Integer(R));
    end;
    if WaitForSingleObject(FProcHandle, 0) = WAIT_OBJECT_0 then Exit;
    Sleep(10);
    Inc(Waited, 10);
    if Waited >= 50 then Exit;
  end;
end;

function TStdioProcess.Running: Boolean;
var
  Code: DWORD;
begin
  if (FProcHandle = 0) or not FStarted then Exit(False);
  if not GetExitCodeProcess(FProcHandle, Code) then Exit(False);
  Result := Code = STILL_ACTIVE;
  if (not Result) and (not FExited) then
  begin
    FExited := True;
    FExitCode := Integer(Code);
  end;
end;

procedure TStdioProcess.Terminate;
begin
  if (FProcHandle <> 0) and Running then
    TerminateProcess(FProcHandle, 0);
end;

function TStdioProcess.ProcessId: Integer;
begin
  Result := FWinPid;
end;

function RunOneShotWithEnv(const Cmd, WorkingDir: string;
                            ExtraEnv: TStringList;
                            out Output: string): Integer;
{ Delphi/Windows: cmd.exe /C <Cmd>, capturing merged stdout+stderr. ExtraEnv
  (when non-nil) is injected via Spawn's CREATE_UNICODE_ENVIRONMENT block --
  parent env + overrides -- so execute_code's tool-RPC vars actually reach
  the child. RunOneShot is the no-env case (ExtraEnv = nil). }
var
  P: TStdioProcess;
  Args: TStringList;
  Buf: array[0..ReadBufferSize - 1] of Byte;
  N, TimeoutMs: Integer;
  Total: Int64;
  Acc: TMemoryStream;
  Bytes: TBytes;
  StartT: TDateTime;
  TimedOut, Stopped: Boolean;
begin
  Result := -1;
  Output := '';
  P := TStdioProcess.Create;
  Args := TStringList.Create;
  Acc := TMemoryStream.Create;
  try
    Args.Add('/C'); Args.Add(Cmd);
    { WorkingDir flows into CreateProcessW.lpCurrentDirectory inside
      Spawn -- no parent-side ChDir, so two calls firing in parallel from
      the gateway can't trample each other's cwd. }
    if not P.Spawn('cmd.exe', Args, {MergeStderr=}True, WorkingDir, ExtraEnv) then Exit;
    P.CloseStdin;   { the command reads end-of-file, not a pipe nobody writes }
    Total := 0;
    TimeoutMs := EffectiveShellTimeoutMs;
    StartT := Now;
    TimedOut := False;
    Stopped := False;
    while True do
    begin
      N := P.ReadAvailable(Buf, SizeOf(Buf));
      if N > 0 then
      begin
        if not AppendCapped(Acc, Buf, N, Total) then
        begin
          { The tree here too -- see the timeout exit below. }
          Stopped := True;
          TerminateProcessTree(P.ProcessId);
          if P.Running then P.Terminate;
          Break;
        end;
      end
      else if not P.Running then Break;
      if (TimeoutMs > 0) and (Trunc((Now - StartT) * 86400000.0) >= TimeoutMs) then
      begin
        TimedOut := True;
        { The tree, not just the shell: see TerminateProcessTree. }
        TerminateProcessTree(P.ProcessId);
        if P.Running then P.Terminate;
        Break;
      end;
    end;
    WaitForSingleObject(P.FProcHandle, INFINITE);
    P.Running;   { latches ExitCode via the side effect }
    Result := P.ExitCode;
    if TimedOut or Stopped then Result := OneShotStoppedExitCode;
    if Acc.Size > 0 then
    begin
      SetLength(Bytes, Acc.Size);
      Acc.Position := 0;
      Acc.ReadBuffer(Bytes[0], Acc.Size);
      { OEM-aware decode on Windows; plain UTF-8 on POSIX. The
        helper makes both branches go through one place so the
        bug-fix history -- "cmd.exe is in OEM not UTF-8" -- lives
        in one comment block (see DecodeShellOutputBytes). }
      Output := DecodeShellOutputBytes(Bytes, Length(Bytes));
    end;
    Output := Output + ShellOutputCapNote(Total, Stopped);
    if TimedOut then Output := Output + ShellTimeoutNote(TimeoutMs);
  finally
    Acc.Free;
    Args.Free;
    P.Free;
  end;
end;

function RunOneShot(const Cmd, WorkingDir: string; out Output: string): Integer;
begin
  Result := RunOneShotWithEnv(Cmd, WorkingDir, nil, Output);
end;

{$ELSE}
(* ----- Delphi/POSIX backend ----- *)

const
  STDIN_FILENO  = 0;
  STDOUT_FILENO = 1;
  STDERR_FILENO = 2;

type
  { Fixed-size pipe fd pair; pass by var so the C ABI receives a bare pointer,
    not the (High,Ptr) pair that Delphi's open-array convention would send. }
  TPipeFDs = array[0..1] of Integer;

function pipe(var pipefds: TPipeFDs): Integer; cdecl;
  external libc name _PU + 'pipe';
function execvp(const path: PAnsiChar; const argv: PPAnsiChar): Integer; cdecl;
  external libc name _PU + 'execvp';
function chdir(const path: PAnsiChar): Integer; cdecl;
  external libc name _PU + 'chdir';
function setenv(const name, value: PAnsiChar; overwrite: Integer): Integer; cdecl;
  external libc name _PU + 'setenv';

constructor TStdioProcess.Create;
begin
  inherited Create;
  FPid := 0;
  FStdinFd := -1;
  FStdoutFd := -1;
end;

destructor TStdioProcess.Destroy;
begin
  Terminate;
  if FStdinFd  >= 0 then __close(FStdinFd);
  if FStdoutFd >= 0 then __close(FStdoutFd);
  inherited Destroy;
end;

function TStdioProcess.Spawn(const Cmd: string; Args: TStrings;
                              MergeStderr: Boolean;
                              const WorkingDir: string;
                              ExtraEnv: TStrings): Boolean;
var
  StdinPipe, StdoutPipe: TPipeFDs;
  Pid: pid_t;
  i, EqPos: Integer;
  Argv: array of Pointer;
  ArgsI: array of RawByteString;
  Path, WDPath, EnvNm, EnvVal: AnsiString;
begin
  if FStarted then Exit(False);
  if pipe(StdinPipe)  <> 0 then Exit(False);
  if pipe(StdoutPipe) <> 0 then begin __close(StdinPipe[0]); __close(StdinPipe[1]); Exit(False); end;

  Pid := fork;
  if Pid < 0 then
  begin
    { fork() failed -- parent still owns both pipes' fds. Close them
      before returning or we'd leak 4 fds per failed spawn (matters
      under the gateway's burst-spawn pattern: a low ulimit can EMFILE
      quickly). }
    __close(StdinPipe[0]);  __close(StdinPipe[1]);
    __close(StdoutPipe[0]); __close(StdoutPipe[1]);
    Exit(False);
  end;

  if Pid = 0 then
  begin
    { child }
    dup2(StdinPipe[0],  STDIN_FILENO);
    dup2(StdoutPipe[1], STDOUT_FILENO);
    { stderr: merge into stdout pipe iff caller asked. Otherwise leave
      it pointing at whatever the parent's stderr is (terminal, log
      file, etc.) so child diagnostics don't pollute the stdout
      JSON-RPC stream MCP stdio servers write. }
    if MergeStderr then
      dup2(StdoutPipe[1], STDERR_FILENO);
    __close(StdinPipe[0]);  __close(StdinPipe[1]);
    __close(StdoutPipe[0]); __close(StdoutPipe[1]);

    { Bind cwd in the child rather than parent-side ChDir + restore.
      Safe for concurrent shell_exec because the parent's cwd is
      untouched. chdir failure is non-fatal here -- exec runs anyway
      and either picks the wrong files (rare, since callers pass
      absolute paths) or returns a non-zero status the parent will
      surface. }
    if WorkingDir <> '' then
    begin
      WDPath := UTF8Encode(WorkingDir);
      chdir(PAnsiChar(WDPath));
    end;

    { ExtraEnv: the child already inherited the parent's environment across
      fork(), so we only setenv the overrides (overwrite=1). setenv copies
      its args, so the transient AnsiStrings are safe. Done in the child, so
      the parent's env and concurrent spawns are untouched. }
    if ExtraEnv <> nil then
      for i := 0 to ExtraEnv.Count - 1 do
      begin
        EqPos := Pos('=', ExtraEnv[i]);
        if EqPos <= 0 then Continue;
        EnvNm  := UTF8Encode(Copy(ExtraEnv[i], 1, EqPos - 1));
        EnvVal := UTF8Encode(Copy(ExtraEnv[i], EqPos + 1, MaxInt));
        setenv(PAnsiChar(EnvNm), PAnsiChar(EnvVal), 1);
      end;

    Path := UTF8Encode(Cmd);
    SetLength(ArgsI, Args.Count);
    SetLength(Argv, Args.Count + 2);
    Argv[0] := PAnsiChar(Path);
    for i := 0 to Args.Count - 1 do
    begin
      ArgsI[i] := UTF8Encode(Args[i]);
      Argv[i + 1] := PAnsiChar(ArgsI[i]);
    end;
    Argv[Args.Count + 1] := nil;
    execvp(PAnsiChar(Path), PPAnsiChar(@Argv[0]));
    _exit(127);
  end;

  { parent }
  __close(StdinPipe[0]);
  __close(StdoutPipe[1]);
  FStdinFd  := StdinPipe[1];
  FStdoutFd := StdoutPipe[0];
  FPid := Pid;
  FStarted := True;
  Result := True;
end;

function TStdioProcess.WriteBytes(const Buf; Count: Integer): Integer;
begin
  if FStdinFd < 0 then Exit(0);
  { @Buf: Delphi's Posix.Unistd declares __write(Handle, Buf: Pointer,
    Count) -- an untyped const param doesn't implicitly convert, so
    take its address explicitly. }
  Result := __write(FStdinFd, @Buf, Count);
end;

function TStdioProcess.WriteLineUTF8(const S: string): Boolean;
var
  Line: UTF8String;
begin
  Line := UTF8String(S) + #10;
  Result := WriteBytes(Pointer(Line)^, Length(Line)) = Length(Line);
end;

procedure TStdioProcess.CloseStdin;
begin
  if FStdinFd >= 0 then
  begin
    __close(FStdinFd);
    FStdinFd := -1;
  end;
end;

function TStdioProcess.ReadAvailable(var Buf; BufSize: Integer): Integer;
var
  Status, R, Waited: Integer;
  { fd_set, not FPC's TFDSet -- Delphi's Posix.SysSelect keeps the
    C type name. Its FD_* helpers are __-prefixed (__FD_SET below)
    because the bare name FD_SET would collide case-insensitively
    with the fd_set type itself. }
  TimeoutFd: fd_set;
  Tv: timeval;
begin
  Result := 0;
  if FStdoutFd < 0 then Exit;
  Waited := 0;
  while True do
  begin
    FillChar(TimeoutFd, SizeOf(TimeoutFd), 0);
    __FD_SET(FStdoutFd, TimeoutFd);
    Tv.tv_sec  := 0;
    Tv.tv_usec := 10 * 1000;   { 10 ms }
    Status := select(FStdoutFd + 1, @TimeoutFd, nil, nil, @Tv);
    if Status > 0 then
    begin
      { @Buf -- same Pointer-param contract as __write above. }
      R := __read(FStdoutFd, @Buf, BufSize);
      if R > 0 then Exit(R);
      Exit;
    end;
    if not Running then Exit;
    Inc(Waited, 10);
    if Waited >= 50 then Exit;
  end;
end;

function TStdioProcess.Running: Boolean;
var
  Status, R: Integer;
begin
  if (FPid = 0) or not FStarted then Exit(False);
  { @Status: Delphi's Posix.SysWait waitpid takes stat_loc: PInteger,
    not a var param like FPC's fpWaitPid. }
  R := waitpid(FPid, @Status, WNOHANG);
  if R = 0 then Exit(True);   { still running }
  if R = FPid then
  begin
    FExited := True;
    if WIFEXITED(Status) then FExitCode := WEXITSTATUS(Status)
    else FExitCode := -1;
  end;
  Result := False;
end;

procedure TStdioProcess.Terminate;
begin
  if (FPid <> 0) and Running then
    kill(FPid, SIGTERM);
end;

function TStdioProcess.ProcessId: Integer;
begin
  Result := FPid;
end;

function RunOneShotWithEnv(const Cmd, WorkingDir: string;
                            ExtraEnv: TStringList;
                            out Output: string): Integer;
{ Delphi/POSIX: /bin/sh -c <Cmd>, capturing merged stdout+stderr. ExtraEnv
  (when non-nil) is applied via setenv in the forked child inside Spawn, so
  execute_code's tool-RPC vars actually reach the child. RunOneShot is the
  no-env case (ExtraEnv = nil). }
var
  P: TStdioProcess;
  Args: TStringList;
  Buf: array[0..ReadBufferSize - 1] of Byte;
  N, Status, TimeoutMs: Integer;
  Total: Int64;
  Acc: TMemoryStream;
  Bytes: TBytes;
  StartT: TDateTime;
  TimedOut, Stopped: Boolean;
begin
  Result := -1;
  Output := '';
  P := TStdioProcess.Create;
  Args := TStringList.Create;
  Acc := TMemoryStream.Create;
  try
    Args.Add('-c'); Args.Add(Cmd);
    { WorkingDir flows into chdir() in the forked child inside Spawn --
      no parent-side ChDir, so two calls firing in parallel from the
      gateway can't trample each other's cwd. }
    if not P.Spawn('/bin/sh', Args, {MergeStderr=}True, WorkingDir, ExtraEnv) then Exit;
    P.CloseStdin;   { the command reads end-of-file, not a pipe nobody writes }
    Total := 0;
    TimeoutMs := EffectiveShellTimeoutMs;
    StartT := Now;
    TimedOut := False;
    Stopped := False;
    while True do
    begin
      N := P.ReadAvailable(Buf, SizeOf(Buf));
      if N > 0 then
      begin
        if not AppendCapped(Acc, Buf, N, Total) then
        begin
          { The tree here too -- see the timeout exit below. }
          Stopped := True;
          TerminateProcessTree(P.ProcessId);
          if P.Running then P.Terminate;
          Break;
        end;
      end
      else if not P.Running then Break;
      if (TimeoutMs > 0) and (Trunc((Now - StartT) * 86400000.0) >= TimeoutMs) then
      begin
        TimedOut := True;
        { The tree, not just the shell: see TerminateProcessTree. }
        TerminateProcessTree(P.ProcessId);
        if P.Running then P.Terminate;
        Break;
      end;
    end;
    waitpid(P.FPid, @Status, 0);   { PInteger stat_loc -- see Running }
    if WIFEXITED(Status) then Result := WEXITSTATUS(Status) else Result := -1;
    if TimedOut or Stopped then Result := OneShotStoppedExitCode;
    if Acc.Size > 0 then
    begin
      SetLength(Bytes, Acc.Size);
      Acc.Position := 0;
      Acc.ReadBuffer(Bytes[0], Acc.Size);
      { OEM-aware decode on Windows; plain UTF-8 on POSIX. The
        helper makes both branches go through one place so the
        bug-fix history -- "cmd.exe is in OEM not UTF-8" -- lives
        in one comment block (see DecodeShellOutputBytes). }
      Output := DecodeShellOutputBytes(Bytes, Length(Bytes));
    end;
    Output := Output + ShellOutputCapNote(Total, Stopped);
    if TimedOut then Output := Output + ShellTimeoutNote(TimeoutMs);
  finally
    Acc.Free;
    Args.Free;
    P.Free;
  end;
end;

function RunOneShot(const Cmd, WorkingDir: string; out Output: string): Integer;
begin
  Result := RunOneShotWithEnv(Cmd, WorkingDir, nil, Output);
end;

{$ENDIF}
{$ENDIF}

function RunOneShot(const Cmd: string; out Output: string): Integer;
begin
  Result := RunOneShot(Cmd, '', Output);
end;

function RunArgvCapture(const Exe: string; Args: TStrings;
                        const WorkingDir: string; out Output: string;
                        TimeoutMs: Integer = 0): Integer;
{ Cross-platform: built on the TStdioProcess abstraction (TProcess on
  FPC, CreateProcessW on Delphi/Windows, fork+execvp on Delphi/POSIX) so
  there is exactly one implementation. MergeStderr mirrors RunOneShot's
  combined-capture contract. Drain pattern matches RunOneShot and
  MCP.StdioClient: read what's available, and only stop once the pipe is
  empty AND the child has been reaped (Running populates ExitCode on the
  transition).

  TimeoutMs > 0 caps total wall-clock time: on expiry the child is
  Terminated and 124 is returned. This is what keeps a wedged Docker
  daemon (`docker info` that never returns) from hanging serve/agent at
  startup -- the Docker backend passes a bounded timeout for every
  `docker` invocation. 0 (default) preserves the historical unbounded
  behaviour for every other caller. }
var
  P: TStdioProcess;
  M: TMemoryStream;
  Buf: array[0..ReadBufferSize - 1] of Byte;
  Bytes: TBytes;
  N: Integer;
  Total: Int64;
  Overflow, TimedOut: Boolean;
  StartT: TDateTime;
begin
  Result := -1;
  Output := '';
  P := TStdioProcess.Create;
  M := TMemoryStream.Create;
  try
    if not P.Spawn(Exe, Args, {MergeStderr=}True, WorkingDir) then Exit;
    P.CloseStdin;   { the program reads end-of-file, not a pipe nobody writes }
    Total := 0;
    Overflow := False;
    TimedOut := False;
    StartT := Now;
    while True do
    begin
      N := P.ReadAvailable(Buf, SizeOf(Buf));
      if N > 0 then
      begin
        if not AppendCapped(M, Buf, N, Total) then
        begin
          Overflow := True;
          { The tree here too -- see the timeout exit below. }
          TerminateProcessTree(P.ProcessId);
          if P.Running then P.Terminate;
          Break;
        end;
      end
      else if not P.Running then
      begin
        (* The pipe was empty a moment ago and the child is gone now --
           but a child that writes everything and exits at once (xdotool
           listing a hundred windows) may have done both in between. Read
           what it left before stopping, or that output is lost and the
           caller sees a clean exit with nothing said. *)
        repeat
          N := P.ReadAvailable(Buf, SizeOf(Buf));
        until (N <= 0) or not AppendCapped(M, Buf, N, Total);
        Break;
      end
      else
        Sleep(20);
      { Wall-clock cap. 86400000 = ms/day; Now's resolution (~10-16ms) is
        ample for the second-scale timeouts callers use. }
      if (TimeoutMs > 0) and
         (Trunc((Now - StartT) * 86400000.0) >= TimeoutMs) then
      begin
        TimedOut := True;
        { The tree, not just the shell: see TerminateProcessTree. }
        TerminateProcessTree(P.ProcessId);
        if P.Running then P.Terminate;
        Break;
      end;
    end;
    if Overflow or TimedOut then
      Result := OneShotStoppedExitCode   { killed (hard stop or timeout); matches RunOneShot }
    else
      Result := P.ExitCode;
    if M.Size > 0 then
    begin
      SetLength(Bytes, M.Size);
      M.Position := 0;
      M.ReadBuffer(Bytes[0], M.Size);
      Output := DecodeShellOutputBytes(Bytes, Length(Bytes));
    end;
    Output := Output + ShellOutputCapNote(Total, Overflow);
    if TimedOut then
      Output := Trim(Output + Format(' (timed out after %d ms)', [TimeoutMs]));
  finally
    M.Free;
    P.Free;
  end;
end;

end.
