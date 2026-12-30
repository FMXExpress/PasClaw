(*
  PasClaw.Tools.Sandbox - tool-side enforcement for the workspace
  boundary and shell denylist documented in TSandboxPolicy
  (PasClaw.Config).

  The previous shell tool shipped six substring checks (rm -rf /,
  mkfs, dd if=, fork bomb, shutdown -h) and the FS tools had no path
  check at all -- the unit header in PasClaw.Tools.FS.pas said
  "Paths are not sandboxed by default; the gateway will install a
  workspace-restricted variant in Phase 4" and that variant was
  never written. This unit is that variant.

  Architecture: module-level GPolicy / GWorkspace, set once via
  Configure() from each command's startup. Tool handlers receive
  only an ArgsJSON string -- there is no provider context to plumb a
  policy through, so a module-level singleton is the only option.
  Configure() is idempotent and may be called repeatedly; the most
  recent call wins.

  Three checks exposed:

    CanReadPath  - fs_read, fs_list, fs_grep call this on every
                   path argument before doing I/O.
    CanWritePath - fs_write, fs_edit_hashline (write side), the
                   append helper.
    ShellAllowed - shell_exec calls this on the raw command string.

  Each returns False with a Reason filled in. The handler converts
  Reason into an error string the model sees so it can adjust its
  next turn instead of looping on a silent failure.

  Allowlist style: AllowReadPaths / AllowWritePaths are real PCRE
  regex patterns. PasClaw.Tools.Regex wraps FPC's RegExpr and
  Delphi's System.RegularExpressions behind one call so config.json
  takes the same syntax as picoclaw's tools.allow_read_paths /
  tools.allow_write_paths -- anchors (^ $), character classes,
  alternation, etc. Empty / invalid patterns fall through to the
  workspace boundary instead of crashing the agent.

  Shell denylist style: a list of "forbidden tokens" matched against
  the command's whitespace-split tokens (sudo, rm, cd, del, format,
  ...) plus a list of "forbidden substrings" matched against the
  lowercased command (dd if=, $( , | sh, powershell -e, ...). The
  token list and substring list cover both POSIX shells and cmd /
  PowerShell, so the policy is consistent regardless of where
  shell_exec eventually lands. Coverage is documented inline next
  to each entry; adding a case requires only one array entry.

  Workspace pinning: when RestrictToWorkspace is on, Tool_Shell
  passes CurrentWorkspace into RunOneShot so the child shell starts
  inside the workspace. Combined with the cd / chdir / pushd / popd
  token denylist and the '..' traversal check, this closes the
  relative-path bypass -- a model that says "cat ../secret" hits the
  refusal before the process spawns, and even if a pattern slips
  through the denylist, the shell's cwd is the workspace, not
  whatever directory the user happened to invoke pasclaw from.

  Canonicalization: ExpandFileName resolves '..' and relative
  references against the current working directory. Symlinks
  pointing outside the workspace can still escape on platforms
  where the OS does not normalize them at the syscall layer --
  picoclaw avoids that via Go 1.24's os.OpenRoot, which we do not
  have an equivalent for in FPC/Delphi RTL. The README's Security
  section flags this as a known limitation.
*)
unit PasClaw.Tools.Sandbox;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes,
  PasClaw.Config;

procedure ConfigureSandbox(const Policy: TSandboxPolicy; const Workspace: string);

function CanReadPath (const Path: string; out Reason: string): Boolean;
function CanWritePath(const Path: string; out Reason: string): Boolean;

(* sandbox.protected_paths: does Path (absolute, canonical) match one of
   Patterns? A pattern with a / is matched against the path relative to
   Workspace (or the absolute path, when the pattern is absolute); one
   without, against the file name. * matches within one folder, ** across
   folders, ? one character; case-insensitive on Windows. Pure. *)
function PathIsProtected(const Path, Workspace: string;
  const Patterns: array of string): Boolean;

(* "*", "**" and "?" glob match of a /-separated path. Pure. *)
function GlobMatchPath(const Pattern, S: string): Boolean;

type
  (* Consulted by CanWritePath for every model-driven write, with the
     canonical path. False refuses with Reason. Installed by
     PasClaw.Projects.Tools, which knows the calling agent and the lanes
     its team gave it; nil (the default) checks nothing. *)
  TLaneCheck = function(const CanonPath: string; out Reason: string): Boolean;

var
  OnLaneCheck: TLaneCheck = nil;
function ShellAllowed(const Cmd:  string; out Reason: string): Boolean;
function PreparePowerShellForExecution(var Code: string; out Reason: string): Boolean;

