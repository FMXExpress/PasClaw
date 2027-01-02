{
  Agent -- chat with the assistant.

  Two modes:
    pasclaw agent -m "single query"   one-shot
    pasclaw agent                     interactive

  Always wires the built-in tools registry (fs_read, fs_write, fs_list,
  shell_exec). Falls back to an offline preview if no provider is configured.
}
unit PasClaw.Cmd.Agent;
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

function Cmd_Agent_Run(const Argv: array of string): Integer;

(* `pasclaw acp` -- PasClaw as an Agent Client Protocol agent over stdio,
   for Zed and any other ACP client. Same tools, permission rules, sessions
   and modes as `pasclaw agent`; the protocol lives in PasClaw.ACP. *)
function Cmd_ACP_Run(const Argv: array of string): Integer;

implementation

uses
  PasClaw.Workspaces,
  PasClaw.Agent.Guide,     { GuideTurnLogPath -- the per-model guide log }
  SysUtils, Classes,
  PasClaw.Config, PasClaw.Utils, PasClaw.CliUI, PasClaw.LineEdit, PasClaw.Logger,
  PasClaw.Permissions,        { TAskAnswer -- the REPL's permissions asker }
  PasClaw.Config.Guide,       { GuideTurnStatsJSON -- a guided turn's stats line }
  PasClaw.Memory.AutoDistill,
  PasClaw.Memory.Facts.Embed,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Factory,
  PasClaw.Tools.Registry,
  PasClaw.Tools.FS,
  PasClaw.Tools.Shell,
  PasClaw.Tools.ExecuteCode,
  PasClaw.Tools.Memory,
  PasClaw.Tools.KB,
  PasClaw.Tools.DelphiBuild,
  PasClaw.Tools.SessionSearch,
  PasClaw.Tools.PlanWrite,
  PasClaw.Tools.Worktree,
  PasClaw.Cmd.Attach,         { --attach: the terminal as a gateway client }
  PasClaw.Agent.SuggestLocal, { TerminalSuggestion -- the next prompt's grey guess }
  PasClaw.Client.Api,         { TChatTurnOptions -- what an attached turn asks for }
  PasClaw.Tools.SendMessage,
  PasClaw.Tools.DB,
  PasClaw.Tools.Cron,
  PasClaw.Projects.Tools,
  PasClaw.Agents.Tools,           { agent -- standing agents and their mailbox }
  PasClaw.Tools.WebSearch,
  PasClaw.Search.Factory,
  PasClaw.Tools.WebFetch,
  PasClaw.Tools.MemoryFetch,
  PasClaw.Tools.Vault,
  PasClaw.Tools.OutputCache,
  PasClaw.Tools.ToolLoop,
  PasClaw.Agent.Compact,
  PasClaw.Agent.Prune,
  PasClaw.MCP.Bridge,
  PasClaw.MCP.Disclosure,   { tool_search must exist even with --no-mcp }
  PasClaw.MCP.Elicit,       { the REPL answers MCP elicitation at the keyboard }
  PasClaw.Skills.Loader,
  PasClaw.Skills.Slash,       { /name -> prompt skill expansion in the REPL }
  PasClaw.Skills.Manage,
  PasClaw.Skills.Disclosure,
  PasClaw.Agent.SkillDistiller,
  PasClaw.Agent.Mode,
  PasClaw.Agent.Prompt,
  PasClaw.Agent.Subagent,
  PasClaw.Agent.SubagentBg,
  PasClaw.Agent.AutoRouter,
  PasClaw.Agent.AutoRouter.Apply,
  PasClaw.Agent.Advisor,           { advisor tool, --advisor, /advisor }
  PasClaw.Session.Store,
  PasClaw.Tools.Sandbox,
  PasClaw.Shell.Backend,           { StartShellSession / CloseShellSession +
                                     SetCurrentSessionId -- so the
                                     active shell backend (docker, ssh,
                                     local) knows which session is
                                     running and dispatches Exec to the
                                     right container. }
  PasClaw.Shell.Backend.Factory,   { InstallShellBackend -- called once
                                     from Cmd_Agent_Run with the loaded
                                     Cfg + the optional --backend
                                     override. Sets the process-wide
                                     active backend. }
  PasClaw.Identity,
  PasClaw.Agent.Steering,
  PasClaw.Checkpoints,
  PasClaw.Agent.Goals,
  PasClaw.Markdown.Render,
  SyncObjs,
  PasClaw.JSON,
  PasClaw.ACP;                     { the Agent Client Protocol, for `pasclaw acp` }

{ Every path that creates a persisted session goes through here, so the
  profile stamp cannot be forgotten on one of them. Codex on #551 caught
  exactly that: the stamp started life inline in RunInteractive, which left
  `agent --session <id> -m ...` and interactive /new writing sessions with no
  profile -- and an unstamped session resumes under the ambient profile,
  silently dropping the sandbox it was created under.

  Only stamps when empty: a session records the profile it was CREATED under
  and keeps it, so an explicit --profile for one invocation does not rewrite
  the binding. }
function NewStampedSession(const Id: string; const Cfg: TConfig): TSession;
begin
  Result := TSession.Create(Id);
  if Result.Meta.Profile = '' then Result.Meta.Profile := Cfg.ProfileName;
end;

{ ', profile X' for the session banner, or '' when the session runs on
  stock defaults -- no profile line for the case that needs no words. }
function ProfileSuffix(const Name: string): string;
begin
  if Name = '' then Result := '' else Result := ', profile ' + Name;
end;

const
  { How this command's step-limit notice says to raise the limit. }
  AgentRaiseLimitHint = '--max-iterations N, or `max_iterations` in config';

type
  (* --orient / --no-orient: per-invocation override of
     Cfg.OrientTaskAware (task-aware MEMORY slicing, PasClaw.Agent.Orient).
     ooUnset = leave whatever config.json / the profile resolved to;
     ooOn = force task-aware slicing on for this run; ooOff = force whole-
     file injection. The feature ships off on every profile, so --orient
     is the normal way to try it without editing config.json. *)
  TOrientOverride = (ooUnset, ooOn, ooOff);

  TAgentArgs = record
    Message:       string;
    Model:         string;
    Provider:      string;
    SystemPrompt:  string;
    Thinking:      string;
    MaxTokens:     Integer;
    MaxIterations: Integer;
    MaxIterationsSet: Boolean;   { --max-iterations was given, even at the default }
    NoTools:       Boolean;
    NoMCP:         Boolean;
    NoHashline:    Boolean;
    { --attach -- be a client of the running gateway instead of running a
      loop here (PasClaw.Cmd.Attach). cli.attach in config can make this
      the default; the flag forces it for one run and fails when no
      gateway is up. }
    Attach:        Boolean;
    { --no-plan -- opt out of the workspace/PLAN.md auto-pickup
      added in PR-cycle "pasclaw plan / pasclaw build" Phase 2.
      Default False; when True, BuildActivePlanSection emits empty
      so PLAN.md is ignored for this run. Cmd.Build also reads this
      from A.Forwarded to skip its post-success archival step. }
    NoPlan:        Boolean;
    { --goal-objective "<text>" -- Phase 3 of the plan/build pairing.
      When non-empty in the one-shot -m path, RunSingleTurnGoalDriven
      drives the Ralph judge loop (PasClaw.Agent.Goals.TGoalRunner)
      against the objective instead of doing a single-shot turn. Empty
      -> single-shot. Set by Cmd.Build --goal after parsing PLAN.md's
      "## Goal" section. Interactive mode does NOT consume this --
      operators in REPL use the /goal slash command instead. }
    GoalObjective: string;
    { --goal-max-iters N -- override the Ralph budget for the
      --goal-objective driver. Defaults to
      PasClaw.Agent.Goals.DefaultGoalMaxIter. Ignored when
      GoalObjective is empty. }
    GoalMaxIters:  Integer;
    { Session id to resume. Empty (the default) = interactive mode
      auto-allocates a fresh id and persists from turn 1, so a Ctrl-C
      / crash never drops the conversation. Non-empty AND existing on
      disk = load history + system-prompt override from
      workspace/sessions/<id>.json. Non-empty AND missing on disk =
      create that session id with empty history (so a script can
      pre-seed an id like "daily-2026-06-01"). Alongside -m it makes
      RunSingleTurn one turn ON that session: the stored history is
      sent, and the prompt, tool history and reply are added to it --
      which is also what lets scripted callers (notably `pasclaw
      profile bench`, PR #292 P1) read back per-turn stats. Callers
      that don't pass --session keep the original "single turns
      aren't persisted" behaviour. }
    Session:       string;
    { --scenarios <dir> -- held-out checks run after the final answer
      (PasClaw.Agent.Verify); overrides config verification.scenarios. }
    Scenarios:     string;
    { --backend local|docker. Empty = use Cfg.ShellBackend. Override
      is per-invocation; we don't persist it to config. }
    BackendOverride: string;
    (* --quiet / -q: machine-friendly output. RunSingleTurn drops the
       `assistant (provider/model):` header, every tool-call /
       tool-result preview line, and the trailing dim
       [tokens in=... out=... iters=...] line, leaving only the
       assistant's final reply on stdout (followed by a single
       newline). PrintBanner is also skipped at the dpr level via
       IsQuietInvocation. Designed for Replicate / Lambda / curl
       pipelines where the caller wants the model's answer as the
       sole stdout payload. Interactive mode ignores this; quiet
       only makes sense for one-shot -m. *)
    Quiet: Boolean;
    (* --verbose / --brief: controls how much of each tool call's args and
       result is echoed. Verbose (the default) shows a generous preview so you
       can see what the agent is actually doing -- close to what --debug gives,
       minus the HTTP/provider chatter. --brief clips back to a short one-liner
       per call; --quiet (above) suppresses the per-tool lines entirely and
       wins over both. *)
    Verbose: Boolean;
    (* --mode plan|build|improve (PR #290). Default Build (full tool access).
       Plan refuses tcMutating tools at dispatch time -- the model gets
       analysis-only access. The interactive loop also re-checks the
       current value before each turn so an in-session /mode switch
       takes effect immediately. *)
    Mode: TPasClawMode;
    (* --profile <name> (PR #291). Overrides PASCLAW_PROFILE / the
       config.json "profile" field for this invocation. Empty string
       means "fall through to the env var / config.json / no-profile
       chain". *)
    Profile: string;
    { --orient / --no-orient override of Cfg.OrientTaskAware. See
      TOrientOverride. ooUnset = honour config/profile. }
    OrientOverride: TOrientOverride;
    { --advisor <[provider:]model> / --no-advisor: the second model the
      agent may consult (PasClaw.Agent.Advisor), for this run. }
    Advisor:       string;
    NoAdvisor:     Boolean;
  end;

  TLoopHandlers = class
    Quiet: Boolean;    { when True, OnToolCall / OnToolResult emit nothing.
                         Set by Cmd_Agent_Run before passing to BuildLoopConfig
                         so machine-friendly callers (-q / --quiet) get the
                         assistant reply on stdout with no per-tool decoration. }
    Verbose: Boolean;  { when True (the default), show a generous preview of
                         each call's args + result; when False (--brief), clip
                         to a short one-liner. Ignored under Quiet. }
    MetaRef: PSessionMeta; { the persisted session's meta, when there is one.
                             Compaction flushes working state into it before
                             dropping history; nil (one-shot runs) disables
                             the flush, not the compaction. }
    Interactive: Boolean; { True only in the line REPL, where a human is at
                            the keyboard. One-shot / piped runs leave it
                            False and an "ask" rule then refuses. }
    procedure OnToolCall(const Name, ArgsJSON: string);
    procedure OnToolResult(const Name, ResultText, Err: string);
    procedure OnBeforeCompact(const Messages: array of TMessage);
    { Permissions asker for the line REPL: prints the request and reads
      one line -- y/once, s/session, anything else denies. }
    function AskPermission(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
    procedure OnBeforePrune(const Messages: array of TMessage);
    { The turn's counters as it runs, into the session's meta.stats: the
      meta the turn will save, and the file on disk now, so a long turn's
      tokens (and cost) can be watched while it runs. }
    function OnRunningStats(const Usage: TUsageInfo;
                            ToolCalls, TruncatedBytes: Int64): Boolean;
  end;

const
  BriefPreviewChars   = 200;    { --brief: a terse one-liner per call/result   }
  VerbosePreviewChars = 2000;   { default: fuller args/results, close to --debug }

{ Clip S to Max chars, appending an ellipsis when truncated. Byte-oriented like
  the previous inline Copy() -- a multi-byte codepoint may straddle the cut, but
  the terminal tolerates it and this matches the pre-existing behaviour. }
function PreviewCap(const S: string; Max: Integer): string;
begin
  if Length(S) <= Max then Result := S
  else Result := Copy(S, 1, Max) + '…';
end;

(* Fired by CompactMessages with the FULL history, just before the
   older half is summarised away. UpdateWorkingStateAfterTurn normally
   runs at end of turn -- so a mid-turn compaction used to drop tool
   calls the working state had never seen, and the paths they edited
   were gone from the transcript AND from the snapshot built to
   outlive it. Flushing here closes that gap. Persisting is left to
   the ordinary end-of-turn PersistSession; this only updates the
   in-memory meta the turn will save anyway. *)
procedure TLoopHandlers.OnBeforeCompact(const Messages: array of TMessage);
var
  Arr: TMessageArray;
  i: Integer;
begin
  if MetaRef = nil then Exit;
  SetLength(Arr, Length(Messages));
  for i := 0 to High(Messages) do Arr[i] := Messages[i];
  UpdateWorkingStateAfterTurn(MetaRef^, Arr);
  { And the record, as the gateway's compaction hook keeps it: the full
    history goes to the transcript log now, while it still exists, and
    the count is marked stale so the end-of-turn save (RecordAndSave)
    re-anchors on the compacted array instead of indexing the old one. }
  LogSessionTurn(MetaRef^, Arr);
  MetaRef^.LogPending := True;
end;

(* Save a session the CLI ran a turn on, with its record: the messages the
   transcript log does not hold yet are appended first. The log is what
   session_search and session_read read, so a turn saved without it
   would be missing from both once the session has a log (from the
   gateway or the TUI). *)
procedure RecordAndSave(S: TSession);
begin
  if S = nil then Exit;
  LogSessionTurn(S.Meta, S.Messages);
  S.Save;
end;

(* Fired by PruneMessages just before it deletes anything.

   Pruning removes messages from the history the turn will persist, so
   the deleted turns leave the session file and every export of it.
   That is right for the LIVE file -- it is the resume state, and a
   resume that replayed the pruned messages would undo the prune -- but
   the record of what the agent actually saw should not be a casualty
   of context management. So the transcript is copied once, on the
   first prune, to <id>.orig.json; `session export --full` reads it
   back. Once, because the point is the ORIGINAL: a copy taken on the
   second prune is already missing what the first one removed. *)
procedure TLoopHandlers.OnBeforePrune(const Messages: array of TMessage);
begin
  if MetaRef = nil then Exit;          { one-shot run: no session file }
  if ArchiveSessionOnce(MetaRef^.Id) then
    LogInfo('session: archived %s before its first prune', [MetaRef^.Id]);
end;

function TLoopHandlers.OnRunningStats(const Usage: TUsageInfo;
                                      ToolCalls, TruncatedBytes: Int64): Boolean;
var
  D: TSessionStats;
begin
  Result := False;
  if MetaRef = nil then Exit;          { one-shot run: no session file }
  D := Default(TSessionStats);
  D.InputTokens          := Usage.InputTokens;
  D.OutputTokens         := Usage.OutputTokens;
  D.CacheReadTokens      := Usage.CacheReadTokens;
  D.CacheCreatedTokens   := Usage.CacheCreatedTokens;
  D.ToolCalls            := ToolCalls;
  D.TruncationBytesSaved := TruncatedBytes;
  { The meta in memory is what the end-of-turn save writes, so it holds
    the counters whatever happens to the file write below. }
  AddSessionStats(MetaRef^.Stats, D);
  AddSessionFileStats(MetaRef^.Id, D, MetaRef^.Model, MetaRef^.Provider);
  Result := True;
end;

function TLoopHandlers.AskPermission(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
var
  Line, Res: string;
begin
  { No terminal to ask on: nobody answered, which is not a no. }
  Result := aaNobody;
  if not Interactive then Exit;
  Result := aaDeny;
  Res := Resource;
  if Length(Res) > 160 then Res := Copy(Res, 1, 157) + '...';
  if Res <> '' then Res := '  ' + Ansi.Dim + Res + Ansi.Reset;
  (* One prompt at a time. The loop dispatches tool calls in parallel, so
     two ask-gated calls in one batch arrive here on two threads, both
     printing to the same terminal and both calling ReadLn on the same
     stdin: the prompts interleave and whichever thread the OS hands the
     line to consumes it, which need not be the one whose prompt the
     operator was answering. (Codex P1 on #611.) *)
  BeginInteractiveAsk;
  try
    PrintLn('');
    PrintLn(Ansi.Bold + 'permission: ' + Ansi.Reset + ToolName + Res);
    PrintLn(Ansi.Dim + '  (' + Reason + ')' + Ansi.Reset);
    { The exact action: the tool and every argument it was called with. }
    PrintLn(PermissionActionText(ToolName, ArgsJSON));
    Print('  allow [y]once / [s]ession / [n]o > ');
    if EOF then begin Result := aaNobody; Exit; end;
    ReadLn(Line);
    Line := LowerCase(Trim(Line));
    if (Line = 'y') or (Line = 'yes') or (Line = 'once') then Result := aaAllowOnce
    else if (Line = 's') or (Line = 'session') or (Line = 'always') then Result := aaAllowSession;
  finally
    EndInteractiveAsk;
  end;
end;

procedure TLoopHandlers.OnToolCall(const Name, ArgsJSON: string);
var
  Cap: Integer;
begin
  if Quiet then Exit;
  if Verbose then Cap := VerbosePreviewChars else Cap := BriefPreviewChars;
  PrintLn(Ansi.Magenta + '› tool ' + Name + Ansi.Reset + ' ' + PreviewCap(ArgsJSON, Cap));
end;

procedure TLoopHandlers.OnToolResult(const Name, ResultText, Err: string);
var
  Cap: Integer;
begin
  if Quiet then Exit;
  if Err <> '' then
    PrintLn(Ansi.Red + '  ✗ ' + Err + Ansi.Reset)
  else
  begin
    if Verbose then Cap := VerbosePreviewChars else Cap := BriefPreviewChars;
    PrintLn(Ansi.Dim + '  ✓ ' + PreviewCap(ResultText, Cap) + Ansi.Reset);
  end;
end;

function DefaultAgentArgs: TAgentArgs;
begin
  { Whole-record zero first. This used to assign field by field and missed
    Mode, Attach, Session, BackendOverride and Profile -- the enum and the
    Boolean among them then held whatever the caller's stack did, so a run
    could come up in a mode, or attached, that nobody asked for. }
  Result := Default(TAgentArgs);
  Result.Message       := '';
  Result.Model         := '';
  Result.Provider      := '';
  Result.SystemPrompt  := '';
  Result.Thinking      := '';
  Result.MaxTokens     := 8192;   { see DefaultChatOptions in PasClaw.Providers.Types -- same rationale }
  Result.MaxIterations := 8;
  Result.NoTools       := False;
  Result.NoMCP         := False;
  Result.NoHashline    := False;
  Result.NoPlan        := False;
  Result.GoalObjective := '';
  Result.GoalMaxIters  := 0;  { 0 = use DefaultGoalMaxIter }
  Result.Quiet         := False;
  Result.Verbose       := True;   { fuller tool-call previews by default }
  Result.OrientOverride := ooUnset;
end;

(* What an attached turn should ask the gateway for, from the flags this
   run was given -- and, in Unsupported, the flags a gateway turn cannot
   carry at all.

   An attached turn used to send the message and nothing else. The gateway
   treats a request with no mode as build mode, so `pasclaw agent --attach
   --plan` ran with mutating tools exposed -- the opposite of what --plan
   is for -- and --model, --system, --max-tokens and --no-tools were
   dropped the same way. The five the chat endpoint takes per request are
   forwarded; the rest are refused by name, because quietly running
   `--attach --provider x` on the gateway's provider changes what the
   command means. Display-only flags (--quiet, --verbose, --brief) stay
   local and are fine. (Codex P1 on #613.) *)
function AttachTurnOptions(const A: TAgentArgs; out Unsupported: string): TChatTurnOptions;
var
  D: TAgentArgs;

  procedure Refuse(const Flag: string);
  begin
    if Unsupported <> '' then Unsupported := Unsupported + ', ';
    Unsupported := Unsupported + Flag;
  end;

begin
  D := DefaultAgentArgs;
  Result := Default(TChatTurnOptions);
  Unsupported := '';
  if A.Mode <> pmBuild then Result.Mode := ModeName(A.Mode);
  Result.Model  := A.Model;
  Result.System := A.SystemPrompt;
  if A.MaxTokens <> D.MaxTokens then Result.MaxTokens := A.MaxTokens;
  Result.NoTools := A.NoTools;

  if A.Provider <> '' then Refuse('--provider');
  if A.Thinking <> '' then Refuse('--thinking');
  if A.MaxIterations <> D.MaxIterations then Refuse('--max-iterations');
  if A.NoMCP then Refuse('--no-mcp');
  if A.NoHashline then Refuse('--no-hashline');
  if A.NoPlan then Refuse('--no-plan');
  if A.OrientOverride <> ooUnset then Refuse('--orient/--no-orient');
  if (A.GoalObjective <> '') or (A.GoalMaxIters <> D.GoalMaxIters) then
    Refuse('--goal-objective/--goal-max-iters');
  if A.BackendOverride <> '' then Refuse('--backend');
  if A.Profile <> '' then Refuse('--profile');
  { The gateway's own advisor setting answers an attached turn. }
  if (A.Advisor <> '') or A.NoAdvisor then Refuse('--advisor/--no-advisor');
end;

function ParseArgs(const Argv: array of string; var A: TAgentArgs): Boolean;
var
  i: Integer;
begin
  Result := True;
  A := DefaultAgentArgs;
  i := 0;
  while i <= High(Argv) do
  begin
    if (Argv[i] = '-m') or (Argv[i] = '--message') then
    begin
      if i = High(Argv) then Exit(False);
      A.Message := Argv[i + 1]; Inc(i, 2); Continue;
    end;
    if Argv[i] = '--model'    then begin if i = High(Argv) then Exit(False); A.Model := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--provider' then begin if i = High(Argv) then Exit(False); A.Provider := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--system'   then begin if i = High(Argv) then Exit(False); A.SystemPrompt := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--thinking' then begin if i = High(Argv) then Exit(False); A.Thinking := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--max-tokens'     then begin if i = High(Argv) then Exit(False); A.MaxTokens     := StrToIntDef(Argv[i + 1], A.MaxTokens);     Inc(i, 2); Continue; end;
    if Argv[i] = '--max-iterations' then begin if i = High(Argv) then Exit(False); A.MaxIterations := StrToIntDef(Argv[i + 1], A.MaxIterations); A.MaxIterationsSet := True; Inc(i, 2); Continue; end;
    if Argv[i] = '--no-tools'    then begin A.NoTools    := True; Inc(i); Continue; end;
    if Argv[i] = '--no-mcp'      then begin A.NoMCP      := True; Inc(i); Continue; end;
    if Argv[i] = '--no-hashline' then begin A.NoHashline := True; Inc(i); Continue; end;
    if Argv[i] = '--attach'      then begin A.Attach     := True; Inc(i); Continue; end;
    if Argv[i] = '--orient'      then begin A.OrientOverride := ooOn;  Inc(i); Continue; end;
    if Argv[i] = '--no-orient'   then begin A.OrientOverride := ooOff; Inc(i); Continue; end;
    if Argv[i] = '--no-plan'     then begin A.NoPlan     := True; Inc(i); Continue; end;
    if Argv[i] = '--goal-objective' then begin if i = High(Argv) then Exit(False); A.GoalObjective := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--goal-max-iters' then begin if i = High(Argv) then Exit(False); A.GoalMaxIters := StrToIntDef(Argv[i + 1], A.GoalMaxIters); Inc(i, 2); Continue; end;
    if (Argv[i] = '--quiet') or (Argv[i] = '-q') then begin A.Quiet := True; Inc(i); Continue; end;
    if Argv[i] = '--verbose'     then begin A.Verbose := True;  Inc(i); Continue; end;
    if Argv[i] = '--brief'       then begin A.Verbose := False; Inc(i); Continue; end;
    if Argv[i] = '--session'     then begin if i = High(Argv) then Exit(False); A.Session := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--scenarios'   then begin if i = High(Argv) then Exit(False); A.Scenarios := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--backend'     then begin if i = High(Argv) then Exit(False); A.BackendOverride := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--mode'        then
    begin
      if i = High(Argv) then Exit(False);
      if not ParseMode(Argv[i + 1], A.Mode) then
      begin
        PrintLnErr('invalid --mode "' + Argv[i + 1] + '" (expected plan|build|improve)');
        Exit(False);
      end;
      Inc(i, 2); Continue;
    end;
    if Argv[i] = '--plan'        then begin A.Mode := pmPlan;  Inc(i); Continue; end;
    if Argv[i] = '--build'       then begin A.Mode := pmBuild; Inc(i); Continue; end;
    if Argv[i] = '--profile'     then begin if i = High(Argv) then Exit(False); A.Profile := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--advisor'     then begin if i = High(Argv) then Exit(False); A.Advisor := Argv[i + 1]; Inc(i, 2); Continue; end;
    if Argv[i] = '--no-advisor'  then begin A.NoAdvisor := True; Inc(i); Continue; end;
    Inc(i);
  end;
end;

function PickProvider(Cfg: TConfig; const A: TAgentArgs;
                      out Provider: ILLMProvider; out Err: string): Boolean;
var
  Name: string;
begin
  if A.Provider <> '' then Name := A.Provider else Name := Cfg.DefaultProvider;
  if Name = '' then
  begin
    Err := 'no provider configured';
    Exit(False);
  end;
  Result := NewProviderFromConfig(Cfg, Name, Provider, Err);
end;

function NewBuiltinRegistry(UseHashline: Boolean = True;
                            EnableVault: Boolean = False;
                            EnableWebSearch: Boolean = False;
                            EnableWebFetch: Boolean = False;
                            EnableOutputCache: Boolean = False;
                            EnableCron: Boolean = False;
                            const DBConfigJSON: string = '';
                            EnableDesktopTools: Boolean = False;
                            EnableWorktree: Boolean = True): TToolRegistry;
var
  Skills: TSkillSpecArray;
begin
  Result := TToolRegistry.Create;
  RegisterFSTools(Result, UseHashline);
  RegisterShellTool(Result);
  RegisterExecuteCodeTool(Result);
  RegisterMemoryTools(Result);
  RegisterKBTools(Result);
  { delphi_build self-gates: registers only when a RAD Studio install is
    found (so it's invisible on non-Delphi hosts). Runs host-side, which is
    the point -- the compiler lives on the host even when shell_exec is in
    a docker container. }
  RegisterDelphiBuildTool(Result);
  RegisterSessionSearchTool(Result);
  { web_search registers only when a real provider is configured
    (Brave / Tavily / Perplexity / Gemini key, or SearXNG base URL).
    Callers compute the flag via PasClaw.Search.Factory's
    HasConfiguredWebSearchProvider and pass it here. The DDG scrape
    fallback is intentionally hidden from the model because DDG's
    bot-detection wall refuses non-browser TLS fingerprints in 2026. }
  if EnableWebSearch then RegisterWebSearchTool(Result)
  else                    LogWebSearchSkipOnce;
  { web_fetch is opt-in (Cfg.WebFetchEnabled). Off by default
    because picoclaw's model fetches URLs via shell+curl and we
    don't want to silently divert that traffic. Operators on
    container/sandboxed deploys without curl can flip this in
    config.json. }
  if EnableWebFetch then RegisterWebFetchTool(Result);
  { memory_fetch piggybacks on the same WebFetch enable: it uses
    the same HTTP machinery + SSRF gate, and an operator who's
    declined to enable URL fetching shouldn't get a second tool
    that also fetches URLs. }
  if EnableWebFetch then RegisterMemoryFetchTool(Result);
  { Vault tools register only when explicitly enabled -- callers pass
    Cfg.VaultToolsEnabled. Off-by-default per the onboarding opt-in
    flow; flipping the config flag (or re-running `pasclaw onboard`)
    is the way to turn it on. }
  if EnableVault then RegisterVaultTools(Result);
  { tool_output_get gets registered alongside the rest when the
    operator has flipped on Cfg.ToolOutputCap. The tool's only
    useful while truncation is active, so the flag gates both. }
  if EnableOutputCache then RegisterOutputCacheTool(Result);
  { cron tool: opt-in (Cfg.CronToolEnabled). Lets the model schedule an
    existing skill on a cron; off by default since it grants background
    autonomy. In `agent` there's no live scheduler, so additions apply the
    next time serve/gateway runs. }
  if EnableCron then RegisterCronTool(Result);
  (* task/rule: the desktop board. For an ORDINARY chat, opt-in
     (Cfg.DesktopToolsEnabled): the desktop clients drive the board over
     HTTP, and the tools are only for when you want the model to manage
     it. A standing agent's turn has them whatever the flag says: a team is
     these tools, and starting one is the opt-in. `project` is every
     chat's either way -- it is how any conversation builds an app. *)
  RegisterProjectTools(Result, not EnableDesktopTools);
  (* agent: standing agents and the mailbox between them. Gates itself on
     the loaded config rather than taking a parameter -- the same shape
     send_message uses below, and it keeps the CLI in step with `gateway`
     and `serve` without threading a flag through every caller of this
     function. Without it, an operator who set agent_tools_enabled got
     the tool on the gateway and silently nothing on the CLI. *)
  RegisterAgentTools(Result, not LoadConfig.AgentToolsEnabled);
  { plan_write registers when running in pmPlan mode (Cmd.Plan and
    `pasclaw agent --mode plan` both arrive here with the flag set).
    The tool is tcReadOnly even though it writes the one plan-meta
    file -- see PasClaw.Tools.PlanWrite for the rationale. }
  { Unconditional (Codex P1 on PR #595). This used to be gated on
    --mode plan, which left every other surface without the tool --
    fatal for SPACE mode, whose dispatch gate refuses mutating tools
    until plan_write succeeds: the refusal named a tool the registry
    did not carry, and the session was permanently read-only. The
    gateway makes the conditional unfixable in principle: its registry
    is built once at boot while the mode arrives per-request. And the
    tool is harmless everywhere -- tcReadOnly, one fixed path, and the
    PLAN.md it writes is picked up by the Active Plan section in every
    mode except pmPlan itself. }
  RegisterPlanWriteTool(Result);
  { git worktrees: worktree_create / list / remove, and the `worktree`
    argument on spawn / spawn_background. worktree.enabled (default on). }
  if EnableWorktree then RegisterWorktreeTools(Result);
  (* send_message gates itself: it registers only when config.json
     declares named channels (a "channels" array of name/kind/target
     entries), so there's no flag to thread through here. The model
     can only post to operator-declared targets -- see
     PasClaw.Tools.SendMessage. Paren-star delimiters because the
     literal braces of a JSON object example inside curly-brace
     comments terminate the comment early on dcc64; FPC tolerated
     it but Delphi closes on the first '}'. *)
  RegisterSendMessageTool(Result);
  { advisor: listed only while an advisor model is set -- config, --advisor,
    or /advisor in the REPL. Cmd_Agent_Run / Cmd_ACP_Run seed the settings
    from the loaded config and the flags before any registry is built. }
  RegisterAdvisorTool(Result, nil);
  { Install the configured db_* connections before RegisterSkills, which lists
    the db_* tools only when there is one. Process-global, so one call per
    surface suffices. }
  SetDBConfigFromJSON(DBConfigJSON);
  Skills := LoadSkillManifests(GetHome);
  RegisterSkills(Result, Skills);
end;

{ When the operator declared subagents in config.json, install the
  `spawn` tool into the registry -- once MCP tools have already been
  bridged in so subagents can include them in their allowlist.
  Returns the created spawn tool so the caller can `Free` it during
  cleanup; nil when no subagents are configured. }
function MaybeRegisterSpawnTool(Cfg: TConfig; Provider: ILLMProvider;
                                 Reg: TToolRegistry; const Model: string): TSpawnTool;
var
  Ctx: TSubagentContext;
  Specs: TSubagentSpecArray;
begin
  Result := nil;
  Specs := ResolveSubagentSpecs(Cfg);   { configured + built-in general-purpose; empty when disabled }
  if (Reg = nil) or (Length(Specs) = 0) then Exit;
  Ctx.Provider       := Provider;
  Ctx.Fallbacks      := ResolveFallbacks(Cfg, Ctx.FallbackModels);
  Ctx.ParentRegistry := Reg;
  Ctx.DefaultModel   := Model;
  Ctx.PromptCache    := Cfg.PromptCache;
  Ctx.Cfg            := Cfg;   { subagent inherits MCP progressive disclosure }
  Result := RegisterSpawnTool(Reg, Ctx, Specs);
end;

function MaybeRegisterBackgroundSpawnTools(Cfg: TConfig; Provider: ILLMProvider;
                                            Reg: TToolRegistry;
                                            const Model: string)
                                            : TBackgroundSpawnCoordinator;
var
  Ctx: TSubagentContext;
  Specs: TSubagentSpecArray;
begin
  Result := nil;
  Specs := ResolveSubagentSpecs(Cfg);
  { NOT gated on Specs: with subagents disabled this still registers
    shell_background and the handle verbs, which are shell tools.
    RegisterBackgroundSpawnTools skips only spawn_background. (Codex P2
    on #619.) }
  if Reg = nil then Exit;
  Ctx.Provider       := Provider;
  Ctx.Fallbacks      := ResolveFallbacks(Cfg, Ctx.FallbackModels);
  Ctx.ParentRegistry := Reg;
  Ctx.DefaultModel   := Model;
  Ctx.PromptCache    := Cfg.PromptCache;
  Ctx.Cfg            := Cfg;   { subagent inherits MCP progressive disclosure }
  Result := RegisterBackgroundSpawnTools(Reg, Ctx, Specs);
end;

function ConnectMCP(Cfg: TConfig; Reg: TToolRegistry; NoMCP: Boolean): TMCPClientList;
begin
  SetLength(Result, 0);
  if Reg = nil then Exit;
  if NoMCP then
  begin
    { --no-mcp still needs the disclosure surface. tool_search is the only
      way to load a deferred schema, and built-in long-tail deferral is on
      by default, so skipping this would hide spawn*/db_*/workflow_* AND
      remove the tool that reveals them -- undiscoverable, not just
      invisible (Codex P1, PR #547). Registering it also latches the
      deferral, so the two can never come apart. With no MCP clients,
      built-in deferral is the only reason for the tool, and the tool
      must not talk about MCP servers that will never start -- the
      --no-mcp entry does both (Codex P2 on #615). }
    RegisterBuiltinDisclosureTools(Reg, Cfg);
    Exit;
  end;
  Result := ConnectMCPServers(Cfg, Reg);
end;

function BuildLoopConfig(const Cfg: TConfig;
                         Provider: ILLMProvider; Reg: TToolRegistry;
                         const Model: string; const A: TAgentArgs;
                         Handlers: TLoopHandlers;
                         const TaskHint: string = ''): TToolLoopConfig;
begin
  { Function results of record type are as uninitialized as locals: any
    field this builder doesn't set (e.g. DisableProgressLedger) would read
    garbage and flip features at random on the CLI path. Same fix shape as
    the gateway/TUI Default-inits. }
  Result := Default(TToolLoopConfig);
  Result.Provider      := Provider;
  Result.Registry      := Reg;
  Result.Model         := Model;
  (* Plan mode runs on the plan model, when one is configured.

     plan_model existed nowhere until pruning needed a name for "the
     model that thinks rather than does" -- and a setting called
     plan_model that plan mode itself ignored would be a lie. An
     explicit --model still wins: it is the more specific instruction,
     and Model already carries it by the time we get here. *)
  if (A.Mode = pmPlan) and (Cfg.PlanModel <> '') and (A.Model = '') then
    Result.Model := Cfg.PlanModel;
  { --max-iterations, else config's max_iterations, else this command's
    own default (A.MaxIterations still holds it when no flag was given). }
  Result.MaxIterations := ResolveMaxIterations(A.MaxIterationsSet, A.MaxIterations,
                                               Cfg.MaxIterations, A.MaxIterations);
  Result.Parallel := True;
  { Held-out verification: --scenarios wins over config.verification. }
  if A.Scenarios <> '' then
    Result.ScenariosDir := ExcludeTrailingPathDelimiter(ExpandFileName(A.Scenarios))
  else
    Result.ScenariosDir := ResolveScenariosDir(Cfg);
  Result.VerifyMaxRounds := Cfg.Verification.MaxRounds;
  { Guided runs: config's "guide" block (the `guided` profile sets it). }
  Result.Guide := Cfg.Guide;
  if Cfg.Guide.Enabled then
    Result.GuideLog := GuideTurnLogPath(JoinPath(GetHome, ActiveWorkspaceName));
  { Permissions "ask" rules: the REPL asks at the keyboard; one-shot and
    piped runs (Handlers.Interactive = False) answer deny inside
    AskPermission, so the rule never quietly becomes allow. }
  if Handlers <> nil then
    Result.OnAsk := Handlers.AskPermission;
  { MCP elicitation (a server asking the user to fill in a form or visit a
    URL) is answered at the keyboard in the REPL only; one-shot and piped
    runs leave it nil and the request is declined with a note to the
    model. }
  if (Handlers <> nil) and Handlers.Interactive then
    Result.Elicitor := ConsoleElicitationHandler;
  Result.Fallbacks     := ResolveFallbacks(Cfg, Result.FallbackModels);
  Result.Options       := DefaultChatOptions;
  { ToolsEnabled tracks the registry we are about to hand RunToolLoop
    so the system prompt stays in sync with what the model can
    actually call. Reg is nil when --no-tools is set (RunBuilder
    passes nil; see Run* call sites above) -- deriving from the
    registry, not from A.NoTools, also handles the case where future
    callers nil out Reg for other reasons.

    TaskHint is the current user message where the call site has it
    (one-shot Prompt, the interactive Line, the goal turn's UserMsg)
    -- only consulted when Cfg.OrientTaskAware is on, in which case
    the MEMORY section slices to task-relevant sections instead of
    whole files. }
  Result.Options.SystemPrompt  := BuildSystemPrompt(Cfg, A.SystemPrompt,
                                                    Reg <> nil, TaskHint,
                                                    A.Mode, A.NoPlan);
  Result.Mode := A.Mode;
  { --thinking for this run, else config.json's "thinking" }
  if Trim(A.Thinking) <> '' then
    Result.Options.ThinkingLevel := NormalizeThinkingLevel(A.Thinking)
  else
    ApplyThinkingConfig(Result.Options);
  if A.MaxTokens > 0 then Result.Options.MaxTokens := A.MaxTokens;
  { Prompt caching threads through TChatOptions so each provider
    builder can decide what to emit (Anthropic: cache_control on
    system + last tool; OpenAI: prompt_cache_key). CacheKey is set
    per-turn in RunInteractive (it's the persistent session id);
    RunSingleTurn leaves it empty since one-shots aren't worth
    keying. }
  ApplyPromptCacheConfig(Result.Options, Cfg.PromptCache);
  { Identity for the CLI path. $USER on POSIX, %USERNAME% on Windows;
    falls back to 'local' so the canonical id is never empty. Channels
    + gateway override this with their platform-specific sender. }
  Result.Identity := MakeIdentity('cli',
    GetEnvironmentVariable({$IFDEF MSWINDOWS}'USERNAME'{$ELSE}'USER'{$ENDIF}));
  if Result.Identity.UserId = '' then Result.Identity.UserId := 'local';
  Result.OnText        := nil;
  Result.OnToolCall    := Handlers.OnToolCall;
  Result.OnToolResult  := Handlers.OnToolResult;
  { Conversation-history compaction: on by default, tunable via the
    "compaction" block in config.json. The tool loop only pays the
    cost of a summariser round when the running history actually
    trips the threshold, so short conversations are unaffected. }
  Result.CompactEnabled := Cfg.Compaction.Enabled;
  Result.CompactOpts    := DefaultCompactOptions;
  Result.CompactOpts.ThresholdTokens    := Cfg.Compaction.ThresholdTokens;
  Result.CompactOpts.RetainBudgetTokens := Cfg.Compaction.RetainBudgetTokens;
  Result.CompactOpts.KeepRecentTurns    := Cfg.Compaction.KeepRecentTurns;
  Result.CompactOpts.SummaryBudget      := Cfg.Compaction.SummaryBudget;
  Result.CompactOpts.WindowTokens       := Cfg.ContextWindow;
  { Before a compaction drops the transcript's older half, refresh
    the session's working state from it -- the paths edited and
    commands run in that half would otherwise vanish from both the
    history AND the cross-turn snapshot that exists to outlive it.
    Only wired when a session is being persisted; MetaRef is nil on
    one-shot runs, and the handler does nothing then. }
  Result.CompactOpts.OnBefore := Handlers.OnBeforeCompact;
  { LLM-guided pruning ahead of compaction. Off unless configured; the
    pruner runs on the PLAN model, because deciding what a session still
    needs is a judgement rather than a transformation -- the same reason
    plan mode exists. Empty plan_model falls back to the loop's own. }
  Result.PruneEnabled       := Cfg.Prune.Enabled;
  Result.PruneMinIterations := Cfg.Prune.MinIterations;
  Result.PruneOpts          := DefaultPruneOptions;
  Result.PruneOpts.Enabled            := Cfg.Prune.Enabled;
  Result.PruneOpts.ThresholdTokens    := Cfg.Prune.ThresholdTokens;
  Result.PruneOpts.ProtectTailTokens  := Cfg.Prune.ProtectTailTokens;
  Result.PruneOpts.MinCandidateTokens := Cfg.Prune.MinCandidateTokens;
  Result.PruneOpts.PreviewChars       := Cfg.Prune.PreviewChars;
  Result.PruneOpts.Model              := Cfg.PlanModel;
  { Only when the turn runs on the default provider: background_model is a
    name on THAT provider, and handing it to a --provider override would
    send one provider another's model name. }
  Result.CompactModel                 := BackgroundModelOn(Cfg, A.Provider);
  Result.PruneOpts.OnBefore           := Handlers.OnBeforePrune;
  { Forward the tool-output truncation cap (per-tool-result bytes)
    from config. 0 = off (legacy verbatim behaviour); when an
    operator sets it, RunToolLoop diverts oversize results to the
    OutputCache and replaces them with head+tail+handle. The
    `tool_output_get` tool is registered alongside the other core
    tools in RegisterFSTools' caller (Cmd.Agent / Cmd.TUI). }
  Result.ToolOutputCap := Cfg.ToolOutputCap;
  Result.ProviderRetryAttempts  := Cfg.ProviderRetryAttempts;
  Result.ProviderRetryBackoffMs := Cfg.ProviderRetryBackoffMs;
  { Stream-reliability: same default-shape pattern -- forwarded as
    a struct copy so the loop's primary Provider.Chat call goes
    through ChatWithEmptyRetry. Loop-side fallback walk is
    unaffected; this only catches the empty-turn brownout shape. }
  Result.StreamReliability := Cfg.StreamReliability;
end;

{ One-line per-turn token summary. Cache fields only appear when
  non-zero so a non-Anthropic / cache-disabled run stays clean.
  cache_w = cache_creation (a one-time write cost -- 25% premium on
  Anthropic but only on the first turn); cache_r = cache_read
  (the win -- 90% discount on Anthropic, 50% on OpenAI). }
function FormatTokenLine(const U: TUsageInfo; Iterations: Integer): string;
begin
  Result := Format('  [tokens in=%d out=%d', [U.InputTokens, U.OutputTokens]);
  if U.CacheReadTokens    > 0 then Result := Result + Format(' cache_r=%d', [U.CacheReadTokens]);
  if U.CacheCreatedTokens > 0 then Result := Result + Format(' cache_w=%d', [U.CacheCreatedTokens]);
  Result := Result + Format(', iters=%d]', [Iterations]);
end;

(* Total prompt tokens the model actually saw, summed across cached
   and uncached portions. Anthropic reports input_tokens EXCLUDING
   cached/written tokens (those are separate fields), so a Reads +
   InputTokens denominator is needed for a correct hit-rate. OpenAI
   reports cached_tokens as a SUBSET of prompt_tokens -- InputTokens
   alone is the right denominator. We distinguish by provider name
   because cache_creation_tokens can be zero on a pure-read turn,
   so "presence of CacheCreatedTokens" isn't a reliable Anthropic
   marker. Codex P2 on PR #118. *)
function TotalPromptTokens(const U: TUsageInfo; const ProviderName: string): Int64;
begin
  if ProviderName = 'anthropic' then
    Result := Int64(U.InputTokens) + U.CacheReadTokens + U.CacheCreatedTokens
  else
    Result := U.InputTokens;
end;

{ Prompt without the working-state block a turn put in front of it.

  The block (FormatWorkingStateBlock) is added for one turn. When
  compaction did not fire, the loop hands the prompt back with the block
  still on it, and keeping that as the session's prompt would add another
  copy on every later turn. When compaction did fire the summariser may
  have rewritten the whole prompt: the comparison then fails and the
  text is kept as it is. Codex P2 on PR #180. }
function StripWorkingStatePrefix(const Prompt, Block: string): string;
var
  Lead: string;
begin
  Result := Prompt;
  if Block = '' then Exit;
  Lead := Block + sLineBreak;
  if (Length(Prompt) > Length(Lead)) and (Copy(Prompt, 1, Length(Lead)) = Lead) then
    Result := Copy(Prompt, Length(Lead) + 1, MaxInt);
end;

function MaybeRender(const Cfg: TConfig; const S: string): string; inline;
{ Wraps the LLM's output in PasClaw.Markdown.Render when the
  operator hasn't turned it off (Cfg.RenderMarkdown, default True).
  Markdown rendering targets terminal surfaces -- pasclaw agent and
  pasclaw tui -- and is opt-out for operators who pipe the output
  through other tools that want the raw markdown. }
begin
  if Cfg.RenderMarkdown then Result := RenderMarkdown(S)
  else                       Result := S;
end;

function RunSingleTurn(const Cfg: TConfig; const A: TAgentArgs;
                       const Prompt: string): Boolean;
(* Returns True on a clean turn (provider resolved, RunToolLoop
   returned True) and False on either failure mode. Cmd_Agent_Run
   maps False -> process exit code 1 so scripts using --quiet (or
   anything else parsing $?) treat a missing provider or a failed
   tool loop as a failed invocation. PR #243 P2: prior behaviour
   always exited 0 even when the assistant produced no reply,
   which silently masked provider-config errors in machine-readable
   pipelines. *)
var
  RestUsage: TUsageInfo;                   { the turn counters not yet in meta.stats }
  RestToolCalls, RestTruncated: Int64;
  Provider: ILLMProvider;
  Err: string;
  Msgs: array of TMessage;
  Reg: TToolRegistry;
  Handlers: TLoopHandlers;
  Loop: TToolLoopResult;
  LoopCfg: TToolLoopConfig;
  GuideModel, GuideWhy: string;
  Model: string;
  MCPClients: TMCPClientList;
  Spawn: TSpawnTool;
  BgCoord: TBackgroundSpawnCoordinator;
  OneShotSessionId: string;
  PersistedSession: TSession;       { non-nil only when A.Session is set (PR #292 P1) }
  i: Integer;
  RoutedNm: string;
  SysOverride, WorkingStateBlock, Refusal: string;
  LoopRan: Boolean;
begin
  { Default to True; only flip to False on a known failure path.
    Any code path that hits Exit before producing a real assistant
    reply MUST set Result := False first so Cmd_Agent_Run can map
    it to a non-zero process exit. }
  Result := True;
  if not PickProvider(Cfg, A, Provider, Err) then
  begin
    Result := False;
    if A.Quiet then
      { Quiet mode: a single undecorated line so scripts have
        SOMETHING on stdout to surface, without the banner-y "(offline
        preview)" / "You: ..." mock-conversation rendering. Exit
        code (non-zero, via Cmd_Agent_Run) is the authoritative
        success signal. }
      PrintLn('pasclaw error: provider not configured (' + Err + ')')
    else
    begin
      PrintLn(Ansi.Yellow + '(offline preview -- ' + Err + ')' + Ansi.Reset);
      PrintLn('You: ' + Prompt);
      PrintLn('Assistant: <provider not configured; run `pasclaw onboard`>');
    end;
    Exit;
  end;

  { Resolve the effective model BEFORE registering the spawn tool.
    MaybeRegisterSpawnTool captures Model into the TSubagentContext
    by value; if we hand it an empty string the child subagent loop
    will fall back to the provider's GetDefaultModel instead of the
    user's --model selection. RunInteractive already does this in the
    right order -- fixing the asymmetry here. (Codex P2 on PR #107.) }
  if A.Model <> '' then Model := A.Model else Model := Cfg.DefaultModel;

  Reg := nil;
  if not A.NoTools then
  begin
    Reg := NewBuiltinRegistry((not A.NoHashline) and Cfg.HashlineEnabled,
                              Cfg.VaultToolsEnabled,
                              HasConfiguredWebSearchProvider(Cfg),
                              Cfg.WebFetchEnabled,
                              (Cfg.ToolOutputCap > 0)
                                or Cfg.CondenseReversible,
                              Cfg.CronToolEnabled,
                              Cfg.DatabaseJSON,
                              Cfg.DesktopToolsEnabled,
                              Cfg.Worktree.Enabled);
    RegisterSkillManageTool(Reg, Cfg);
    RegisterSkillDisclosureTools(Reg, Cfg);
  end;
  MCPClients := ConnectMCP(Cfg, Reg, A.NoMCP);
  Spawn := MaybeRegisterSpawnTool(Cfg, Provider, Reg, Model);
  BgCoord := MaybeRegisterBackgroundSpawnTools(Cfg, Provider, Reg, Model);
  Handlers := TLoopHandlers.Create;
  { Propagate --quiet so the per-tool decoration the loop fires
    through the OnToolCall / OnToolResult callbacks no-ops. Combined
    with the header + token-line skips below, the only thing
    RunSingleTurn writes to stdout in quiet mode is the assistant's
    final reply (plus a single trailing newline). }
  Handlers.Quiet := A.Quiet;
  Handlers.Verbose := A.Verbose;
  { Allocate a one-shot session id so the active shell backend
    (docker, ssh, ...) actually isolates this turn. Codex P1 on
    PR #233: an empty SessionId let the docker backend fall back to
    RunOneShot ON THE HOST, bypassing isolation -- so we always set a
    real id here. The id is purely for the backend (one-shot turns
    aren't persisted as PasClaw sessions); short prefix avoids docker's
    64-char container-name cap.
    Lazy docker (PR #286): we set the current session id but no longer
    pre-spawn the container -- TDockerShellBackend.Exec spawns it on the
    first shell tool call, so a turn that never shells out never touches
    Docker and `pasclaw agent` doesn't stall at startup when Docker is
    down/slow. }
  (* Codex PR #292 P1: when --session <id> is supplied alongside -m,
     persist the one-shot turn to that session file. Previously the
     one-shot path ignored A.Session entirely and used an internal
     `oneshot-...` id purely for shell-backend isolation, so a
     scripted caller (notably `pasclaw profile bench`) reading back
     workspace/sessions/<id>.json would find nothing -- token /
     turn / tool-call columns silently stayed at zero even when
     stats_collection_enabled was on. Honouring --session here doesn't
     change pre-existing behaviour for callers that don't pass it. *)
  PersistedSession := nil;
  SysOverride := '';
  WorkingStateBlock := '';
  LoopRan := False;
  if A.Session <> '' then
  begin
    PersistedSession := NewStampedSession(A.Session, Cfg);
    Handlers.MetaRef := @PersistedSession.Meta;
    OneShotSessionId := A.Session;
  end
  else
    OneShotSessionId := 'oneshot-' + FormatDateTime('yyyymmdd-hhnnss', Now) +
                        '-' + IntToHex(Random(1 shl 24), 6);
  SetCurrentSessionId(OneShotSessionId);
  try
    (* A turn on a stored conversation starts from what it holds.

       -m with --session sent the model the new prompt alone and then
       saved that turn's history over the session. So the conversation so
       far was not shown to the model, and was not kept either: one
       question replaced the whole transcript, the interactive turns of a
       session someone later passed here included. Now the turn runs the
       way RunInteractive resumes one: the stored messages come first, the
       stored prompt (a compaction summary lives there) is the prompt, and
       the turn works where the session works. *)
    if (PersistedSession <> nil) and PersistedSession.MetaExists then
    begin
      SetLength(Msgs, Length(PersistedSession.Messages) + 1);
      for i := 0 to High(PersistedSession.Messages) do
        Msgs[i] := PersistedSession.Messages[i];
      SysOverride := PersistedSession.Meta.SystemPromptOverride;
      if (PersistedSession.Meta.Location <> '') and
         DirectoryExists(PersistedSession.Meta.Location) and
         (ExcludeTrailingPathDelimiter(ExpandFileName(PersistedSession.Meta.Location)) <> CurrentWorkspace) then
      begin
        ConfigureSandbox(Cfg.Sandbox, PersistedSession.Meta.Location);
        if not A.Quiet then
          PrintLn(Ansi.Dim + '(workspace: ' + PersistedSession.Meta.Location + ')' + Ansi.Reset);
      end;
    end
    else
      SetLength(Msgs, 1);
    Msgs[High(Msgs)] := MakeMessage(mrUser, Prompt);

    LoopCfg := BuildLoopConfig(Cfg, Provider, Reg, Model, A, Handlers, Prompt);
    { meta.stats after every model call, not only when the turn ends; the
      end adds the rest (UnpersistedTurnStats). Nothing without a session. }
    if Cfg.StatsCollectionEnabled then LoopCfg.OnRunningStats := Handlers.OnRunningStats;
    if PersistedSession <> nil then
    begin
      { As RunInteractive: the session's own prompt, pointed at this run's
        mode, with the working-state snapshot in front of it for the turn. }
      if SysOverride <> '' then
        LoopCfg.Options.SystemPrompt := RetargetModeSection(SysOverride, A.Mode);
      WorkingStateBlock := FormatWorkingStateBlock(PersistedSession.Meta);
      if WorkingStateBlock <> '' then
        LoopCfg.Options.SystemPrompt :=
          WorkingStateBlock + sLineBreak + LoopCfg.Options.SystemPrompt;
    end;
    { Auto-router (opt-in) on the one-shot path too -- shared helper, no-op
      unless Cfg.AutoRouter.Enabled. }
    ApplyAutoRoute(LoopCfg, Cfg, Msgs, RoutedNm);

    if not A.Quiet then
      PrintLn(Ansi.Cyan + 'assistant' + Ansi.Reset +
              ' (' + Provider.GetName + '/' + Model + '):');
    LoopRan := RunToolLoop(LoopCfg, Msgs, Loop);
    if LoopRan then
    begin
      { In quiet mode skip MaybeRender -- the markdown renderer adds
        ANSI styling that defeats the "machine-readable plain text"
        contract --quiet promises. The model's raw reply text goes
        straight to stdout, no decoration. }
      if A.Quiet then
        PrintLn(Loop.Content)
      else
        PrintLn(MaybeRender(Cfg, Loop.Content));
      { The tool loop stopped at the iteration cap mid-task -- tell the
        operator instead of letting the partial answer look complete. In
        quiet mode route it to stderr so stdout stays machine-readable.
        One-shot history only carries over when --session is set, so the
        "reply continue" hint is gated on that. }
      if Loop.VerifyRounds > 0 then
        if A.Quiet then
          PrintErr(Loop.VerifyReport + sLineBreak)
        else if Loop.Verified then
          PrintLn(Ansi.Green + Loop.VerifyReport + Ansi.Reset)
        else
          PrintLn(Ansi.Red + Loop.VerifyReport + ' -- the answer above is NOT verified' + Ansi.Reset);
      { Guided runs: what the rules, the gate and the review did, as one JSON
        line a script can read (stderr under --quiet). }
      if Loop.Guide.Active then
        if A.Quiet then
          PrintErr('guide: ' + GuideTurnStatsJSON(Loop.Guide) + sLineBreak)
        else
          PrintLn(Ansi.Dim + 'guide: ' + GuideTurnStatsJSON(Loop.Guide) + Ansi.Reset)
      { on, but "auto" or "models" left this turn out: say why }
      else if LoopCfg.Guide.Enabled and (LoopCfg.Provider <> nil) then
      begin
        GuideModel := LoopCfg.Model;
        if GuideModel = '' then GuideModel := LoopCfg.Provider.GetDefaultModel;
        if not GuideWantedFor(LoopCfg.Guide, LoopCfg.Provider.GetName, GuideModel, GuideWhy) then
          if A.Quiet then
            PrintErr('guide: off for this turn (' + GuideWhy + ')' + sLineBreak)
          else
            PrintLn(Ansi.Dim + 'guide: off for this turn (' + GuideWhy + ')' + Ansi.Reset);
      end;
      if Loop.HitMaxIterations then
        if A.Quiet then
          PrintErr(FormatMaxIterNotice(Loop, Loop.Iterations, AgentRaiseLimitHint, A.Session <> '') + sLineBreak)
        else
          PrintLn(Ansi.Yellow + FormatMaxIterNotice(Loop, Loop.Iterations, AgentRaiseLimitHint, A.Session <> '') + Ansi.Reset);
      { Self-improving skills: after the user-facing reply is printed,
        consider distilling this turn into a reusable skill. No-op
        unless the distiller is enabled and the turn was non-trivial. }
      MaybeDistillTurn(Cfg, Provider, Model, Prompt, Loop.Content,
                       DistillTranscriptFromMessages(Loop.FinalMessages),
                       Loop.ToolCallsDispatched);
    end
    else
    begin
      Result := False;
      { Failed loop: a "(loop failed)" sentinel still goes to stdout
        in both modes so a caller eyeballing the output sees what
        happened, but Result := False bubbles up so Cmd_Agent_Run
        exits non-zero (PR #243 P2 fix). }
      PrintLn('(loop failed)');
    end;
    if (not A.Quiet) and
       (Loop.TotalUsage.InputTokens + Loop.TotalUsage.OutputTokens > 0) then
      PrintLn(Ansi.Dim + FormatTokenLine(Loop.TotalUsage, Loop.Iterations) + Ansi.Reset);

    (* Persist the one-shot session when the operator asked: the
       conversation so far, this prompt, the tool history and the answer,
       plus AccumulateTurnStats when stats_collection_enabled so the bench
       harness (and any other reader) sees real token / turn / tool-
       call counters.

       FinalMessages is the history the loop fed the provider and stops
       one message short: the answer is in Loop.Content and nowhere in the
       array. Saving the array alone kept the question and dropped the
       reply. It is appended here -- unless the provider refused, when
       Content is the provider's error text and not something the
       assistant said (ProviderRefused), or there is no text at all.

       A loop that left no history (it never ran) leaves the stored
       conversation as it was, not replaced by nothing. *)
    if PersistedSession <> nil then
    begin
      if Length(Loop.FinalMessages) > 0 then
      begin
        SetLength(PersistedSession.Messages, Length(Loop.FinalMessages));
        for i := 0 to High(Loop.FinalMessages) do
          PersistedSession.Messages[i] := Loop.FinalMessages[i];
      end;
      if LoopRan then
      begin
        if (Trim(Loop.Content) <> '') and not ProviderRefused(Loop, Refusal) then
        begin
          SetLength(PersistedSession.Messages, Length(PersistedSession.Messages) + 1);
          PersistedSession.Messages[High(PersistedSession.Messages)] :=
            MakeMessage(mrAssistant, Loop.Content);
        end;
        { The prompt the next turn starts from -- after a compaction the
          summary of what was dropped is in it and nowhere else -- without
          this turn's working-state prefix, and the snapshot brought up to
          date from what the turn did. }
        PersistedSession.Meta.SystemPromptOverride :=
          StripWorkingStatePrefix(Loop.FinalSystemPrompt, WorkingStateBlock);
        if Length(Loop.FinalMessages) > 0 then
          UpdateWorkingStateAfterTurn(PersistedSession.Meta, Loop.FinalMessages);
      end;
      PersistedSession.Meta.Model    := Model;
      if Provider <> nil then
        PersistedSession.Meta.Provider := Provider.GetName;
      if Cfg.StatsCollectionEnabled then
      begin
        { what OnRunningStats has not put in the meta already }
        UnpersistedTurnStats(Loop, RestUsage, RestToolCalls, RestTruncated);
        AccumulateTurnStats(PersistedSession.Meta,
                            RestUsage.InputTokens,
                            RestUsage.OutputTokens,
                            RestUsage.CacheReadTokens,
                            RestUsage.CacheCreatedTokens,
                            RestToolCalls,
                            RestTruncated);
      end;
      PersistedSession.AutoTitle;
      PersistedSession.Touch;
      RecordAndSave(PersistedSession);
    end;
  finally
    CloseShellSession(OneShotSessionId);
    SetCurrentSessionId('');
    if PersistedSession <> nil then PersistedSession.Free;
    Handlers.Free;
    FreeMCPClients(MCPClients);
    if Spawn <> nil then Spawn.Free;
    Reg.Free;
  end;
end;

{ ============================================================
  Goal-driven one-shot path (Phase 3 of plan/build pairing).

  RunSingleTurnGoalDriven wraps the one-shot RunToolLoop call in a
  PasClaw.Agent.Goals.TGoalRunner instead of running it once. The
  Ralph judge loop pumps turns: agent runs -> judge verdicts
  (MET / CONTINUE / FAILED) -> next iteration with the judge's
  suggestion as the new user message, up to MaxIters.

  Cmd.Build --goal sets A.GoalObjective to PLAN.md's parsed Goal
  line, and `pasclaw agent --goal-objective "<text>"` lets operators
  drive the same machinery directly. Interactive mode does NOT
  consume A.GoalObjective -- REPL operators use /goal instead.

  Deliberately skipped vs the regular RunSingleTurn:
    - Session persistence: a goal-driven run doesn't write to
      workspace/sessions/. Operators wanting goal results in their
      session history can re-pipe via `pasclaw agent --session <id>`
      after the fact. Future work could add per-iteration persistence.
    - SkillDistiller post-turn hook: the distiller assumes one
      coherent task per turn; goal loops produce N iterations and
      the right distillation moment is unclear. Skipped for V1.
    - Auto-router per-iteration: goal CONTINUE turns are mid-task
      and shouldn't route to a cheaper tier. Stays on the primary
      model. Mirrors the interactive /goal handler.
  ============================================================ }

type
  TOneShotGoalCallbacks = class
    Cfg:      TConfig;
    A:        TAgentArgs;
    Provider: ILLMProvider;
    Reg:      TToolRegistry;
    Model:    string;
    Handlers: TLoopHandlers;
    function  TurnFn(const UserMsg: string;
                      var Hist: TMessageArray;
                      out Reply: string): Boolean;
    procedure Progress(IterNo, MaxIter: Integer; const Reply: string);
  end;

function TOneShotGoalCallbacks.TurnFn(const UserMsg: string;
                                       var Hist: TMessageArray;
                                       out Reply: string): Boolean;
{ TGoalTurnFn implementation -- one agent turn during the Ralph loop.
  Slimmed-down counterpart to TGoalCmdCallbacks.TurnFn in the
  interactive path: no session, no background-spawn drain key, no
  systems-prompt-override threading (the goal-driven one-shot doesn't
  persist across turns by design). }
var
  Loop:    TToolLoopResult;
  LoopCfg: TToolLoopConfig;
begin
  Result := False;
  Reply  := '';
  SetLength(Hist, Length(Hist) + 1);
  Hist[High(Hist)] := MakeMessage(mrUser, UserMsg);

  LoopCfg := BuildLoopConfig(Cfg, Provider, Reg, Model, A, Handlers, UserMsg);
  if not RunToolLoop(LoopCfg, Hist, Loop) then Exit;

  { Mirror the RunSingleTurn / interactive convention: RunToolLoop
    returns Hist with tool transcripts but the final assistant text
    in Loop.Content -- append it explicitly so the judge call (which
    reads the most recent assistant message) sees it. Codex P1 on
    PR #223 covers the original interactive fix; same shape here. }
  Hist := Loop.FinalMessages;
  if Trim(Loop.Content) <> '' then
  begin
    SetLength(Hist, Length(Hist) + 1);
    Hist[High(Hist)] := MakeMessage(mrAssistant, Loop.Content);
  end;
  Reply := Loop.Content;
  if Trim(Reply) = '' then Reply := '(no reply)';
  Result := True;
end;

procedure TOneShotGoalCallbacks.Progress(IterNo, MaxIter: Integer;
                                          const Reply: string);
begin
  { Quiet mode: no per-iteration chatter, just the final reply.
    Verbose mode: per-iteration banner so a long goal loop doesn't
    sit silent for tens of seconds. }
  if A.Quiet then Exit;
  PrintLn;
  PrintLn(Ansi.Dim + Format('— goal iter %d/%d —', [IterNo, MaxIter]) + Ansi.Reset);
  if Trim(Reply) <> '' then
    PrintLn(MaybeRender(Cfg, Reply));
end;

function VerdictName(V: TGoalVerdict): string;
begin
  case V of
    gvMet:              Result := 'MET';
    gvFailed:           Result := 'FAILED';
    gvBudgetExhausted:  Result := 'BUDGET-EXHAUSTED';
    gvAborted:          Result := 'ABORTED';
  else
    Result := 'UNKNOWN';
  end;
end;

function RunSingleTurnGoalDriven(const Cfg: TConfig; const A: TAgentArgs;
                                  const Prompt: string): Boolean;
{ Goal-driven counterpart to RunSingleTurn. Setup mirrors the regular
  one-shot path but the per-iteration RunToolLoop call is wrapped in
  TGoalRunner.

  Returns True when the loop ended with MET or BUDGET-EXHAUSTED (the
  latter is "we tried hard but ran out of turns" -- still a successful
  best-effort run). Returns False on FAILED, ABORTED, or any
  setup-time failure (no provider, etc.) so Cmd_Agent_Run maps it to
  exit 1. Phase 3 of the plan/build pairing. }
var
  Provider:   ILLMProvider;
  Err, Model: string;
  Reg:        TToolRegistry;
  Handlers:   TLoopHandlers;
  MCPClients: TMCPClientList;
  Spawn:      TSpawnTool;
  BgCoord:    TBackgroundSpawnCoordinator;
  Msgs:       TMessageArray;
  Callbacks:  TOneShotGoalCallbacks;
  Runner:     TGoalRunner;
  MaxIter:    Integer;
  R:          TGoalResult;
  OneShotSessionId: string;
begin
  Result := False;
  if not PickProvider(Cfg, A, Provider, Err) then
  begin
    PrintErr(Err);
    Exit;
  end;
  if A.Model <> '' then Model := A.Model else Model := Cfg.DefaultModel;

  Reg := nil;
  if not A.NoTools then
  begin
    Reg := NewBuiltinRegistry((not A.NoHashline) and Cfg.HashlineEnabled,
                              Cfg.VaultToolsEnabled,
                              HasConfiguredWebSearchProvider(Cfg),
                              Cfg.WebFetchEnabled,
                              (Cfg.ToolOutputCap > 0)
                                or Cfg.CondenseReversible,
                              Cfg.CronToolEnabled,
                              Cfg.DatabaseJSON,
                              Cfg.DesktopToolsEnabled,
                              Cfg.Worktree.Enabled);
    RegisterSkillManageTool(Reg, Cfg);
    RegisterSkillDisclosureTools(Reg, Cfg);
  end;
  MCPClients := ConnectMCP(Cfg, Reg, A.NoMCP);
  Spawn      := MaybeRegisterSpawnTool(Cfg, Provider, Reg, Model);
  BgCoord    := MaybeRegisterBackgroundSpawnTools(Cfg, Provider, Reg, Model);
  Handlers   := TLoopHandlers.Create;
  { Propagate --quiet so per-tool decoration fired through
    OnToolCall / OnToolResult no-ops. Mirrors RunSingleTurn at
    Cmd.Agent.pas:572. Codex P2 reviewer on PR #317: without this,
    pasclaw build --goal would print tool-call/result previews to
    stdout during each Ralph iteration even though Cmd.Build always
    injects -q, polluting cog reply.txt and other subprocess
    consumers that rely on -q meaning "only the final assistant
    reply". The verbose banner + verdict lines are still gated on
    `not A.Quiet` further down so non-quiet operators still see
    them. }
  Handlers.Quiet := A.Quiet;
  Handlers.Verbose := A.Verbose;

  { Per-process shell-backend session id, same shape as RunSingleTurn.
    Lazy docker container -- only spawned on the first shell tool call. }
  OneShotSessionId := 'oneshot-goal-' + FormatDateTime('yyyymmdd-hhnnss', Now) +
                      '-' + IntToHex(Random(1 shl 24), 6);
  SetCurrentSessionId(OneShotSessionId);

  try
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, Prompt);

    MaxIter := A.GoalMaxIters;
    if MaxIter <= 0 then MaxIter := DefaultGoalMaxIter;

    if not A.Quiet then
    begin
      PrintLn(Ansi.Bold + '— goal —' + Ansi.Reset + ' ' + A.GoalObjective +
              Ansi.Dim + Format('  (budget=%d)', [MaxIter]) + Ansi.Reset);
      PrintLn(Ansi.Cyan + 'assistant' + Ansi.Reset +
              ' (' + Provider.GetName + '/' + Model + '):');
    end;

    Callbacks := TOneShotGoalCallbacks.Create;
    Callbacks.Cfg      := Cfg;
    Callbacks.A        := A;
    Callbacks.Provider := Provider;
    Callbacks.Reg      := Reg;
    Callbacks.Model    := Model;
    Callbacks.Handlers := Handlers;
    try
      { The judge reads a transcript and returns MET / CONTINUE / FAILED:
        background work, so the background model when one is configured. }
      Runner := TGoalRunner.Create(Provider, ModelOr(BackgroundModelOn(Cfg, A.Provider), Model),
                                   MaxIter, Callbacks.TurnFn);
      try
        Runner.OnProgress := Callbacks.Progress;
        R := Runner.Run(A.GoalObjective, Msgs);
      finally
        Runner.Free;
      end;
    finally
      Callbacks.Free;
    end;

    { Final reply. Quiet mode emits the last assistant text only (cog
      caller pipes it); verbose mode emits a verdict banner + reason. }
    if A.Quiet then
      PrintLn(R.LastReply)
    else
    begin
      PrintLn;
      PrintLn(Ansi.Bold + '— verdict —' + Ansi.Reset + ' ' + VerdictName(R.Verdict) +
              ' (iterations=' + IntToStr(R.Iterations) + ')');
      if R.Reason <> '' then
        PrintLn(Ansi.Dim + R.Reason + Ansi.Reset);
    end;

    Result := R.Verdict in [gvMet, gvBudgetExhausted];
  finally
    CloseShellSession(OneShotSessionId);
    SetCurrentSessionId('');
    Handlers.Free;
    FreeMCPClients(MCPClients);
    if Spawn <> nil then Spawn.Free;
    if Reg <> nil then Reg.Free;
  end;
end;

type
  PMessageArray = ^TMessageArray;
  PStringRef    = ^string;

  { Bundles the per-/goal-call state that GoalRunner's of-object
    callbacks need into a real method-of-object form. The
    TGoalTurnFn / TGoalProgressFn callbacks in PasClaw.Agent.Goals
    are `of object`; Delphi (dcc64) rejects assigning a nested
    procedure to an of-object type (FPC tolerates it via the
    `is nested` calling convention, but Delphi has no equivalent),
    so the /goal handler bundles the captures into this helper and
    hands TurnFn / Progress as proper method pointers. The pMsgs /
    pSysPromptOverride fields point back at RunInteractive's local
    vars so the runner can mutate them in place, matching what the
    original nested-procedure form did via lexical capture. }
  TGoalCmdCallbacks = class
    Cfg:                TConfig;
    A:                  TAgentArgs;
    Provider:           ILLMProvider;
    Reg:                TToolRegistry;
    Model:              string;
    Handlers:           TLoopHandlers;
    Session:            TSession;
    BgCoord:            TBackgroundSpawnCoordinator;
    pMsgs:              PMessageArray;
    pSysPromptOverride: PStringRef;
    procedure PersistSessionCb;
    function  TurnFn(const UserMsg: string;
                      var Hist: TMessageArray;
                      out Reply: string): Boolean;
    procedure Progress(IterNo, MaxIter: Integer; const Reply: string);
  end;

procedure TGoalCmdCallbacks.PersistSessionCb;
var j: Integer;
begin
  if Session = nil then Exit;
  SetLength(Session.Messages, Length(pMsgs^));
  for j := 0 to High(pMsgs^) do Session.Messages[j] := pMsgs^[j];
  Session.Meta.SystemPromptOverride := pSysPromptOverride^;
  Session.Meta.Model := Model;
  if Provider <> nil then Session.Meta.Provider := Provider.GetName;
  Session.AutoTitle;
  Session.Touch;
  RecordAndSave(Session);
end;

function TGoalCmdCallbacks.TurnFn(const UserMsg: string;
                                   var Hist: TMessageArray;
                                   out Reply: string): Boolean;
{ TGoalTurnFn implementation -- one agent turn during the Ralph loop.
  Mirrors the relevant subset of RunInteractive's main `while Inputs
  do` body: append user message, build the same LoopCfg, run BeginTurn
  (checkpoints) then RunToolLoop, swap Hist for the loop's compaction-
  aware history. Compaction summary survives across iterations because
  pSysPromptOverride^ is the enclosing RunInteractive's var.

  Deliberately skips a couple of bells the main loop has on each user-
  typed turn (auto-router, working-state prefix, /think one-shot):
  those depend on UI state that doesn't apply to the judge-driven
  Continue stream. Operators who want them per-turn on a goal run
  should drive each step interactively. }
var
  GLoop: TToolLoopResult;
  GCfg:  TToolLoopConfig;
  k:     Integer;
begin
  Result := False;
  Reply := '';
  SetLength(Hist, Length(Hist) + 1);
  Hist[High(Hist)] := MakeMessage(mrUser, UserMsg);

  GCfg := BuildLoopConfig(Cfg, Provider, Reg, Model, A, Handlers, UserMsg);
  if pSysPromptOverride^ <> '' then
    GCfg.Options.SystemPrompt := pSysPromptOverride^;
  if Session <> nil then
  begin
    GCfg.Options.CacheKey := Session.Meta.Id;
    GCfg.SteeringKey      := Session.Meta.Id;
    if BgCoord <> nil then
    begin
      BgCoord.SetKey(Session.Meta.Id);
      GCfg.BackgroundDrainKey := Session.Meta.Id;
    end;
  end;

  BeginTurn;
  if not RunToolLoop(GCfg, Hist, GLoop) then Exit;

  { RunToolLoop returns FinalMessages BEFORE the final non-tool
    assistant text -- the regular CLI / TUI paths explicitly append
    Loop.Content afterwards. Mirror that here, otherwise the
    assistant's actual answer gets dropped from history and the next
    judge-driven turn (and the persisted session) only see the tool
    transcript. Codex P1 on PR #223. }
  Hist := GLoop.FinalMessages;
  if Trim(GLoop.Content) <> '' then
  begin
    SetLength(Hist, Length(Hist) + 1);
    Hist[High(Hist)] := MakeMessage(mrAssistant, GLoop.Content);
  end;
  Reply := GLoop.Content;
  if Trim(Reply) = '' then Reply := '(no reply)';
  if GLoop.FinalSystemPrompt <> '' then
    pSysPromptOverride^ := GLoop.FinalSystemPrompt;

  { Mirror Msgs from the local var the main loop reads on subsequent
    iterations. The goal runner walks Hist; copy it back so a follow-
    up user turn (after the goal loop ends) picks up the same compacted
    state. pMsgs^ is the enclosing RunInteractive's array; rebuilding
    it keeps /undo, /compact, /status all consistent. }
  SetLength(pMsgs^, Length(Hist));
  for k := 0 to High(Hist) do pMsgs^[k] := Hist[k];
  PersistSessionCb;
  Result := True;
end;

procedure TGoalCmdCallbacks.Progress(IterNo, MaxIter: Integer; const Reply: string);
begin
  PrintLn(Ansi.Dim + Format('— goal iter %d/%d —', [IterNo, MaxIter]) + Ansi.Reset);
  PrintLn(Ansi.Cyan + 'assistant' + Ansi.Reset + ': ' +
          MaybeRender(Cfg, Reply));
end;

procedure RunInteractive(const Cfg: TConfig; var A: TAgentArgs);
var
  RestUsage: TUsageInfo;                   { the turn counters not yet in meta.stats }
  RestToolCalls, RestTruncated: Int64;
  Line: string;
  Provider: ILLMProvider;
  Err: string;
  Msgs: TMessageArray;
  Reg: TToolRegistry;
  Handlers: TLoopHandlers;
  Loop: TToolLoopResult;
  LoopCfg: TToolLoopConfig;
  Model: string;
  Offline: Boolean;
  i: Integer;
  Names: TStringArray;
  MCPClients: TMCPClientList;
  Spawn: TSpawnTool;
  BgCoord: TBackgroundSpawnCoordinator;
  SystemPromptOverride: string;   { tracks the compacted system prompt across turns }
  WorkingStateBlock: string;       { per-turn prefix from Session.Meta.WorkingState }
  ThinkingOn: Boolean;             { toggled by /think; cleared each turn after sending }
  { Auto-router state. PrimaryProvider keeps the originally-picked
    provider so we can restore after a routed turn, and so the
    routed turn can prepend it to the fallback list. EasyProvider
    is built lazily on first need, cached for the rest of the
    session. PrimaryFallbacks remembers the fallback chain we'd
    use on a non-routed turn so we can swap it out for the routed
    chain ("original primary + original fallbacks") and back. }
  PrimaryProvider:   ILLMProvider;
  EasyProvider:      ILLMProvider;
  PrimaryFallbacks:  TLLMProviderArray;
  RoutedProviderNm:  string;
  RoutedModelOverride: string;
  { Prompt skills as slash commands (PasClaw.Skills.Slash). }
  SlashSkills: TSkillSpecArray;
  SkSpec: TSkillSpec;
  SkArgs, SkModel, SkOut, SkErr: string;
  SkChildCfg: TToolLoopConfig;
  SkChildHist: TMessageArray;
  SkChildLoop: TToolLoopResult;
  RoutedScoreVal:    Double;
  RoutedThisTurn:    Boolean;
  CompactOptsLocal: TCompactOptions;
  CompactedLiveOpts: TChatOptions;
  Session: TSession;               { always non-nil in interactive mode }
  TotalCacheRead, TotalCacheWrite, TotalPrompt: Int64;   { cumulative across turns for /status }

  procedure PersistSession;
  var j: Integer;
  begin
    if Session = nil then Exit;
    SetLength(Session.Messages, Length(Msgs));
    for j := 0 to High(Msgs) do Session.Messages[j] := Msgs[j];
    Session.Meta.SystemPromptOverride := SystemPromptOverride;
    Session.Meta.Model := Model;
    if Provider <> nil then Session.Meta.Provider := Provider.GetName;
    Session.AutoTitle;
    Session.Touch;
    RecordAndSave(Session);
  end;

  procedure RewireCheckpoints;
  { Point the checkpoints module at the active session. No-op when
    the operator hasn't opted in. Called every time Session is
    swapped (initial create, /reset --> new id, /new). The per-turn
    BeginTurn call before RunToolLoop fires the actual snapshot
    boundary; this just sets the session subdir. Mirrors the TUI's
    RewireCheckpoints. }
  var
    CC: TCheckpointConfig;
  begin
    if Session = nil then Exit;
    CC.Enabled   := Cfg.CheckpointsEnabled;
    CC.SessionId := Session.Meta.Id;
    CC.Root      := JoinPath(JoinPath(GetHome, ActiveWorkspaceName), 'checkpoints');
    CC.KeepLast  := Cfg.CheckpointsKeepLast;
    InitCheckpoints(CC);
  end;

  procedure HandleGoalCommand(const Args: string);
  { /goal <objective> or /goal --max N <objective>. Spins up a
    TGoalRunner that pumps Callbacks.TurnFn through up to MaxIter
    judge-arbitrated turns. The judge model defaults to the
    primary Model -- the operator can wire a cheaper one via
    Cfg.AutoRouter.EasyModel in a follow-up.

    Callbacks wraps the per-turn / per-progress state in a method-
    of-object form because TGoalTurnFn / TGoalProgressFn are
    `of object` and dcc64 refuses to assign a nested procedure to
    an of-object type. See TGoalCmdCallbacks above. }
  var
    Runner: TGoalRunner;
    Callbacks: TGoalCmdCallbacks;
    Trimmed, Goal: string;
    MaxIter: Integer;
    R: TGoalResult;
    SpacePos: Integer;
    NumStr: string;
    HistAlias: TMessageArray;
    k: Integer;
  begin
    Trimmed := Trim(Args);
    MaxIter := DefaultGoalMaxIter;
    if Copy(Trimmed, 1, 6) = '--max ' then
    begin
      Trimmed := Trim(Copy(Trimmed, 7, MaxInt));
      SpacePos := Pos(' ', Trimmed);
      if SpacePos > 0 then
      begin
        NumStr := Copy(Trimmed, 1, SpacePos - 1);
        MaxIter := StrToIntDef(NumStr, DefaultGoalMaxIter);
        if MaxIter <= 0 then MaxIter := DefaultGoalMaxIter;
        Goal := Trim(Copy(Trimmed, SpacePos + 1, MaxInt));
      end
      else
        Goal := '';
    end
    else
      Goal := Trimmed;
    if Goal = '' then
    begin
      PrintLn(Ansi.Yellow + '/goal: needs an objective. Usage: /goal [--max N] <objective>' + Ansi.Reset);
      Exit;
    end;
    if Provider = nil then
    begin
      PrintLn(Ansi.Yellow + '/goal: no provider configured (offline mode)' + Ansi.Reset);
      Exit;
    end;
    PrintLn(Ansi.Bold + '— goal —' + Ansi.Reset + ' ' + Goal +
            Ansi.Dim + Format('  (budget=%d)', [MaxIter]) + Ansi.Reset);

    Callbacks := TGoalCmdCallbacks.Create;
    Callbacks.Cfg                := Cfg;
    Callbacks.A                  := A;
    Callbacks.Provider           := Provider;
    Callbacks.Reg                := Reg;
    Callbacks.Model              := Model;
    Callbacks.Handlers           := Handlers;
    Callbacks.Session            := Session;
    Callbacks.BgCoord            := BgCoord;
    Callbacks.pMsgs              := @Msgs;
    Callbacks.pSysPromptOverride := @SystemPromptOverride;

    Runner := TGoalRunner.Create(Provider, Model, MaxIter, Callbacks.TurnFn);
    try
     try
      Runner.OnProgress := Callbacks.Progress;
      HistAlias := nil;
      SetLength(HistAlias, Length(Msgs));
      for k := 0 to High(Msgs) do HistAlias[k] := Msgs[k];
      R := Runner.Run(Goal, HistAlias);
      SetLength(Msgs, Length(HistAlias));
      for k := 0 to High(HistAlias) do Msgs[k] := HistAlias[k];

      case R.Verdict of
        gvMet:
          PrintLn(Ansi.Green + '✓ goal met' + Ansi.Reset +
                  Format(' after %d iter(s)', [R.Iterations]));
        gvFailed:
          PrintLn(Ansi.Red + '✗ judged FAILED' + Ansi.Reset +
                  Format(' after %d iter(s)', [R.Iterations]));
        gvBudgetExhausted:
          PrintLn(Ansi.Yellow + '… budget exhausted' + Ansi.Reset +
                  Format(' (%d iter(s))', [R.Iterations]));
        gvAborted:
          PrintLn(Ansi.Yellow + '… aborted' + Ansi.Reset +
                  Format(' after %d iter(s)', [R.Iterations]));
      end;
      if Trim(R.Reason) <> '' then
        PrintLn(Ansi.Dim + '  judge: ' + Trim(R.Reason) + Ansi.Reset);
     finally
      Runner.Free;
     end;
    finally
      Callbacks.Free;
    end;
  end;

  procedure HandleUndoCommand(const Args: string);
  { `/undo` -> rewind 1 turn; `/undo N` -> rewind N turns. Restores
    file contents captured at the start of each rewound turn. Files
    the model created inside the rewound window are left in place
    (v1 conservative semantic). Mirrors the TUI's HandleUndoCommand
    so both interactive surfaces feel the same. }
  var
    N, k: Integer;
    Restored: TRestoredFileArray;
    UndoErr, Trimmed: string;
  begin
    Trimmed := Trim(Args);
    if Trimmed = '' then
      N := 1
    else
      N := StrToIntDef(Trimmed, -1);
    if N <= 0 then
    begin
      PrintLn(Ansi.Yellow + '/undo: argument must be a positive turn count' + Ansi.Reset);
      Exit;
    end;
    if not UndoTurns(N, Restored, UndoErr) then
    begin
      PrintLn(Ansi.Yellow + '/undo: ' + UndoErr + Ansi.Reset);
      Exit;
    end;
    if Length(Restored) = 0 then
      PrintLn(Ansi.Dim + Format('/undo %d: no files to restore', [N]) + Ansi.Reset)
    else
    begin
      PrintLn(Ansi.Green + Format('/undo %d: restored %d file(s)',
                                   [N, Length(Restored)]) + Ansi.Reset);
      for k := 0 to High(Restored) do
        PrintLn(Ansi.Dim + '  - ' + Restored[k].Path + Ansi.Reset);
    end;
  end;

begin
  SystemPromptOverride := '';
  Session := nil;
  TotalCacheRead  := 0;
  TotalCacheWrite := 0;
  TotalPrompt     := 0;
  Offline := not PickProvider(Cfg, A, Provider, Err);
  if Offline then
    PrintLn(Ansi.Yellow + '(offline preview -- ' + Err + ')' + Ansi.Reset);
  PrimaryProvider     := Provider;
  EasyProvider        := nil;       { lazy }
  RoutedThisTurn      := False;
  RoutedProviderNm    := '';
  RoutedModelOverride := '';
  PrintLn(Ansi.Dim + 'PasClaw interactive chat. /help for commands, /quit to exit.' + Ansi.Reset);

  if A.Model <> '' then Model := A.Model else Model := Cfg.DefaultModel;
  Reg := nil;
  if not A.NoTools then
  begin
    Reg := NewBuiltinRegistry((not A.NoHashline) and Cfg.HashlineEnabled,
                              Cfg.VaultToolsEnabled,
                              HasConfiguredWebSearchProvider(Cfg),
                              Cfg.WebFetchEnabled,
                              (Cfg.ToolOutputCap > 0)
                                or Cfg.CondenseReversible,
                              Cfg.CronToolEnabled,
                              Cfg.DatabaseJSON,
                              Cfg.DesktopToolsEnabled,
                              Cfg.Worktree.Enabled);
    RegisterSkillManageTool(Reg, Cfg);
    RegisterSkillDisclosureTools(Reg, Cfg);
  end;
  { Before the connect: a legacy server learns at initialize whether this
    client can answer its elicitation/create, and here someone can. }
  SetMCPProcessElicitationHandler(ConsoleElicitationHandler);
  MCPClients := ConnectMCP(Cfg, Reg, A.NoMCP);
  Spawn := MaybeRegisterSpawnTool(Cfg, Provider, Reg, Model);
  BgCoord := MaybeRegisterBackgroundSpawnTools(Cfg, Provider, Reg, Model);
  Handlers := TLoopHandlers.Create;
  Handlers.Interactive := True;   { a human is at this keyboard: ask rules can ask }
  try
    SetLength(Msgs, 0);
    ThinkingOn := False;

    { Persistence is on by default in interactive mode -- a passed
      --session resumes that id (or starts fresh under it when the
      file doesn't exist), an empty --session auto-allocates a new
      id so the conversation survives Ctrl-C / crash regardless.
      Codex P1 on PR #117: making this opt-in defeated the whole
      "history survives restarts" point. }
    Session := NewStampedSession(A.Session, Cfg);
    Handlers.MetaRef := @Session.Meta;
    RewireCheckpoints;
    { Tell the active shell backend a session is starting so docker
      can spawn its per-session container BEFORE the first tool
      call. SetCurrentSessionId makes shell_exec / execute_code
      dispatch through the right container (or fall back cleanly
      on local). The matching CloseShellSession runs in the
      finally below. }
    StartShellSession(Session.Meta.Id);
    SetCurrentSessionId(Session.Meta.Id);
    if Session.MetaExists then
    begin
      SetLength(Msgs, Length(Session.Messages));
      for i := 0 to High(Session.Messages) do Msgs[i] := Session.Messages[i];
      SystemPromptOverride := Session.Meta.SystemPromptOverride;
      { Go back to where the session worked (a project dir, a worktree)
        when it still exists and differs from where we were launched.
        The workspace is the directory relative paths and the shell cwd
        resolve against, so without this a resume from $HOME would put
        the session's edits in the wrong tree. }
      if (Session.Meta.Location <> '') and DirectoryExists(Session.Meta.Location) and
         (ExcludeTrailingPathDelimiter(ExpandFileName(Session.Meta.Location)) <> CurrentWorkspace) then
      begin
        ConfigureSandbox(Cfg.Sandbox, Session.Meta.Location);
        PrintLn(Ansi.Dim + '(workspace: ' + Session.Meta.Location + ')' + Ansi.Reset);
      end;
      PrintLn(Ansi.Dim + '(resumed session ' + Session.Meta.Id +
              ' -- ' + IntToStr(Length(Msgs)) + ' messages' +
              ProfileSuffix(Session.Meta.Profile) + ')' + Ansi.Reset);
    end
    else
      PrintLn(Ansi.Dim + '(new session ' + Session.Meta.Id +
              ' -- pasclaw resume ' + Session.Meta.Id + ' to continue later' +
              ProfileSuffix(Session.Meta.Profile) + ')' + Ansi.Reset);

    { Installed prompt skills answer to /name (after the built-ins
      below). Loaded once; `skills_manage` installs mid-session show up
      on the next start, like the tool registration they get. }
    SlashSkills := LoadSkillManifests(GetHome);
    SkModel := '';
    while True do
    begin
      SkModel := '';
      { Edited, with Up/Down history, at a terminal; a plain ReadLn
        when stdin is a pipe (PasClaw.LineEdit). }
      if not ReadEditedLine(Ansi.Bold + '> ' + Ansi.Reset,
                            JoinPath(GetHome, 'input_history'), Line) then Break;
      Line := Trim(Line);
      if (Line = '/quit') or (Line = '/exit') then Break;
      if (Line = '/reset') or (Line = '/new') then
      begin
        SetLength(Msgs, 0);
        SystemPromptOverride := '';   { drop the compacted summary too }
        { /new starts a brand-new session id so the existing one
          stays on disk for resume; /reset keeps the current session
          but clears its messages in place. Distinction matches
          openclaw and nanobot semantics. }
        if Line = '/new' then
        begin
          { Old session's queue might have leftover pending steering
            messages -- drop them before re-keying so the fresh session
            doesn't pick up the previous conversation's interrupts. }
          ClearSteering(Session.Meta.Id);
          Session.Free;
          Session := NewStampedSession('', Cfg);   { fresh id }
          { MetaRef pointed into the freed session; re-aim it before
            any compaction can flush working state into dead memory. }
          Handlers.MetaRef := @Session.Meta;
          RewireCheckpoints;
          PrintLn(Ansi.Dim + '(new session ' + Session.Meta.Id + ')' + Ansi.Reset);
        end
        else
        begin
          ClearSteering(Session.Meta.Id);
          PersistSession;   { writes empty Msgs + cleared override }
          PrintLn(Ansi.Dim + '(history cleared)' + Ansi.Reset);
        end;
        Continue;
      end;
      if Copy(Line, 1, 7) = '/steer ' then
      begin
        { Same-process steering -- handy for testing, but the real
          win is `pasclaw steer <id> "..."` from another terminal
          while a long loop is mid-execution. }
        if PushSteering(Session.Meta.Id, Copy(Line, 8, MaxInt)) then
          PrintLn(Ansi.Dim + '(queued; injects at top of next iteration)' + Ansi.Reset)
        else
          PrintLn(Ansi.Red + '(steer push failed)' + Ansi.Reset);
        Continue;
      end;
      if Line = '/tasks' then
      begin
        { Background jobs (spawn_background / shell_background) of this
          process, running first -- the CLI's view of the gateway's
          Background tab. }
        PrintLn(FormatBackgroundJobsText);
        Continue;
      end;
      if Line = '/tools' then
      begin
        if Reg = nil then
          PrintLn('(tools disabled -- restart without --no-tools)')
        else
        begin
          Names := Reg.Names;
          for i := 0 to High(Names) do PrintLn('  ' + Names[i]);
        end;
        Continue;
      end;
      if (Line = '/help') or (Line = '/?') then
      begin
        PrintLn('  /help        show this list');
        PrintLn('  /status      model + provider + message count + thinking state');
        PrintLn('  /new         clear conversation history (alias: /reset)');
        PrintLn('  /reset       clear conversation history');
        PrintLn('  /compact     force a one-shot summariser pass on the history now');
        PrintLn('  /think       toggle extended thinking on the next turn (if the provider supports it)');
        PrintLn('  /tools       list registered tools');
        PrintLn('  /tasks       list background jobs (spawn_background / shell_background), running first');
        PrintLn('  /mode [plan|build|improve]  show or set the mode (plan = read-only, build = full access, improve = measure-first loop)');
        PrintLn('  /steer <msg> queue a mid-loop steering message for the NEXT iteration');
        PrintLn('  /undo [N]    rewind N turns by restoring file checkpoints (default 1)');
        PrintLn('  /goal [--max N] <objective>');
        PrintLn('               auto-continue turns until a judge model says MET / FAILED (budget N, default 5)');
        PrintLn('  ' + AdvisorCommandHelp);
        PrintLn('  /quit        exit (alias: /exit)');
        if SlashSkillHelp(SlashSkills) <> '' then
        begin
          PrintLn('  prompt skills (installed SKILL.md files with kind: prompt):');
          PrintLn(SlashSkillHelp(SlashSkills));
        end;
        Continue;
      end;
      if (Line = '/mode') or (Copy(Line, 1, 6) = '/mode ') then
      begin
        if Line = '/mode' then
          PrintLn('  mode: ' + ModeName(A.Mode) +
                  '  (/mode plan -> read-only; build -> full; improve -> measure first)')
        else
        begin
          if not ParseMode(Trim(Copy(Line, 7, MaxInt)), A.Mode) then
            PrintLn('  invalid mode -- use plan|build|improve')
          else
          begin
            { Re-build the system prompt so the next turn announces the new
              mode to the model. The dispatch gate is the authority; this
              keeps the model's own behaviour aligned. }
            LoopCfg.Mode := A.Mode;
            LoopCfg.Options.SystemPrompt :=
              BuildSystemPrompt(Cfg, A.SystemPrompt, Reg <> nil, '',
                                A.Mode, A.NoPlan);
            PrintLn('  ' + Ansi.Green + '✓' + Ansi.Reset +
                    ' mode -> ' + ModeName(A.Mode));
          end;
        end;
        Continue;
      end;
      if (Line = '/undo') or (Copy(Line, 1, 6) = '/undo ') then
      begin
        HandleUndoCommand(Copy(Line, 7, MaxInt));
        Continue;
      end;
      if (Line = '/goal') or (Copy(Line, 1, 6) = '/goal ') then
      begin
        HandleGoalCommand(Copy(Line, 7, MaxInt));
        Continue;
      end;
      if (Line = '/advisor') or (Copy(Line, 1, 9) = '/advisor ') then
      begin
        { The tool follows on the next request: the registry asks the
          advisor settings on every lookup. }
        PrintLn('  ' + AdvisorCommand(Copy(Line, 10, MaxInt)));
        if Reg = nil then
          PrintLn(Ansi.Dim + '  (tools are off in this run, so the agent cannot call it)' + Ansi.Reset);
        Continue;
      end;
      if Line = '/status' then
      begin
        if Provider <> nil then
          PrintLn('  provider:  ' + Provider.GetName)
        else
          PrintLn('  provider:  (offline)');
        PrintLn('  model:     ' + Model);
        PrintLn('  messages:  ' + IntToStr(Length(Msgs)));
        if Reg <> nil then
          PrintLn('  tools:     ' + IntToStr(Reg.Count))
        else
          PrintLn('  tools:     (disabled)');
        if ThinkingOn then
          PrintLn('  thinking:  on (next turn)')
        else
          PrintLn('  thinking:  off');
        { AdvisorStatus reads "advisor: ..."; drop its label for the column. }
        PrintLn('  advisor:   ' + Copy(AdvisorStatus, Length('advisor: ') + 1, MaxInt));
        if SystemPromptOverride <> '' then
          PrintLn('  compacted: yes (summary in system prompt)')
        else
          PrintLn('  compacted: no');
        if Cfg.PromptCache.Enabled then
        begin
          if TotalPrompt > 0 then
            PrintLn(Format('  cache:     on, %d read / %d written (%d%% hit on prompt so far)',
                           [TotalCacheRead, TotalCacheWrite,
                            (TotalCacheRead * 100) div TotalPrompt]))
          else
            PrintLn('  cache:     on, no turns yet');
        end
        else
          PrintLn('  cache:     off (prompt_cache.enabled=false in config)');
        if Session <> nil then
        begin
          i := PendingSteeringCount(Session.Meta.Id);
          if i > 0 then
            PrintLn('  steering:  ' + IntToStr(i) + ' pending (folded at next iteration)')
          else
            PrintLn('  steering:  none queued');
        end;
        Continue;
      end;
      if Line = '/think' then
      begin
        if (Provider <> nil) and (not Provider.SupportsThinking) then
        begin
          PrintLn(Ansi.Yellow + 'provider ' + Provider.GetName +
                  ' does not support extended thinking -- flag ignored.' + Ansi.Reset);
          Continue;
        end;
        ThinkingOn := not ThinkingOn;
        if ThinkingOn then
          PrintLn(Ansi.Dim + '(thinking on for next turn)' + Ansi.Reset)
        else
          PrintLn(Ansi.Dim + '(thinking off)' + Ansi.Reset);
        Continue;
      end;
      if Line = '/compact' then
      begin
        if Length(Msgs) = 0 then
        begin
          PrintLn(Ansi.Dim + '(no history to compact)' + Ansi.Reset);
          Continue;
        end;
        if Offline then
        begin
          PrintLn(Ansi.Yellow + '/compact needs a configured provider to summarise.' + Ansi.Reset);
          Continue;
        end;
        CompactOptsLocal := DefaultCompactOptions;
        CompactOptsLocal.ThresholdTokens    := Cfg.Compaction.ThresholdTokens;
        CompactOptsLocal.RetainBudgetTokens := Cfg.Compaction.RetainBudgetTokens;
        CompactOptsLocal.KeepRecentTurns    := Cfg.Compaction.KeepRecentTurns;
        CompactOptsLocal.SummaryBudget      := Cfg.Compaction.SummaryBudget;
        CompactOptsLocal.WindowTokens       := Cfg.ContextWindow;
        CompactOptsLocal.OnBefore           := Handlers.OnBeforeCompact;
        { The loop's own resolution (retention, the summariser's cap),
          then the slice forced. }
        CompactOptsLocal := ResolveLoopCompactOptions(CompactOptsLocal,
          ProviderEntryName(Provider), Model, Model);
        CompactOptsLocal.ThresholdTokens := 1;  { force the slice }
        CompactedLiveOpts := DefaultChatOptions;
        ApplyPromptCacheConfig(CompactedLiveOpts, Cfg.PromptCache);
        if SystemPromptOverride <> '' then
          CompactedLiveOpts.SystemPrompt := SystemPromptOverride;
        Msgs := CompactMessages(Provider, Model, Msgs,
                                 CompactedLiveOpts, CompactOptsLocal);
        SystemPromptOverride := CompactedLiveOpts.SystemPrompt;
        { Persist the compacted state immediately -- otherwise a
          /quit or Ctrl-C before the next LLM turn loses the
          summary and resume replays the full transcript. Codex P2
          on PR #117. }
        PersistSession;
        PrintLn(Ansi.Dim + '(history compacted; summary folded into system prompt)' + Ansi.Reset);
        Continue;
      end;
      if Line = '' then Continue;

      (* A slash that is not a built-in but names an installed prompt
         skill: expand the template with the rest of the line. Where it
         runs comes from the skill's frontmatter -- agent: through the
         spawn tool, subagent: in a fresh child loop on this registry,
         else as this turn's user message; model: overrides the model
         for that run. The transcript records the command the operator
         typed and the child's reply, so the main conversation knows
         what was done without carrying the child's tool traffic. *)
      if (Line[1] = '/') and ResolveSlashSkill(Line, SlashSkills, SkSpec, SkArgs) then
      begin
        SkModel := SkSpec.Model;
        if (SkSpec.Agent <> '') and (not Offline) and (Reg <> nil) then
        begin
          PrintLn(Ansi.Dim + '(skill /' + SkSpec.Name + ' -> subagent ' + SkSpec.Agent + ')' + Ansi.Reset);
          SkOut := Reg.RunTool('spawn', SlashSkillSpawnArgs(SkSpec, ExpandSlashSkill(SkSpec, SkArgs)), SkErr);
          if SkErr <> '' then SkOut := '(spawn failed: ' + SkErr + ')';
          PrintLn(Ansi.Cyan + 'assistant' + Ansi.Reset + ' > ' + SkOut);
          SetLength(Msgs, Length(Msgs) + 2);
          Msgs[High(Msgs) - 1] := MakeMessage(mrUser, Line);
          Msgs[High(Msgs)]     := MakeMessage(mrAssistant, SkOut);
          PersistSession;
          Continue;
        end;
        if SkSpec.Subagent and (not Offline) then
        begin
          PrintLn(Ansi.Dim + '(skill /' + SkSpec.Name + ' -> child session)' + Ansi.Reset);
          SkChildCfg := BuildLoopConfig(Cfg, Provider, Reg, Model, A, Handlers, Line);
          if SkModel <> '' then SkChildCfg.Model := SkModel;
          SetLength(SkChildHist, 1);
          SkChildHist[0] := MakeMessage(mrUser, ExpandSlashSkill(SkSpec, SkArgs));
          if RunToolLoop(SkChildCfg, SkChildHist, SkChildLoop) then
            SkOut := SkChildLoop.Content
          else
            SkOut := '(child session failed)';
          PrintLn(Ansi.Cyan + 'assistant' + Ansi.Reset + ' > ' + SkOut);
          SetLength(Msgs, Length(Msgs) + 2);
          Msgs[High(Msgs) - 1] := MakeMessage(mrUser, Line);
          Msgs[High(Msgs)]     := MakeMessage(mrAssistant, SkOut);
          PersistSession;
          Continue;
        end;
        PrintLn(Ansi.Dim + '(skill /' + SkSpec.Name + ')' + Ansi.Reset);
        Line := ExpandSlashSkill(SkSpec, SkArgs);
      end;

      SetLength(Msgs, Length(Msgs) + 1);
      Msgs[High(Msgs)] := MakeMessage(mrUser, Line);

      if Offline then
      begin
        PrintLn(Ansi.Cyan + 'assistant' + Ansi.Reset + ' (offline): I would respond once a provider is configured.');
        SetLength(Msgs, Length(Msgs) + 1);
        Msgs[High(Msgs)] := MakeMessage(mrAssistant, '(no response -- offline)');
        Continue;
      end;

      LoopCfg := BuildLoopConfig(Cfg, Provider, Reg, Model, A, Handlers, Line);
      { meta.stats after every model call (see RunSingleTurn) }
      if Cfg.StatsCollectionEnabled then LoopCfg.OnRunningStats := Handlers.OnRunningStats;
      if SkModel <> '' then
      begin
        LoopCfg.Model := SkModel;       { a slash skill's model: for this turn }
        LoopCfg.ModelPinned := True;    { ...which the auto-router below keeps }
      end;
      { After the first compaction the summary lives in
        LiveOptions.SystemPrompt inside RunToolLoop and gets returned
        via Loop.FinalSystemPrompt. We override here so the next turn
        ships the summary back to the provider; without it
        BuildSystemPrompt rebuilds the original prompt and the
        compacted summary leaks out of the conversation. It was built
        for the mode of an earlier turn, so point it at the current one:
        a /mode switch otherwise changes the gate but not what the
        model is told. }
      if SystemPromptOverride <> '' then
        LoopCfg.Options.SystemPrompt :=
          RetargetModeSection(SystemPromptOverride, A.Mode);
      { Working-state snapshot from prior turns goes BEFORE the
        compacted summary (or the freshly-built default system
        prompt) so the model sees structured edit/shell/error
        context at the top of every turn. Empty string when the
        snapshot is empty -- pre-feature sessions stay verbatim. }
      WorkingStateBlock := FormatWorkingStateBlock(Session.Meta);
      if WorkingStateBlock <> '' then
        LoopCfg.Options.SystemPrompt :=
          WorkingStateBlock + sLineBreak + LoopCfg.Options.SystemPrompt;
      { Anchor OpenAI's prompt_cache_key to the persistent session
        id so the cache bucket lines up across turns of THIS chat
        (not someone else's parallel session that happens to share a
        prefix). Anthropic ignores the field; OpenAI uses it to pin
        prefix routing on the back-end. }
      if Session <> nil then
      begin
        LoopCfg.Options.CacheKey := Session.Meta.Id;
        { Steering queue key -- RunToolLoop drains it at iteration
          top and folds pending messages into history as
          "[user steering] ..." system notes. The other terminal's
          `pasclaw steer <session-id> "..."` writes to the same
          file the loop is about to read. }
        LoopCfg.SteeringKey := Session.Meta.Id;
        { Background subagents: bind the coordinator to this session
          on first turn (idempotent re-binds are cheap), and let
          RunToolLoop fold finished results into the system prompt
          via the same channel steering uses. }
        if BgCoord <> nil then
        begin
          BgCoord.SetKey(Session.Meta.Id);
          LoopCfg.BackgroundDrainKey := Session.Meta.Id;
        end;
      end;
      { /think: apply ThinkingLevel for this turn, then clear so
        subsequent turns reset (matches the OpenClaw /think model --
        single-turn extended thinking). The user can /think again
        to keep it on. }
      if ThinkingOn then
      begin
        LoopCfg.Options.ThinkingLevel := 'medium';
        ThinkingOn := False;
      end;

      { Auto-router: classify the latest user message and, if it looks easy
        enough, swap LoopCfg.Provider to the cheap provider for this turn (and
        prepend the primary to the fallback chain). Shared with the TUI /
        gateway / component via ApplyAutoRoute -- one implementation, all
        surfaces. No-op unless Cfg.AutoRouter.Enabled. }
      RoutedThisTurn := False;
      if (not Offline) and (PrimaryProvider <> nil) then
        if ApplyAutoRoute(LoopCfg, Cfg, Msgs, RoutedProviderNm, RoutedScoreVal) then
        begin
          RoutedThisTurn      := True;
          RoutedModelOverride := LoopCfg.Model;   { for the assistant label }
          PrintLn(Ansi.Dim + '(routed -> ' + RoutedProviderNm +
                  ' [score=' + FormatFloat('0.00', RoutedScoreVal) + '])' + Ansi.Reset);
        end;

      { Open a fresh checkpoints turn so any fs_write / fs_edit_hashline
        this loop fires lands in turn-NNNN/ under this session. No-op
        when checkpoints aren't enabled. The checkpoints module owns
        its turn counter internally (resumed from on-disk state at
        InitCheckpoints), so the FPC line-based agent and the TUI
        agree on what /undo N rolls back to. }
      BeginTurn;

      if RunToolLoop(LoopCfg, Msgs, Loop) then
      begin
        if RoutedThisTurn then
          PrintLn(Ansi.Cyan + 'assistant' + Ansi.Reset + ' (' +
                  RoutedProviderNm + '/' + RoutedModelOverride +
                  ', auto-routed):')
        else
          PrintLn(Ansi.Cyan + 'assistant' + Ansi.Reset + ' (' + Provider.GetName + '/' + Model + '):');
        PrintLn(MaybeRender(Cfg, Loop.Content));
        { Stopped at the iteration cap mid-task -- surface it so the
          operator knows the answer is partial and can just type "continue"
          (the interactive history carries over to the next turn). }
        if Loop.VerifyRounds > 0 then
          if Loop.Verified then
            PrintLn(Ansi.Green + Loop.VerifyReport + Ansi.Reset)
          else
            PrintLn(Ansi.Red + Loop.VerifyReport + ' -- the answer above is NOT verified' + Ansi.Reset);
        if Loop.HitMaxIterations then
          PrintLn(Ansi.Yellow + FormatMaxIterNotice(Loop, Loop.Iterations,
                  AgentRaiseLimitHint, {Resumable=} True) + Ansi.Reset);
        if Loop.TotalUsage.InputTokens + Loop.TotalUsage.OutputTokens > 0 then
        begin
          { Surface aggregate usage across every provider call in the
            turn (incl. tool-using rounds), not just the final reply.
            Codex P2 on PR #118. }
          PrintLn(Ansi.Dim + FormatTokenLine(Loop.TotalUsage, Loop.Iterations) + Ansi.Reset);
          Inc(TotalPrompt,     TotalPromptTokens(Loop.TotalUsage, Provider.GetName));
          Inc(TotalCacheRead,  Loop.TotalUsage.CacheReadTokens);
          Inc(TotalCacheWrite, Loop.TotalUsage.CacheCreatedTokens);
        end;
        if Cfg.StatsCollectionEnabled and (Session <> nil) then
        begin
          { what OnRunningStats has not put in the meta already }
          UnpersistedTurnStats(Loop, RestUsage, RestToolCalls, RestTruncated);
          AccumulateTurnStats(Session.Meta,
                              RestUsage.InputTokens,
                              RestUsage.OutputTokens,
                              RestUsage.CacheReadTokens,
                              RestUsage.CacheCreatedTokens,
                              RestToolCalls,
                              RestTruncated);
        end;

        { Opt-in distilled memory: background-distil the latest exchange
          into the fact store. Best-effort, non-blocking; needs a session
          for provenance. Uses the chat provider, no ONNX -- on the
          background model when the operator configured one, else the
          turn's model. }
        if Cfg.MemoryDistillEnabled and (Session <> nil) then
          ScheduleDistill(Provider, ModelOr(BackgroundModelOn(Cfg, A.Provider), Model), GetHome, Session.Meta.Id,
            BuildRecentTranscript(Loop.FinalMessages, Loop.Content, DefaultRecentMsgs));

        { Pick up the compacted history from RunToolLoop so the next
          interactive turn starts from the summarised state, not the
          full pre-compaction transcript (Codex PR #87 P2). If
          compaction didn't fire this turn, Loop.FinalMessages mirrors
          Msgs + new assistant/tool entries -- same growth path as
          before. If it DID fire, Msgs shrinks to the compacted view
          and SystemPromptOverride below preserves the summary across
          subsequent BuildLoopConfig calls. }
        if Length(Loop.FinalMessages) > 0 then
        begin
          SetLength(Msgs, Length(Loop.FinalMessages) + 1);
          for i := 0 to High(Loop.FinalMessages) do
            Msgs[i] := Loop.FinalMessages[i];
          Msgs[High(Msgs)] := MakeMessage(mrAssistant, Loop.Content);
        end
        else
        begin
          SetLength(Msgs, Length(Msgs) + 1);
          Msgs[High(Msgs)] := MakeMessage(mrAssistant, Loop.Content);
        end;
        { Without the per-turn working-state prefix prepended above:
          persisting it would re-prepend it on every later turn. }
        SystemPromptOverride := StripWorkingStatePrefix(Loop.FinalSystemPrompt,
                                                        WorkingStateBlock);

        { Refresh the working-state snapshot from this turn's final
          history (fs_write/fs_edit paths, shell commands, tool
          errors). Updates Session.Meta.WorkingState in place;
          PersistSession below writes it out so a /quit-then-resume
          picks up the same context next time. }
        if Length(Loop.FinalMessages) > 0 then
          UpdateWorkingStateAfterTurn(Session.Meta, Loop.FinalMessages);

        { Persist after every successful turn -- crash / Ctrl-C in
          the middle of the NEXT user prompt only loses what they
          were typing, not the existing conversation. }
        PersistSession;

        { The grey guess at the next message, in the empty line the
          next prompt starts with; Tab or Right takes it. Made here, on
          the chat's own provider and model, with the last reply and
          the recent prompts only (PasClaw.Agent.SuggestLocal). Only at
          a terminal, never on the relay. }
        if not Offline then
          SetNextLineSuggestion(TerminalSuggestion(Cfg.PromptSuggestions.Enabled,
            PrimaryProvider, Model, Msgs, Cfg.PromptSuggestions.History));
      end;
    end;
  finally
    Handlers.Free;
    FreeMCPClients(MCPClients);
    if Spawn <> nil then Spawn.Free;
    Reg.Free;
    if Session <> nil then
    begin
      { Stop the per-session container before freeing the session
        meta. The Local backend's CloseSession is a no-op; the
        Docker backend issues `docker stop <name>` (which --rm
        cleans up). }
      CloseShellSession(Session.Meta.Id);
      SetCurrentSessionId('');
      Session.Free;
    end;
  end;
end;

{ ============================================================
  `pasclaw acp` -- the loop behind the Agent Client Protocol.
  ============================================================ }

type
  (* One ACP session's PasClaw side: the persisted session and the
     compacted system prompt carried from turn to turn, as RunInteractive
     carries them. *)
  TACPSessionState = class
    Session:     TSession;
    SysOverride: string;
    destructor Destroy; override;
  end;

  (* The real TACPHost: PasClaw's tool loop, built once per process the way
     RunSingleTurn builds it, shared by every session the client opens.
     What differs per session is passed per turn -- the editor's project
     directory as the loop's workspace, the session id as the steering /
     background / cache key, the mode. *)
  TACPLoopHost = class(TACPHost)
  private
    FCfg:      TConfig;
    FArgs:     TAgentArgs;
    FProvider: ILLMProvider;
    FModel:    string;
    FReg:      TToolRegistry;
    FMCP:      TMCPClientList;
    FMCPNames: TStringList;        { servers connected so far, by name }
    FMCPLock:  TCriticalSection;
    FSpawn:    TSpawnTool;
    FBg:       TBackgroundSpawnCoordinator;
    { --profile or $PASCLAW_PROFILE chose this process's profile on
      purpose, over whatever a loaded session was created under. }
    FProfileChosen: Boolean;
    procedure ConnectClientMCP(Servers: TJsonArray);
  public
    constructor Create(Cfg: TConfig; const A: TAgentArgs; Provider: ILLMProvider;
                       const Model: string; ProfileChosen: Boolean);
    destructor Destroy; override;
    function OpenSession(S: TACPSession; McpServers: TJsonArray; Load: Boolean;
                         out History: TMessageArray; out NotFound: Boolean;
                         out Err: string): Boolean; override;
    function RunPrompt(S: TACPSession; const PromptText: string;
                       Turn: TACPTurn): TACPTurnOutcome; override;
  private
    function RunTurn(S: TACPSession; St: TACPSessionState;
                             const PromptText: string; Turn: TACPTurn): TACPTurnOutcome;
  end;

  { stdout, one line per message, flushed: the client reads as we write. }
  TACPStdout = class
    procedure WriteLine(const Line: string);
  end;

destructor TACPSessionState.Destroy;
begin
  Session.Free;
  inherited;
end;

procedure TACPStdout.WriteLine(const Line: string);
begin
  WriteLn(Output, Line);
  Flush(Output);
end;

constructor TACPLoopHost.Create(Cfg: TConfig; const A: TAgentArgs;
  Provider: ILLMProvider; const Model: string; ProfileChosen: Boolean);
begin
  inherited Create;
  FCfg := Cfg;
  FArgs := A;
  FProvider := Provider;
  FModel := Model;
  FProfileChosen := ProfileChosen;
  FMCPNames := TStringList.Create;
  FMCPLock := TCriticalSection.Create;
  FReg := nil;
  if not A.NoTools then
  begin
    FReg := NewBuiltinRegistry((not A.NoHashline) and Cfg.HashlineEnabled,
                               Cfg.VaultToolsEnabled,
                               HasConfiguredWebSearchProvider(Cfg),
                               Cfg.WebFetchEnabled,
                               (Cfg.ToolOutputCap > 0) or Cfg.CondenseReversible,
                               Cfg.CronToolEnabled,
                               Cfg.DatabaseJSON,
                               Cfg.DesktopToolsEnabled,
                               Cfg.Worktree.Enabled);
    RegisterSkillManageTool(FReg, Cfg);
    RegisterSkillDisclosureTools(FReg, Cfg);
  end;
  FMCP := ConnectMCP(Cfg, FReg, A.NoMCP);
  FSpawn := MaybeRegisterSpawnTool(Cfg, Provider, FReg, Model);
  FBg := MaybeRegisterBackgroundSpawnTools(Cfg, Provider, FReg, Model);
end;

destructor TACPLoopHost.Destroy;
begin
  FreeMCPClients(FMCP);
  FSpawn.Free;
  FReg.Free;
  FMCPLock.Free;
  FMCPNames.Free;
  inherited;
end;

(* The client's own MCP servers (session/new mcpServers). Stdio only -- the
   one transport every ACP agent must take, and the only one advertised.
   Connected into the shared registry once per name: a client typically
   sends the same servers with every session. *)
procedure TACPLoopHost.ConnectClientMCP(Servers: TJsonArray);
var
  i, j: Integer;
  O: TJsonObject;
  Args: TJsonArray;
  Env: TJsonArray;
  Name, Typ, ArgStr, A: string;
  Add: array of TMCPServer;
  NewClients: TMCPClientList;
begin
  if (Servers = nil) or (FReg = nil) or FArgs.NoMCP then Exit;
  SetLength(Add, 0);
  FMCPLock.Enter;
  try
    for i := 0 to Servers.Count - 1 do
    begin
      O := Servers.ItemObject(i);   { wrappers the caller frees: O, Args, Env }
      if O = nil then Continue;
      Args := nil;
      Env := nil;
      try
        Name := O.GetStr('name', '');
        Typ := O.GetStr('type', '');
        if (Typ <> '') and (Typ <> 'stdio') then
        begin
          LogWarn('acp: mcp server "%s" uses %s, which this agent does not take (stdio only)',
                  [Name, Typ]);
          Continue;
        end;
        if (Name = '') or (O.GetStr('command', '') = '') or
           (FMCPNames.IndexOf(Name) >= 0) then
          Continue;
        { args go through the launcher's quote-aware split, so quote each. }
        ArgStr := '';
        Args := O.ChildArray('args');
        if Args <> nil then
          for j := 0 to Args.Count - 1 do
          begin
            A := Args.ItemStr(j);
            if Pos('"', A) > 0 then A := '''' + A + '''' else A := '"' + A + '"';
            if ArgStr <> '' then ArgStr := ArgStr + ' ';
            ArgStr := ArgStr + A;
          end;
        Env := O.ChildArray('env');
        if (Env <> nil) and (Env.Count > 0) then
          LogWarn('acp: mcp server "%s": its env is not passed on -- PasClaw''s MCP ' +
                  'launcher starts servers with the agent''s own environment', [Name]);
        SetLength(Add, Length(Add) + 1);
        Add[High(Add)] := Default(TMCPServer);
        Add[High(Add)].Name := Name;
        Add[High(Add)].Cmd := O.GetStr('command', '');
        Add[High(Add)].Args := ArgStr;
        Add[High(Add)].Enabled := True;
        Add[High(Add)].CodeMode := FCfg.MCPCodeModeDefault;
        FMCPNames.Add(Name);
      finally
        Env.Free;
        Args.Free;
        O.Free;
      end;
    end;
    if Length(Add) = 0 then Exit;
    { The shared config stays as it is: turns of other sessions read it. }
    NewClients := ConnectMCPServerList(Add, FCfg, FReg);
    for i := 0 to High(NewClients) do
    begin
      SetLength(FMCP, Length(FMCP) + 1);
      FMCP[High(FMCP)] := NewClients[i];
    end;
  finally
    FMCPLock.Leave;
  end;
end;

function TACPLoopHost.OpenSession(S: TACPSession; McpServers: TJsonArray;
  Load: Boolean; out History: TMessageArray; out NotFound: Boolean;
  out Err: string): Boolean;
var
  St: TACPSessionState;
  Running: string;
begin
  Result := False;
  NotFound := False;
  Err := '';
  SetLength(History, 0);
  if Load and not IsSafeSessionId(S.Id) then
  begin
    NotFound := True;
    Err := 'no such session: ' + S.Id;
    Exit;
  end;
  if not Load then S.Id := NewSessionId;
  St := TACPSessionState.Create;
  St.Session := NewStampedSession(S.Id, FCfg);
  if Load then
  begin
    if not St.Session.MetaExists then
    begin
      St.Free;
      NotFound := True;
      Err := 'no such session: ' + S.Id;
      Exit;
    end;
    { A session keeps the profile it was created under (a `security`
      session stays sandboxed), as `pasclaw agent --session` does. This
      process has one config for every session, so it cannot switch to
      that profile; it refuses rather than run the session without it. }
    if (not FProfileChosen) and (St.Session.Meta.Profile <> '') and
       (St.Session.Meta.Profile <> FCfg.ProfileName) then
    begin
      if FCfg.ProfileName = '' then Running := 'no profile'
      else Running := 'profile "' + FCfg.ProfileName + '"';
      Err := Format('session %s was created under profile "%s", and this agent ' +
                    'runs %s -- start it with `pasclaw acp --profile %s` to open it',
                    [S.Id, St.Session.Meta.Profile, Running, St.Session.Meta.Profile]);
      St.Free;
      Exit;
    end;
    History := Copy(St.Session.Messages);
    St.SysOverride := St.Session.Meta.SystemPromptOverride;
  end;
  { Where the session works is the editor's project, not PasClaw's
    workspace (what Save records by default): `pasclaw resume <id>` goes
    back to it. }
  St.Session.Meta.Location := S.Cwd;
  { The shell backend makes the project visible to the session's commands
    (docker mounts it in the session's container). A container already
    started for another project does not have this one: stop it, and the
    next command starts one that does. }
  if ShellSessionDir(S.Id) <> S.Cwd then
  begin
    if ShellSessionDir(S.Id) <> '' then CloseShellSession(S.Id);
    SetShellSessionDir(S.Id, S.Cwd);
  end;
  ConnectClientMCP(McpServers);
  S.Mode := FArgs.Mode;
  S.Data := St;
  Result := True;
end;

function TACPLoopHost.RunPrompt(S: TACPSession; const PromptText: string;
  Turn: TACPTurn): TACPTurnOutcome;
var
  St: TACPSessionState;
  SavedWs, SavedSid: string;
begin
  Result := Default(TACPTurnOutcome);
  Result.StopReason := 'end_turn';
  St := TACPSessionState(S.Data);
  if FProvider = nil then
  begin
    Result.Error := 'no provider configured -- run `pasclaw onboard`';
    Exit;
  end;
  { The editor's project is this thread's workspace for the whole turn,
    not only for tool dispatches (LoopCfg.Workspace): the system prompt is
    built from it too -- its Workspace section, the project's AGENTS.md and
    instruction files. Sessions and memory stay in PasClaw's home.

    The session is this thread's shell session the same way (the docker
    backend's container), and LoopCfg.ShellSessionId carries it to the
    loop's parallel workers and to any background job the turn starts,
    which captures it and keeps it after the turn ends. Per thread, not
    process-wide: sessions run their turns side by side, and a job never
    reads an id another session's turn set or this turn's end cleared.
    A session's container lives until the process exits, when the backend
    stops every one it started -- ACP has no "this thread is done", and a
    reloaded session keeps its id, so it keeps its container too. }
  SavedWs := ThreadSandboxWorkspace;
  SavedSid := ThreadShellSessionId;
  SetThreadSandboxWorkspace(S.Cwd);
  SetThreadShellSessionId(S.Id);
  try
    Result := RunTurn(S, St, PromptText, Turn);
  finally
    SetThreadShellSessionId(SavedSid);
    SetThreadSandboxWorkspace(SavedWs);
  end;
end;

function TACPLoopHost.RunTurn(S: TACPSession; St: TACPSessionState;
  const PromptText: string; Turn: TACPTurn): TACPTurnOutcome;
var
  RestUsage: TUsageInfo;                   { the turn counters not yet in meta.stats }
  RestToolCalls, RestTruncated: Int64;
  A: TAgentArgs;
  Handlers: TLoopHandlers;
  LoopCfg: TToolLoopConfig;
  Loop: TToolLoopResult;
  Msgs: TMessageArray;
  WorkingStateBlock, RoutedNm, Failed: string;
  i: Integer;
begin
  Result := Default(TACPTurnOutcome);
  Result.StopReason := 'end_turn';
  A := FArgs;
  A.Mode := S.Mode;
  { The model should know it is in an editor, and that the project it
    names is the code the user means. }
  A.SystemPrompt := Trim(FArgs.SystemPrompt + sLineBreak + sLineBreak +
    'You are running inside an editor through the Agent Client Protocol. ' +
    'The user''s project is ' + S.Cwd + ': tools resolve relative paths ' +
    'there, and that is the code the user means. The editor shows your ' +
    'tool calls and file edits as you make them.');
  Msgs := Copy(St.Session.Messages);
  SetLength(Msgs, Length(Msgs) + 1);
  Msgs[High(Msgs)] := MakeMessage(mrUser, PromptText);

  Handlers := TLoopHandlers.Create;
  try
    Handlers.Quiet := True;
    Handlers.MetaRef := @St.Session.Meta;
    LoopCfg := BuildLoopConfig(FCfg, FProvider, FReg, FModel, A, Handlers, PromptText);
    { meta.stats after every model call (see RunSingleTurn) }
    if FCfg.StatsCollectionEnabled then LoopCfg.OnRunningStats := Handlers.OnRunningStats;
    if St.SysOverride <> '' then
      LoopCfg.Options.SystemPrompt := RetargetModeSection(St.SysOverride, S.Mode);
    WorkingStateBlock := FormatWorkingStateBlock(St.Session.Meta);
    if WorkingStateBlock <> '' then
      LoopCfg.Options.SystemPrompt := WorkingStateBlock + sLineBreak +
                                      LoopCfg.Options.SystemPrompt;
    { The loop's events are the protocol's events. }
    LoopCfg.OnText       := Turn.Text;
    LoopCfg.OnTextDelta  := Turn.TextDelta;   { as it is written, when the provider streams }
    LoopCfg.OnThoughtDelta := Turn.ThoughtDelta;   { the model's thinking, likewise }
    LoopCfg.OnToolCall   := Turn.ToolCall;
    LoopCfg.OnToolResult := Turn.ToolResult;
    LoopCfg.OnAsk        := Turn.Ask;
    LoopCfg.ShouldCancel := Turn.Cancelled;
    LoopCfg.Workspace          := S.Cwd;
    LoopCfg.ShellSessionId     := S.Id;
    LoopCfg.SteeringKey        := S.Id;   { also where "allow for this session" is kept }
    LoopCfg.BackgroundDrainKey := S.Id;
    LoopCfg.Options.CacheKey   := S.Id;
    LoopCfg.Identity := MakeIdentity('acp',
      GetEnvironmentVariable({$IFDEF MSWINDOWS}'USERNAME'{$ELSE}'USER'{$ENDIF}));
    if LoopCfg.Identity.UserId = '' then LoopCfg.Identity.UserId := 'local';
    ApplyAutoRoute(LoopCfg, FCfg, Msgs, RoutedNm);

    if not RunToolLoop(LoopCfg, Msgs, Loop) then
    begin
      if Turn.Cancelled then Exit;
      Result.Error := Format('the model call failed (HTTP %d)', [Loop.LastResp.StatusCode]);
      Exit;
    end;

    { History as RunInteractive keeps it: the loop's final messages (with
      any compaction applied) and the closing answer. }
    if Length(Loop.FinalMessages) > 0 then
    begin
      SetLength(Msgs, Length(Loop.FinalMessages));
      for i := 0 to High(Loop.FinalMessages) do Msgs[i] := Loop.FinalMessages[i];
    end;
    { A provider that could not answer leaves its error in Content. That
      is the turn's error, not the model's reply: the editor shows it as
      one, and the session does not keep it as something the assistant
      said. Tool work done before the failure stays, as on cancel; a
      prompt nothing answered does not. }
    if ProviderRefused(Loop, Failed) then
    begin
      Result.Error := Failed;
      if (Length(Msgs) > 0) and (Msgs[High(Msgs)].Role = mrUser) then
        SetLength(Msgs, Length(Msgs) - 1);
    end
    else if Trim(Loop.Content) <> '' then
    begin
      SetLength(Msgs, Length(Msgs) + 1);
      Msgs[High(Msgs)] := MakeMessage(mrAssistant, Loop.Content);
    end;
    St.SysOverride := Loop.FinalSystemPrompt;
    if (WorkingStateBlock <> '') and
       (Copy(St.SysOverride, 1, Length(WorkingStateBlock) + Length(sLineBreak)) =
        WorkingStateBlock + sLineBreak) then
      St.SysOverride := Copy(St.SysOverride,
                             Length(WorkingStateBlock) + Length(sLineBreak) + 1, MaxInt);
    if Length(Loop.FinalMessages) > 0 then
      UpdateWorkingStateAfterTurn(St.Session.Meta, Loop.FinalMessages);
    if FCfg.StatsCollectionEnabled then
    begin
      { what OnRunningStats has not put in the meta already }
      UnpersistedTurnStats(Loop, RestUsage, RestToolCalls, RestTruncated);
      AccumulateTurnStats(St.Session.Meta,
                          RestUsage.InputTokens, RestUsage.OutputTokens,
                          RestUsage.CacheReadTokens, RestUsage.CacheCreatedTokens,
                          RestToolCalls, RestTruncated);
    end;

    { What the reply alone would not say. }
    if Loop.VerifyRounds > 0 then
      if Loop.Verified then Turn.Notice(Loop.VerifyReport)
      else Turn.Notice(Loop.VerifyReport + ' -- the answer above is NOT verified');
    if Loop.Cancelled then
      Result.StopReason := 'cancelled'
    else if Loop.HitMaxIterations then
    begin
      Turn.Notice(FormatMaxIterNotice(Loop, Loop.Iterations, AgentRaiseLimitHint, True));
      Result.StopReason := 'max_turn_requests';
    end
    else if SameText(Loop.LastResp.FinishReason, 'length') or
            SameText(Loop.LastResp.FinishReason, 'max_tokens') then
      Result.StopReason := 'max_tokens';
  finally
    Handlers.Free;
    { Persist whatever the turn did -- a cancelled turn's work included. }
    St.Session.Messages := Msgs;
    St.Session.Meta.SystemPromptOverride := St.SysOverride;
    St.Session.Meta.Model := FModel;
    if FProvider <> nil then St.Session.Meta.Provider := FProvider.GetName;
    St.Session.AutoTitle;
    St.Session.Touch;
    try
      RecordAndSave(St.Session);
    except
      on E: Exception do LogWarn('acp: could not save session %s: %s', [S.Id, E.Message]);
    end;
  end;
end;

function Cmd_ACP_Run(const Argv: array of string): Integer;
var
  A: TAgentArgs;
  Cfg: TConfig;
  Provider: ILLMProvider;
  Model, Err, Line, BackendDesc: string;
  KindSelected: TShellBackendKind;
  Host: TACPLoopHost;
  Agent: TACPAgent;
  Out_: TACPStdout;
begin
  { stdout is the protocol from the first byte: every word for a person
    goes to stderr. }
  if not ParseArgs(Argv, A) then
  begin
    PrintLnErr('usage: pasclaw acp [--model M] [--provider P] [--mode build|plan|improve|space]');
    PrintLnErr('                   [--max-iterations N] [--system S] [--thinking low|medium|high]');
    PrintLnErr('                   [--no-mcp] [--profile P] [--backend local|docker]');
    Exit(1);
  end;
  { An editor turn does real work; the CLI's default of 8 rounds is a
    one-shot's budget. An explicit --max-iterations still wins, 8 included. }
  if not A.MaxIterationsSet then A.MaxIterations := 50;
  Cfg := LoadConfig(A.Profile);
  try
    if A.OrientOverride = ooOn then Cfg.OrientTaskAware := True
    else if A.OrientOverride = ooOff then Cfg.OrientTaskAware := False;
    { The advisor, as `pasclaw agent` seeds it: the same registry builder
      lists the tool from these settings. }
    if not ApplyAdvisorFlags(Cfg, A.Advisor, A.NoAdvisor, Err) then
    begin
      LogError('acp: %s', [Err]);
      Exit(2);
    end;
    if Cfg.MemoryDistillEnabled then EnableBestFactEmbedder(GetHome);
    ConfigureSandbox(Cfg.Sandbox, '');
    try
      InstallShellBackend(Cfg, A.BackendOverride, KindSelected, BackendDesc);
    except
      on E: Exception do
      begin
        LogError('acp: %s', [E.Message]);
        Exit(1);
      end;
    end;
    if not PickProvider(Cfg, A, Provider, Err) then
    begin
      { Still speak the protocol -- an editor shows the reason on the
        first prompt instead of a dead process. }
      LogError('acp: provider not configured (%s) -- run `pasclaw onboard`', [Err]);
      Provider := nil;
    end;
    if A.Model <> '' then Model := A.Model else Model := Cfg.DefaultModel;
    LogInfo('acp: ready (model %s)', [Model]);
    Host := TACPLoopHost.Create(Cfg, A, Provider, Model,
      (A.Profile <> '') or (GetEnvironmentVariable('PASCLAW_PROFILE') <> ''));
    Out_ := TACPStdout.Create;
    Agent := TACPAgent.Create(Host, Out_.WriteLine, FormatVersion);
    Agent.AskTimeoutMs := Cardinal(Cfg.PermissionsAskTimeoutSec) * 1000;
    try
      while not Eof(Input) do
      begin
        ReadLn(Input, Line);
        Agent.HandleLine(Line);
      end;
      Agent.Shutdown;
    finally
      Agent.Free;
      Out_.Free;
      Host.Free;
    end;
    Result := 0;
  finally
    Cfg.Free;
  end;
end;

function Cmd_Agent_Run(const Argv: array of string): Integer;
var
  A: TAgentArgs;
  Cfg: TConfig;
  KindSelected: TShellBackendKind;
  BackendDesc, SessionProfile: string;
  AttachURL, AttachReason, AttachWarn, Unsupported: string;
  AttachFail: Boolean;
  Turn: TChatTurnOptions;
  AdvisorErr: string;
begin
  if not ParseArgs(Argv, A) then
  begin
    PrintLnErr('usage: pasclaw agent [-m "msg"] [--model M] [--provider P] [--system S]');
    PrintLnErr('                     [--thinking low|medium|high] [--max-tokens N]');
    PrintLnErr('                     [--max-iterations N] [--no-tools] [-q|--quiet] [--verbose|--brief]');
    PrintLnErr('                     [--orient|--no-orient] [--mode plan|build|improve] [--plan|--build]');
    PrintLnErr('                     [--profile baseline|low-token|security|max-build|all-on|relay-build|guided|<custom>]');
    PrintLnErr('                     [--advisor [provider:]model | --no-advisor]');
    Exit(1);
  end;

  (* Profile precedence for this run:

       1. --profile             (typed for this invocation)
       2. $PASCLAW_PROFILE      (ambient, set once per shell)
       3. the resumed session's own recorded profile
       4. the workspace binding / global "profile" field

     Layers 1, 2 and 4 already live inside LoadConfig; layer 3 is added
     here by passing the session's profile as the override when nothing
     more explicit was given. Doing it this way keeps Config unaware of
     sessions -- Config sits underneath the session store, so the
     dependency can only point this direction -- and an empty result
     falls straight through to LoadConfig's own chain.

     The point: a session started under `security` resumes sandboxed,
     even from a shell whose config.json names something else. *)
  SessionProfile := A.Profile;
  if (SessionProfile = '') and (GetEnvironmentVariable('PASCLAW_PROFILE') = '')
     and (A.Session <> '') then
    SessionProfile := PeekSessionProfile(A.Session);

  Cfg := LoadConfig(SessionProfile);
  { --orient / --no-orient override task-aware MEMORY slicing for this
    run, on top of whatever config.json / the profile resolved to. The
    feature ships off on every profile, so --orient is the no-edit way
    to try it. }
  if A.OrientOverride = ooOn  then Cfg.OrientTaskAware := True
  else if A.OrientOverride = ooOff then Cfg.OrientTaskAware := False;
  { Attach mode: a live gateway owns the session, this process is its
    terminal. Decided before any local machinery (embedder, sandbox,
    shell backend, registry) is set up, because none of it runs here. }
  if ResolveAttach(Cfg, A.Attach, AttachURL, AttachReason, AttachWarn, AttachFail) then
  begin
    try
      Turn := AttachTurnOptions(A, Unsupported);
      if Unsupported <> '' then
      begin
        PrintErr(AttachUnsupportedRefusal(Unsupported));
        Exit(2);
      end;
      if AttachWarn <> '' then PrintLn(Ansi.Yellow + '! ' + Ansi.Reset + AttachWarn);
      Result := RunAttached(Cfg, AttachURL, A.Session, A.Message, A.Quiet, Turn);
    finally
      Cfg.Free;
    end;
    Exit;
  end
  else if AttachFail then
  begin
    PrintLn(Ansi.Red + '✗ ' + Ansi.Reset + AttachReason);
    Cfg.Free;
    Exit(1);
  end;
  { The advisor: config, then --advisor / --no-advisor. Before any
    registry is built -- NewBuiltinRegistry lists the tool from these. }
  if not ApplyAdvisorFlags(Cfg, A.Advisor, A.NoAdvisor, AdvisorErr) then
  begin
    PrintErr(FormatCLIError(AdvisorErr, 'pasclaw agent'));
    Cfg.Free;
    Exit(2);
  end;
  { Phase 4c: best-effort load the semantic fact embedder once per run
    (no-op when distill off or ONNX unprovisioned). }
  if Cfg.MemoryDistillEnabled then
    EnableBestFactEmbedder(GetHome);
  ConfigureSandbox(Cfg.Sandbox, '');
  { Install the active shell backend BEFORE any session can spawn a
    container or build its tool registry (shell_exec's description
    advertises the backend). Surfaces docker-daemon errors here
    with the right command-line context so the operator sees what
    --backend they picked. }
  try
    InstallShellBackend(Cfg, A.BackendOverride, KindSelected, BackendDesc);
  except
    on E: Exception do
    begin
      PrintLn(Ansi.Red + '✗ ' + Ansi.Reset + E.Message);
      Exit(1);
    end;
  end;
  try
    if A.Message <> '' then
    begin
      { One-shot path: RunSingleTurn returns False on (a) no provider
        configured or (b) a failed tool loop. Map either to exit 1 so
        `pasclaw agent --quiet -m "..."` callers checking $? see real
        failures instead of a silently-zero exit code that lies about
        success. PR #243 P2. Interactive mode has no equivalent
        return -- session lifecycle is the user's signal there.

        Phase 3 of plan/build: --goal-objective (set by Cmd.Build
        --goal after parsing PLAN.md's Goal line) routes the one-shot
        path through RunSingleTurnGoalDriven instead, wrapping
        RunToolLoop in TGoalRunner so the Ralph judge loop pumps
        iterations until MET / FAILED / BUDGET-EXHAUSTED. }
      if A.GoalObjective <> '' then
      begin
        if RunSingleTurnGoalDriven(Cfg, A, A.Message) then
          Result := 0
        else
          Result := 1;
      end
      else if RunSingleTurn(Cfg, A, A.Message) then
        Result := 0
      else
        Result := 1;
    end
    else
    begin
      RunInteractive(Cfg, A);
      Result := 0;
    end;
  finally
    Cfg.Free;
  end;
end;

end.