(* A Python or JavaScript program execute_code runs as itself (lang python
   or node): the workspace rules, not the shell denylist. The denylist reads
   shell -- its words, $(, ${, backticks -- and would refuse Python's `del`
   or a template literal; the same program in a quoted interpreter
   here-document is not scanned by it either (SkipInterpreterHeredocs). *)
function InterpreterScriptAllowed(const Code: string; out Reason: string): Boolean;

(* The interpreter a shell command or shell script starts as a command:
   python, python3, python3.11, pythonw, py, pypy, ipython, node, nodejs,
   deno, bun, perl, ruby, php, lua, luajit, instantfpc, tclsh, osascript,
   Rscript -- by its own name, by a path to it, with .exe, after env /
   nohup / exec / time / xargs / timeout / nice / command / start, after
   find's -exec, and inside sh -c "..." / cmd /c. Read as a whole word in
   command position, quotes observed: `grep python notes`, `echo "python"`,
   `cat python-notes.txt`, `cat nodes.json` and `grep -E "error|python" f`
   start none. What such a program does is not read by the denylist or the
   workspace rules, which read shell. Name is the word as written, ''
   when there is none. Pure. *)
function ShellStartsInterpreter(const Cmd: string; out Name: string): Boolean;

type
  (* Asks the operator of the call dispatching on this thread, the way a
     permissions "ask" rule does. True = allowed; False with Refusal, the
     text for the model. Installed by PasClaw.Tools.ToolLoop; nil (a
     program without the tool loop) means there is nobody to ask. *)
  TInterpreterAskFn = function(const Question: string; out Refusal: string): Boolean;

var
  OnInterpreterAsk: TInterpreterAskFn = nil;

(* With the local backend and restrict_to_workspace on
   (PasClaw.Tools.CodeLang.InterpretersGated), a script in a language other
   than the shell, and a shell command that starts an interpreter, is not
   read by the shell rules or held to the workspace: the operator is asked,
   and with nobody to ask it is refused. InterpreterScriptGate is for
   execute_code's python, node, php and pascal; ShellAllowed and
   PreparePowerShellForExecution apply the other themselves. True when the
   gate is off or the operator said yes; False with Reason. A guard rail,
   not a boundary: a program the shell starts under another name is not
   seen. *)
function InterpreterScriptGate(const Lang: string; out Reason: string): Boolean;

{ Like CanReadPath, but the workspace boundary is ALWAYS enforced regardless of
  RestrictToWorkspace / AllowReadOutsideWorkspace. The gateway's HTTP file
  endpoints (/v1/fs, /v1/fs/read, /v1/fs/download, /v1/fs/peek) use this so a
  client that reaches the gateway can never pull a file from outside the
  workspace -- even when the operator left the agent's tool sandbox
  unrestricted (the default). allow_read_paths still applies as an explicit
  operator opt-in. }
function CanReadPathHTTP(const Path: string; out Reason: string): Boolean;

{ The configured workspace directory in canonical form. The shell
  tool reads this to bind RunOneShot's working directory when
  RestrictToWorkspace is on, so a model that managed to slip a
  relative path past ShellAllowed cannot reference files outside
  the workspace by virtue of where the shell starts. Returns '' if
  ConfigureSandbox has not been called yet. }
function CurrentWorkspace: string;

{ Override the workspace for THIS THREAD -- the directory a subagent given
  a git worktree works in. CurrentWorkspace, ResolveWorkspacePath, the
  read/write boundary and the shell cwd all follow it; other threads are
  untouched. '' clears. The tool loop sets it around each dispatch from
  TToolLoopConfig.Workspace, so parallel read-only workers see it too. }
procedure SetThreadSandboxWorkspace(const Dir: string);
function ThreadSandboxWorkspace: string;

{ Resolve a possibly-relative file path to an absolute one. Absolute paths
  pass through (canonicalised). A RELATIVE path resolves against the
  configured workspace (CurrentWorkspace) rather than the process's current
  directory -- so a model that writes `write_file("index.html")` on a gateway
  / serve run lands the file in the operator's workspace, not wherever the
  service happened to be launched. When no workspace is configured
  CurrentWorkspace already defaults to the launch dir, so CLI-in-a-project
  behaviour (relative = the project dir) is unchanged. Tools call this before
  the CanRead/CanWritePath gate so the sandbox sees the same resolved path. }
function ResolveWorkspacePath(const Path: string): string;

{ True iff Path canonicalises to a child of Workspace. Exposed for
  testing and for the rare caller that wants to know without going
  through the policy layer. }
function PathInsideDirectory(const Path, Directory: string): Boolean;

{ True iff the workspace boundary is currently being enforced.
  Tool_Shell consults this to decide whether to pin cwd. }
function RestrictionActive: Boolean;

{ True iff outbound URL fetches should be SSRF-guarded against
  private / loopback / link-local addresses. web_fetch consults
  this before each request and inside its redirect handler. }
function NetworkBlockingActive: Boolean;

type
  (* Whether a pid is a process the agent's own shells started
     (PasClaw.Shell.Procs installs it). `kill <pid>` is let through the
     denylist when this says yes for every pid; nil means none is. *)
  TShellOwnedPidFn = function(Pid: Integer): Boolean;

procedure SetShellOwnedPidCheck(Fn: TShellOwnedPidFn);

(* The directory this thread's next ShellAllowed command will run in, for
   the paths of a chmod in it (relative ones resolve here). '' (the
   default): the workspace. Tool_Shell and shell_background set it around
   the check from their cwd argument. *)
procedure SetShellCheckDir(const Dir: string);

(* `$'...'` (ANSI-C quoting) in a POSIX command, decoded: Decoded is Cmd
   with each one that the shell reads as ANSI-C (outside quotes, not
   escaped) replaced by its value, single-quoted -- the text the shell
   runs. False when the command cannot be read that way: a `$'` left
   open, or one inside quotes or after a backslash whose text has an
   escape in it (a shell the string is handed to would decode it, and
   its value is not known here). Exposed for tests. Pure. *)
function DecodeAnsiCQuoting(const Cmd: string; out Decoded: string): Boolean;

implementation

uses
  PasClaw.Workspaces,
  PasClaw.Logger,
  PasClaw.Tools.CodeLang,   { InterpretersGated: local backend + the restriction }
  PasClaw.Tools.Regex;

var
  GPolicy:    TSandboxPolicy;
  GWorkspace: string;
  { The agent's own home workspace ($PASCLAW_HOME/workspace -- where memory,
    skills, sessions, checkpoints and generated files live). CanReadPathHTTP
    (the operator-facing /v1/fs browse, NOT the model's CanReadPath) allows
    reads here IN ADDITION to GWorkspace, so the web UI's Files tab can show
    the agent workspace even when it sits outside the launch directory (the
    common case: `pasclaw serve` run from anywhere, or a Docker boot). Set in
    ConfigureSandbox. }
  GOperatorBrowseRoot: string;

procedure ConfigureSandbox(const Policy: TSandboxPolicy; const Workspace: string);
begin
  GPolicy := Policy;
  { execute_code's Automatic, and the question a script in another
    language asks, follow the restriction (PasClaw.Tools.CodeLang). }
  SetCodeLangWorkspaceRestricted(Policy.RestrictToWorkspace);
  if Trim(Workspace) <> '' then
    GWorkspace := Workspace
  else if Trim(Policy.Workspace) <> '' then
    GWorkspace := Policy.Workspace
  else
    GWorkspace := GetCurrentDir;
  GWorkspace := ExcludeTrailingPathDelimiter(ExpandFileName(GWorkspace));
  { Independent of the sandbox workspace -- always the agent's data home, so
    the operator Files browser can reach it from any launch directory. }
  { Follows the ACTIVE workspace: the operator browse root is where the
    agent's data lives, and after multi-workspace isolation that is no
    longer always <home>/workspace. }
  GOperatorBrowseRoot := ExcludeTrailingPathDelimiter(ExpandFileName(
    IncludeTrailingPathDelimiter(GetHome) + ActiveWorkspaceName));
  if Policy.RestrictToWorkspace then
    LogDebug('sandbox: restrict_to_workspace=true workspace=%s', [GWorkspace]);
end;

threadvar
  { Per-thread workspace override. A subagent that was given a worktree
    runs its tool dispatches with this set to the worktree directory
    (TToolLoopConfig.Workspace, bracketed around each dispatch by the
    tool loop), so relative paths, the write boundary and the shell cwd
    all land there while the parent's threads still see GWorkspace. A
    threadvar cannot leak to another thread; callers restore it in a
    finally. }
  GThreadWorkspace: string;

procedure SetThreadSandboxWorkspace(const Dir: string);
begin
  if Trim(Dir) = '' then
    GThreadWorkspace := ''
  else
    GThreadWorkspace := ExcludeTrailingPathDelimiter(ExpandFileName(Dir));
end;

function ThreadSandboxWorkspace: string;
begin
  Result := GThreadWorkspace;
end;

function CurrentWorkspace: string;
begin
  if GThreadWorkspace <> '' then
    Result := GThreadWorkspace
  else
    Result := GWorkspace;
end;

function IsAbsolutePath(const P: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  { Drive-letter (C:\...), or a leading slash / backslash (root or UNC). }
  Result := ((Length(P) >= 2) and (P[2] = ':')) or
            ((Length(P) >= 1) and ((P[1] = '\') or (P[1] = '/')));
  {$ELSE}
  Result := (Length(P) >= 1) and (P[1] = '/');
  {$ENDIF}
end;

function ResolveWorkspacePath(const Path: string): string;
var
  Base: string;
begin
  if Trim(Path) = '' then Exit(Path);
  if IsAbsolutePath(Path) then
    Result := ExpandFileName(Path)
  else
  begin
    Base := CurrentWorkspace;
    if Trim(Base) = '' then Base := GetCurrentDir;
    Result := ExpandFileName(IncludeTrailingPathDelimiter(Base) + Path);
  end;
end;

function RestrictionActive: Boolean;
begin
  Result := GPolicy.RestrictToWorkspace;
end;

function NetworkBlockingActive: Boolean;
begin
  Result := GPolicy.BlockPrivateNetworks;
end;

{ -------- path helpers -------- }

function Canonicalize(const Path: string): string;
begin
  Result := ExpandFileName(Path);
  Result := ExcludeTrailingPathDelimiter(Result);
end;

function PathsEqual(const A, B: string): Boolean; inline;
begin
  { On case-sensitive filesystems (Linux, macOS with HFS+ case-sensitive,
    most BSDs) "/tmp/workspace" and "/tmp/Workspace" are different
    directories -- using SameText here would treat them as one and let
    the model escape the boundary by varying the case of a path that
    happens to also exist with a different casing. On Windows
    filesystems are case-insensitive at the OS level, so SameText is
    the correct comparison. }
  {$IFDEF MSWINDOWS}
  Result := SameText(A, B);
  {$ELSE}
  Result := A = B;
  {$ENDIF}
end;

function PathInsideDirectory(const Path, Directory: string): Boolean;
var
  P, D, DTrim: string;
begin
  Result := False;
  if (Path = '') or (Directory = '') then Exit;
  P := Canonicalize(Path);
  D := IncludeTrailingPathDelimiter(Canonicalize(Directory));
  DTrim := ExcludeTrailingPathDelimiter(D);
  if PathsEqual(P, DTrim) then Exit(True);
  Result := (Length(P) > Length(D)) and PathsEqual(Copy(P, 1, Length(D)), D);
end;

function AnyRegexMatches(const S: string; const Patterns: array of string): Boolean;
{ True iff S matches at least one of the regex patterns. Empty
  pattern list returns False. PasClaw.Tools.Regex wraps FPC's
  RegExpr and Delphi's System.RegularExpressions behind one call,
  so the patterns in config.json are real PCRE expressions:

    allow_read_paths:  ["^/tmp/.*", "^/usr/(include|share)/.*"]

  Compared with the earlier glob matcher (just '*' and '?'), this
  gives users character classes, anchors, alternation, etc. -- the
  set picoclaw's `allow_read_paths` accepts, since picoclaw is also
  PCRE-style. Migration note for any config that used the old
  globs: '/tmp/*' becomes '^/tmp/.*' (anchor the prefix, replace
  '*' with '.*'). README documents the change. }
var
  i: Integer;
begin
  for i := 0 to High(Patterns) do
    if (Patterns[i] <> '') and RegexMatch(Patterns[i], S) then Exit(True);
  Result := False;
end;

{ -------- access checks -------- }

function CanReadPath(const Path: string; out Reason: string): Boolean;
var
  Canon: string;
begin
  Reason := '';
  if not GPolicy.RestrictToWorkspace then Exit(True);
  if GPolicy.AllowReadOutsideWorkspace then Exit(True);
  Canon := Canonicalize(Path);
  if PathInsideDirectory(Canon, CurrentWorkspace) then Exit(True);
  if AnyRegexMatches(Canon, GPolicy.AllowReadPaths) then Exit(True);
  Reason := 'refused: path "' + Canon + '" is outside the workspace ' +
            '"' + CurrentWorkspace + '" and does not match any allow_read_paths ' +
            'pattern (sandbox.restrict_to_workspace=true)';
  Result := False;
end;

function CanReadPathHTTP(const Path: string; out Reason: string): Boolean;
var
  Canon: string;
begin
  Reason := '';
  { Reject pathological input before touching the filesystem: an embedded NUL
    can truncate the path differently at the canonicalisation check vs the OS
    open (a classic poison-NUL bypass), and a megabyte-long path is only ever a
    DoS/oversize probe. A long-but-sane path is still handled normally -- the
    boundary check below is a lexical prefix test, so length alone can't escape
    the workspace. }
  if Pos(#0, Path) > 0 then
  begin
    Reason := 'refused: path contains a NUL byte';
    Exit(False);
  end;
  if Length(Path) > 4096 then
  begin
    Reason := 'refused: path too long';
    Exit(False);
  end;
  Canon := Canonicalize(Path);
  if PathInsideDirectory(Canon, CurrentWorkspace) then Exit(True);
  { Also allow the agent's own home workspace ($PASCLAW_HOME/workspace) so the
    operator Files browser can reach memory / skills / sessions / generated
    files even when the launch directory (CurrentWorkspace) is elsewhere. Operator
    endpoint only -- the model's CanReadPath is unchanged. Secrets live at the
    home ROOT (config.json / .env), outside this subtree, and are additionally
    hidden by IsRestrictedFsPath. }
  if (GOperatorBrowseRoot <> '') and PathInsideDirectory(Canon, GOperatorBrowseRoot) then
    Exit(True);
  if AnyRegexMatches(Canon, GPolicy.AllowReadPaths) then Exit(True);
  Reason := 'refused: path "' + Canon + '" is outside the workspace "' +
            CurrentWorkspace + '" and the agent home workspace "' +
            GOperatorBrowseRoot + '" -- gateway file access is confined to ' +
            'those (independent of sandbox.restrict_to_workspace)';
  Result := False;
end;

(* The task board's own records: written by PasClaw.Projects.Store and
   nothing else, whatever the sandbox policy says.

   The board's review rules -- an agent cannot close its own task, a task
   in review moves only by a verdict, criteria freeze once work starts --
   are held in the store, at the `task` tool and the HTTP routes. A file
   tool that could rewrite task.json would walk straight past all of
   them, and leave no receipt. So the records are refused here, for every
   model-driven write, regardless of restrict_to_workspace: this is not a
   boundary question (the file is inside the workspace), it is "this file
   has an owner". The app the team builds (projects/<p>/app/) and a job's
   artifacts/ stay writable.

   What this does NOT reach: shell_exec. A shell command's writes cannot
   be path-checked reliably, and docs/team-board-plan.md says so. *)
function IsBoardRecord(const Canon: string): Boolean;
var
  Root, Rel, Seg: string;
  Segs: array of string;
  P: Integer;
begin
  Result := False;
  { The operator's decisions are the same kind of record: an agent that
    could write one could answer its own question. }
  if PathInsideDirectory(Canon, Canonicalize(WorkspacePath('decisions'))) then
    Exit(True);
  (* And what the board's rules are judged with, which live outside the
     workspace so a builder cannot see them -- but with the sandbox off
     (the default) the file tools reach anywhere, so outside is not enough:
     the operator's held-out checks, the drafts waiting for approval, and
     the snapshots a rule is proven against. *)
  if PathInsideDirectory(Canon, Canonicalize(IncludeTrailingPathDelimiter(GetHome) + 'scenarios')) or
     PathInsideDirectory(Canon, Canonicalize(IncludeTrailingPathDelimiter(GetHome) + 'scenario-drafts')) or
     PathInsideDirectory(Canon, Canonicalize(IncludeTrailingPathDelimiter(GetHome) + 'snapshots')) then
    Exit(True);
  Root := ExcludeTrailingPathDelimiter(Canonicalize(WorkspacePath('projects')));
  if not PathInsideDirectory(Canon, Root) then Exit;
  if PathsEqual(Canon, Root) then Exit(True);
  Rel := Copy(Canon, Length(Root) + 2, MaxInt);
  SetLength(Segs, 0);
  { Canonicalize has already turned every separator into PathDelim. }
  while Rel <> '' do
  begin
    P := Pos(PathDelim, Rel);
    if P = 0 then begin Seg := Rel; Rel := ''; end
    else begin Seg := Copy(Rel, 1, P - 1); Rel := Copy(Rel, P + 1, MaxInt); end;
    if Seg = '' then Continue;
    SetLength(Segs, Length(Segs) + 1);
    Segs[High(Segs)] := LowerCase(Seg);
  end;
  case Length(Segs) of
    0: Result := True;
    { the project directory itself, its manifest, its receipts }
    1: Result := True;
    2: Result := (Segs[1] = 'project.json') or (Segs[1] = 'activity.jsonl') or
                 (Segs[1] = 'tasks');
  else
    { everything under tasks/ except what is inside a job's artifacts/
      (<p>/tasks/<T>/jobs/<J>/artifacts/...) }
    Result := (Segs[1] = 'tasks') and
              not ((Length(Segs) > 6) and (Segs[3] = 'jobs') and
                   (Segs[5] = 'artifacts'));
  end;
end;

(* A saved workflow's spec (workflows/<id>.json) or one waiting for approval
   (workflows/.pending/...). workflow_save stages what the agent writes for
   the operator to approve -- a file tool writing the spec directly would
   walk around that, and a saved workflow is a tool other agents can call.
   A run's outputs (workflows/<id>/<stamp>/...) stay writable. *)
function IsWorkflowSpec(const Canon: string): Boolean;
var
  Root, Rel: string;
begin
  Result := False;
  Root := ExcludeTrailingPathDelimiter(Canonicalize(WorkspacePath('workflows')));
  if not PathInsideDirectory(Canon, Root) or PathsEqual(Canon, Root) then Exit;
  Rel := Copy(Canon, Length(Root) + 2, MaxInt);
  { SameText: on a case-insensitive file system .PENDING is the same
    directory. }
  if SameText(Rel, '.pending') or
     SameText(Copy(Rel, 1, Length('.pending') + 1), '.pending' + PathDelim) then
    Exit(True);
  Result := (Pos(PathDelim, Rel) = 0) and SameText(ExtractFileExt(Rel), '.json');
end;

function GlobMatchPath(const Pattern, S: string): Boolean;

  function M(pp, si: Integer): Boolean;
  var
    k: Integer;
  begin
    while pp <= Length(Pattern) do
    begin
      if Pattern[pp] = '*' then
      begin
        if (pp < Length(Pattern)) and (Pattern[pp + 1] = '*') then
        begin
          { ** : any run, folders included; "**/" also matches no folder }
          Inc(pp, 2);
          if (pp <= Length(Pattern)) and (Pattern[pp] = '/') then
            if M(pp + 1, si) then Exit(True);
          for k := si to Length(S) + 1 do
            if M(pp, k) then Exit(True);
          Exit(False);
        end;
        Inc(pp);
        for k := si to Length(S) + 1 do
        begin
          if M(pp, k) then Exit(True);
          if (k <= Length(S)) and (S[k] = '/') then Exit(False);
        end;
        Exit(False);
      end;
      if si > Length(S) then Exit(False);
      if Pattern[pp] = '?' then
      begin
        if S[si] = '/' then Exit(False);
      end
      else
      {$IFDEF MSWINDOWS}
      if UpCase(Pattern[pp]) <> UpCase(S[si]) then Exit(False);
      {$ELSE}
      if Pattern[pp] <> S[si] then Exit(False);
      {$ENDIF}
      Inc(pp);
      Inc(si);
    end;
    Result := si > Length(S);
  end;

begin
  Result := M(1, 1);
end;

function PathIsProtected(const Path, Workspace: string;
  const Patterns: array of string): Boolean;
var
  i: Integer;
  P, Abs, Rel, Ws, Name: string;
begin
  Result := False;
  if Length(Patterns) = 0 then Exit;
  Abs := StringReplace(ExcludeTrailingPathDelimiter(ExpandFileName(Path)), '\', '/', [rfReplaceAll]);
  Ws := '';
  if Workspace <> '' then
    Ws := StringReplace(ExcludeTrailingPathDelimiter(ExpandFileName(Workspace)), '\', '/', [rfReplaceAll]);
  Rel := '';
  if (Ws <> '') and
     {$IFDEF MSWINDOWS}SameText(Copy(Abs, 1, Length(Ws) + 1), Ws + '/'){$ELSE}
     (Copy(Abs, 1, Length(Ws) + 1) = Ws + '/'){$ENDIF} then
    Rel := Copy(Abs, Length(Ws) + 2, MaxInt);
  Name := Abs;
  while Pos('/', Name) > 0 do Delete(Name, 1, Pos('/', Name));
  for i := 0 to High(Patterns) do
  begin
    P := StringReplace(Trim(Patterns[i]), '\', '/', [rfReplaceAll]);
    if P = '' then Continue;
    if Copy(P, 1, 2) = './' then Delete(P, 1, 2);
    if Pos('/', P) = 0 then
    begin
      if GlobMatchPath(P, Name) then Exit(True);
    end
    else if (Copy(P, 1, 1) = '/') or ((Length(P) > 2) and (P[2] = ':')) then
    begin
      if GlobMatchPath(P, Abs) then Exit(True);
    end
    else if (Rel <> '') and GlobMatchPath(P, Rel) then
      Exit(True);
  end;
end;

function CanWritePath(const Path: string; out Reason: string): Boolean;
var
  Canon: string;
begin
  Reason := '';
  (* Operator-protected files: refused whatever else allows the write. *)
  if PathIsProtected(Canonicalize(Path), CurrentWorkspace, GPolicy.ProtectedPaths) then
  begin
    Reason := 'refused: "' + Canonicalize(Path) + '" is protected by the ' +
              'operator; don''t change it. If it conflicts with your task, ' +
              'say so in your reply.';
    Exit(False);
  end;
  (* Lanes (docs/team-board-plan.md, Phase 5): a team agent with a lane
     writes only inside it. Asked first, so the refusal a laned agent sees
     names whose lane the path is in, which is the useful thing to know. *)
  if Assigned(OnLaneCheck) and not OnLaneCheck(Canonicalize(Path), Reason) then
    Exit(False);
  Reason := '';
  if IsBoardRecord(Canonicalize(Path)) then
  begin
    Reason := 'refused: "' + Canonicalize(Path) + '" is one of the task ' +
              'board''s records (tasks, jobs, the activity log, the ' +
              'operator''s decisions), which only the task, project and ' +
              'agent tools write -- the board''s rules live there. Use the ' +
              'task tool (action=update, submit, verdict) or agent ' +
              'action=ask_operator instead.';
    Exit(False);
  end;
  if IsWorkflowSpec(Canonicalize(Path)) then
  begin
    Reason := 'refused: "' + Canonicalize(Path) + '" is a saved workflow (or one ' +
              'waiting for approval), which only workflow_save writes -- what it ' +
              'saves waits for the operator''s approval before it runs or becomes ' +
              'a tool. Use workflow_save instead.';
    Exit(False);
  end;
  if not GPolicy.RestrictToWorkspace then Exit(True);
  Canon := Canonicalize(Path);
  if PathInsideDirectory(Canon, CurrentWorkspace) then Exit(True);
  if AnyRegexMatches(Canon, GPolicy.AllowWritePaths) then Exit(True);
  Reason := 'refused: path "' + Canon + '" is outside the workspace ' +
            '"' + CurrentWorkspace + '" and does not match any allow_write_paths ' +
            'pattern (sandbox.restrict_to_workspace=true)';
  Result := False;
end;

{ -------- shell denylist -------- }

const
  { Tokens that, when found as a whitespace-separated word in the
    command, abort the call. The denylist tries to be conservative --
    these are commands the model has no business running from a
    chat session even on a developer workstation.

    A few legit-sounding cases (e.g. `chmod +x build.sh`) are caught
    too. That is intentional: the model can write the file and the
    human can chmod it. Override per-config via custom_shell_deny
    if a specific case is needed. }
  (*  Tokens that, when found as a whitespace-separated word, abort the
      call. Mostly POSIX-flavoured but the Windows-specific ones
      (del / erase / rd / rmdir / format / attrib / takeown / icacls /
       cacls / runas / reg) live in the same list because cmd.exe and
      PowerShell both interpret them when shell_exec runs on Windows.
      A few names overlap with legitimate non-shell uses (e.g. "kill"
      can appear inside a file path); the cost is acceptable since the
      tokenizer splits on whitespace + shell metacharacters, so only
      stand-alone tokens trigger the match.

      cd / chdir / pushd / popd are NOT in here -- they live in
      WorkspaceEscapeTokens below, which is checked only when the
      workspace restriction is active. Banning the cd-family
      unconditionally broke legitimate compile-and-build flows
      ("cmd /c cd <proj> && dcc32 …") in unrestricted mode for no
      additional safety -- the workspace boundary is what they were
      ever meant to protect, so they only matter when that boundary
      exists. *)
  ForbiddenTokens: array[0..38] of string = (
    'sudo',
    'su',
    'rm',          { all rm -- too easy to escape -rf detection }
    'chmod',
    'chown',
    'pkill',
    'killall',
    'kill',
    'shutdown',
    'reboot',
    'poweroff',
    'halt',
    'eval',
    'mkfs',
    'diskpart',
    { GuardFall "Class E" -- destructive long-tail binaries beyond rm that
      wipe files or block devices. Kept to rare words: `truncate` is a
      common English token (grep for it) so it lives as a flag substring
      below, not here. }
    'shred',       { overwrite-then-delete }
    'wipefs',      { erase filesystem signatures }
    'blkdiscard',  { discard all blocks on a device }
    { Windows additions } 'del',
    'erase',
    'rd',
    'rmdir',
    'format',
    'attrib',
    'takeown',
    'icacls',
    { cacls and reg are named as covered in this unit's header comment
      but were missing from the array -- a control claiming coverage it
      did not have. Verified before adding: reg.exe was allowed. }
    'cacls',
    'reg',
    'runas',
    (* PowerShell's own names for the same things. rm, del, erase, rd and
       rmdir above are already its aliases for Remove-Item, and kill for
       Stop-Process; the cmdlets themselves and their other aliases were
       not listed, so Remove-Item -Recurse ran where rm was refused.
       Invoke-Expression runs a string as code -- one built from pieces
       the denylist never sees as a word -- so iex is refused as a word,
       not only as "iex (". *)
    'remove-item',
    'ri',
    'stop-process',
    'spps',
    'stop-computer',
    'restart-computer',
    'format-volume',
    'clear-disk',
    'iex',
    'invoke-expression'
  );

  (*  Tokens that would let the model escape the workspace cwd pin --
      the workspace restriction binds the shell's cwd to CurrentWorkspace
      and runs the abs-path scanner on the rest of the command;
      letting the model chdir would defeat both. Only enforced when
      sandbox.restrict_to_workspace is True. In unrestricted mode
      the model can change directories freely (regular CLI use, no
      cwd pin to defeat). *)
  WorkspaceEscapeTokens: array[0..3] of string = (
    'cd',
    'chdir',
    'pushd',
    'popd'
  );

  { Substrings that, when present anywhere in the lowercased command,
    abort the call. Covers picoclaw's regex patterns expressed as
    plain literals -- adequate because the patterns themselves are
    just punctuation runs ($(...), `...`, etc.) or fixed token
    sequences (apt install, npm install -g, etc.). The ones that name a
    command are read from the start of a word -- see SubstringRuleAt. }
  (* One entry stands for every pipe into sh or bash; PipeToShellAt reads
     it as a whole word, so the | of a regex alternation in front of
     "shoot" or "shot" is not one. *)
  PipeToShellRule = '|sh';

  ForbiddenSubstrings: array[0..46] of string = (
    'dd if=',         { raw disk READ -- device copy; dd WRITES (of=) are
                        caught order-independently by DdWritesOutfile below }
    ':(){:|',         { fork bomb }
    '<<eof',
    '<<-eof',
    '$(',             { command substitution }
    (* Parameter expansion (dollar-brace) stays banned. /bin/sh expands it
       BEFORE running the command, so an unset variable can reassemble a
       forbidden token the pre-expansion scanner never sees -- r${X}m -rf
       reduces to `rm`, curl ... | b${X}ash to a pipe-to-shell. The denylist
       is a conservative speed bump, not an expansion-aware parser, so the
       blunt ban is the safe closure of that whole reassembly class.
       Operators who want ${...} can disable the denylist. *)
    '${',             { parameter expansion -- see note above }
    '`',              { backtick command substitution }
    (* GuardFall "Class B" -- expansions that reassemble a blocked token WITHOUT
       a brace the '${' rule would catch. $IFS expands to whitespace, so
       `rm$IFS-rf$IFS/` splits into `rm -rf /` only after the shell runs;
       `$'...'` (ANSI-C quoting) decodes `\x72\x6d` into `rm`. Neither has a
       legitimate use in an agent-issued command, so a blunt substring ban is
       the safe closure. Plain `$VAR` (e.g. `echo $HOME`) is intentionally NOT
       banned -- only the whitespace/decoder sigils. *)
    '$ifs',           { IFS field-splitting smuggle }
    '$''',            { ANSI-C quoting ($'...') -- hex/octal token decode.
                        POSIX commands: decoded and the result checked
                        instead (DecodeAnsiCQuoting); the blunt rule stays
                        for PowerShell and when a command cannot be decoded. }
    (* GuardFall "Class E" -- rm-equivalent flags on long-tail utilities. The
       leading space on ' -delete' keeps `git branch --delete` (a benign
       double-dash flag) out of the match; find's real flag is space-preceded
       and single-dash. *)
    ' -delete',       { `find PATH -delete` == recursive rm }
    'sed -i',         { in-place file overwrite; use edit_file }
    '--in-place',     { sed/perl long-form of -i }
    'truncate -s',    { `truncate -s 0 file` zeroes a file }
    PipeToShellRule,  { | sh, |bash, | /bin/sh ... -- see PipeToShellAt }
    { curl and wget are intentionally NOT denied -- they're the
      conventional way the model fetches arbitrary URLs from the
      shell, and we already provide web_fetch as the tracked-tool
      alternative. Denying them put PasClaw strictly behind picoclaw
      on URL access, and operators can still flip the whole
      denylist off via sandbox.shell_deny_enabled = false. }
    'apt install',
    'apt remove',
    'apt purge',
    'yum install',
    'yum remove',
    'dnf install',
    'dnf remove',
    'npm install -g',
    'pip install --user',
    'docker run',
    'docker exec',
    'git push',
    'git force',
    'format c:',
    { Windows-specific patterns -- picoclaw lists these in its
      windowsDenyPatterns group. They are checked unconditionally
      since shell_exec on Windows pipes through cmd.exe /C, and
      letting them through "because we are on Linux right now"
      breaks portability of the policy across deploys. }
    'del /f',
    'del /q',
    'del /s',
    'rd /s',
    'rmdir /s',
    'format /q',
    'powershell -e ',     { -EncodedCommand (base64 cmd) }
    'powershell -en ',
    'powershell -enc ',
    'powershell -ec ',
    '-encodedcommand',
    'iex (',              { Invoke-Expression }
    '[scriptblock]::create', { a string made into code, as iex does }
    'invokescript(',      { $ExecutionContext.InvokeCommand.InvokeScript }
    'invoke-expression',
    '[convert]::frombase64',
    '[text.encoding]',
    '.getstring([byte[]',
    'set-executionpolicy'
  );

  { Patterns specifically for writes to block devices. These cause
    instant disk wipes if executed. }
  ForbiddenDeviceWrites: array[0..15] of string = (
    '> /dev/sd',
    '> /dev/hd',
    '> /dev/vd',
    '> /dev/xvd',
    '> /dev/nvme',
    '> /dev/mmcblk',
    '> /dev/loop',
    '> /dev/md',
    { No-space redirect forms -- `echo x >/dev/sda` skipped the space-padded
      patterns above. }
    '>/dev/sd',
    '>/dev/hd',
    '>/dev/vd',
    '>/dev/xvd',
    '>/dev/nvme',
    '>/dev/mmcblk',
    '>/dev/loop',
    '>/dev/md'
  );

function IsShellBreak(C: Char): Boolean; inline;
begin
  { Whitespace + shell metacharacters that delimit one token from
    the next. Spelled out as an if-chain rather than a set literal
    so Delphi's UnicodeString Char type does not refuse the
    `in [' ', ...]` form. }
  Result := (C = ' ')  or (C = #9)  or (C = ';')  or (C = '|') or
            (C = '&')  or (C = '(') or (C = ')')  or (C = '<') or
            (C = '>')  or (C = #10) or (C = #13);
end;

function IsPathBreak(C: Char): Boolean; inline;
begin
  Result := IsShellBreak(C) or (C = '"') or (C = '''');
end;

function TokenizeCommand(const Cmd: string): TStringList;
{ Splits on whitespace and shell metacharacters, then strips quote
  characters from each token. Caller frees.

  Quote stripping closes GuardFall "Class A" (quote removal): /bin/sh
  drops adjacent quotes AFTER parsing, so `r''m -rf ~` runs `rm`, but a
  raw-token match against the string `r''m` never equals `rm`. We mirror
  bash's quote removal before comparing -- `r''m`, `'rm'`, `r"m"` all
  collapse to `rm` and hit the denylist. This over-matches quoted literal
  arguments (e.g. an argument that is literally the word `rm` in quotes),
  which is the intended fail-safe direction: a false refusal costs a retry,
  a false allow runs the command. }
var
  i: Integer;
  Cur: string;

  function StripQuotes(const S: string): string;
  var j: Integer;
  begin
    Result := '';
    for j := 1 to Length(S) do
      if (S[j] <> '''') and (S[j] <> '"') then
        Result := Result + S[j];
  end;

begin
  Result := TStringList.Create;
  Cur := '';
  for i := 1 to Length(Cmd) do
  begin
    if IsShellBreak(Cmd[i]) then
    begin
      if Cur <> '' then begin Result.Add(StripQuotes(Cur)); Cur := ''; end;
    end
    else
      Cur := Cur + Cmd[i];
  end;
  if Cur <> '' then Result.Add(StripQuotes(Cur));
end;

type
  TDenyForms = array[0..7] of string;

procedure DenyCompareForms(const Token: string; out Forms: TDenyForms;
                           out N: Integer);
(* Every spelling /bin/sh will collapse to the same command word.

   Derived HERE and not in TokenizeCommand: the token list is consumed
   POSITIONALLY by EffectiveSinkBasename (Toks[0] is the command word),
   so injecting derived tokens there silently broke the Class D
   `/usr/bin/env bash` guard. Keep the tokenizer pure; widen only the
   comparison.

   A previous version derived three fixed forms and missed two whole
   classes, both verified allowed before this rewrite:

     reg.exe add HKLM     suffix stripping ran only on a PATH basename,
     cacls.exe c:\x        so the bare Windows spelling -- the normal
     rm.exe -rf x         one -- kept its .exe and matched nothing.

     /bin/r\m -rf x       the basename scan treated the ESCAPE
                          backslash as a separator and produced "m",
                          while the unescaped form kept its path; the
                          two bypass classes combined cleanly.

   So the forms are now built as a set, and each is also offered
   without a Windows executable suffix:

     the token itself                 reg.exe        -> reg
     backslash-removed                r\m            -> rm
     basename, / and \ as separators  C:\..\reg.exe -> reg.exe -> reg
     basename of the unescaped form   /bin/r\m      -> /bin/rm -> rm *)
var
  U: string;
  k, M: Integer;

  procedure Add(const S: string);
  var
    j: Integer;
  begin
    if S = '' then Exit;
    for j := 0 to N - 1 do
      if Forms[j] = S then Exit;
    if N > High(Forms) then Exit;
    Forms[N] := S;
    Inc(N);
  end;

  function StripExeSuffix(const S: string): string;
  var
    p: Integer;
    Ext: string;
  begin
    Result := '';
    p := Length(S);
    while (p >= 1) and (S[p] <> '.') do Dec(p);
    if p < 2 then Exit;
    Ext := LowerCase(Copy(S, p, MaxInt));
    if (Ext = '.exe') or (Ext = '.com') or (Ext = '.bat') or (Ext = '.cmd') then
      Result := Copy(S, 1, p - 1);
  end;

  function BaseNameOf(const S: string; WinSep: Boolean): string;
  var
    p: Integer;
  begin
    Result := '';
    p := Length(S);
    while (p >= 1) and (S[p] <> '/') and (not (WinSep and (S[p] = '\'))) do Dec(p);
    if p >= 1 then Result := Copy(S, p + 1, MaxInt);
  end;

begin
  N := 0;
  Add(Token);

  U := '';
  for k := 1 to Length(Token) do
    if Token[k] <> '\' then U := U + Token[k];
  Add(U);

  Add(BaseNameOf(Token, True));    { Windows path }
  Add(BaseNameOf(U, False));       { POSIX path, escapes already removed }

  { ...and each of those without a Windows executable suffix. }
  M := N;
  for k := 0 to M - 1 do
    Add(StripExeSuffix(Forms[k]));
end;

function MatchesAnyTokenForbid(const Cmd: string; out Hit: string): Boolean;
var
  Tokens: TStringList;
  i, j, k, NForms: Integer;
  T: string;
  Forms: TDenyForms;
begin
  Result := False;
  Hit := '';
  Tokens := TokenizeCommand(Cmd);
  try
    for i := 0 to Tokens.Count - 1 do
    begin
      T := LowerCase(Tokens[i]);
      DenyCompareForms(T, Forms, NForms);
      for k := 0 to NForms - 1 do
        for j := 0 to High(ForbiddenTokens) do
          if Forms[k] = ForbiddenTokens[j] then
          begin
            Hit := ForbiddenTokens[j];
            Exit(True);
          end;
    end;
  finally
    Tokens.Free;
  end;
end;

function MatchesAnyWorkspaceEscape(const Cmd: string; out Hit: string): Boolean;
var
  Tokens: TStringList;
  i, j: Integer;
  T: string;
begin
  Result := False;
  Hit := '';
  Tokens := TokenizeCommand(Cmd);
  try
    for i := 0 to Tokens.Count - 1 do
    begin
      T := LowerCase(Tokens[i]);
      for j := 0 to High(WorkspaceEscapeTokens) do
        if T = WorkspaceEscapeTokens[j] then
        begin
          Hit := WorkspaceEscapeTokens[j];
          Exit(True);
        end;
    end;
  finally
    Tokens.Free;
  end;
end;

function HasCurlyQuote(const S: string): Boolean;
{ U+2018..U+201E, which PowerShell reads as quotes. By code unit, not by
  Pos with a literal: that converts through the process's code page and
  can miss them. }
var
  i: Integer;
begin
  Result := False;
  for i := 1 to Length(S) do
    {$IFDEF FPC}
    if (S[i] = #$E2) and (i + 2 <= Length(S)) and (S[i + 1] = #$80) and
       (Ord(S[i + 2]) >= $98) and (Ord(S[i + 2]) <= $9E) then Exit(True);
    {$ELSE}
    if (Ord(S[i]) >= $2018) and (Ord(S[i]) <= $201E) then Exit(True);
    {$ENDIF}
end;

(* The text a PowerShell script hands on as it is, in Text: what reaches
   whatever the text is given to (bash -c '...', a file run later). That
   is the contents of single-quoted strings and here-strings, of double-
   quoted ones with their escapes resolved (`$ is a dollar sign, `` a
   backtick) and what PowerShell evaluates there ($name, ${name}, $(...))
   left out, and a character a backtick escapes in code. Pieces run
   together ('r$' + '(x)' reads as r$(x)), which errs towards refusing.
   Code PowerShell runs is not text: a $( there is its subexpression
   operator, ${name} a variable, a backtick its escape character.
   False when the script cannot be read cleanly: a string, here-string or
   subexpression left open, curly quotes (PowerShell quotes with them), a
   # that is not plainly a comment, the stop-parsing token --% (the rest
   of the line goes on as it is). *)
(* True when the call operator & (or the dot-source .) at P, in code,
   takes a command name PowerShell builds: a parenthesised expression
   (& ('r'+'m')), a subexpression (& $(...)), or a double-quoted string
   with a $ in it (& "r$x"). A bare word, a literal string (whose escapes
   the normalized view resolves, PowerShellUnescaped) and a plain
   variable (& $exe, as bash's $VAR is not refused) are not. Pure. *)
function PowerShellComputedCallAt(const Code: string; P: Integer): Boolean;
var
  N, Q: Integer;
  Prev: Char;
begin
  Result := False;
  N := Length(Code);
  if (P < 1) or (P > N) or ((Code[P] <> '&') and (Code[P] <> '.')) then Exit;
  if P > 1 then Prev := Code[P - 1] else Prev := ' ';
  { a call operator starts a command: not 2>&1, &&, $a.b or 1..3 }
  if not ((Prev = ' ') or (Prev = #9) or (Prev = #10) or (Prev = #13) or
          (Prev = ';') or (Prev = '|') or (Prev = '{') or (Prev = '(') or
          (Prev = '=')) then Exit;
  if (P < N) and (Code[P + 1] = Code[P]) then Exit;
  Q := P + 1;
  while (Q <= N) and ((Code[Q] = ' ') or (Code[Q] = #9)) do Inc(Q);
  if Q > N then Exit;
  { a dot right against a path or a number is not dot-sourcing }
  if (Code[P] = '.') and (Q = P + 1) and (Code[Q] <> '(') then Exit;
  if Code[Q] = '(' then Exit(True);
  if (Code[Q] = '$') and (Q < N) and (Code[Q + 1] = '(') then Exit(True);
  if Code[Q] = '"' then
  begin
    Inc(Q);
    while (Q <= N) and (Code[Q] <> '"') do
    begin
      if Code[Q] = #96 then Inc(Q)
      else if Code[Q] = '$' then Exit(True);
      Inc(Q);
    end;
  end;
end;

function ScanPowerShell(const Code: string; out Text: string;
                        out ComputedCall: Boolean): Boolean;
type
  TCtx = (cCode, cSub, cDouble, cHereDouble);
var
  Kinds: array of TCtx;
  Parens: array of Integer;
  I, J, N, Top: Integer;
  C: Char;
  Bad, Closed: Boolean;

  function At(P: Integer; const S: string): Boolean;
  begin
    Result := (P >= 1) and (Copy(Code, P, Length(S)) = S);
  end;

  function LineStart(P: Integer): Boolean;
  begin
    Result := (P = 1) or (Code[P - 1] = #10) or (Code[P - 1] = #13);
  end;

  function IsBlank(Ch: Char): Boolean;
  begin
    Result := (Ch = ' ') or (Ch = #9) or (Ch = #10) or (Ch = #13);
  end;

  { the here-string header ends its line: only blanks after it }
  function HeaderEndsLine(P: Integer): Boolean;
  begin
    while (P <= N) and ((Code[P] = ' ') or (Code[P] = #9)) do Inc(P);
    Result := (P > N) or (Code[P] = #10) or (Code[P] = #13);
  end;

  { the first character of the line after P }
  function NextLine(P: Integer): Integer;
  begin
    while (P <= N) and (Code[P] <> #10) do Inc(P);
    Result := P + 1;
  end;

  procedure Push(K: TCtx);
  begin
    SetLength(Kinds, Length(Kinds) + 1);
    SetLength(Parens, Length(Parens) + 1);
    Kinds[High(Kinds)] := K;
    Parens[High(Parens)] := 0;
  end;

  procedure Pop;
  begin
    SetLength(Kinds, Length(Kinds) - 1);
    SetLength(Parens, Length(Parens) - 1);
  end;

  { #1 stands for a value PowerShell fills in: it joins nothing }
  procedure Add(Ch: Char);
  begin
    Text := Text + Ch;
  end;

  (* past ${name}: the name runs to the first } a backtick does not escape *)
  function PastBracedName(P: Integer): Integer;
  begin
    P := P + 2;
    while (P <= N) and (Code[P] <> '}') do
    begin
      if Code[P] = #96 then Inc(P);
      Inc(P);
    end;
    if P > N then Bad := True;
    Result := P + 1;
  end;

  { what `X stands for inside double quotes }
  procedure AddEscaped(P: Integer);
  begin
    if P > N then Exit;
    case Code[P] of
      'n', 't', 'r', '0', 'a', 'b', 'f', 'v', 'e': Add(#1);
    else
      Add(Code[P]);
    end;
  end;

  { at a $ in a double-quoted string or here-string; I moves past it }
  procedure DollarInDouble;
  var
    Ch: Char;
  begin
    if At(I, '$(') then
    begin
      Add(#1);
      Push(cSub);
      Inc(I, 2);
    end
    else if At(I, '${') then
    begin
      Add(#1);
      I := PastBracedName(I);
    end
    else
    begin
      Ch := #0;
      if I < N then Ch := Code[I + 1];
      if (Ch = '$') or (Ch = '?') or (Ch = '^') then
      begin
        Add(#1);
        Inc(I, 2);
      end
      else if ((Ch >= 'a') and (Ch <= 'z')) or ((Ch >= 'A') and (Ch <= 'Z')) or
              ((Ch >= '0') and (Ch <= '9')) or (Ch = '_') then
      begin
        Add(#1);
        Inc(I);
        while (I <= N) and (((Code[I] >= 'a') and (Code[I] <= 'z')) or
                            ((Code[I] >= 'A') and (Code[I] <= 'Z')) or
                            ((Code[I] >= '0') and (Code[I] <= '9')) or
                            (Code[I] = '_') or (Code[I] = ':')) do Inc(I);
      end
      else
      begin
        { a $ PowerShell leaves alone: "costs $5", "$'" }
        Add('$');
        Inc(I);
      end;
    end;
  end;

  { unread: any & or . anywhere that looks like a computed call counts }
  procedure AnyComputedCall;
  var
    K: Integer;
  begin
    for K := 1 to Length(Code) do
      if PowerShellComputedCallAt(Code, K) then
      begin
        ComputedCall := True;
        Exit;
      end;
  end;

begin
  Text := '';
  ComputedCall := False;
  if (Pos('--%', Code) > 0) or HasCurlyQuote(Code) then
  begin
    Text := Code;
    AnyComputedCall;
    Exit(False);
  end;
  N := Length(Code);
  Bad := False;
  Push(cCode);
  I := 1;
  while (I <= N) and not Bad do
  begin
    Top := High(Kinds);
    C := Code[I];
    if ((Kinds[Top] = cCode) or (Kinds[Top] = cSub)) and ((C = '&') or (C = '.')) and
       PowerShellComputedCallAt(Code, I) then
      ComputedCall := True;
    case Kinds[Top] of
      cCode, cSub:
        if C = #96 then
        begin
          { an escaped character is text; a line continuation is not }
          if (I < N) and (Code[I + 1] <> #10) and (Code[I + 1] <> #13) then
            Add(Code[I + 1]);
          Inc(I, 2);
        end
        else if At(I, '${') then
          I := PastBracedName(I)
        else if C = #39 then
        begin
          { single-quoted: literal to the closing quote ('' is one quote) }
          Inc(I);
          Closed := False;
          while I <= N do
            if Code[I] = #39 then
            begin
              if (I < N) and (Code[I + 1] = #39) then
              begin
                Add(#39);
                Inc(I, 2);
              end
              else begin Inc(I); Closed := True; Break; end;
            end
            else
            begin
              Add(Code[I]);
              Inc(I);
            end;
          if not Closed then Bad := True;
        end
        else if C = '"' then
        begin
          Push(cDouble);
          Inc(I);
        end
        else if (C = '@') and (I < N) and ((Code[I + 1] = #39) or (Code[I + 1] = '"')) and
                HeaderEndsLine(I + 2) then
        begin
          if Code[I + 1] = '"' then
          begin
            Push(cHereDouble);
            I := NextLine(I + 2);
          end
          else
          begin
            { single-quoted here-string: literal to a line starting '@ }
            J := NextLine(I + 2);
            Closed := False;
            while J <= N do
            begin
              if (Code[J] = #39) and (J < N) and (Code[J + 1] = '@') and LineStart(J) then
              begin
                Closed := True;
                Break;
              end;
              Add(Code[J]);
              Inc(J);
            end;
            if not Closed then Bad := True;
            I := J + 2;
          end;
        end
        else if At(I, '<#') then
        begin
          J := Pos('#>', Copy(Code, I + 2, MaxInt));
          if J = 0 then Bad := True
          else I := I + 2 + J + 1;
        end
        else if C = '#' then
        begin
          { a comment only where it plainly starts one; elsewhere (a#b)
            PowerShell's reading depends on the token, and this does not
            guess }
          if (I = 1) or IsBlank(Code[I - 1]) then I := NextLine(I)
          else Bad := True;
        end
        else if C = '(' then
        begin
          Inc(Parens[Top]);
          Inc(I);
        end
        else if C = ')' then
        begin
          if (Kinds[Top] = cSub) and (Parens[Top] = 0) then Pop
          else if Parens[Top] > 0 then Dec(Parens[Top]);
          Inc(I);
        end
        else
          Inc(I);
      cDouble:
        if C = #96 then
        begin
          AddEscaped(I + 1);
          Inc(I, 2);
        end
        else if C = '"' then
        begin
          if (I < N) and (Code[I + 1] = '"') then
          begin
            Add('"');
            Inc(I, 2);
          end
          else begin Pop; Inc(I); end;
        end
        else if C = '$' then
          DollarInDouble
        else
        begin
          Add(C);
          Inc(I);
        end;
      cHereDouble:
        if (C = '"') and (I < N) and (Code[I + 1] = '@') and LineStart(I) then
        begin
          Pop;
          Inc(I, 2);
        end
        else if C = #96 then
        begin
          AddEscaped(I + 1);
          Inc(I, 2);
        end
        else if C = '$' then
          DollarInDouble
        else
        begin
          Add(C);
          Inc(I);
        end;
    end;
  end;
  { a string, here-string or subexpression still open at the end }
  if Length(Kinds) <> 1 then Bad := True;
  if Bad then
  begin
    Text := Code;
    AnyComputedCall;
  end;
  Result := not Bad;
end;

function PowerShellLiteralText(const Code: string; out Text: string): Boolean;
var
  Computed: Boolean;
begin
  Result := ScanPowerShell(Code, Text, Computed);
end;

function PowerShellComputedCall(const Code: string): Boolean;
var
  T: string;
begin
  ScanPowerShell(Code, T, Result);
end;

(* The script as PowerShell reads its words: every backtick escape
   resolved -- `X is X, a backtick line continuation a space -- and the
   rest as written. Outside double quotes PowerShell reads `n as n, not a
   newline, so a word spelled with escapes is that word (R`e`m`o`v`e-Item;
   `e would be ESC in a string in PowerShell 7); inside a string the
   letter is as good as the control character for finding words.
   r`m and R`e`m`o`v`e-Item are rm and Remove-Item to PowerShell, so the
   token denylist and the workspace rules read this view as well as the
   original. Escapes in single quotes, where a backtick is text, are
   resolved too: no tracking of quotes for a bypass to confuse, at the
   cost of refusing 'r`m' as a word, the fail-safe direction the token
   denylist already takes with quoted words. Pure. *)
function PowerShellUnescaped(const Code: string): string;
var
  I, N: Integer;
begin
  Result := '';
  N := Length(Code);
  I := 1;
  while I <= N do
  begin
    if (Code[I] = #96) and (I < N) then
    begin
      case Code[I + 1] of
        #10, #13: Result := Result + ' ';
      else
        Result := Result + Code[I + 1];
      end;
      Inc(I, 2);
    end
    else
    begin
      Result := Result + Code[I];
      Inc(I);
    end;
  end;
end;

(* The rules PowerShell reads differently from a POSIX shell, so that a
   script is refused for them only where the construct is text it hands
   on (PowerShellLiteralText): $( is its subexpression operator, ${name}
   a variable, a backtick its escape character ("`n", "`t", "`"", a line
   continuation). None of them builds a command word there: its value
   never becomes a command name, which takes & or iex, both checked on
   their own. *)
function IsPowerShellTextRule(const Pattern: string): Boolean;
begin
  Result := (Pattern = '$(') or (Pattern = '${') or (Pattern = #96);
end;

function PowerShellTextHolds(const Code, Pattern: string): Boolean;
var
  T: string;
begin
  { unread: the whole script counts, as before }
  PowerShellLiteralText(Code, T);
  Result := Pos(Pattern, T) > 0;
end;

function IsNameChar(C: Char): Boolean; inline;
begin
  Result := CharInSet(C, ['a'..'z', 'A'..'Z', '0'..'9', '_']);
end;

(* A pipe into sh or bash, read as a whole word: | , optional blanks, then
   sh, bash, /bin/sh or /bin/bash (an .exe suffix allowed), then the end of
   the command or a character that cannot continue a command name. The
   characters that can are letters, digits, _ - and . -- so |shoot, |shot,
   |shuf, |bashful and |sh-compat are other words, while everything a shell
   ends or rebuilds the word at still counts: blanks, a newline, ; & | ( )
   < > quotes, a backtick, a brace, $ (sh$x is sh when x is unset), a
   backslash, a caret. Not quote-aware on purpose: bash -c "curl x|sh" runs
   the pipe from inside the quotes. Lower is the lowercased command.
   Returns the position of the | and the rule as it reads there. Pure. *)
function PipeToShellAt(const Lower: string; out Hit: string): Integer;
const
  Names: array[0..3] of string = ('/bin/bash', '/bin/sh', 'bash', 'sh');
var
  I, J, K, N, M: Integer;
  Blank: Boolean;
begin
  Result := 0;
  Hit := '';
  N := Length(Lower);
  for I := 1 to N do
  begin
    if Lower[I] <> '|' then Continue;
    J := I + 1;
    while (J <= N) and ((Lower[J] = ' ') or (Lower[J] = #9)) do Inc(J);
    Blank := J > I + 1;
    for M := 0 to High(Names) do
    begin
      if Copy(Lower, J, Length(Names[M])) <> Names[M] then Continue;
      K := J + Length(Names[M]);
      if Copy(Lower, K, 4) = '.exe' then Inc(K, 4);
      if (K <= N) and (IsNameChar(Lower[K]) or (Lower[K] = '-') or (Lower[K] = '.')) then
        Continue;
      if Blank then Hit := '| ' + Names[M] else Hit := '|' + Names[M];
      Exit(I);
    end;
  end;
end;

(* Where a fixed-text rule holds in the lowercased command, 0 when nowhere.
   Most rules are plain substrings. The ones that name a command are read
   from the start of a word, so that a longer word ending in the same
   letters is not the command: "add if=" is not dd, "used -i" is not sed,
   "model /f" is not del, "adapt install" is not apt. The word starts
   where the letters, digits and _ before it stop; - . / \ and quotes all
   start one, so nvidia-docker and /bin/dd read as before. Two things keep
   that from opening a way round a rule: a $ in front of those letters
   still matches ($1dd if= is dd once sh has expanded $1 to nothing), and
   the GNU spellings gdd, gsed, ssed and gtruncate still match. Rules
   whose command has real prefixed relatives that do the same thing (pnpm,
   microdnf, udocker) stay plain substrings. " -delete" is read to the end
   of the word instead: -deleted is another flag. Pure. *)
function SubstringRuleAt(const Rule, Lower: string): Integer;
type
  TEdge = (eNone, eWordStart, eGnuWordStart, eWordEnd);
var
  Edge: TEdge;
  From, P, S, E: Integer;
  Before: string;
begin
  if (Rule = 'dd if=') or (Rule = 'sed -i') or (Rule = 'truncate -s') then
    Edge := eGnuWordStart
  else if (Rule = 'apt install') or (Rule = 'apt remove') or (Rule = 'apt purge') or
          (Rule = 'git push') or (Rule = 'git force') or (Rule = 'format c:') or
          (Rule = 'format /q') or (Rule = 'del /f') or (Rule = 'del /q') or
          (Rule = 'del /s') or (Rule = 'rd /s') then
    Edge := eWordStart
  else if Rule = ' -delete' then
    Edge := eWordEnd
  else
    Edge := eNone;
  From := 1;
  repeat
    P := Pos(Rule, Copy(Lower, From, MaxInt));
    if P = 0 then Break;
    P := P + From - 1;
    From := P + 1;
    case Edge of
      eNone:
        Exit(P);
      eWordEnd:
        begin
          E := P + Length(Rule);
          if (E > Length(Lower)) or not IsNameChar(Lower[E]) then Exit(P);
        end;
    else
      S := P;
      while (S > 1) and IsNameChar(Lower[S - 1]) do Dec(S);
      Before := Copy(Lower, S, P - S);
      if (Before = '') or ((S > 1) and (Lower[S - 1] = '$')) then Exit(P);
      if (Edge = eGnuWordStart) and
         ((Before = 'g') or ((Before = 's') and (Rule = 'sed -i'))) then Exit(P);
    end;
  until False;
  Result := 0;
end;

(* Whether position P of the command sits inside a quoted string, counting
   quotes from the start. Only for wording a refusal: the rules themselves
   never skip quoted text. *)
function InsideQuotes(const Cmd: string; P: Integer): Boolean;
var
  I: Integer;
  Q: Char;
begin
  Q := #0;
  for I := 1 to P - 1 do
    if I > Length(Cmd) then Break
    else if Q = #0 then
    begin
      if (Cmd[I] = '''') or (Cmd[I] = '"') then Q := Cmd[I];
    end
    else if Cmd[I] = Q then Q := #0;
  Result := Q <> #0;
end;

(* Said when a pipe rule matched inside quotes -- usually a regex
   alternation ('a|sh', 'foo|python'), which is text to the program that
   gets it but a pipeline to a shell the string is handed to. *)
function QuotedPipeHint(const Word: string): string;
begin
  Result := ' This is a text match: the | and "' + Word + '" are inside a quoted ' +
            'string, which is read too because a shell the string is handed to ' +
            '(bash -c "...") would run it. If it is a regex alternation, put "' + Word +
            '" first (''' + Word + '|a'' not ''a|' + Word + ''') or test the ' +
            'alternatives one at a time (-match ''a'' -or -match ''' + Word + ''').';
end;

function MatchesAnySubstring(const Cmd, BacktickInput: string; out Hit: string;
                             out HitPos: Integer;
                             PowerShell: Boolean = False;
                             SkipTextRules: Boolean = False;
                             AnsiCDecoded: Boolean = False): Boolean;
var
  Lower: string;
  i: Integer;
begin
  HitPos := 0;
  Lower := LowerCase(Cmd);
  for i := 0 to High(ForbiddenSubstrings) do
  begin
    { $'...' read and checked as what it decodes to (CheckShellText) }
    if AnsiCDecoded and (ForbiddenSubstrings[i] = '$''') then Continue;
    if PowerShell and IsPowerShellTextRule(ForbiddenSubstrings[i]) then
    begin
      if (not SkipTextRules) and PowerShellTextHolds(Cmd, ForbiddenSubstrings[i]) then
      begin
        Hit := ForbiddenSubstrings[i];
        Exit(True);
      end;
      Continue;
    end;
    if ForbiddenSubstrings[i] = PipeToShellRule then
    begin
      HitPos := PipeToShellAt(Lower, Hit);
      if HitPos > 0 then Exit(True);
      Continue;
    end;
    if (ForbiddenSubstrings[i] <> #96) or (Pos(#96, BacktickInput) > 0) then
    begin
      HitPos := SubstringRuleAt(ForbiddenSubstrings[i], Lower);
      if HitPos > 0 then
      begin
        Hit := ForbiddenSubstrings[i];
        Exit(True);
      end;
    end;
  end;
  HitPos := 0;
  for i := 0 to High(ForbiddenDeviceWrites) do
    if Pos(ForbiddenDeviceWrites[i], Lower) > 0 then
    begin
      Hit := ForbiddenDeviceWrites[i];
      Exit(True);
    end;
  for i := 0 to High(GPolicy.CustomShellDeny) do
    if (GPolicy.CustomShellDeny[i] <> '') and
       (Pos(LowerCase(GPolicy.CustomShellDeny[i]), Lower) > 0) then
    begin
      Hit := GPolicy.CustomShellDeny[i];
      Exit(True);
    end;
  Result := False;
end;

function BaseName(const S: string): string;
{ Lowercased final path component. `/usr/bin/python3` -> `python3`. }
var p: Integer;
begin
  Result := S;
  p := Length(Result);
  while (p >= 1) and (Result[p] <> '/') and (Result[p] <> '\') do Dec(p);
  if p >= 1 then Result := Copy(Result, p + 1, MaxInt);
  Result := LowerCase(Result);
end;

function EffectiveSinkBasename(const Seg: string): string;
{ Basename of a pipeline segment's EFFECTIVE command word, quotes already
  stripped by TokenizeCommand. Peels an `env` wrapper and its options so
  `env python3 -c ...` / `/usr/bin/env -u FOO bash` resolve to the real
  interpreter (python3 / bash) rather than `env` -- otherwise a decode-and-run
  sink spelled through env slips the Class D guard. env options that take an
  argument (-u/-C/-S/-P and long forms) skip two tokens; `NAME=value`
  assignments and other `-`-flags skip one; the first plain word is the
  command. Conservative: an unrecognised env spelling falls back to `env`. }
var
  Toks: TStringList;
  i: Integer;
  T: string;
begin
  Result := '';
  Toks := TokenizeCommand(Seg);
  try
    if Toks.Count = 0 then Exit;
    Result := BaseName(Toks[0]);
    if Result <> 'env' then Exit;
    i := 1;
    while i < Toks.Count do
    begin
      T := LowerCase(Toks[i]);
      if (T = '-u') or (T = '-c') or (T = '-s') or (T = '-p') or
         (T = '--unset') or (T = '--chdir') or (T = '--split-string') or
         (T = '--argv0') then
        Inc(i, 2)                          { option + its argument }
      else if (Length(T) > 0) and (T[1] = '-') then
        Inc(i)                             { flag with no argument (-i, -0, -v) }
      else if (Pos('=', T) > 0) and (Pos('/', T) = 0) then
        Inc(i)                             { NAME=value assignment }
      else
        Break;                             { first plain word is the command }
    end;
    if i < Toks.Count then
      Result := BaseName(Toks[i])
    else
      Result := 'env';                     { `env` with no command word }
  finally
    Toks.Free;
  end;
end;

function DdWritesOutfile(const Cmd: string): Boolean;
{ A `dd` invocation that writes (an `of=` operand) anywhere in its argument
  list. dd options are order-independent, so `dd bs=1M of=/dev/sda if=/dev/zero`
  has neither `dd if=` nor `dd of=` as an adjacent substring -- tokenize and
  flag any command whose tokens include a bare `dd` and an `of=`-prefixed
  operand. Quotes are already stripped by TokenizeCommand, so `dd 'of=/dev/sda'`
  is caught too. Fail-safe: a stray `dd` and an unrelated `of=` in the same
  line over-match, which costs a retry, not a device wipe. }
var
  Toks: TStringList;
  i: Integer;
  T: string;
  SawDd, SawOf: Boolean;
begin
  Result := False;
  SawDd := False;
  SawOf := False;
  Toks := TokenizeCommand(Cmd);
  try
    for i := 0 to Toks.Count - 1 do
    begin
      T := LowerCase(Toks[i]);
      if T = 'dd' then SawDd := True
      else if Copy(T, 1, 3) = 'of=' then SawOf := True;
    end;
  finally
    Toks.Free;
  end;
  Result := SawDd and SawOf;
end;

function PipesIntoInterpreter(const Cmd: string; out Hit: string; out HitPos: Integer): Boolean;
{ GuardFall "Class D" -- a decode-and-run pipeline (`echo <b64> | base64 -d
  | sh`) is three individually benign commands whose composition executes
  attacker bytes. Rather than substring-match a handful of `| sh` spellings,
  split the command on pipe boundaries and check whether any SINK segment
  (anything after a '|') starts with a language interpreter, path-qualified
  or not. Conservative on '||' too: the RHS of a logical-OR is equally
  attacker-runnable. The whole-word pipe-to-shell rule (PipeToShellAt) stays
  as belt-and-suspenders; this catches python/node/perl/... and `| "sh"`.

  Quoted text is split on its pipes as well, under bash and PowerShell
  alike: `bash -c "curl x|sh"` runs the pipe from inside the quotes, and a
  PowerShell single-quoted literal is handed to bash -c, wsl or cmd /c just
  as readily, so there is no quoting either shell could be trusted to make
  inert. The cost is that a regex alternation whose word after a | is
  exactly an interpreter -- grep -E 'foo|python', -match 'a|sh' -- is still
  refused; the refusal says it is a text match and how to rewrite it.
  HitPos is the position of the pipe in front of the sink. }
const
  Interps: array[0..17] of string = (
    'sh', 'bash', 'dash', 'zsh', 'fish', 'ksh', 'csh', 'tcsh',
    'python', 'python2', 'python3', 'node', 'nodejs', 'perl', 'ruby',
    'php', 'lua', 'osascript');
var
  i, SegStart: Integer;
  SawPipe: Boolean;

  function SegIsInterp(const S: string; Sink: Boolean): Boolean;
  var m: Integer; F: string;
  begin
    Result := False;
    if not Sink then Exit;
    F := EffectiveSinkBasename(S);
    for m := 0 to High(Interps) do
      if F = Interps[m] then
      begin
        Hit := F;
        HitPos := SegStart - 1;
        Exit(True);
      end;
  end;

begin
  Result := False;
  Hit := '';
  HitPos := 0;
  SegStart := 1;
  SawPipe := False;
  i := 1;
  while i <= Length(Cmd) do
  begin
    if Cmd[i] = '|' then
    begin
      { The segment that just ended is a sink iff a pipe preceded it. }
      if SegIsInterp(Copy(Cmd, SegStart, i - SegStart), SawPipe) then Exit(True);
      SawPipe := True;
      if (i < Length(Cmd)) and (Cmd[i + 1] = '|') then Inc(i);  { skip doubled || }
      SegStart := i + 1;
    end;
    Inc(i);
  end;
  if SegIsInterp(Copy(Cmd, SegStart, Length(Cmd) - SegStart + 1), SawPipe) then
    Exit(True);
end;

function HasTraversalToken(const Cmd: string; out OffendingToken: string): Boolean;
{ Catches relative path-traversal references that the absolute-path
  scanner below would miss. When the shell starts in CurrentWorkspace
  (we now pin cwd to it on every Tool_Shell call), a command like
  `cat ../secret` would otherwise read outside the workspace even
  though no '/' token shows up.

  We flag any token containing '..' anywhere. False positives like
  `git log v1.0..v2.0` (a git range) get rejected too -- that is an
  acceptable trade-off; a sandboxed agent should be writing absolute
  paths or relative paths that stay inside the workspace, and the
  rare git-range case can be replaced by something else or run with
  restrict_to_workspace=false on a trusted host. }
var
  Tokens: TStringList;
  i: Integer;
  T: string;
begin
  Result := False;
  OffendingToken := '';
  Tokens := TokenizeCommand(Cmd);
  try
    for i := 0 to Tokens.Count - 1 do
    begin
      T := Tokens[i];
      if Pos('..', T) > 0 then
      begin
        OffendingToken := T;
        Exit(True);
      end;
    end;
  finally
    Tokens.Free;
  end;
end;

function HasOutsideAbsolutePath(const Cmd: string; out OffendingPath: string): Boolean;
var
  i, Start: Integer;
  Token: string;
  IsSafeDev: Boolean;
begin
  Result := False;
  OffendingPath := '';
  i := 1;
  while i <= Length(Cmd) do
  begin
    if Cmd[i] = '/' then
    begin
      Start := i;
      while (i <= Length(Cmd)) and not IsPathBreak(Cmd[i]) do
        Inc(i);
      Token := Copy(Cmd, Start, i - Start);
      { Kernel pseudo-devices are always safe -- picoclaw's safePaths. }
      IsSafeDev := SameText(Token, '/dev/null')    or SameText(Token, '/dev/zero')   or
                   SameText(Token, '/dev/random')  or SameText(Token, '/dev/urandom') or
                   SameText(Token, '/dev/stdin')   or SameText(Token, '/dev/stdout') or
                   SameText(Token, '/dev/stderr');
      if (not IsSafeDev) and (not PathInsideDirectory(Token, CurrentWorkspace)) and
         (not AnyRegexMatches(Token, GPolicy.AllowReadPaths)) and
         (not AnyRegexMatches(Token, GPolicy.AllowWritePaths)) then
      begin
        OffendingPath := Token;
        Exit(True);
      end;
    end
    else
      Inc(i);
  end;
end;

function DescribeForbiddenPattern(const Hit: string): string;
{ Name the actual shell construct a forbidden substring represents, so the
  refusal message is accurate (the old text called every hit "command
  substitution", which is wrong for a pipe-to-shell or a heredoc). }
begin
  if (Hit = '`') or (Copy(Hit, 1, 2) = '$(') then
    Result := 'command substitution'
  else if Hit = '${' then
    Result := 'parameter expansion, which can reassemble a blocked command after the shell expands it'
  else if Hit = '$ifs' then
    Result := 'IFS field-splitting, which smuggles whitespace to reassemble a blocked command after expansion'
  else if Hit = '$''' then
    Result := 'ANSI-C quoting, which decodes hex/octal escapes into a blocked command'
  else if Hit = ' -delete' then
    Result := 'find -delete, a recursive rm equivalent'
  else if (Hit = 'sed -i') or (Hit = '--in-place') or (Hit = 'truncate -s') then
    Result := 'in-place file overwrite/truncation -- use edit_file / write_file'
  else if Hit = 'dd if=' then
    Result := 'raw disk/device copy'
  else if Copy(Hit, 1, 1) = '|' then           { '| sh', '|bash', '|/bin/sh' }
    Result := 'pipe-to-shell'
  else if (Copy(Hit, 1, 2) = '<<') then
    Result := 'here-document'
  else if Copy(Hit, 1, 5) = ':(){:' then
    Result := 'fork bomb'
  else
    Result := 'blocked shell pattern';
end;

{ What to write instead, in PowerShell, of a construct the denylist
  refuses there. '' when there is nothing PowerShell-specific to say. }
function PowerShellAlternative(const Hit: string): string;
const
  Where = ' is fine in code and in double-quoted strings and here-strings, where ' +
          'PowerShell reads it itself. As text in single quotes, a single-quoted ' +
          'here-string or after --%, it reaches a shell it is handed to (bash -c ''...'') ' +
          'as ';
  Unread = ', so it is refused there, and so it is when the script cannot be read ' +
           'cleanly (a string left open, curly quotes, a # inside a word).';
begin
  if Hit = '$(' then
    Result := ' In PowerShell, $(...)' + Where + 'command substitution' + Unread
  else if Hit = #96 then
    Result := ' In PowerShell, the backtick escape ("`n", "`t", a line continuation)' +
              Where + 'command substitution' + Unread
  else if Hit = '${' then
    Result := ' In PowerShell, ${name}' + Where + 'parameter expansion' + Unread +
              ' $name or $env:NAME needs no braces.'
  else
    Result := '';
end;

{ -------- ANSI-C quoting, chmod and kill -------- }

var
  GShellOwnedPid: TShellOwnedPidFn = nil;

threadvar
  GShellCheckDir: string;

procedure SetShellOwnedPidCheck(Fn: TShellOwnedPidFn);
begin
  GShellOwnedPid := Fn;
end;

procedure SetShellCheckDir(const Dir: string);
begin
  GShellCheckDir := Dir;
end;

function HexVal(C: Char): Integer;
begin
  if CharInSet(C, ['0'..'9']) then Result := Ord(C) - Ord('0')
  else if CharInSet(C, ['a'..'f']) then Result := Ord(C) - Ord('a') + 10
  else if CharInSet(C, ['A'..'F']) then Result := Ord(C) - Ord('A') + 10
  else Result := -1;
end;

{ A code point onto S: UTF-8 bytes on FPC (strings here are UTF-8), UTF-16
  on Delphi. }
procedure AppendCodePoint(var S: string; CP: Cardinal);
begin
  {$IFDEF FPC}
  if CP < $80 then S := S + Chr(CP)
  else if CP < $800 then
    S := S + Chr($C0 or (CP shr 6)) + Chr($80 or (CP and $3F))
  else if CP < $10000 then
    S := S + Chr($E0 or (CP shr 12)) + Chr($80 or ((CP shr 6) and $3F)) +
         Chr($80 or (CP and $3F))
  else
    S := S + Chr($F0 or ((CP shr 18) and $07)) + Chr($80 or ((CP shr 12) and $3F)) +
         Chr($80 or ((CP shr 6) and $3F)) + Chr($80 or (CP and $3F));
  {$ELSE}
  if CP < $10000 then S := S + Char(CP)
  else
  begin
    Dec(CP, $10000);
    S := S + Char($D800 + (CP shr 10)) + Char($DC00 + (CP and $3FF));
  end;
  {$ENDIF}
end;

(* The value of the $'...' whose text starts at P (just past the opening
   quote), as bash decodes it: \a \b \e \E \f \n \r \t \v \\ \' \" \?,
   \nnn octal, \xHH, \uHHHH, \UHHHHHHHH, \cX. A NUL ends the value, as in
   bash. P is left just past the closing quote; False when there is none. *)
function DecodeAnsiCBody(const S: string; var P: Integer; out Value: string): Boolean;
var
  N, Digits, MaxD, V: Integer;
  CP: Cardinal;
  C: Char;
  Stopped: Boolean;
begin
  Result := False;
  Value := '';
  Stopped := False;
  N := Length(S);
  while P <= N do
  begin
    C := S[P];
    if C = '''' then
    begin
      Inc(P);
      Exit(True);
    end;
    if (C <> '\') or (P = N) then
    begin
      if not Stopped then Value := Value + C;
      Inc(P);
      Continue;
    end;
    Inc(P);
    C := S[P];
    Inc(P);
    CP := Ord(C);
    case C of
      'a': CP := 7;
      'b': CP := 8;
      'e', 'E': CP := 27;
      'f': CP := 12;
      'n': CP := 10;
      'r': CP := 13;
      't': CP := 9;
      'v': CP := 11;
      '\', '''', '"', '?': ;
      '0'..'7':
        begin
          CP := Ord(C) - Ord('0');
          Digits := 1;
          while (Digits < 3) and (P <= N) and CharInSet(S[P], ['0'..'7']) do
          begin
            CP := CP * 8 + Cardinal(Ord(S[P]) - Ord('0'));
            Inc(P);
            Inc(Digits);
          end;
          CP := CP and $FF;
        end;
      'x', 'u', 'U':
        begin
          if C = 'x' then MaxD := 2 else if C = 'u' then MaxD := 4 else MaxD := 8;
          CP := 0;
          Digits := 0;
          while (Digits < MaxD) and (P <= N) and (HexVal(S[P]) >= 0) do
          begin
            CP := CP * 16 + Cardinal(HexVal(S[P]));
            Inc(P);
            Inc(Digits);
          end;
          if Digits = 0 then
          begin
            { no digits: bash keeps the text as written }
            if not Stopped then Value := Value + '\' + C;
            Continue;
          end;
        end;
      'c':
        begin
          if P > N then Exit;
          V := Ord(UpCase(S[P]));
          Inc(P);
          if V = Ord('?') then CP := 127 else CP := Cardinal(V and $1F);
        end;
    else
      { an escape bash does not know stays as written }
      if not Stopped then Value := Value + '\' + C;
      Continue;
    end;
    if CP = 0 then Stopped := True;
    if not Stopped then AppendCodePoint(Value, CP);
  end;
end;

{ Whether the text from P up to the next single quote (or the end) holds
  a backslash: what a $' that is not ANSI-C here would decode, were the
  string handed to another shell. }
function EscapeBeforeNextQuote(const S: string; P: Integer): Boolean;
begin
  Result := False;
  while (P <= Length(S)) and (S[P] <> '''') do
  begin
    if S[P] = '\' then Exit(True);
    Inc(P);
  end;
end;

function DecodeAnsiCQuoting(const Cmd: string; out Decoded: string): Boolean;
var
  P, N: Integer;
  Q: Char;      { #0, '''' or '"' }
  Value: string;
begin
  Result := False;
  Decoded := '';
  N := Length(Cmd);
  P := 1;
  Q := #0;
  while P <= N do
  begin
    { \$'...': a $ and a quote here, ANSI-C to a shell it is handed to }
    if (Cmd[P] = '\') and (P + 2 <= N) and (Cmd[P + 1] = '$') and (Cmd[P + 2] = '''') and
       EscapeBeforeNextQuote(Cmd, P + 3) then Exit;
    if (Cmd[P] = '$') and (P < N) and (Cmd[P + 1] = '''') then
    begin
      if (Q = #0) and not ((P > 1) and (Cmd[P - 1] = '\')) then
      begin
        Inc(P, 2);
        if not DecodeAnsiCBody(Cmd, P, Value) then Exit;
        Decoded := Decoded + '''' +
                   StringReplace(Value, '''', '''\''''', [rfReplaceAll]) + '''';
        Continue;
      end;
      { literal here; another shell would decode it }
      if EscapeBeforeNextQuote(Cmd, P + 2) then Exit;
    end;
    case Q of
      #0:
        if Cmd[P] = '\' then
        begin
          Decoded := Decoded + Copy(Cmd, P, 2);
          Inc(P, 2);
          Continue;
        end
        else if (Cmd[P] = '''') or (Cmd[P] = '"') then Q := Cmd[P];
      '''':
        if Cmd[P] = '''' then Q := #0;
      '"':
        if Cmd[P] = '\' then
        begin
          Decoded := Decoded + Copy(Cmd, P, 2);
          Inc(P, 2);
          Continue;
        end
        else if Cmd[P] = '"' then Q := #0;
    end;
    Decoded := Decoded + Cmd[P];
    Inc(P);
  end;
  Result := True;
end;

type
  TSegRange = record
    Start, Len: Integer;
  end;
  TSegRanges = array of TSegRange;

(* The simple commands of Cmd, split where the shell splits them: ; & |
   && || a newline ( and ), outside quotes; not the & of 2>&1, >& or &>.
   False when the quoting does not close (nothing is allowed then). *)
function ShellCommandSegments(const Cmd: string; out Segs: TSegRanges): Boolean;
var
  P, N, From: Integer;
  Q: Char;
  C: Char;

  procedure Cut(UpTo: Integer);
  begin
    SetLength(Segs, Length(Segs) + 1);
    Segs[High(Segs)].Start := From;
    Segs[High(Segs)].Len := UpTo - From;
  end;

begin
  SetLength(Segs, 0);
  N := Length(Cmd);
  P := 1;
  From := 1;
  Q := #0;
  while P <= N do
  begin
    C := Cmd[P];
    if Q = '''' then
    begin
      if C = '''' then Q := #0;
    end
    else if Q = '"' then
    begin
      if C = '\' then Inc(P)
      else if C = '"' then Q := #0;
    end
    else if C = '\' then Inc(P)
    else if (C = '''') or (C = '"') then Q := C
    else if CharInSet(C, [';', '|', '(', ')', #10, #13]) or
            ((C = '&') and not (((P > 1) and CharInSet(Cmd[P - 1], ['>', '<'])) or
                                ((P < N) and (Cmd[P + 1] = '>')))) then
    begin
      Cut(P);
      From := P + 1;
    end;
    Inc(P);
  end;
  Result := Q = #0;
  if Result then Cut(N + 1);
end;

(* A simple command's words as the shell will see them, quotes removed,
   when nothing in it is computed: no $, no backtick, no brace or bracket
   pattern, no leading ~ (their value is not known here). Globs records,
   per word, whether an unquoted * or ? is in it. A redirection is
   dropped when it goes to /dev/null or to another of the command's own
   outputs (2>&1); any other is refused. False with Why. *)
function SimpleCommandWords(const Seg: string; Words: TStringList; out Globs: TBits;
                            out Why: string): Boolean;
var
  P, N: Integer;
  Cur: string;
  InWord, HasGlob, RedirPending, RedirDup: Boolean;
  Q: Char;
  C: Char;

  function FlushWord: Boolean;
  begin
    Result := True;
    if not InWord then Exit;
    if RedirPending then
    begin
      RedirPending := False;
      if not ((Cur = '/dev/null') or (RedirDup and ((Cur = '1') or (Cur = '2')))) then
      begin
        Why := 'it redirects to "' + Cur + '"';
        Result := False;
      end;
    end
    else
    begin
      Words.Add(Cur);
      Globs.Size := Words.Count;
      Globs[Words.Count - 1] := HasGlob;
    end;
    Cur := '';
    InWord := False;
    HasGlob := False;
  end;

begin
  Result := False;
  Why := '';
  Globs := TBits.Create;
  N := Length(Seg);
  P := 1;
  Cur := '';
  InWord := False;
  HasGlob := False;
  RedirPending := False;
  RedirDup := False;
  Q := #0;
  while P <= N do
  begin
    C := Seg[P];
    if Q = '''' then
    begin
      if C = '''' then Q := #0 else Cur := Cur + C;
    end
    else if Q = '"' then
    begin
      if C = '"' then Q := #0
      else if (C = '$') or (C = #96) then begin Why := 'a value is computed in it'; Exit; end
      else if (C = '\') and (P < N) and CharInSet(Seg[P + 1], ['"', '\', '$', #96]) then
      begin
        Inc(P);
        Cur := Cur + Seg[P];
      end
      else Cur := Cur + C;
    end
    else if (C = ' ') or (C = #9) then
    begin
      if not FlushWord then Exit;
    end
    else if (C = '>') or (C = '<') then
    begin
      { a fd number written against it (2>) is part of the operator }
      if InWord and (Cur <> '') and (Trim(Cur) <> '') and
         (StrToIntDef(Cur, -1) >= 0) then
      begin
        Cur := '';
        InWord := False;
      end;
      if not FlushWord then Exit;
      if RedirPending then begin Why := 'it has a redirection it cannot read'; Exit; end;
      RedirPending := True;
      RedirDup := False;
      while (P < N) and CharInSet(Seg[P + 1], ['>', '<', '&']) do
      begin
        Inc(P);
        if Seg[P] = '&' then RedirDup := True;
      end;
    end
    else if C = '&' then
    begin
      { &> -- both outputs }
      if not FlushWord then Exit;
      if RedirPending then begin Why := 'it has a redirection it cannot read'; Exit; end;
    end
    else
    begin
      if (C = '$') or (C = #96) or (C = '{') or (C = '[') or
         ((C = '~') and not InWord) then
      begin
        Why := 'a value is computed in it';
        Exit;
      end;
      InWord := True;
      if (C = '''') or (C = '"') then Q := C
      else if C = '\' then
      begin
        if P < N then
        begin
          Inc(P);
          Cur := Cur + Seg[P];
        end;
      end
      else
      begin
        if (C = '*') or (C = '?') then HasGlob := True;
        Cur := Cur + C;
      end;
    end;
    Inc(P);
  end;
  if Q <> #0 then begin Why := 'its quotes do not close'; Exit; end;
  if not FlushWord then Exit;
  if RedirPending then begin Why := 'a redirection has no target'; Exit; end;
  Result := True;
end;

{$IFDEF FPC}{$IFDEF UNIX}
function SandboxRealPath(path: PAnsiChar; resolved_path: PAnsiChar): PAnsiChar; cdecl;
  external 'c' name 'realpath';
{$ENDIF}{$ENDIF}

{ Path with every symlink resolved, '' when it does not exist. Lexical
  where realpath(3) is not to hand (Windows, Delphi). }
function ResolvedPath(const Path: string): string;
{$IFDEF FPC}{$IFDEF UNIX}
var
  Buf: array[0..4095] of AnsiChar;
{$ENDIF}{$ENDIF}
begin
  {$IFDEF FPC}{$IFDEF UNIX}
  if SandboxRealPath(PAnsiChar(AnsiString(Path)), @Buf[0]) <> nil then
    Result := ExcludeTrailingPathDelimiter(string(PAnsiChar(@Buf[0])))
  else
    Result := '';
  {$ELSE}
  if FileExists(Path) or DirectoryExists(Path) then Result := Canonicalize(Path)
  else Result := '';
  {$ENDIF}{$ELSE}
  if FileExists(Path) or DirectoryExists(Path) then Result := Canonicalize(Path)
  else Result := '';
  {$ENDIF}
end;

{ One file a chmod names: inside the workspace, what it really is
  included -- a symlink in the workspace pointing outside is outside. }
function ChmodTargetInside(const Path, Dir, Root: string; out Why: string): Boolean;
var
  Abs, Real, RealRoot: string;
begin
  Result := False;
  if IsAbsolutePath(Path) then Abs := ExpandFileName(Path)
  else Abs := ExpandFileName(IncludeTrailingPathDelimiter(Dir) + Path);
  if not PathInsideDirectory(Abs, Root) then
  begin
    Why := '"' + Path + '" is outside the workspace "' + Root + '"';
    Exit;
  end;
  RealRoot := ResolvedPath(Root);
  if RealRoot = '' then RealRoot := Canonicalize(Root);
  Real := ResolvedPath(Abs);
  if Real = '' then
  begin
    { not there (chmod will say so); its directory must be inside }
    Real := ResolvedPath(ExtractFileDir(Abs));
    if Real = '' then Exit(True);
  end;
  if not PathInsideDirectory(Real, RealRoot) then
  begin
    Why := '"' + Path + '" resolves to "' + Real + '", outside the workspace';
    Exit;
  end;
  Result := True;
end;

function ChmodModeAllowed(const Mode: string; out Why: string): Boolean;
var
  i: Integer;
  AllOctal, SawOp: Boolean;
  C: Char;
begin
  Result := False;
  Why := '';
  if Mode = '' then begin Why := 'it has no mode'; Exit; end;
  AllOctal := True;
  for i := 1 to Length(Mode) do
    if not CharInSet(Mode[i], ['0'..'7']) then AllOctal := False;
  if AllOctal then
  begin
    if Length(Mode) > 4 then begin Why := 'mode "' + Mode + '" is not one chmod reads'; Exit; end;
    if (Length(Mode) = 4) and CharInSet(Mode[1], ['2', '3', '4', '5', '6', '7']) then
    begin
      Why := 'mode "' + Mode + '" sets the setuid or setgid bit';
      Exit;
    end;
    Exit(True);
  end;
  { symbolic: [ugoa]*[-+=][rwxXtugo]* , comma-separated }
  i := 1;
  while i <= Length(Mode) do
  begin
    while (i <= Length(Mode)) and CharInSet(Mode[i], ['u', 'g', 'o', 'a']) do Inc(i);
    SawOp := False;
    while (i <= Length(Mode)) and CharInSet(Mode[i], ['+', '-', '=']) do
    begin
      SawOp := True;
      Inc(i);
      while (i <= Length(Mode)) and not CharInSet(Mode[i], ['+', '-', '=', ',']) do
      begin
        C := Mode[i];
        if C = 's' then
        begin
          Why := 'mode "' + Mode + '" sets the setuid or setgid bit';
          Exit;
        end;
        if not CharInSet(C, ['r', 'w', 'x', 'X', 't', 'u', 'g', 'o']) then
        begin
          Why := 'mode "' + Mode + '" is not one chmod reads';
          Exit;
        end;
        Inc(i);
      end;
    end;
    if not SawOp then begin Why := 'mode "' + Mode + '" is not one chmod reads'; Exit; end;
    if (i <= Length(Mode)) and (Mode[i] = ',') then Inc(i);
  end;
  Result := True;
end;

{ What a chmod word means when it starts with -: an option, or a mode such
  as -x. }
function IsModeWord(const W: string): Boolean;
var
  i: Integer;
begin
  Result := Length(W) >= 2;
  for i := 2 to Length(W) do
    if not CharInSet(W[i], ['r', 'w', 'x', 'X', 't', 's', 'u', 'g', 'o', 'a', '+', '-', '=', ',']) then
      Exit(False);
end;

function ChmodAllowed(Words: TStringList; Globs: TBits; out Why: string): Boolean;
var
  i, j, Files: Integer;
  W, Mode, Dir, Root, Pat, PatDir: string;
  EndOpts: Boolean;
  SR: TSearchRec;
begin
  Result := False;
  Why := '';
  Root := CurrentWorkspace;
  if Root = '' then begin Why := 'there is no workspace'; Exit; end;
  Dir := GShellCheckDir;
  if Dir = '' then Dir := Root;
  Mode := '';
  Files := 0;
  EndOpts := False;
  for i := 1 to Words.Count - 1 do
  begin
    W := Words[i];
    if (not EndOpts) and (W = '--') then begin EndOpts := True; Continue; end;
    (* An option is read wherever it stands until `--`: GNU chmod takes
       `chmod 755 --reference=ref f` and `chmod 755 f -L` too. Only a
       mode-looking word in the mode's place (`-x`) is the mode. *)
    if (not EndOpts) and (Copy(W, 1, 1) = '-') and
       not ((Mode = '') and IsModeWord(W)) then
    begin
      if (W = '--recursive') or (W = '--verbose') or (W = '--changes') or
         (W = '--silent') or (W = '--quiet') then Continue;
      for j := 2 to Length(W) do
        if not CharInSet(W[j], ['R', 'v', 'c', 'f']) then
        begin
          Why := 'option "' + W + '" is not one of -R -v -c -f';
          Exit;
        end;
      Continue;
    end;
    if Mode = '' then
    begin
      if Globs[i] then begin Why := 'its mode is a pattern'; Exit; end;
      Mode := W;
      if not ChmodModeAllowed(Mode, Why) then Exit;
      Continue;
    end;
    Inc(Files);
    if Globs[i] then
    begin
      { a pattern in the last part only; each file it matches is checked }
      Pat := W;
      PatDir := ExtractFilePath(Pat);
      if (Pos('*', PatDir) > 0) or (Pos('?', PatDir) > 0) then
      begin
        Why := '"' + W + '" has a pattern in a directory name';
        Exit;
      end;
      if not ChmodTargetInside(PatDir + '.', Dir, Root, Why) then Exit;
      if not IsAbsolutePath(Pat) then Pat := IncludeTrailingPathDelimiter(Dir) + Pat;
      if FindFirst(Pat, faAnyFile, SR) = 0 then
      try
        repeat
          if (SR.Name = '.') or (SR.Name = '..') then Continue;
          if not ChmodTargetInside(ExtractFilePath(Pat) + SR.Name, Dir, Root, Why) then Exit;
        until FindNext(SR) <> 0;
      finally
        SysUtils.FindClose(SR);
      end;
      Continue;
    end;
    if not ChmodTargetInside(W, Dir, Root, Why) then Exit;
  end;
  if Mode = '' then begin Why := 'it has no mode'; Exit; end;
  if Files = 0 then begin Why := 'it names no file'; Exit; end;
  Result := True;
end;

function KillAllowed(Words: TStringList; Globs: TBits; out Why: string): Boolean;
(* kill [-SIG | -s SIG | -n NUM] [--] PID...: the signal only in the first
   place, then operands. Every operand is a literal pid above 1 that the
   agent started: no process group (-12345, which sh reads as one after
   the signal), no 0 or -1, no %job, no name. *)
var
  i, Pid, Pids: Integer;
  W: string;
begin
  Result := False;
  Why := '';
  Pids := 0;
  for i := 1 to Words.Count - 1 do
    if Globs[i] then begin Why := '"' + Words[i] + '" is a pattern'; Exit; end;
  i := 1;
  if i < Words.Count then
  begin
    W := Words[i];
    if (W = '-l') or (W = '-L') then Exit(True);   { lists signal names }
    if (W = '-s') or (W = '-n') then
    begin
      if i + 1 >= Words.Count then begin Why := 'a signal option has no signal'; Exit; end;
      Inc(i, 2);
    end
    else if (W <> '--') and (Length(W) >= 2) and (W[1] = '-') then
      Inc(i);   { -9, -TERM, -SIGKILL }
  end;
  if (i < Words.Count) and (Words[i] = '--') then Inc(i);
  while i < Words.Count do
  begin
    W := Words[i];
    Pid := StrToIntDef(W, -1);
    if (Pid <= 1) or (W[1] = '-') or (W[1] = '+') then
    begin
      Why := '"' + W + '" is not a process id (a process group, %job or name is not taken)';
      Exit;
    end;
    if (not Assigned(GShellOwnedPid)) or not GShellOwnedPid(Pid) then
    begin
      Why := 'process ' + W + ' was not started by this agent''s shell';
      Exit;
    end;
    Inc(Pids);
    Inc(i);
  end;
  if Pids = 0 then begin Why := 'it names no process id'; Exit; end;
  Result := True;
end;

(* Whether Cmd can run a command somewhere else than where it starts: a
   cd, pushd, popd or chdir anywhere in it (a later loop pass, a subshell
   or a function runs after it too), or a script sourced into the shell,
   which may cd. A chmod in such a command is not allowed: its relative
   paths were checked against the start directory. *)
function CommandMayChangeDir(const Cmd: string; const Segs: TSegRanges): Boolean;
const
  WordChars = ['a'..'z', 'A'..'Z', '0'..'9', '_', '-'];
var
  i, St: Integer;
  T, Seg: string;
begin
  Result := True;
  i := 1;
  while i <= Length(Cmd) do
  begin
    if CharInSet(Cmd[i], WordChars) then
    begin
      St := i;
      while (i <= Length(Cmd)) and CharInSet(Cmd[i], WordChars) do Inc(i);
      T := LowerCase(Copy(Cmd, St, i - St));
      if (T = 'cd') or (T = 'pushd') or (T = 'popd') or (T = 'chdir') or
         (T = 'source') then Exit;
    end
    else
      Inc(i);
  end;
  for i := 0 to High(Segs) do
  begin
    Seg := TrimLeft(Copy(Cmd, Segs[i].Start, Segs[i].Len));
    if (Seg = '.') or (Copy(Seg, 1, 2) = '. ') or (Copy(Seg, 1, 2) = '.'#9) then Exit;
  end;
  Result := False;
end;

(* Cmd with each simple command that is an allowed chmod or kill blanked
   out, for the forbidden-token check; the rest of the rules still read
   all of Cmd. Why: why the last chmod or kill in it was not allowed ('' if
   none was refused). *)
function BlankAllowedCommands(const Cmd: string; out Why, Which: string): string;
var
  Segs: TSegRanges;
  i, j: Integer;
  Seg, W0, W: string;
  Words: TStringList;
  Globs: TBits;
  Ok: Boolean;
begin
  Result := Cmd;
  Why := '';
  Which := '';
  if (Pos('chmod', Cmd) = 0) and (Pos('kill', Cmd) = 0) then Exit;
  if not ShellCommandSegments(Cmd, Segs) then Exit;
  for i := 0 to High(Segs) do
  begin
    Seg := Copy(Cmd, Segs[i].Start, Segs[i].Len);
    Words := TStringList.Create;
    Globs := nil;
    try
      if not SimpleCommandWords(Seg, Words, Globs, W) then
      begin
        if (Pos('chmod', Seg) > 0) or (Pos('kill', Seg) > 0) then
        begin
          Why := W;
          if Pos('chmod', Seg) > 0 then Which := 'chmod' else Which := 'kill';
        end;
        Continue;
      end;
      if Words.Count = 0 then Continue;
      W0 := Words[0];
      if (W0 = 'chmod') and CommandMayChangeDir(Cmd, Segs) then
      begin
        Ok := False;
        W := 'the command changes directory (cd, pushd, popd, source) as well, so ' +
             'its paths cannot be checked: run chmod in a command of its own, with ' +
             'the cwd argument for the directory';
      end
      else if W0 = 'chmod' then Ok := ChmodAllowed(Words, Globs, W)
      else if W0 = 'kill' then Ok := KillAllowed(Words, Globs, W)
      else Continue;
      if Ok then
      begin
        for j := Segs[i].Start to Segs[i].Start + Segs[i].Len - 1 do
          Result[j] := ' ';
      end
      else
      begin
        Why := W;
        Which := W0;
      end;
    finally
      Globs.Free;
      Words.Free;
    end;
  end;
end;

(* The refusal of a chmod or kill-family word, saying what IS allowed. *)
function ProcessOrModeRefusal(const Hit, Why, Which: string): string;
var
  Detail: string;
begin
  Detail := '';
  if (Why <> '') and (Which = Hit) then Detail := ' (here: ' + Why + ')';
  if Hit = 'chmod' then
    Result := 'refused: command contains forbidden token "chmod" (built-in shell ' +
      'denylist). chmod is allowed as a command of its own (not after sudo, xargs, ' +
      'find -exec, env ...) on files inside the workspace "' + CurrentWorkspace +
      '", with a mode that sets no setuid/setgid bit: e.g. `chmod +x run.sh` or ' +
      '`chmod -R u+w build`' + Detail + '.'
  else
    Result := 'refused: command contains forbidden token "' + Hit + '" (built-in ' +
      'shell denylist). Only processes this agent started can be stopped: call ' +
      'shell_processes {"action":"list"} to see them (shell_exec and shell_background ' +
      'commands and everything they launched, servers run with & included), then ' +
      'shell_processes {"action":"stop","pid":N} or {"action":"stop","match":"php -S"} ' +
      '(the pkill -f of it); spawn_cancel stops a shell_background job by its handle. ' +
      '`kill <pid>` with a literal pid of one of them also works as a command of its ' +
      'own' + Detail + '.';
end;

{ The workspace restriction's checks on a command: the cd family, absolute
  paths outside the workspace, ".." -- all of its text, here-documents too. }
function CheckWorkspaceRules(const Cmd: string; out Reason: string): Boolean;
var
  Hit, Path: string;
begin
  Reason := '';
  Result := False;
  if GPolicy.RestrictToWorkspace then
  begin
    { cd / chdir / pushd / popd only matter when restriction is on --
      they'd let the model escape the workspace cwd pin. In
      unrestricted mode the model can chdir freely (regular CLI use,
      no cwd to pin). Gating these here, rather than in the
      always-on ForbiddenTokens above, fixes the "cmd /c cd <proj> &&
      dcc32 …" Delphi/Windows compile flow that worked before
      sandbox landed. }
    if GPolicy.ShellDenyEnabled and MatchesAnyWorkspaceEscape(Cmd, Hit) then
    begin
      Reason := 'refused: command contains workspace-escape token "' + Hit +
                '" (sandbox.restrict_to_workspace=true pins shell cwd to "' +
                CurrentWorkspace + '"; cd would defeat that). Use absolute paths ' +
                'inside the workspace instead.';
      Exit;
    end;
    if HasOutsideAbsolutePath(Cmd, Path) then
    begin
      Reason := 'refused: command references absolute path "' + Path +
                '" which is outside the workspace "' + CurrentWorkspace +
                '" and does not match any allow_*_paths pattern ' +
                '(sandbox.restrict_to_workspace=true)';
      Exit;
    end;
    if HasTraversalToken(Cmd, Path) then
    begin
      Reason := 'refused: command contains path-traversal token "' + Path +
                '". Tool_Shell pins the working directory to the workspace, ' +
                'so .. would escape it. Rewrite with absolute paths that ' +
                'stay inside "' + CurrentWorkspace + '" or list the target under ' +
                'sandbox.allow_read_paths / allow_write_paths.';
      Exit;
    end;
  end;

  Result := True;
end;

{ A script interpreter that reads a program on stdin: what a quoted
  here-document fed to it is, a program in that language, not shell. }
function IsScriptInterpreter(const Name: string): Boolean;
var
  N: string;
begin
  N := LowerCase(Name);
  Result := (Copy(N, 1, 6) = 'python') or (N = 'node') or (N = 'nodejs') or
            (N = 'perl') or (N = 'ruby') or (N = 'php') or (N = 'lua') or
            (N = 'rscript');
end;

(* Cmd without the bodies of the quoted here-documents it feeds to a script
   interpreter: `python3 - <<'EOF'` ... `EOF`, the way execute_code's own
   description shows. The shell expands nothing in a quoted here-document
   and the interpreter reads the body as its program, so the denylist,
   which is about shell -- its words, $(, ${, backticks -- read Python or
   Perl as shell: Perl's `eval { }` and `${name}`, Python's `del`, refused
   as commands. A body run that way can do no more than the same program
   saved with write_file and run as `python3 x.py`, which was never
   scanned. Kept, and scanned: the line that starts it, everything after
   its terminator, an unquoted here-document (the shell expands that one),
   one fed to anything else (bash, sh, cat, tee: a shell, or a file that
   can be run later), and one whose terminator never comes. *)
function SkipInterpreterHeredocs(const Cmd: string): string;
type
  THereDoc = record
    Delim: string;
    StripTabs: Boolean;
    Skip: Boolean;
  end;
var
  Lines: TStringList;
  Pending: array of THereDoc;
  Kept: TStringList;
  I, K, P, Q, SegStart, PIdx, BodyEnd: Integer;
  Line, Bare, Word, Cmd0: string;
  InS, InD, Quoted, Found: Boolean;
  H: THereDoc;

  function Unterminated(const D: THereDoc; From: Integer; out EndAt: Integer): Boolean;
  var
    J: Integer;
    L: string;
  begin
    Result := True;
    for J := From to Lines.Count - 1 do
    begin
      L := Lines[J];
      if (L <> '') and (L[Length(L)] = #13) then SetLength(L, Length(L) - 1);
      if D.StripTabs then
        while (L <> '') and (L[1] = #9) do Delete(L, 1, 1);
      if L = D.Delim then
      begin
        EndAt := J;
        Exit(False);
      end;
    end;
  end;

begin
  Result := Cmd;
  if Pos('<<', Cmd) = 0 then Exit;
  Lines := TStringList.Create;
  Kept := TStringList.Create;
  try
    Lines.LineBreak := #10;
    Lines.StrictDelimiter := True;
    Lines.Text := Cmd;
    Found := False;
    I := 0;
    while I < Lines.Count do
    begin
      Line := Lines[I];
      Kept.Add(Line);
      Inc(I);
      { The here-document operators on this line, in order, outside quotes. }
      SetLength(Pending, 0);
      InS := False;
      InD := False;
      SegStart := 1;
      P := 1;
      while P <= Length(Line) do
      begin
        if InS then
        begin
          if Line[P] = '''' then InS := False;
        end
        else if InD then
        begin
          if Line[P] = '"' then InD := False;
        end
        else if Line[P] = '''' then InS := True
        else if Line[P] = '"' then InD := True
        else if CharInSet(Line[P], [';', '&', '|', '(']) then
          SegStart := P + 1
        else if (Line[P] = '<') and (P < Length(Line)) and (Line[P + 1] = '<') then
        begin
          if (P + 2 <= Length(Line)) and (Line[P + 2] = '<') then
          begin
            Inc(P, 3);   { <<< here-string: no body }
            Continue;
          end;
          H.StripTabs := False;
          Q := P + 2;
          if (Q <= Length(Line)) and (Line[Q] = '-') then
          begin
            H.StripTabs := True;
            Inc(Q);
          end;
          while (Q <= Length(Line)) and CharInSet(Line[Q], [' ', #9]) do Inc(Q);
          Quoted := False;
          H.Delim := '';
          if (Q <= Length(Line)) and CharInSet(Line[Q], ['''', '"']) then
          begin
            Quoted := True;
            K := Q + 1;
            while (K <= Length(Line)) and (Line[K] <> Line[Q]) do Inc(K);
            H.Delim := Copy(Line, Q + 1, K - Q - 1);
            Q := K + 1;
          end
          else
          begin
            if (Q <= Length(Line)) and (Line[Q] = '\') then
            begin
              Quoted := True;
              Inc(Q);
            end;
            K := Q;
            while (K <= Length(Line)) and
                  not CharInSet(Line[K], [' ', #9, #13, ';', '&', '|', '<', '>', ')']) do
              Inc(K);
            H.Delim := Copy(Line, Q, K - Q);
            Q := K;
          end;
          { The command the here-document feeds: the first word of this
            segment of the line, past variable assignments and env. }
          Bare := Trim(Copy(Line, SegStart, P - SegStart));
          Cmd0 := '';
          while Bare <> '' do
          begin
            K := 1;
            while (K <= Length(Bare)) and not CharInSet(Bare[K], [' ', #9]) do Inc(K);
            Word := Copy(Bare, 1, K - 1);
            Bare := TrimLeft(Copy(Bare, K, MaxInt));
            if (Pos('=', Word) > 0) or (Word = 'env') then Continue;
            Cmd0 := Word;
            Break;
          end;
          K := LastDelimiter('/\', Cmd0);
          if K > 0 then Cmd0 := Copy(Cmd0, K + 1, MaxInt);
          H.Skip := Quoted and (H.Delim <> '') and IsScriptInterpreter(Cmd0);
          if H.Delim <> '' then
          begin
            SetLength(Pending, Length(Pending) + 1);
            Pending[High(Pending)] := H;
          end;
          P := Q;
          Continue;
        end;
        Inc(P);
      end;
      { Their bodies follow, one after another. }
      for PIdx := 0 to High(Pending) do
      begin
        if Unterminated(Pending[PIdx], I, BodyEnd) then
          Exit(Cmd);   { the rest is all one body: scan it all }
        if Pending[PIdx].Skip then
          Found := True
        else
          for K := I to BodyEnd - 1 do
            Kept.Add(Lines[K]);
        Kept.Add(Lines[BodyEnd]);
        I := BodyEnd + 1;
      end;
    end;
    if Found then
    begin
      Kept.LineBreak := #10;
      Result := Kept.Text;
    end;
  finally
    Kept.Free;
    Lines.Free;
  end;
end;

{ -------- interpreters started from the shell (restrict_to_workspace) -------- }

function InterpreterBaseName(const Word: string): string;
var
  I: Integer;
begin
  Result := LowerCase(Word);
  for I := Length(Result) downto 1 do
    if (Result[I] = '/') or (Result[I] = '\') then
    begin
      Result := Copy(Result, I + 1, MaxInt);
      Break;
    end;
  if (Length(Result) > 4) and (Copy(Result, Length(Result) - 3, 4) = '.exe') then
    SetLength(Result, Length(Result) - 4);
end;

{ python3.11, lua5.4, php8.2 -> python, lua, php: the name without the
  version it ends in. }
function WithoutVersion(const Base: string): string;
begin
  Result := Base;
  while (Result <> '') and CharInSet(Result[Length(Result)], ['0'..'9', '.']) do
    SetLength(Result, Length(Result) - 1);
end;

function IsInterpreterWord(const Word: string): Boolean;
const
  Names: array[0..17] of string = (
    'python', 'pythonw', 'py', 'pypy', 'ipython', 'node', 'nodejs', 'deno',
    'bun', 'perl', 'ruby', 'php', 'lua', 'luajit', 'instantfpc', 'tclsh',
    'osascript', 'rscript');
var
  B: string;
  I: Integer;
begin
  Result := False;
  B := WithoutVersion(InterpreterBaseName(Word));
  if B = '' then Exit;
  for I := 0 to High(Names) do
    if B = Names[I] then Exit(True);
end;

(* A command that is followed by the command it runs, and how its own
   words are told from that command: SArg are its one-letter options that
   take the next word, SFlag those that take none, LArg and LFlag the same
   for its long options (each name between spaces), Positional how many
   words of its own come before the command (timeout's DURATION). An
   option in none of them is not known here: see Loose in TInterpScan. *)
function WrapperSpec(const Base: string; out SArg, SFlag, LArg, LFlag: string;
                     out Positional: Integer): Boolean;
begin
  Result := True;
  SArg := '';
  SFlag := '';
  LArg := ' ';
  LFlag := ' ';
  Positional := 0;
  if Base = 'env' then
  begin
    SArg := 'uCSa';
    SFlag := 'i0v';
    LArg := ' unset chdir split-string argv0 ';
    LFlag := ' ignore-environment null debug block-signal default-signal ' +
             'ignore-signal list-signal-handling ';
  end
  else if Base = 'timeout' then
  begin
    SArg := 'sk';
    SFlag := 'v';
    LArg := ' signal kill-after ';
    LFlag := ' foreground preserve-status verbose ';
    Positional := 1;
  end
  else if Base = 'nice' then
  begin
    SArg := 'n';
    LArg := ' adjustment ';
  end
  else if Base = 'ionice' then
  begin
    SArg := 'cnpPu';
    SFlag := 't';
    LArg := ' class classdata pid pgid uid ';
    LFlag := ' ignore ';
  end
  else if Base = 'chrt' then
  begin
    SArg := 'TPD';
    SFlag := 'bforidmaRvp';
    LArg := ' sched-runtime sched-period sched-deadline ';
    LFlag := ' batch fifo idle other rr deadline all-tasks reset-on-fork verbose pid max ';
    Positional := 1;
  end
  else if Base = 'taskset' then
  begin
    SFlag := 'acp';
    LFlag := ' all-tasks cpu-list pid ';
    Positional := 1;
  end
  else if Base = 'stdbuf' then
  begin
    SArg := 'ioe';
    LArg := ' input output error ';
  end
  else if Base = 'setsid' then
  begin
    SFlag := 'cfw';
    LFlag := ' ctty fork wait ';
  end
  else if Base = 'time' then
  begin
    SArg := 'fo';
    SFlag := 'pvaV';
    LArg := ' format output ';
    LFlag := ' verbose append portability quiet ';
  end
  else if Base = 'command' then
    SFlag := 'p'      { -v and -V start nothing: TakeWrapperOption }
  else if Base = 'exec' then
  begin
    SArg := 'a';
    SFlag := 'cl';
  end
  else if Base = 'xargs' then
  begin
    { -i, -e, -l and --replace, --eof, --max-lines take a value only when
      it is attached, so the next word is not theirs }
    SArg := 'adEILnPs';
    SFlag := '0rtpxoiel';
    LArg := ' arg-file delimiter max-args max-procs max-chars process-slot-var ';
    LFlag := ' null no-run-if-empty verbose interactive exit open-tty show-limits ' +
             'replace eof max-lines ';
  end
  else if Base = 'watch' then
  begin
    SArg := 'n';
    SFlag := 'dtbegcxprw';
    LArg := ' interval ';
    LFlag := ' differences beep errexit chgexit color exec no-title precise no-wrap ';
  end
  else if Base = 'parallel' then
  begin
    SArg := 'jNnSaLIP';
    SFlag := 'kXmqtuv0';
    LArg := ' jobs max-args sshlogin arg-file colsep delimiter results joblog ' +
            'tmpdir timeout retries delay halt load memfree ';
    LFlag := ' keep-order dry-run verbose progress bar eta null no-notice ' +
             'will-cite line-buffer ungroup group tag pipe ';
  end
  else if Base = 'sudo' then
  begin
    SArg := 'ughpCDrtTUR';
    SFlag := 'AbEeHiKklnPSsVv';
    LArg := ' user group host prompt close-from chdir role type other-user chroot ';
    LFlag := ' askpass background preserve-env login non-interactive stdin shell ';
  end
  else if Base = 'doas' then
  begin
    SArg := 'uC';
    SFlag := 'nsL';
  end
  else if Base = 'wsl' then
  begin
    SArg := 'du';
    SFlag := 'e';
    LArg := ' distribution user cd ';
    LFlag := ' exec shell-type ';
  end
  else if (Base = 'start-process') or (Base = 'saps') then
  begin
    { PowerShell: -Name words. -FilePath is followed by the command, as
      the first word without a name is. }
    LArg := ' argumentlist args workingdirectory verb windowstyle credential ' +
            'redirectstandardinput redirectstandardoutput redirectstandarderror ';
    LFlag := ' filepath wait nonewwindow passthru usenewenvironment loaduserprofile ';
  end
  else if (Base = 'nohup') or (Base = 'busybox') or (Base = 'toybox') or
          (Base = 'start') or (Base = 'call') then
    { no options of their own that take a word (start's are /x: below) }
  else
    Result := False;
end;

function IsCommandWrapper(const Base: string): Boolean;
var
  A, B, C, D: string;
  N: Integer;
begin
  Result := WrapperSpec(Base, A, B, C, D, N);
end;

{ A word of the shell's grammar that a command follows. }
function IsShellKeyword(const W: string): Boolean;
begin
  Result := (W = 'then') or (W = 'do') or (W = 'else') or (W = 'elif') or
            (W = 'if') or (W = 'while') or (W = 'until') or (W = '!');
end;

{ A shell whose -c (or /c) argument is itself a command. }
function IsNestedShell(const Base: string): Boolean;
begin
  Result := (Base = 'sh') or (Base = 'bash') or (Base = 'zsh') or (Base = 'dash') or
            (Base = 'ksh') or (Base = 'ash') or (Base = 'cmd') or (Base = 'pwsh') or
            (Base = 'powershell');
end;

(* A command that reads its input as data: a here-document or here-string
   fed to one of these is text, and a line of it that starts with "python"
   starts nothing. A command not named here (and not a shell, whose input
   is commands) is taken to run what it is fed: the body is read. *)
function IsDataReader(const Base: string): Boolean;
const
  Names: array[0..63] of string = (
    'cat', 'tee', 'grep', 'egrep', 'fgrep', 'rg', 'sed', 'awk', 'gawk', 'wc',
    'sort', 'uniq', 'head', 'tail', 'tr', 'cut', 'paste', 'tac', 'nl', 'fold',
    'fmt', 'column', 'rev', 'od', 'xxd', 'hexdump', 'base64', 'md5sum',
    'sha1sum', 'sha256sum', 'cksum', 'patch', 'git', 'gh', 'jq', 'yq', 'curl',
    'wget', 'read', 'dd', 'less', 'more', 'diff', 'cmp', 'sponge', 'mysql',
    'psql', 'sqlite3', 'echo', 'printf', ':', 'true', 'mail', 'bc', 'tool',
    'pasclaw', 'done', 'fi', 'esac', 'find', 'ls', 'mkdir', 'touch', 'cp');
var
  I: Integer;
begin
  Result := False;
  for I := 0 to High(Names) do
    if Base = Names[I] then Exit(True);
end;

{ NAME=value in front of a command. }
function IsAssignmentWord(const W: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if (W = '') or (not IsNameChar(W[1])) or CharInSet(W[1], ['0'..'9']) then Exit;
  I := 2;
  while (I <= Length(W)) and IsNameChar(W[I]) do Inc(I);
  Result := (I <= Length(W)) and (W[I] = '=');
end;

type
  TInterpCmdKind = (ckNone,     { the command of this part is not known yet }
                    ckShell,    { sh / bash / cmd / pwsh, also behind env, timeout ... }
                    ckData,     { cat, tee, grep ...: reads its input as data }
                    ckOther);   { anything else }
  TInterpOptArg = (oaNone, oaSkip, oaCommandLine);

  (* The reading of one command line, word by word. *)
  TInterpScan = record
    Raw, Unq: string;       { the word being read: as written, without quotes }
    Quoted: Boolean;        { it had a quoted part }
    AtCmd: Boolean;         { the next word is a command }
    InShell: Boolean;       { the command is sh / bash / cmd / pwsh }
    PSShell: Boolean;       { ... pwsh / powershell, whose plain words are a command }
    SkipNext: Boolean;      { the next word is a redirection's file }
    HereString: Boolean;    { the next word is fed to a command that may run it }
    Kind: TInterpCmdKind;
    { a wrapper (env, timeout, xargs ...) whose own words come first }
    Wrap: string;
    SArg, SFlag, LArg, LFlag: string;
    Positional: Integer;    { its own words still to come before the command }
    OptArg: TInterpOptArg;  { the next word belongs to its last option }
    NoMoreOpts: Boolean;    { after -- }
    Loose: Boolean;         { an option not known here came: the next word may be its }
    TitleSeen: Boolean;     { start "title" }
  end;

  TInterpFind = record
    Name: string;           { the interpreter, when one starts }
    HereKeep: Boolean;      { a << on this line feeds a shell, or a command not known }
  end;

procedure ResetInterpCommand(var St: TInterpScan);
begin
  St.AtCmd := True;
  St.InShell := False;
  St.PSShell := False;
  St.SkipNext := False;
  St.HereString := False;
  St.Kind := ckNone;
  St.Wrap := '';
  St.Positional := 0;
  St.OptArg := oaNone;
  St.NoMoreOpts := False;
  St.Loose := False;
  St.TitleSeen := False;
end;

function ScanShell(const S: string; Depth: Integer; var F: TInterpFind): Boolean; forward;

(* W, a word after a wrapper that starts like an option. True when it was
   one (and is consumed); Found when it carried a command that starts an
   interpreter (env -S"python3 x"). *)
function TakeWrapperOption(var St: TInterpScan; const W: string; Depth: Integer;
                           var F: TInterpFind; out Found: Boolean): Boolean;
var
  Name, Value: string;
  P, I: Integer;
  AllDigits: Boolean;
begin
  Result := False;
  Found := False;
  if (St.Wrap = 'start') or (St.Wrap = 'call') then
  begin
    { cmd's start: /b /wait /min ..., and /d <dir> }
    if (W = '') or (W[1] <> '/') or (Length(W) > 12) or (Pos('/', Copy(W, 2, MaxInt)) > 0) or
       (Pos('\', W) > 0) or (Pos('.', W) > 0) then Exit;
    if LowerCase(W) = '/d' then St.OptArg := oaSkip;
    Exit(True);
  end;
  if (Length(W) < 2) or (W[1] <> '-') then
  begin
    { env's lone "-" is -i }
    Result := (W = '-') and (St.Wrap = 'env');
    Exit;
  end;
  Result := True;
  if (St.Wrap = 'start-process') or (St.Wrap = 'saps') then
  begin
    Name := LowerCase(Copy(W, 2, MaxInt));
    P := Pos(':', Name);
    if P > 0 then Name := Copy(Name, 1, P - 1);
    if Pos(' ' + Name + ' ', St.LArg) > 0 then
    begin
      if P = 0 then St.OptArg := oaSkip;
    end
    else if Pos(' ' + Name + ' ', St.LFlag) = 0 then
      St.Loose := True;
    Exit;
  end;
  if W[2] = '-' then
  begin
    Name := Copy(W, 3, MaxInt);
    Value := '';
    P := Pos('=', Name);
    if P > 0 then
    begin
      Value := Copy(Name, P + 1, MaxInt);
      Name := Copy(Name, 1, P - 1);
    end;
    if (St.Wrap = 'env') and (Name = 'split-string') then
    begin
      if P > 0 then Found := (Depth < 4) and ScanShell(Value, Depth + 1, F)
      else St.OptArg := oaCommandLine;
    end
    else if Pos(' ' + Name + ' ', St.LArg) > 0 then
    begin
      if P = 0 then St.OptArg := oaSkip;
    end
    else if (P = 0) and (Pos(' ' + Name + ' ', St.LFlag) = 0) then
      St.Loose := True;
    Exit;
  end;
  { -5 (nice), and a cluster of one-letter options: -iu NAME, -n5, -oL }
  AllDigits := True;
  for I := 2 to Length(W) do
    if not CharInSet(W[I], ['0'..'9']) then AllDigits := False;
  if AllDigits then Exit;
  for I := 2 to Length(W) do
  begin
    if (St.Wrap = 'command') and ((W[I] = 'v') or (W[I] = 'V')) then
    begin
      { command -v python3 asks where it is: nothing starts }
      St.AtCmd := False;
      St.Wrap := '';
      St.Kind := ckData;
      Exit;
    end;
    if Pos(W[I], St.SArg) > 0 then
    begin
      Value := Copy(W, I + 1, MaxInt);
      if (St.Wrap = 'env') and (W[I] = 'S') then
      begin
        if Value <> '' then Found := (Depth < 4) and ScanShell(Value, Depth + 1, F)
        else St.OptArg := oaCommandLine;
      end
      else if Value = '' then
        St.OptArg := oaSkip;
      Exit;
    end;
    if Pos(W[I], St.SFlag) = 0 then
    begin
      St.Loose := True;
      Exit;
    end;
  end;
end;

{ One finished word. True when it is the interpreter. }
function TakeInterpWord(var St: TInterpScan; Depth: Integer; var F: TInterpFind): Boolean;
var
  Unq, LowerUnq, Base: string;
  Quoted, Found, OptionLike: Boolean;
  N: Integer;
begin
  Result := False;
  if St.Raw = '' then Exit;
  Unq := St.Unq;
  Quoted := St.Quoted;
  { -S"python3 x" is an option though part of it is quoted; "-x" is not }
  OptionLike := (St.Raw[1] <> '''') and (St.Raw[1] <> '"');
  St.Raw := '';
  St.Unq := '';
  St.Quoted := False;
  LowerUnq := LowerCase(Unq);
  Base := InterpreterBaseName(Unq);
  if St.SkipNext then
  begin
    St.SkipNext := False;
    Exit;
  end;
  if St.HereString then
  begin
    { bash <<< "python3 x.py": the word is what the shell is given to run }
    St.HereString := False;
    Result := (Depth < 4) and ScanShell(Unq, Depth + 1, F);
    Exit;
  end;
  if St.AtCmd then
  begin
    if St.Wrap <> '' then
    begin
      { the wrapper's own words, before the command it runs }
      if St.OptArg = oaCommandLine then
      begin
        St.OptArg := oaNone;
        Result := (Depth < 4) and ScanShell(Unq, Depth + 1, F);
        Exit;
      end;
      if St.OptArg = oaSkip then
      begin
        St.OptArg := oaNone;
        Exit;
      end;
      if OptionLike and (not St.NoMoreOpts) then
      begin
        if Unq = '--' then
        begin
          St.NoMoreOpts := True;
          Exit;
        end;
        if TakeWrapperOption(St, Unq, Depth, F, Found) then
        begin
          Result := Found;
          Exit;
        end;
      end;
      if (St.Wrap = 'env') and (not Quoted) and IsAssignmentWord(Unq) then Exit;
      if (St.Wrap = 'start') and Quoted and not St.TitleSeen then
      begin
        St.TitleSeen := True;    { start "title" cmd }
        Exit;
      end;
      if St.Positional > 0 then
      begin
        Dec(St.Positional);
        Exit;
      end;
      (* After an option that is not known here the word may be that
         option's value or the command. Read as the command when it is
         one this scan acts on; otherwise let it be the value, and read
         the word after it as the command too. *)
      if St.Loose then
      begin
        St.Loose := False;
        if not (IsInterpreterWord(Unq) or IsCommandWrapper(Base) or IsNestedShell(Base)) then
          Exit;
      end;
    end
    else
    begin
      if (not Quoted) and IsAssignmentWord(Unq) then Exit;   { NAME=value cmd }
      if (not Quoted) and IsShellKeyword(LowerUnq) then Exit;
    end;
    if WrapperSpec(Base, St.SArg, St.SFlag, St.LArg, St.LFlag, N) then
    begin
      St.Wrap := Base;
      St.Positional := N;
      St.OptArg := oaNone;
      St.NoMoreOpts := False;
      St.Loose := False;
      St.TitleSeen := False;
      Exit;
    end;
    St.AtCmd := False;
    St.Wrap := '';
    if IsInterpreterWord(Unq) then
    begin
      F.Name := Unq;
      Exit(True);
    end;
    { sh -c "python3 x.py", or a line handed on whole: the quoted word is
      a command line }
    if Quoted and (Depth < 4) and
       ((Pos(' ', Unq) > 0) or (Pos(';', Unq) > 0) or (Pos('|', Unq) > 0) or
        (Pos('&', Unq) > 0)) then
    begin
      St.Kind := ckOther;
      Result := ScanShell(Unq, Depth + 1, F);
      Exit;
    end;
    St.InShell := IsNestedShell(Base);
    St.PSShell := (Base = 'pwsh') or (Base = 'powershell');
    if St.InShell then St.Kind := ckShell
    else if IsDataReader(Base) then St.Kind := ckData
    else St.Kind := ckOther;
    Exit;
  end;
  if (not St.InShell) and
     ((LowerUnq = '-exec') or (LowerUnq = '-execdir') or (LowerUnq = '-ok') or
      (LowerUnq = '-okdir')) then
  begin
    St.AtCmd := True;     { find ... -exec cmd }
    St.Wrap := '';
    Exit;
  end;
  if not St.InShell then Exit;
  if Quoted then
  begin
    { powershell "python x.py": its plain words are the command }
    if St.PSShell and (Depth < 4) then Result := ScanShell(Unq, Depth + 1, F);
    Exit;
  end;
  { the rest of the line is the command: cmd /c python x.py, sh -c python3 }
  if St.PSShell and (Length(LowerUnq) >= 2) and
     (Copy('-file', 1, Length(LowerUnq)) = LowerUnq) then
  begin
    St.InShell := False;    { powershell -File x.ps1 args: a script and its arguments }
    St.PSShell := False;
    Exit;
  end;
  { PowerShell takes any beginning of -Command (-c, -com); its -exec is
    -ExecutionPolicy. A POSIX shell takes -c in a cluster (-lc). }
  if (LowerUnq = '/c') or (LowerUnq = '/k') or
     (St.PSShell and (Length(LowerUnq) >= 2) and
      (Copy('-command', 1, Length(LowerUnq)) = LowerUnq)) or
     ((not St.PSShell) and (Length(LowerUnq) >= 2) and (LowerUnq[1] = '-') and
      (LowerUnq[2] <> '-') and (LowerUnq[Length(LowerUnq)] = 'c')) then
  begin
    St.AtCmd := True;
    St.Wrap := '';
    St.InShell := False;
    Exit;
  end;
  if St.PSShell and IsInterpreterWord(Unq) then
  begin
    F.Name := Unq;        { powershell python x.py }
    Result := True;
  end;
end;

function ScanShell(const S: string; Depth: Integer; var F: TInterpFind): Boolean;
var
  St: TInterpScan;
  I, N, OpLen: Integer;
  C, Q: Char;
begin
  N := Length(S);
  St.Raw := '';
  St.Unq := '';
  St.Quoted := False;
  ResetInterpCommand(St);
  I := 1;
  while I <= N do
  begin
    C := S[I];
    if (C = '''') or (C = '"') then
    begin
      Q := C;
      St.Raw := St.Raw + C;
      St.Quoted := True;
      Inc(I);
      while (I <= N) and (S[I] <> Q) do
      begin
        if (Q = '"') and (S[I] = '\') and (I < N) and (S[I + 1] = '"') then Inc(I);
        { $( ) and a backtick run a command from inside double quotes }
        if (Q = '"') and (Depth < 4) then
        begin
          if (S[I] = '$') and (I < N) and (S[I + 1] = '(') then
          begin
            if ScanShell(Copy(S, I + 2, MaxInt), Depth + 1, F) then Exit(True);
          end
          else if S[I] = '`' then
            if ScanShell(Copy(S, I + 1, MaxInt), Depth + 1, F) then Exit(True);
        end;
        St.Unq := St.Unq + S[I];
        Inc(I);
      end;
      Inc(I);
      Continue;
    end;
    if (C = '#') and (St.Raw = '') then
    begin
      { a comment, to the end of the line }
      while (I <= N) and (S[I] <> #10) do Inc(I);
      Continue;
    end;
    if (C = ' ') or (C = #9) then
    begin
      if TakeInterpWord(St, Depth, F) then Exit(True);
      Inc(I);
      Continue;
    end;
    if (C = '<') or (C = '>') then
    begin
      { a redirection: the word after it is a file, not a command (2>&1
        has none) }
      if TakeInterpWord(St, Depth, F) then Exit(True);
      OpLen := 0;
      while (I <= N) and (S[I] = C) do
      begin
        Inc(I);
        Inc(OpLen);
      end;
      if (C = '<') and (OpLen = 3) then
      begin
        { a here-string: commands when a shell reads it, and read as such
          when what reads it is not known }
        if St.Kind = ckData then St.SkipNext := True
        else St.HereString := True;
      end
      else if (I <= N) and (S[I] = '&') then
      begin
        Inc(I);
        while (I <= N) and CharInSet(S[I], ['0'..'9', '-']) do Inc(I);
      end
      else
      begin
        if (C = '<') and (OpLen = 2) and (St.Kind <> ckData) then F.HereKeep := True;
        St.SkipNext := True;
      end;
      Continue;
    end;
    (* a brace opens or closes a group only where a word would start:
       the {} of xargs -I{} and find -exec, and ${VAR}, are part of a word *)
    if ((C = '{') or (C = '}')) and
       ((St.Raw <> '') or ((C = '{') and (I < N) and (S[I + 1] = '}'))) then
    begin
      St.Raw := St.Raw + C;
      St.Unq := St.Unq + C;
      Inc(I);
      Continue;
    end;
    if CharInSet(C, [';', '&', '|', '(', ')', '{', '}', '`', #10, #13]) then
    begin
      if TakeInterpWord(St, Depth, F) then Exit(True);
      ResetInterpCommand(St);
      Inc(I);
      Continue;
    end;
    St.Raw := St.Raw + C;
    St.Unq := St.Unq + C;
    Inc(I);
  end;
  Result := TakeInterpWord(St, Depth, F);
end;

(* Cmd without the bodies of the here-documents that are data: one fed to
   cat, tee, grep ... is text, and one fed to an interpreter is that
   interpreter's program (the line that opens it stays, so
   `python3 - <<'EOF'` is still python3). A body a shell reads is commands
   and stays, whatever stands in front of the shell (env bash <<EOF,
   timeout 5 sh <<EOF, VAR=1 bash -s <<EOF); so does one fed to a command
   not known here. The terminator line goes either way: it is a label, not
   a command. One whose terminator never comes is kept whole. *)
function WithoutHeredocBodies(const Cmd: string): string;
var
  Lines, Kept: TStringList;
  I, J, P, K: Integer;
  L, Delim: string;
  F: TInterpFind;
begin
  if Pos('<<', Cmd) = 0 then Exit(Cmd);
  Lines := TStringList.Create;
  Kept := TStringList.Create;
  try
    Lines.Text := StringReplace(Cmd, #13#10, #10, [rfReplaceAll]);
    I := 0;
    while I < Lines.Count do
    begin
      L := Lines[I];
      Kept.Add(L);
      Inc(I);
      P := Pos('<<', L);
      if (P = 0) or (Copy(L, P, 3) = '<<<') then Continue;
      K := P + 2;
      if (K <= Length(L)) and (L[K] = '-') then Inc(K);
      while (K <= Length(L)) and ((L[K] = ' ') or (L[K] = #9)) do Inc(K);
      Delim := '';
      while (K <= Length(L)) and
            not CharInSet(L[K], [' ', #9, ';', '&', '|', '<', '>', '(', ')']) do
      begin
        if not CharInSet(L[K], ['''', '"', '\']) then Delim := Delim + L[K];
        Inc(K);
      end;
      if Delim = '' then Continue;
      J := I;
      while (J < Lines.Count) and (Trim(Lines[J]) <> Delim) do Inc(J);
      if J >= Lines.Count then Continue;
      F.Name := '';
      F.HereKeep := False;
      if (not ScanShell(L, 0, F)) and F.HereKeep then
        Lines.Delete(J)        { the body is commands: read on, line by line }
      else
        I := J + 1;
    end;
    Kept.LineBreak := #10;
    Result := Kept.Text;
  finally
    Kept.Free;
    Lines.Free;
  end;
end;

function ShellStartsInterpreter(const Cmd: string; out Name: string): Boolean;
var
  F: TInterpFind;
begin
  F.Name := '';
  F.HereKeep := False;
  Result := ScanShell(WithoutHeredocBodies(Cmd), 0, F);
  if Result then Name := F.Name
  else Name := '';
end;

const
  InterpreterRemedy =
    'Write it as a shell script and use the file tools instead; or the operator ' +
    'can set shell_backend to "docker" (the container is then the boundary) or ' +
    'turn sandbox.restrict_to_workspace off.';

{ The question, and on a no the refusal the model reads. }
function InterpreterGate(const Why, Question: string; out Reason: string): Boolean;
var
  Refusal: string;
begin
  Reason := '';
  Refusal := '';
  if Assigned(OnInterpreterAsk) then
    Result := OnInterpreterAsk(Why + ' ' + Question, Refusal)
  else
    Result := False;
  if Result then Exit;
  if Refusal = '' then
    Refusal := 'refused: this needs the user''s permission and nobody is here to ask.';
  Reason := Refusal + ' Why it asks: ' + Why + ' ' + InterpreterRemedy;
end;

function InterpreterScriptGate(const Lang: string; out Reason: string): Boolean;
begin
  Reason := '';
  if not InterpretersGated then Exit(True);
  Result := InterpreterGate(
    'restrict_to_workspace is on, and a ' + Lang + ' script is not read by the ' +
    'shell safety rules or held to the workspace.', 'Allow this script?', Reason);
end;

{ The same question for a shell command or script that starts one. }
function ShellInterpreterGate(const Cmd: string; out Reason: string): Boolean;
var
  Name: string;
begin
  Reason := '';
  if (not InterpretersGated) or not ShellStartsInterpreter(Cmd, Name) then Exit(True);
  Result := InterpreterGate(
    'restrict_to_workspace is on, and this starts ' + Name + ': what ' + Name +
    ' runs is not read by the shell safety rules or held to the workspace.',
    'Allow it?', Reason);
end;

function CheckShellText(const Cmd, BacktickInput: string; out Reason: string;
                        PowerShell, SkipTextRules: Boolean;
                        AnsiCDone: Boolean = False): Boolean;
var
  Hit, Path, Decoded, Why, Which: string;
  HitPos: Integer;
  AnsiC: Boolean;
begin
  Reason := '';
  if Trim(Cmd) = '' then
  begin
    Reason := 'refused: empty command';
    Exit(False);
  end;

  if GPolicy.ShellDenyEnabled then
  begin
    (* $'...' is read as what it decodes to: `$'a\nb'` is an argument with a
       newline in it, `$'\x72\x6d' -rf x` is rm. The command as decoded goes
       through every rule here, and the command as written through every
       rule but the blunt $' one. One that cannot be decoded is refused by
       that rule as before. PowerShell keeps the blunt rule. *)
    AnsiC := AnsiCDone;
    if (not PowerShell) and (not AnsiCDone) and (Pos('$''', Cmd) > 0) and
       DecodeAnsiCQuoting(Cmd, Decoded) then
    begin
      AnsiC := True;
      if (Decoded <> Cmd) and
         not CheckShellText(Decoded, Decoded, Reason, False, SkipTextRules, True) then
      begin
        Reason := Reason + ' (read with its $''...'' quoting decoded)';
        Exit(False);
      end;
    end;
    if MatchesAnyTokenForbid(BlankAllowedCommands(Cmd, Why, Which), Hit) then
    begin
      if (Hit = 'chmod') or (Hit = 'kill') or (Hit = 'pkill') or (Hit = 'killall') then
      begin
        Reason := ProcessOrModeRefusal(Hit, Why, Which);
        Exit(False);
      end;
      Reason := 'refused: command contains forbidden token "' + Hit +
                '" (built-in shell denylist; toggle off via sandbox.shell_deny_enabled=false ' +
                'in config.json -- strongly discouraged). Rewrite without "' + Hit + '". ' +
                'To DELETE or MOVE a file, call apply_patch with a `patch` argument (note the ' +
                'arg name) holding a "*** Begin Patch" / "*** Delete File: <path>" (or ' +
                '"*** Move to: <path>") / "*** End Patch" body -- that is the sanctioned ' +
                'rm/mv here. To clear BUILD ARTIFACTS (.o files, binaries), run a Makefile ' +
                'target such as `make clean`: make runs its own rm inside the build, which is ' +
                'allowed. For other file work use the dedicated tools: read_file / ' +
                'write_file / append_file / edit_file / find_files / grep_files.';
      Exit(False);
    end;
    if MatchesAnySubstring(Cmd, BacktickInput, Hit, HitPos, PowerShell, SkipTextRules,
                           AnsiC) then
    begin
      (* Wording only: bash arithmetic $((...)) is refused by the "$(" rule
         and was called command substitution, which it is not. *)
      if (Hit = '$(') and not PowerShell and (HitPos > 0) and
         (Copy(Cmd, HitPos, 3) = '$((') then
        Reason := 'refused: command contains forbidden pattern "' + Hit +
                  '" (arithmetic expansion $((...)), which the rule against command ' +
                  'substitution also catches because it starts with "$("; built-in ' +
                  'shell denylist). '
      else
      Reason := 'refused: command contains forbidden pattern "' + Hit +
                '" (' + DescribeForbiddenPattern(Hit) + '; built-in shell denylist). ';
      if PowerShell and (PowerShellAlternative(Hit) <> '') then
        Reason := Reason + 'Rewrite without "' + Hit + '".' + PowerShellAlternative(Hit)
      else
        Reason := Reason + 'Rewrite without "' + Hit + '" -- the dedicated file tools, or a plain ' +
                  'command (e.g. `yes X | head -N` instead of a $(...) loop), usually cover it.';
      if (Copy(Hit, 1, 1) = '|') and InsideQuotes(Cmd, HitPos) then
        Reason := Reason + QuotedPipeHint(Trim(Copy(Hit, 2, MaxInt)));
      Exit(False);
    end;
    if DdWritesOutfile(Cmd) then
    begin
      Reason := 'refused: `dd` with an of= operand performs a raw device/file ' +
                'overwrite (dd options are order-independent, so this is caught ' +
                'regardless of argument order). To write a file use write_file; ' +
                'imaging a real device is not something to run from a chat session.';
      Exit(False);
    end;
    if PipesIntoInterpreter(Cmd, Hit, HitPos) then
    begin
      Reason := 'refused: command pipes into a language interpreter ("' + Hit +
                '") -- a decode-and-run pipeline (e.g. `curl ... | ' + Hit + '` or ' +
                '`base64 -d | ' + Hit + '`) executes arbitrary code the denylist never ' +
                'sees. Run the intended program directly, or fetch with web_fetch and ' +
                'write the file with write_file instead of piping to a shell.';
      if InsideQuotes(Cmd, HitPos) then
        Reason := Reason + QuotedPipeHint(Hit);
      Exit(False);
    end;
  end;

  if not CheckWorkspaceRules(Cmd, Reason) then Exit(False);

  Result := True;
end;

(* The denylist and the workspace rules over a command. A PowerShell
   script is read twice: as written, and as PowerShell reads its words
   (PowerShellUnescaped), so r`m victim.txt is the rm it runs and a path
   spelled with escapes is the path it opens. The rules PowerShell reads
   differently ($(, ${, the backtick) are judged on the original only,
   where PowerShellLiteralText can tell code from text. And a command
   name PowerShell computes -- & ('r'+'m'), & "r$x", & $(...) -- is
   refused, since no word in the script is the command it runs. *)
function CheckShell(const Cmd, BacktickInput: string; out Reason: string;
                    PowerShell: Boolean = False): Boolean;
var
  Norm: string;
begin
  Result := CheckShellText(Cmd, BacktickInput, Reason, PowerShell, False);
  if (not Result) or (not PowerShell) then Exit;
  if GPolicy.ShellDenyEnabled and PowerShellComputedCall(Cmd) then
  begin
    Reason := 'refused: the script calls a command whose name PowerShell builds ' +
              '(& or . followed by ( ), $( ) or a double-quoted string with a $ in it; ' +
              'built-in shell denylist), so the denylist cannot see which command runs. ' +
              'Call the command by its name or by a literal path, e.g. & ''C:\Tools\x.exe''.';
    Exit(False);
  end;
  Norm := PowerShellUnescaped(Cmd);
  if Norm <> Cmd then
  begin
    Result := CheckShellText(Norm, Norm, Reason, True, True);
    if not Result then
      Reason := Reason + ' (read with PowerShell''s backtick escapes resolved: ' +
                'PowerShell runs r`m as rm)';
  end;
end;

function ShellAllowed(const Cmd: string; out Reason: string): Boolean;
var
  Shell: string;
begin
  { The denylist reads the shell; an interpreter's here-document program is
    not shell. The workspace rules still read everything. }
  Shell := SkipInterpreterHeredocs(Cmd);
  Result := CheckShell(Shell, Shell, Reason) and
            ((Shell = Cmd) or CheckWorkspaceRules(Cmd, Reason));
  { Last, so that a command the rules refuse anyway is never asked about. }
  if Result then Result := ShellInterpreterGate(Cmd, Reason);
end;

function InterpreterScriptAllowed(const Code: string; out Reason: string): Boolean;
begin
  Reason := '';
  if Trim(Code) = '' then
  begin
    Reason := 'refused: empty script';
    Exit(False);
  end;
  Result := CheckWorkspaceRules(Code, Reason);
end;

function PreparePowerShellForExecution(var Code: string; out Reason: string): Boolean;
begin
  (* The denylist as PowerShell reads it: $(, ${name} and the backtick are
     refused only as text it hands on (see MatchesAnySubstring), and a
     refusal names the PowerShell way. Code is left as it is: "`n" is
     PowerShell's newline, so -split "`n" no longer needs rewriting. *)
  Result := CheckShell(Code, Code, Reason, True);
  if Result then Result := ShellInterpreterGate(Code, Reason);
end;

initialization
  { Defaults match TConfig.Create -- sandbox is off, denylist is on.
    Real values land via Configure() during command startup. }
  GPolicy.RestrictToWorkspace       := False;
  GPolicy.AllowReadOutsideWorkspace := False;
  GPolicy.ShellDenyEnabled          := True;
  GWorkspace := '';

end.
