(*
  PasClaw.Agent.SubagentBg -- background subagents: fire-and-continue
  fan-out, Claude Code style.

  The existing `spawn` tool is synchronous: the parent loop blocks
  until the specialist finishes. That's right for "ask the
  researcher and use the answer in this turn", wrong for "kick off
  a 90-second web-research task and keep editing files meanwhile".
  This unit adds the asynchronous sibling:

    spawn_background(agent, prompt) -> handle   returns immediately
    spawn_status(handle)            -> state + elapsed (+ preview)
    spawn_wait(handle, timeout_sec) -> blocks up to timeout, returns
                                       the full result when done
    spawn_cancel(handle)            -> marks the job cancelled

  Completion delivery is PUSH, not poll: when a background job
  finishes, the parent loop's next iteration folds a "[background
  subagent completed]" block into the system prompt -- same channel
  steering and compaction use, for the same reason (providers skip
  in-history mrSystem when Options.SystemPrompt is set). The model
  doesn't have to remember to check; results show up in front of it.
  Folded previews are capped; the model calls spawn_wait(handle) to
  get the full text when the preview was truncated.

  Wiring shape (mirrors how steering reaches the loop):
    - TToolLoopConfig gains BackgroundDrainKey (a string -- managed
      type, so existing callers that don't set it get '' and the
      feature stays inert for them).
    - PasClaw.Tools.ToolLoop exposes GBackgroundDrainHook, a plain
      function pointer this unit assigns at initialization. ToolLoop
      can't `uses` this unit (we call RunToolLoop -- that would be
      circular), so the hook breaks the cycle the same way
      Tools.ToolLoop's other late-bound integrations do.
    - Coordinators self-register in a key -> coordinator map when
      SetKey is called; the hook looks the coordinator up by the
      loop's BackgroundDrainKey and drains finished jobs.

  Lifecycle / threading:
    - One TBgJob = one TThread running RunToolLoop against a
      filtered child registry (the job owns the registry).
    - Job state transitions are guarded by a per-job critical
      section so the coordinator can read/cancel without racing the
      worker thread.
    - Cancel is advisory for a subagent: the loop checks for it at its
      step boundaries (ShouldCancel), so a model call already on the
      wire finishes first; the result is then discarded. A shell job on
      the local backend is killed.
    - Coordinator teardown abandons still-running jobs: they're
      flagged, self-free on completion, and die with the process.
      Their results are lost -- consistent with "background jobs
      live and die with the session".

  Concurrency cap: MaxConcurrentBackground (4). The 5th spawn gets
  a clean error telling the model to wait for or cancel something.

  History: finished jobs stay for spawn_wait, spawn_status, spawn_send
  and the gateway's Background view, at most BackgroundHistoryMax of
  them per coordinator (the oldest go first, those already delivered to
  the model before those that were not). Each job keeps a bounded copy
  of what its subagent said and did (FMessages), which is also what a
  follow-up continues from: spawn_send for the model, the Background
  view's message box (ContinueBackgroundJob) for the operator. A `spawn`
  the turn waited on stays in that history too, so it has a handle to
  follow up. That list is memory; what outlasts it is on disk
  (PasClaw.Session.Subagents): every subagent run of a chat is recorded
  when it starts and its conversation saved when it ends, so a handle the
  list has dropped, or one from before a restart, is found there again --
  spawn_send, spawn_status and spawn_wait bring it back (RestoreJob) for
  the chat that owns it, and spawn_list finds it by topic.

  A message for a subagent that is still RUNNING is queued on its job and
  folded into its next step's system prompt as a note from the agent that
  started it (TToolLoopConfig.OnParentNote). One that arrives after the
  last step is said so with the result.

  A follow-up is a new job (a new run) that starts from the old one's
  conversation; the two are linked, and spawn_send follows the links, so
  the first handle keeps naming "that subagent" however many runs it has
  had. Each run has its own step limit and its own token count.
*)
unit PasClaw.Agent.SubagentBg;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes, SyncObjs,
  PasClaw.Agent.Mode,          { TPasClawMode -- a job's mode }
  PasClaw.Config,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,      { ILLMProvider -- RegisterSubagentTools param }
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.Shell,         { TShellRunOutcome: shell_exec run as a job }
  PasClaw.Tools.ExecuteCode,   { TExecuteCodeRun: execute_code run as a job }
  PasClaw.Agent.Subagent;

const
  MaxConcurrentBackground = 4;
  { Per-result preview cap inside the loop-top fold. Full results
    come back via spawn_wait; the fold just has to carry enough
    for the model to decide whether it needs the rest. }
  DrainPreviewChars = 2000;
  (* Finished jobs a coordinator keeps. Before this nothing was ever
     dropped: a gateway, which shares one coordinator across every chat
     for its whole life, grew the list -- each job holding its result and
     registry -- without bound. *)
  BackgroundHistoryMax = 50;
  (* The transcript a job keeps of its subagent, for viewing and to
     continue from. A message is cut at BgTranscriptMsgChars (tool-call
     arguments are elided past BgTranscriptArgChars, keeping them valid
     JSON); past BgTranscriptMaxMessages or BgTranscriptMaxChars the
     oldest messages after the first prompt go. 50 jobs at the cap stay
     around 13 MB. *)
  BgTranscriptMaxMessages = 200;
  BgTranscriptMsgChars    = 16384;
  BgTranscriptArgChars    = 4096;
  BgTranscriptMaxChars    = 262144;
  { The shell output kept for viewing: the TAIL, where a build or a test
    run says how it ended. Also the cap on a running job's live tail. }
  BgOutputViewChars = 65536;
  { An execute_code job: how much of its script a viewer's "command" line
    carries, and how much of its output so far goes back to the model when
    it is sent to the background (the tail). }
  ExecuteCodeLabelChars = 400;
  ExecuteCodeSoFarChars = 4000;

type
  { The job handles the routines below hand back. A name of this unit's own
    so a caller declares the very type they take, whatever TStringArray its
    own uses list happens to resolve to (under Delphi the TUI's resolves to
    another one). }
  TBgHandles = TStringArray;
  TBgJobState = (bjRunning, bjDone, bjFailed, bjCancelled);
  (* A job is a subagent loop or a shell command. Both share the handle
     space, the cap, status / wait / cancel and the drain; a shell job is
     the cheaper thing that was missing: `make test` that takes four
     minutes should not block the turn, and should be killable. *)
  TBgJobKind = (bjkSubagent, bjkShell);

  (* Fired on the job's own thread when it finishes (done or failed; not
     when cancelled). The TUI flashes it; the gateway publishes a desktop
     event from PublishRaw regardless of this hook. Key is the drain key
     (session) the job reports to. *)
  TBackgroundDoneProc = procedure(const Key, Handle, Summary: string) of object;

  TBgJob = class(TThread)
  private
    FStateLock:  TCriticalSection;
    FKind:       TBgJobKind;
    FHandle:     string;
    FAgentName:  string;
    { Shell jobs. FProc is the live process while it runs on the local
      backend (so cancel can kill it); nil otherwise. Under FStateLock. }
    FCommand:    string;
    FWorkDir:    string;
    FTimeoutMs:  Integer;
    { The local backend runs it, so cancel kills it -- decided when the
      job is made, not when its thread reaches the spawn: a cancel in
      between was reported advisory and the command started anyway. }
    FLocalShell: Boolean;
    FProc:       TObject;
    (* An execute_code script run as a shell job: FCommand is what a viewer
       reads (the script), FSpawnCmd the command line that starts it, and
       FExecRun the TExecuteCodeRun it owns -- the script file, the
       tool-RPC server and the env (FExecRun.Env) the process starts with.
       Freed by the job's thread once the process is done, whether its call
       still waits or it was sent to the background. FExecRun under
       FStateLock. *)
    FSpawnCmd:   string;
    FExecRun:    TExecuteCodeRun;
    FExitCode:   Integer;
    FChildReg:   TToolRegistry;      { owned }
    FChildDisc:  TObject;            { owned TMCPDisclosure when the child inherited
                                       deferred MCP tools; nil otherwise }
    FCfg:        TObject;            { ^TToolLoopConfig boxed -- see impl }
    FPrompt:     string;
    FResultText: string;
    FErrMsg:     string;
    { Parent's checkpoint context, captured on the spawning thread so
      this job's file writes snapshot into the parent's session turn.
      Opaque handle -- nil when checkpoints are off. }
    FCheckpointHandle: TObject;
    (* The drain key of the loop that spawned this job -- the session it
       must report back to. Stamped from CurrentDispatchDrainKey on the
       spawning thread, falling back to the coordinator's own key. Matters
       in the gateway, where many sessions share one registry and so one
       coordinator: before this, a gateway turn could start a job and no
       turn ever heard it finish, because nothing set the key at all. *)
    FDrainKey:   string;
    (* The shell session of the turn that spawned this job, captured on
       the spawning thread like the drain key. The job outlives that turn,
       and the docker backend keys its container on the id: read later
       from the process-wide value it would be gone (an empty-session
       refusal) or another session's (that session's container). *)
    FShellSessionId: string;
    FState:      TBgJobState;
    FCollected:  Boolean;            { delivered via drain already }
    FAbandoned:  Boolean;            { coordinator gone; self-free }
    FStartedAt:  TDateTime;
    FFinishedAt: TDateTime;
    { Git branch a subagent works in, '' when none (FWorkDir then holds
      its worktree path; for a shell job FWorkDir is the cwd). }
    FWorktree:   string;
    (* What the subagent said and did, under FStateLock. Built from the
       loop's callbacks while it runs, so a viewer sees progress, then
       replaced by the loop's own final history, which a follow-up
       continues from. Always passed through BoundTranscript. *)
    FMessages:   TMessageArray;
    FTrimmed:    Boolean;            { BoundTranscript dropped or cut something }
    { The loop's system prompt at the end -- a compaction summary lives
      there, so a follow-up must start from it, not the spec's. }
    FFinalSystemPrompt: string;
    { A follow-up job: the conversation it continues (its prompt is the
      new message), and the links both ways. }
    FSeedHistory:   TMessageArray;
    FContinuedFrom: string;
    FContinuedBy:   string;          { the latest follow-up of this job }
    { The tail of a running local shell job's output, so it can be
      watched before it ends. Under FStateLock. }
    FLiveOut:    TBytes;
    { Holders of this job outside the coordinator lock (spawn_wait while it
      polls). Pruning skips a pinned job. Under the coordinator's FLock. }
    FPins:       Integer;
    (* The turn that started it is waiting on it -- a `spawn` call -- until
       the operator sends it to the background. Under FStateLock. While in
       the foreground a job takes no background slot, is not drained (its
       result goes back as the call's own), and announces nothing when it
       finishes; sent to the background it is an ordinary job from then on. *)
    FForeground: Boolean;
    { The operator sent it to the background while its turn waited on it:
      what a second "send to background" is told. Under FStateLock. }
    FDetached:   Boolean;
    (* An execute_code script in the background and the tools it calls
       from there. FToolsOn: its `tool` calls go on being served (False: a
       subagent's script, refused). FToolCalls: one line of JSON per call
       -- {"at","name","args","outcome"} -- the last BgToolCallsKept of
       them; FToolCallCount all of them. Under FStateLock. The RPC server's
       dispatcher calls ToolsStopped and NoteToolCall from its own
       threads; it is stopped with the run, before the job is freed. *)
    FToolsOn:    Boolean;
    FToolCalls:  TStringList;
    FToolCallCount: Integer;
    { It was waited on at some point: its start was announced on the event
      feed (PublishWaiting), so its end is too. Set before the thread starts. }
    FWasForeground: Boolean;
    (* Who started it, and the workspace pin of the thread that did: the
       agent whose lanes bind its file writes (CallingAgent) and
       PasClaw.Workspaces.ThreadWorkspace. A thread starts with neither, so
       a team agent's subagent, on a thread of its own, wrote outside the
       agent's lane -- spawn_background's always did; `spawn`, run inline,
       inherited both, and runs as a job too now. *)
    FCallerAgent:    string;
    FStoreWorkspace: string;
    (* The mode its loop runs in (also in its config), a note when that is
       not what was asked or pinned, the parent's conversation handed to a
       first run (spawn's `context`; '' = none), which run of its
       conversation this is (1, then 2 for the first follow-up ...), and
       the tokens this run used. FRunTokens under FStateLock. *)
    FMode:       TPasClawMode;
    { The mode of its conversation: FMode, except for a run a read-only
      turn forced into plan mode. A later follow-up goes back to this. }
    FBaseMode:   TPasClawMode;
    FModeNote:   string;
    FContext:    string;
    FRun:        Integer;
    FRunTokensIn, FRunTokensOut: Int64;
    (* The team member it started as ("team/member", '' = none), the model
       and directory its loop was given, and the first run's handle of its
       conversation -- the name of what is saved of it. *)
    FPersona:    string;
    FModel:      string;
    FLoopDir:    string;
    FRoot:       string;
    { Its chat can own a saved conversation: runs are recorded on disk. }
    FPersist:    Boolean;
    (* The chat that owned it was deleted: no tool reaches it any more (a
       later chat that takes the same id is not its owner), it is never
       saved, and its result is delivered to nobody. The Background view
       still shows it until the history drops it. Under FLock. *)
    FOrphan:     Boolean;
    { It was a saved conversation and its record has gone (removed, or past
      its retention): held in memory only from then on, and a follow-up
      says so. }
    FSaveLost:   Boolean;
    (* Where its record was saved (SubagentMetaPath, in its spawner's
       workspace); '' for a job that never had one. What another process
       does to a chat is learnt from it: NoticeRecord. FRecordGone: the
       record went with no deletion marker (its retention ended), so there
       is nothing more to look for. *)
    FRecordPath: string;
    FRecordGone: Boolean;
    (* Its loop is over and its end is being saved: it still reads as
       running, but no step is left to take a queued message. Under
       FStateLock. *)
    FEnding:     Boolean;
    (* Brought back from disk (RestoreJob): a job that never had a thread
       here. Its state is final; FAliases are the earlier handles of its
       conversation, which name it too; FRestoreNote says what did not
       survive. *)
    FRestored:   Boolean;
    FAliases:    TStringArray;
    FRestoreNote: string;
    (* Messages its parent sent while it runs (spawn_send), under
       FStateLock: FNotes wait for the next step, which takes them
       (TakeParentNotes). What is still waiting when the run ends was never
       seen; FUndelivered says so with the result. *)
    FNotes:       TStringArray;
    FUndelivered: string;
    { The report as the subagent gave it, without that notice. }
    FReport:      string;
    { What this run added to the conversation, for the transcript log. }
    FRunLog:      TMessageArray;
    procedure RunShellJob;
    procedure NotifyDone;
    procedure PublishWaiting(Waiting: Boolean);
    function ToolsStopped: Boolean;
    procedure NoteToolCall(const Name, ArgsJSON, Outcome: string);
    { RunToolLoop callbacks (the job's own thread) feeding FMessages. }
    procedure LiveAppend(const M: TMessage);
    procedure LiveText(const S: string);
    procedure LiveToolCall(const Name, ArgsJSON: string);
    procedure LiveToolResult(const Name, ResultText, Err: string);
    { ShouldCancel: the loop stops at its next step once a cancel came. }
    function  CancelAsked: Boolean;
    { OnParentNote: the queued messages, as the block the loop folds in. }
    function  TakeParentNotes: string;
    { Record the run on disk: as it starts, and with its conversation as
      it ends. No-ops unless FPersist. }
    procedure PersistStart;
    procedure PersistEnd(EndState: TBgJobState; EndAt: TDateTime);
    (* The chat that owned it is gone: stop it if it runs, never save it,
       deliver its result to nobody, and answer no tool for it again. *)
    procedure LetGo(const Why: string);
    (* Look at its record, and let go of the job when the record was
       deleted with its chat -- by this process or any other on the
       workspace. One stat while the record is there. Called at each step
       of its loop and wherever a chat's handle, list or delivery finds
       the job. *)
    procedure NoticeRecord;
  protected
    procedure Execute; override;
  public
    destructor Destroy; override;
  end;

  (* A copy of one job, taken under its locks, for viewers: the gateway's
     /v1/background routes and the `/tasks` command. FinishedAt is 0 until
     the job's thread has ended; a cancelled job whose thread is still
     finishing a model call reads State = 'cancelled' with Stopping set.
     Messages / Output are filled only by GetBackgroundJob. *)
  TBgJobInfo = record
    Handle, Kind, AgentName, Command, Prompt, State, Session: string;
    StartedAt, FinishedAt: TDateTime;
    ElapsedSec: Int64;
    Stopping:   Boolean;
    ResultText, ErrMsg: string;
    ExitCode:   Integer;             { shell, once finished; -1 otherwise }
    Collected:  Boolean;             { its result reached its chat's model }
    Killable:   Boolean;             { a live local process cancel can kill }
    Worktree:   string;
    ContinuedFrom, ContinuedBy: string;
    Messages:   TMessageArray;
    Trimmed:    Boolean;
    Output:     string;              { shell: the output tail }
    OutputTruncated: Boolean;
    Foreground: Boolean;             { a `spawn` its turn is waiting on }
    Detached: Boolean;               { sent to the background by the operator }
    { an execute_code script in the background: the tools it has called
      from there, one JSON object per line, and how many in all }
    ToolCalls: string;
    ToolCallCount: Integer;
    ToolsOn: Boolean;                { its tool calls are still served }
    Mode:       string;              { subagent: build / plan / improve / space }
    Persona:    string;              { "team/member" it started as, '' = none }
    Run:        Integer;             { 1; 2 and up for a follow-up }
    TokensIn, TokensOut: Int64;      { this run's, once it has finished }
  end;
  TBgJobInfoArray = array of TBgJobInfo;

  TBgCancelOutcome = (bcoNotFound, bcoKilled, bcoAdvisory, bcoAlreadyFinished);
  TBgContinueOutcome = (bmoStarted, bmoNotFound, bmoEmptyText, bmoNotSubagent,
                        bmoRunning, bmoNoSuchAgent, bmoAtCap, bmoFailed,
                        bmoQueued, bmoQueueRefused);
  { Whether the caller of a follow-up waits for it: as the run it
    continues was waited on, or said outright. }
  TBgContinueWait = (bwBackground, bwForeground, bwAsLatest);
  (* How a follow-up is started. FollowChain: Handle names a subagent, and
     the run to continue is the latest of its conversation (spawn_send);
     without it, exactly the job named (the Background view). Wait: whether
     the caller waits on it (no background slot, pinned for the waiter);
     bwAsLatest takes it from the run that is continued -- the latest one,
     not the one the handle names -- and ContinueJobHow then says which it
     was in Foreground. ForcePlan: the turn sending it is read-only, so
     this run is plan mode whatever the conversation ran in before.
     OnlyChat: when set, the run continued must belong to that chat (its
     drain key); another chat's reads as not found. With it set, a handle
     this process no longer holds is looked for on disk (RestoreJob).
     QueueIfRunning: a subagent still at work is sent Text as a note for
     its next step (bmoQueued) instead of being refused (bmoRunning).
     Note (out): what a caller should be told about the run continued --
     that it came back from disk, and what did not. *)
  TBgContinueHow = record
    FollowChain, ForcePlan: Boolean;
    Wait: TBgContinueWait;
    Foreground: Boolean;   { out: the new run is waited on }
    OnlyChat: string;
    QueueIfRunning: Boolean;
    Note: string;
  end;
  (* bdoPending: nothing of that chat is waited on yet, but a call that
     will be (a `spawn` making its worktree, a command about to start) is
     on its way: it goes to the background the moment it has started. *)
  TBgDetachOutcome = (bdoDetached, bdoNotFound, bdoNotForeground, bdoNotRunning,
                      bdoAtCap, bdoPending);

  TBackgroundSpawnCoordinator = class
  private
    FLock:  TCriticalSection;
    FJobs:  TList;
    FCtx:   TSubagentContext;
    FSpecs: TSubagentSpecArray;
    FKey:   string;
    { Slots promised to a spawn_background that is still creating its
      worktree outside the lock. Counted against MaxJobs like a running
      job, so nothing else can take the slot meanwhile. Under FLock. }
    FReserved: Integer;
    { The execute_code handler this coordinator wraps (HandleExecuteCode);
      nil when the registry had none. }
    FExecCodeInner: TToolHandlerObj;
    (* Calls that are about to become a job their turn waits on, by chat
       (the count is the Objects entry), and the chats whose operator asked
       for "send to background" while one was: it is sent the moment it
       registers. Both under FLock. *)
    FStarting: TStringList;
    FSendWhenStarted: TStringList;
    procedure BeginStart(const Key: string);
    function EndStart(const Key: string): Boolean;
    function FindSpec(const N: string; out S: TSubagentSpec): Boolean;
    function FindJob(const Handle: string): TBgJob;
    (* The job Handle names, from the list or -- for chat Owner, which must
       own it -- brought back from disk as a finished job that continues
       where its saved conversation ends. nil when neither has it. Caller
       holds FLock. *)
    function FindOwned(const Handle, Owner: string): TBgJob;
    function FindOrRestore(const Handle, Owner: string): TBgJob;
    function RestoreJob(const Handle, Owner: string): TBgJob;
    { The chat a tool call on this thread belongs to. }
    function CallerChat: string;
    { spawn_list's liveness check: a run this process is still working on. }
    function IsLiveRun(const Handle: string): Boolean;
    function RunningCount: Integer;
    function SlotsInUse: Integer;   { RunningCount + FReserved; caller holds FLock }
    function MaxJobs: Integer;
    function NewHandle(const Prefix: string): string;
    { Drop finished jobs past BackgroundHistoryMax. Caller holds FLock. }
    procedure PruneHistory;
    { Copy one job for a viewer. Caller holds FLock. }
    procedure FillInfo(J: TBgJob; WithDetail: Boolean; out Info: TBgJobInfo);
    { Make and start a subagent job: spawn_background's and `spawn`'s. A
      background job claims a slot first (refused at the cap); a
      foreground one takes none, and is pinned for the waiter. Tool names
      the caller in errors. }
    function StartSubagent(const Ctx: TSubagentContext; const Spec: TSubagentSpec;
      const Tool, AgentName, Prompt, Model, Worktree: string; const Opt: TSpawnOptions;
      Foreground: Boolean; out Job: TBgJob; out ErrMsg: string): Boolean;
    { A foreground job the waiter is done with: off the list, and freed --
      by us when its thread is past deciding, else by itself. }
    procedure ReleaseForeground(Job: TBgJob);
    { A foreground job that finished while waited on: it stays in the
      history like a background job's, unpinned, so spawn_send can
      continue it. }
    procedure KeepForeground(Job: TBgJob);
    (* Wait, on the turn's thread, for a foreground job -- a `spawn`, or a
       spawn_send that waits -- and return what its call returns. Tool
       names the caller in errors. *)
    function WaitForeground(Job: TBgJob; const Tool: string; out ErrMsg: string): string;
    function ContinueJobHow(const Handle, Text: string; var How: TBgContinueHow;
      out Job: TBgJob; out Msg: string): TBgContinueOutcome;
  public
    constructor Create(const ACtx: TSubagentContext;
                       const ASpecs: TSubagentSpecArray);
    destructor Destroy; override;

    { Bind this coordinator to a drain key (the session id). Also
      registers it in the global key->coordinator map the ToolLoop
      hook consults. Call once the session id is known; re-calling
      with a new key moves the registration. }
    procedure SetKey(const Key: string);
    procedure SetContext(const ACtx: TSubagentContext);

    { Tool handlers (TToolHandlerObj signatures). }
    function HandleSpawnBackground(const ArgsJSON: string; out ErrMsg: string): string;
    { shell_background: run a shell command as a job. Same denylist and
      cwd rules as shell_exec; returns an sh-<hex> handle. }
    function HandleShellBackground(const ArgsJSON: string; out ErrMsg: string): string;
    (* shell_exec on a registry with background jobs: the same tool, with
       the command run as a shell job its call waits on (RunShellForeground)
       so the operator can send it to the background while it runs. *)
    function HandleShellExec(const ArgsJSON: string; out ErrMsg: string): string;
    function RunShellForeground(const Cmd, WorkDir: string; out ExitCode: Integer;
      out Output: string): TShellRunOutcome;
    (* execute_code on a registry with background jobs: the registry's own
       execute_code (FExecCodeInner, bound to that registry for code
       mode), with the script run as a shell job its call waits on
       (RunExecCodeForeground), as shell_exec's command is. *)
    function HandleExecuteCode(const ArgsJSON: string; out ErrMsg: string): string;
    function RunExecCodeForeground(const Cmd, WorkDir: string; Run: TExecuteCodeRun;
      out ExitCode: Integer; out Output: string): TShellRunOutcome;
    (* The job both of those wait on. Run is nil for shell_exec. *)
    function RunCommandForeground(const Cmd, WorkDir: string; Run: TExecuteCodeRun;
      out ExitCode: Integer; out Output: string): TShellRunOutcome;
    function HandleStatus(const ArgsJSON: string; out ErrMsg: string): string;
    function HandleWait(const ArgsJSON: string; out ErrMsg: string): string;
    function HandleCancel(const ArgsJSON: string; out ErrMsg: string): string;
    (* spawn_send: a follow-up message to a finished subagent, by any
       handle of its conversation. Waits for the new report when the run
       it continues was waited on (a `spawn`), else returns at once like
       spawn_background; `background` overrides either way. To a subagent
       still running, the message is queued for its next step. *)
    function HandleSend(const ArgsJSON: string; out ErrMsg: string): string;
    (* spawn_list: this chat's subagents, from what is saved of them, by
       words in their briefs and reports, state and limit; or with
       personas:true the team members a subagent can start as. *)
    function HandleList(const ArgsJSON: string; out ErrMsg: string): string;

    { Collect finished-and-not-yet-delivered jobs into a formatted
      block for the loop-top system-prompt fold. Marks them
      delivered (drain-once). Returns '' when nothing is pending.
      MaxChars bounds the total block size. Key filters to jobs whose
      drain key matches; '' means every job (the TUI/CLI shape, one
      session per coordinator). }
    function DrainFinishedBlock(MaxChars: Integer; const Key: string = ''): string;

    { Viewer operations; the global functions below walk every
      coordinator with these. }
    procedure AppendInfos(var Arr: TBgJobInfoArray);
    function  GetInfo(const Handle: string; out Info: TBgJobInfo): Boolean;
    { The chat with this session id was deleted: stop and let go of its
      subagents (see the implementation). }
    procedure OwnerDeleted(const Owner: string);
    { This coordinator holds work of chat Owner that is not over: a job
      running, or finished with its result not yet delivered. }
    function OwnerBusy(const Owner: string): Boolean;
    function  CancelJob(const Handle: string; out Msg: string): TBgCancelOutcome;
    function  ContinueJob(const Handle, Text: string;
                          out NewJobHandle, Msg: string): TBgContinueOutcome;

    (* `spawn` through this coordinator: the subagent runs as a foreground
       job and this waits for it, on the calling (turn's) thread, until it
       finishes -- its result is then this call's, as an inline spawn's
       was -- or the operator sends it to the background (DetachJobs): this
       returns at once saying so, and the job's result comes to the turn's
       chat later like any background job's. Stops with the turn: when the
       turn's loop is told to stop, the job is cancelled. *)
    function RunForeground(const Ctx: TSubagentContext; const Spec: TSubagentSpec;
      const AgentName, Prompt, Model, Worktree: string; const Opt: TSpawnOptions;
      out ErrMsg: string): string;
    (* Send foreground jobs to the background: the one named Handle, or with
       Handle '' every one of chat Session. Each detached handle is added to
       Handles. Outcome is bdoDetached when any was; else why not. *)
    procedure DetachJobs(const Session, Handle: string; var Handles: TStringArray;
      var Outcome: TBgDetachOutcome; var Msg: string);
  end;

(* Register spawn_background / spawn_send / spawn_status / spawn_wait /
   spawn_cancel against Reg when Specs is non-empty. Returns the
   coordinator (or nil) -- caller keeps it alive for the registry's
   lifetime and may leak it for the CLI one-shot path (module
   finalization reaps). Call coordinator.SetKey(sessionId) once the
   session id is known, and set LoopCfg.BackgroundDrainKey to the
   same value so completions reach the loop. *)
function RegisterBackgroundSpawnTools(Reg: TToolRegistry;
                                      const Ctx: TSubagentContext;
                                      const Specs: TSubagentSpecArray)
                                      : TBackgroundSpawnCoordinator;

(* A surface that wants to be told when a background job finishes --
   the TUI flashes it in the footer -- installs a handler here.

   Set and cleared ONLY through these two calls, never by assigning the
   variable. SetBackgroundDoneHook takes the same lock the dispatch
   takes, so clearing it waits for a callback that is already running
   and no new one can start afterwards. That matters because the only
   caller clears the hook on its way to freeing the object the handler
   is a method of: `if Assigned(hook) then hook(...)` had a window
   between the test and the call where the main thread could clear the
   pointer AND free the object, and the job's thread would then run a
   method of freed memory during an ordinary TUI shutdown. (Codex P2 on
   #610.)

   Pass nil to remove. The lock lives for the life of the unit, so a
   handler is safe to clear from any thread at any time. *)
procedure SetBackgroundDoneHook(Hook: TBackgroundDoneProc);

{ Call the installed handler, if any, under the same lock. Exposed so
  other producers of background completions can reuse the dispatch
  rather than reading the hook themselves. }
procedure FireBackgroundDone(const Key, Handle, Summary: string);

{ One-call wiring of the synchronous `spawn` + the background spawn tools onto
  Reg, for surfaces that don't track the returned tool/coordinator (serve,
  gateway). Builds the TSubagentContext from Cfg/Provider/Reg, resolves the
  effective specs (built-in general-purpose + any configured; empty when
  subagents are disabled), and registers both. With subagents off only
  `spawn` and `spawn_background` are skipped -- shell_background and the
  handle verbs still register, since they are shell tools. No-op when
  there's no provider/registry. The created tools live for the process (Reg
  dispatches through their method pointers), which is the server lifetime. }
procedure RegisterSubagentTools(Cfg: TConfig; Provider: ILLMProvider;
                                Reg: TToolRegistry; const DefaultModel: string);

(* Background work across the whole process -- every coordinator, so on
   the gateway every chat's jobs, not one session's. What the gateway's
   /v1/background routes and the `/tasks` command show.

   ListBackgroundJobs: running (and still-stopping) jobs first, then the
   rest, newest first within each; no transcripts.
   GetBackgroundJob: one job with its transcript (a subagent) or its
   output tail (a shell job).
   CancelBackgroundJob: spawn_cancel's path. bcoAdvisory means the job was
   marked and will stop by itself (a subagent at its next step, a shell
   job under the docker backend), bcoKilled that a local shell job's
   command was stopped -- its process killed, or never started.
   ContinueBackgroundJob: a follow-up message to a finished subagent. A
   new job continues that subagent's conversation with Text, in the same
   chat, workspace and agent; the two are linked (ContinuedFrom /
   ContinuedBy). Refused for a shell job and for a job still running. *)
function ListBackgroundJobs: TBgJobInfoArray;
function GetBackgroundJob(const Handle: string; out Info: TBgJobInfo): Boolean;
function CancelBackgroundJob(const Handle: string; out Msg: string): TBgCancelOutcome;
(* Stop every execute_code script of chat Session that is still running in
   the background: a deleted chat must not go on acting through tools.
   Returns how many were stopped. *)
function CancelBackgroundScriptsOf(const Session: string): Integer;
function ContinueBackgroundJob(const Handle, Text: string;
                               out NewHandle, Msg: string): TBgContinueOutcome;
(* Send a running `spawn` to the background: the job Handle, or with Handle
   '' every foreground job of chat Session. Its turn stops waiting -- the
   call returns telling the model the job is still at work -- and the job
   goes on as a background job, its result delivered to that chat when it
   is done. Refused at the background cap (bdoAtCap). Handles lists what
   was sent; Msg says what happened. *)
function DetachBackgroundJobs(const Session, Handle: string;
                              out Handles: TStringArray; out Msg: string): TBgDetachOutcome;
(* Why a detach sent nothing, for a client to act on without reading the
   sentence: "nothing_waiting" (that chat's turn waits on nothing -- what
   it did wait on has finished), "not_found" (no such handle),
   "background" (already sent), "finished", "at_cap", "starting" (it goes
   as soon as it has started). '' when something was sent. *)
function BgDetachReason(Outcome: TBgDetachOutcome; ByHandle: Boolean): string;

const
  BgNothingWaitingText = 'Nothing to send: this chat is not waiting on a ' +
                         'subagent or a command any more.';

(* For a surface with one turn at a time in this process -- the TUI: send
   whatever subagent a turn is waiting on to the background, wherever its
   job reports. Handles are the jobs sent; Msg says what happened, or why
   nothing was sent (none running, or the background is full). *)
function SendWaitingSubagentsAway(out Handles: TStringArray; out Msg: string): Boolean;
(* The message a chat carries on with when subagents it sent to the
   background are done -- the words every client uses (the web UI, the
   desktops, the TUI), so the model reads one thing. Agents and Handles
   pair up. *)
function BackgroundCarryOnLine(const Agents, Handles: array of string): string;

{ The jobs as a plain-text list, for `/tasks` in `pasclaw agent` and the
  TUI. One line per job, running first; a note when there are none. }
function FormatBackgroundJobsText: string;
{ The same in one line, for the positioned TUI's footer flash. }
function BackgroundJobsSummary: string;

{ How many jobs had their resources freed while their thread could still
  run. Always 0; a test seam for subagent_bg_tests. }
function BackgroundJobsFreedWhileRunning: Integer;

{ A test seam for subagent_bg_tests: while Gate is set, a shell job's
  thread waits on it (up to 10 s) before it checks for a cancel and
  spawns, so a test can cancel in that gap. nil (the default) clears it. }
procedure SetShellSpawnGateForTests(Gate: TEvent);
(* Test-only: hold a command its call will wait on BEFORE it has a job --
   the window a `spawn` making its worktree is in for seconds -- so a test
   can ask for "send to background" while it is still starting. The call
   waits on Gate (up to 10 s) between saying it is starting and
   registering its job. nil (the default) clears it. *)
procedure SetForegroundStartGateForTests(Gate: TEvent);
{ Test-only: move the clock NoticeRecord reads forward by Days (0 = the
  real one), to show what a job that ended long ago does. }
procedure SetSubagentClockSkewForTests(Days: Double);

(* An execute_code job's "command" for viewers: "execute_code (<lang>): "
   and the script, cut at ExecuteCodeLabelChars. And what its call answers
   when the operator sends it to the background: the job handle, its output
   so far ('' reads "(nothing yet)"), and the job verbs. Pure; for tests. *)
function ExecuteCodeJobLabel(const Lang, Code: string): string;
function ExecuteCodeHandOffText(const Handle, SoFar: string; ToolsOn: Boolean = True): string;

(* Apply the transcript bounds (the BgTranscript constants). Cut messages keep
   their role and structure; dropped ones go from the front, after the
   first message, and never leave a tool result without its call.
   Trimmed is set when anything was cut or dropped. Exposed for tests. *)
function BoundTranscript(const Msgs: TMessageArray; out Trimmed: Boolean): TMessageArray;

implementation

uses
  DateUtils,
  PasClaw.JSON,
  PasClaw.Logger,
  PasClaw.Platform,            { TStdioProcess, the output cap, the shell timeout }
  PasClaw.Tools.Sandbox,       { ShellAllowed + cwd rules for shell jobs }
  PasClaw.Shell.Procs,         { the agent's processes: tagged, remembered }
  PasClaw.Shell.Backend,       { non-local backends run shell jobs through Exec }
  PasClaw.Desktop.Events,      { PublishRaw: background_done for the web UI }
  PasClaw.Tools.Worktree,      { EnsureWorktree -- spawn_background(worktree:"<branch>") }
  PasClaw.Providers.Factory,   { ResolveFallbacks for RegisterSubagentTools }
  PasClaw.MCP.Disclosure,      { per-registry tool_search for bg subagents }
  PasClaw.Crypto.Random,
  PasClaw.Checkpoints,
  PasClaw.Utils,               { Utf8SafeTruncate -- transcript and preview cuts }
  PasClaw.Workspaces,          { ThreadWorkspace -- a job keeps its spawner's pin }
  PasClaw.Agents.Tools,        { CallingAgent -- a job keeps its spawner's lanes }
  PasClaw.Agent.Prompt,        { RetargetModeSection -- a follow-up forced to plan mode }
  PasClaw.Session.Store,       { IsSafeSessionId -- which chats can own a saved subagent }
  PasClaw.Session.Subagents,   { what is kept of a subagent between processes }
  PasClaw.Tools.ToolLoop;

type
  { Box for the child TToolLoopConfig so TBgJob can carry it as a
    field without PasClaw.Tools.ToolLoop appearing in our interface
    uses (it's implementation-only here to keep the surface tidy). }
  TLoopCfgBox = class
  public
    Cfg: TToolLoopConfig;
  end;

var
  { key -> coordinator map the ToolLoop drain hook consults. Guarded
    by GMapLock. Coordinators add themselves in SetKey and remove
    themselves in Destroy. }
  GMap:     TStringList = nil;
  GMapLock: TCriticalSection = nil;
  { Coordinators created via RegisterBackgroundSpawnTools, reaped at
    finalization (same ownership shape as ExecuteCode's GRunners). }
  GCoordinators: TList = nil;
  { The completion handler and the lock that makes installing, clearing
    and calling it mutually exclusive. See SetBackgroundDoneHook. }
  GDoneHook:     TBackgroundDoneProc = nil;
  GDoneHookLock: TCriticalSection = nil;

{ Both of these read the lock into a local first. Finalization NILS the
  global without freeing it, so a copy taken a moment earlier stays
  valid -- testing the global and then dereferencing it would be its own
  little race. }
procedure SetBackgroundDoneHook(Hook: TBackgroundDoneProc);
var
  Lk: TCriticalSection;
begin
  Lk := GDoneHookLock;
  if Lk = nil then Exit;   { unit finalised; nothing to install }
  Lk.Enter;
  try
    GDoneHook := Hook;
  finally
    Lk.Leave;
  end;
end;

procedure FireBackgroundDone(const Key, Handle, Summary: string);
var
  Lk: TCriticalSection;
begin
  Lk := GDoneHookLock;
  if Lk = nil then Exit;
  (* Held across the CALL, not just the read. Copying the handler out and
     releasing first would put the window straight back: the copy can be
     invoked after the owner has cleared the hook and freed itself. The
     handler parks a string under its own lock and returns -- holding this
     one across it costs nothing and cannot deadlock back into Set/Fire. *)
  Lk.Enter;
  try
    if Assigned(GDoneHook) then
      try
        GDoneHook(Key, Handle, Summary);
      except
      end;
  finally
    Lk.Leave;
  end;
end;

function RandHex(NBytes: Integer): string;
var
  B: TBytes;
  i: Integer;
const
  HexChars: array[0..15] of Char =
    ('0','1','2','3','4','5','6','7','8','9','a','b','c','d','e','f');
begin
  B := GetRandomBytes(NBytes);
  SetLength(Result, NBytes * 2);
  for i := 0 to NBytes - 1 do
  begin
    Result[(i * 2) + 1] := HexChars[(B[i] shr 4) and $0F];
    Result[(i * 2) + 2] := HexChars[B[i] and $0F];
  end;
end;

{ ----------------------------- TBgJob ----------------------------- }

function JsonStr(const S: string): string;
var
  i: Integer;
  C: Char;
begin
  Result := '"';
  for i := 1 to Length(S) do
  begin
    C := S[i];
    case C of
      '"':  Result := Result + '\"';
      '\': Result := Result + '\\';
      #10:  Result := Result + '\n';
      #13:  Result := Result + '\r';
      #9:   Result := Result + '\t';
    else
      if Ord(C) < 32 then Result := Result + Format('\u%.4x', [Ord(C)])
      else Result := Result + C;
    end;
  end;
  Result := Result + '"';
end;

{ ------------------------- transcript bounds ------------------------- }

function TranscriptMsgSize(const M: TMessage): Integer;
var
  i: Integer;
begin
  Result := Length(M.Content);
  for i := 0 to High(M.ToolCalls) do
    Inc(Result, Length(M.ToolCalls[i].Func.Arguments) + Length(M.ToolCalls[i].Func.Name));
end;

function CutText(const S: string; MaxLen: Integer): string;
{ At most MaxLen characters with the marker: the live transcript is bounded
  again on every append, and a text that came out longer than the cap would
  be cut a second time, its marker then counting only the old marker. }
var
  Head: string;
begin
  if Length(S) <= MaxLen then Exit(S);
  Head := Utf8SafeTruncate(S, MaxLen - 64);
  Result := Head + Format(#10'... [cut: %d more characters]', [Length(S) - Length(Head)]);
end;

function BoundTranscript(const Msgs: TMessageArray; out Trimmed: Boolean): TMessageArray;
var
  i, j, k, Total, Dropped: Integer;
  Args: string;
begin
  Trimmed := False;
  { Copy, not share: the caller's array keeps changing on its own thread. }
  Result := nil;
  SetLength(Result, Length(Msgs));
  Total := 0;
  for i := 0 to High(Msgs) do
  begin
    Result[i] := Msgs[i];
    if Length(Result[i].Content) > BgTranscriptMsgChars then
    begin
      Result[i].Content := CutText(Result[i].Content, BgTranscriptMsgChars);
      Trimmed := True;
    end;
    if Length(Msgs[i].ToolCalls) > 0 then
    begin
      { A fresh array: the source's would be changed through a shared one. }
      SetLength(Result[i].ToolCalls, 0);
      SetLength(Result[i].ToolCalls, Length(Msgs[i].ToolCalls));
      for j := 0 to High(Msgs[i].ToolCalls) do
      begin
        Result[i].ToolCalls[j] := Msgs[i].ToolCalls[j];
        { Elided, never cut: a follow-up sends these back to the provider,
          which wants valid JSON. }
        Args := Msgs[i].ToolCalls[j].Func.Arguments;
        if Length(Args) > BgTranscriptArgChars then
        begin
          { Unchanged when no single field is over the threshold. }
          Result[i].ToolCalls[j].Func.Arguments := ElideLargeToolArgs(Args, BgTranscriptArgChars);
          if Result[i].ToolCalls[j].Func.Arguments <> Args then Trimmed := True;
        end;
      end;
    end;
    Inc(Total, TranscriptMsgSize(Result[i]));
  end;
  (* Over a bound: drop Result[1..k-1], keeping the first message (the task
     the subagent was given). Past the point where the bounds hold, keep
     dropping tool results that would otherwise lead the kept part: a
     provider refuses a tool message whose call is gone. One shift at the
     end, so a long history costs one pass, not one per message. *)
  k := 1;
  Dropped := 0;
  while (k <= High(Result)) and
        ((Length(Result) - (k - 1) > BgTranscriptMaxMessages) or
         (Total - Dropped > BgTranscriptMaxChars) or
         ((k > 1) and (Result[k].Role = mrTool))) do
  begin
    Inc(Dropped, TranscriptMsgSize(Result[k]));
    Inc(k);
  end;
  if k > 1 then
  begin
    for i := k to High(Result) do Result[i - k + 1] := Result[i];
    SetLength(Result, Length(Result) - (k - 1));
    Trimmed := True;
  end;
end;

{ ------------------------- job: live transcript ---------------------- }

const
  { A run's log is what it said and did, message by message; a run that
    somehow passes this is logged up to here. }
  BgRunLogMaxMessages = 1000;

procedure TBgJob.LiveAppend(const M: TMessage);
var
  N: Integer;
  T: Boolean;
begin
  FStateLock.Enter;
  try
    N := Length(FRunLog);
    if N < BgRunLogMaxMessages then
    begin
      SetLength(FRunLog, N + 1);
      FRunLog[N] := M;
      FRunLog[N].Content := CutText(M.Content, BgTranscriptMsgChars);
    end;
    N := Length(FMessages);
    SetLength(FMessages, N + 1);
    FMessages[N] := M;
    { One pass over at most a few hundred messages, once per model round
      or tool result -- nothing next to the call that produced them. }
    FMessages := BoundTranscript(FMessages, T);
    FTrimmed := FTrimmed or T;
  finally
    FStateLock.Leave;
  end;
end;

procedure TBgJob.LiveText(const S: string);
begin
  LiveAppend(MakeMessage(mrAssistant, S));
end;

procedure TBgJob.LiveToolCall(const Name, ArgsJSON: string);
(* The calls of one round arrive one by one after that round's text, if it
   had any: they join the assistant message of the round, or start one when
   the last message is a tool result (the previous round's) or the prompt.
   No call ids are known here; the final history replaces all of this. *)
var
  N, k: Integer;
  TC: TToolCall;
  M: TMessage;
begin
  TC := Default(TToolCall);
  TC.Kind := 'function';
  TC.Func.Name := Name;
  if Length(ArgsJSON) > BgTranscriptArgChars then
    TC.Func.Arguments := ElideLargeToolArgs(ArgsJSON, BgTranscriptArgChars)
  else
    TC.Func.Arguments := ArgsJSON;
  FStateLock.Enter;
  try
    N := Length(FMessages);
    if (N > 0) and (FMessages[N - 1].Role = mrAssistant) then
    begin
      k := Length(FMessages[N - 1].ToolCalls);
      TC.Id := Format('live-%d-%d', [N - 1, k]);
      SetLength(FMessages[N - 1].ToolCalls, k + 1);
      FMessages[N - 1].ToolCalls[k] := TC;
      { the run log's copy of that message takes the call too }
      k := High(FRunLog);
      if (k >= 0) and (FRunLog[k].Role = mrAssistant) then
      begin
        SetLength(FRunLog[k].ToolCalls, Length(FRunLog[k].ToolCalls) + 1);
        FRunLog[k].ToolCalls[High(FRunLog[k].ToolCalls)] := TC;
      end;
      Exit;
    end;
  finally
    FStateLock.Leave;
  end;
  M := MakeMessage(mrAssistant, '');
  TC.Id := Format('live-%d-0', [N]);
  SetLength(M.ToolCalls, 1);
  M.ToolCalls[0] := TC;
  LiveAppend(M);
end;

procedure TBgJob.LiveToolResult(const Name, ResultText, Err: string);
var
  M: TMessage;
begin
  if Err <> '' then M := MakeMessage(mrTool, 'error: ' + Err)
  else M := MakeMessage(mrTool, ResultText);
  M.Name := Name;
  LiveAppend(M);
end;

var
  GClockSkewDays: Double = 0;   { SetSubagentClockSkewForTests }

procedure SetSubagentClockSkewForTests(Days: Double);
begin
  GClockSkewDays := Days;
end;

procedure TBgJob.LetGo(const Why: string);
begin
  FStateLock.Enter;
  try
    if FOrphan then Exit;
    FOrphan := True;
    FPersist := False;
    FCollected := True;
    FNotes := nil;
    if FState = bjRunning then
    begin
      FState := bjCancelled;
      LogInfo('subagent %s: %s; told to stop', [FHandle, Why]);
    end
    else
      LogInfo('subagent %s: %s; let go of', [FHandle, Why]);
  finally
    FStateLock.Leave;
  end;
end;

procedure TBgJob.NoticeRecord;
var
  Fate: TSubagentRecordFate;
  Stale: Boolean;
begin
  if (FRecordPath = '') or FOrphan or FRecordGone then Exit;
  Fate := SubagentRecordFate(FRecordPath);
  if Fate = sfThere then Exit;
  if Fate = sfRemoved then
  begin
    (* No marker: its retention ended, and the job goes on in memory as it
       always did -- unless it ended longer ago than a marker is kept, when
       "no marker" no longer says the chat was not deleted. Such a job is
       past its retention either way, and is let go of. *)
    FStateLock.Enter;
    try
      Stale := (FFinishedAt <> 0) and
               (Now + GClockSkewDays - FFinishedAt > SubagentGoneKeepDays);
    finally
      FStateLock.Leave;
    end;
    if not Stale then
    begin
      FRecordGone := True;
      Exit;
    end;
  end;
  LetGo('chat ' + FDrainKey + ' was deleted by another process');
end;

function TBgJob.CancelAsked: Boolean;
begin
  { each step of its loop: has its chat been deleted meanwhile? }
  NoticeRecord;
  FStateLock.Enter;
  try
    Result := FState = bjCancelled;
  finally
    FStateLock.Leave;
  end;
end;

const
  ParentNoteHeading =
    '[message from the agent that started you -- sent while you work; it is ' +
    'not from the operator]';
  ParentNoteMark = '[from the agent that started this subagent, mid-run] ';

function TBgJob.TakeParentNotes: string;
var
  Notes: TStringArray;
  i: Integer;
begin
  Result := '';
  FStateLock.Enter;
  try
    Notes := FNotes;
    FNotes := nil;
  finally
    FStateLock.Leave;
  end;
  if Length(Notes) = 0 then Exit;
  Result := ParentNoteHeading;
  for i := 0 to High(Notes) do
  begin
    Result := Result + sLineBreak + '- ' + Notes[i];
    { In the transcript a viewer reads and in the run's log, marked: it
      is not a turn of the conversation the next run continues from. }
    LiveAppend(MakeMessage(mrUser, ParentNoteMark + Notes[i]));
  end;
  Result := Result + sLineBreak +
    'Take it into account from this step on. It cannot change your mode or ' +
    'your tools.';
  LogInfo('subagent %s: %d queued message(s) delivered at this step',
          [FHandle, Length(Notes)]);
end;

function ConvHeadOf(Job: TBgJob): TSubagentConv;
begin
  Result := Default(TSubagentConv);
  Result.Root         := Job.FRoot;
  Result.Owner        := Job.FDrainKey;
  Result.Agent        := Job.FAgentName;
  Result.Persona      := Job.FPersona;
  Result.Mode         := ModeName(Job.FBaseMode);
  Result.Model        := Job.FModel;
  Result.Workspace    := Job.FStoreWorkspace;
  Result.LoopDir      := Job.FLoopDir;
  Result.CallerAgent  := Job.FCallerAgent;
  Result.ShellSession := Job.FShellSessionId;
  Result.Worktree     := Job.FWorktree;
  Result.WorkDir      := Job.FWorkDir;
  Result.Topic        := SubagentTopicOf(Job.FPrompt);
end;

function StateLabel(S: TBgJobState): string; forward;

function RunRecordOf(Job: TBgJob): TSubagentRun;
{ Caller holds the job's state lock, or the job has no thread yet. }
begin
  Result := Default(TSubagentRun);
  Result.Handle     := Job.FHandle;
  Result.Run        := Job.FRun;
  Result.State      := StateLabel(Job.FState);
  Result.Mode       := ModeName(Job.FMode);
  Result.StartedAt  := DateTimeToUnix(Job.FStartedAt, False);
  if Job.FFinishedAt <> 0 then
    Result.FinishedAt := DateTimeToUnix(Job.FFinishedAt, False);
  Result.Brief      := Job.FPrompt;
  Result.Report     := Job.FReport;
  Result.Error      := Job.FErrMsg;
  Result.TokensIn   := Job.FRunTokensIn;
  Result.TokensOut  := Job.FRunTokensOut;
  Result.Foreground := Job.FForeground;
end;

procedure TBgJob.PersistStart;
var
  Prev: string;
begin
  if not FPersist then Exit;
  if FOrphan then begin FPersist := False; Exit; end;
  { In the workspace its spawner works in, whichever thread this is (the
    Background view's follow-up comes from a request thread). }
  Prev := ThreadWorkspace;
  SetThreadWorkspace(FStoreWorkspace);
  try
    try
      (* A first run makes the record. A later one adds to it, and if it
         has gone since (its chat deleted, or past its retention) the
         conversation is no longer a saved one: this run and those after
         it are held in memory only. *)
      if SaveSubagentRun(ConvHeadOf(Self), RunRecordOf(Self),
                         (FRun <= 1) and not FRestored) then
        FRecordPath := SubagentMetaPath(FRoot)
      else
      begin
        FPersist := False;
        FSaveLost := True;
        LogInfo('subagent %s: its saved record is gone; this run is not saved', [FHandle]);
        NoticeRecord;   { gone with its chat? then this run is not wanted }
      end;
    except
      on E: Exception do
        LogWarn('subagent %s: not recorded (%s)', [FHandle, E.Message]);
    end;
  finally
    SetThreadWorkspace(Prev);
  end;
end;

procedure TBgJob.PersistEnd(EndState: TBgJobState; EndAt: TDateTime);
(* Called while the job still reads as running (see Execute): EndState and
   EndAt are what it is about to become, and what the record says. *)
var
  Head: TSubagentConv;
  Run: TSubagentRun;
  Msgs, NewMsgs: TMessageArray;
  SysPrompt: string;
begin
  if (not FPersist) or FOrphan then Exit;
  FStateLock.Enter;
  try
    Head := ConvHeadOf(Self);
    Run  := RunRecordOf(Self);
    Run.State := StateLabel(EndState);
    Run.FinishedAt := DateTimeToUnix(EndAt, False);
    Msgs := Copy(FMessages, 0, Length(FMessages));
    NewMsgs := Copy(FRunLog, 0, Length(FRunLog));
    FRunLog := nil;
    SysPrompt := FFinalSystemPrompt;
  finally
    FStateLock.Leave;
  end;
  SetThreadWorkspace(FStoreWorkspace);
  try
    try
      { Into a record that is still there, or nowhere: a conversation
        deleted while this run worked is not written back. }
      if not SaveSubagentRunEnd(Head, Run, SysPrompt, Msgs, NewMsgs) then
      begin
        FPersist := False;
        FSaveLost := True;
        LogInfo('subagent %s: its saved record is gone; nothing was saved', [FHandle]);
        { Its chat may have been deleted since its last step: then it is
          let go of, and its end is told to nobody. }
        NoticeRecord;
      end;
    except
      on E: Exception do
        LogWarn('subagent %s: not saved (%s)', [FHandle, E.Message]);
    end;
  finally
    SetThreadWorkspace('');
  end;
end;

(* "background_wait" on the event feed: the one thing that tells a client
   whether "Send to background" will work for a chat. Waiting=True when a
   job its turn waits on has registered (it can be sent now), False when it
   no longer is one -- sent, finished, stopped. A client offers the control
   for the handles it was told True about and not yet False, instead of
   guessing from a tool call that has no result yet: that guess was wrong
   for a call still asking permission, one that never became a job, and one
   already sent or finished. Takes no lock of ours (the fields it reads are
   written before the thread starts): a job's own thread calls it on its
   way out, where the coordinator may be waiting for that thread. *)
const
  BgToolCallsKept = 200;
  BgToolCallArgsChars = 300;

function TBgJob.ToolsStopped: Boolean;
begin
  Result := FState <> bjRunning;
end;

procedure TBgJob.NoteToolCall(const Name, ArgsJSON, Outcome: string);
var
  A, Line: string;
begin
  A := StringReplace(StringReplace(ArgsJSON, #13, ' ', [rfReplaceAll]), #10, ' ', [rfReplaceAll]);
  if Length(A) > BgToolCallArgsChars then A := Copy(A, 1, BgToolCallArgsChars - 3) + '...';
  Line := '{"at":' + JsonStr(FormatDateTime('yyyy"-"mm"-"dd"T"hh":"nn":"ss', Now)) +
          ',"name":' + JsonStr(Name) + ',"args":' + JsonStr(A) +
          ',"outcome":' + JsonStr(Outcome) + '}';
  FStateLock.Enter;
  try
    if FToolCalls = nil then FToolCalls := TStringList.Create;
    Inc(FToolCallCount);
    FToolCalls.Add(Line);
    while FToolCalls.Count > BgToolCallsKept do FToolCalls.Delete(0);
  finally
    FStateLock.Leave;
  end;
end;

procedure TBgJob.PublishWaiting(Waiting: Boolean);
var
  Kind, S: string;
begin
  if (not FWasForeground) or (FDrainKey = '') then Exit;
  if FKind = bjkShell then Kind := 'shell' else Kind := 'subagent';
  S := '{"type":"background_wait","session":' + JsonStr(FDrainKey) +
       ',"handle":' + JsonStr(FHandle) + ',"kind":"' + Kind +
       '","agent":' + JsonStr(FAgentName);
  if Waiting then S := S + ',"waiting":true' else S := S + ',"waiting":false';
  if (FKind = bjkShell) and FLocalShell then S := S + ',"can_kill":true'
  else S := S + ',"can_kill":false';
  try
    PublishRaw(S + '}');
  except
  end;
end;

procedure TBgJob.NotifyDone;
var
  Summary, Kind: string;
  St: TBgJobState;
  Fg: Boolean;
begin
  FStateLock.Enter;
  try
    St := FState;
    Fg := FForeground;
    if FKind = bjkShell then
    begin
      Kind := 'shell';
      if St = bjDone then Summary := Format('exit=%d: %s', [FExitCode, Copy(FCommand, 1, 80)])
      else Summary := 'failed: ' + Copy(FCommand, 1, 80);
    end
    else
    begin
      Kind := 'subagent';
      if St = bjDone then Summary := 'done: ' + FAgentName
      else Summary := 'failed: ' + FAgentName;
    end;
  finally
    FStateLock.Leave;
  end;
  { Whatever its end was, no turn waits on it any more. }
  PublishWaiting(False);
  if St = bjCancelled then Exit;
  { Its chat was deleted: there is nobody to tell. }
  if FOrphan then Exit;
  { Finished while its turn waited: the result is that call's, not news. }
  if Fg then Exit;
  { Web UI: a desktop event; no listeners, no cost. }
  try
    PublishRaw('{"type":"background_done","session":' + JsonStr(FDrainKey) +
               ',"handle":' + JsonStr(FHandle) + ',"kind":"' + Kind +
               '","summary":' + JsonStr(Summary) + '}');
  except
  end;
  { TUI / CLI: whatever they wired. Through the dispatcher, which
    serialises against teardown -- see SetBackgroundDoneHook. }
  FireBackgroundDone(FDrainKey, FHandle, Summary);
end;

var
  GShellSpawnGate: TEvent = nil;   { SetShellSpawnGateForTests }

procedure TBgJob.RunShellJob;
var
  P: TStdioProcess;
  Args: TStringList;
  Buf: array[0..4095] of Byte;
  Acc: TMemoryStream;
  N, Code, LiveLen: Integer;
  Total: Int64;
  Out_: string;
  StartT: TDateTime;
  TimedOut, Flooded, Cancelled, Ok, Spawned: Boolean;
  Bytes: TBytes;
  SpawnCmd: string;
  SpawnEnv: TStrings;
  AgentEnv: TStringList;
  ExecRun: TExecuteCodeRun;

  procedure KillTree;
  (* Kill the job's whole process tree, not just the /bin/sh (or cmd.exe)
     wrapper this job owns.

     Terminating the wrapper alone left everything it had started --
     compiler workers, a `make -j`, anything launched with `&` -- running
     after spawn_cancel had already reported the job killed, still writing
     files and burning CPU with nothing holding a handle to them. Same for
     the timeout and the output cap. (Codex P1 on #610.)

     Codex asked for an isolated process group. There is no portable way
     to get one from here: FPC's TProcess has no POSIX process-group
     option (poNewProcessGroup is Windows-only) and `setsid` is not a
     binary to count on (util-linux ships one, macOS does not).
     TerminateProcessTree walks the real parent links instead -- every
     descendant that has not deliberately re-parented itself -- and on
     Windows is `taskkill /T /F`, which is a true tree kill. Same idiom
     as the timeout in PasClaw.Platform's own one-shot loops. *)
  begin
    TerminateProcessTree(P.ProcessId);
    if P.Running then try P.Terminate; except end;
  end;

begin
  Ok := False;
  TimedOut := False;
  Flooded := False;
  Code := -1;
  Out_ := '';
  if not FLocalShell then
  begin
    { A non-local backend (docker) owns the process; there is nothing to
      kill from here, so cancel stays advisory for this job. The timeout
      still applies through the backend's own path. }
    try
      SetShellTimeoutOverrideMs(FTimeoutMs);
      try
        { an execute_code script: its own command line and env, as below }
        if FSpawnCmd <> '' then SpawnCmd := FSpawnCmd else SpawnCmd := FCommand;
        if FExecRun <> nil then SpawnEnv := FExecRun.Env else SpawnEnv := nil;
        Code := RunOneShotWithEnvViaBackend(FShellSessionId, SpawnCmd, FWorkDir,
                                            TStringList(SpawnEnv), Out_);
      finally
        SetShellTimeoutOverrideMs(-1);
      end;
      Ok := True;
    except
      on E: Exception do Out_ := E.Message;
    end;
  end
  else
  begin
    P := TStdioProcess.Create;
    Args := TStringList.Create;
    Acc := TMemoryStream.Create;
    try
      { Cancelled before the spawn: the command never starts. }
      if GShellSpawnGate <> nil then GShellSpawnGate.WaitFor(10000);
      FStateLock.Enter;
      try Cancelled := FState = bjCancelled; finally FStateLock.Leave; end;
      Spawned := False;
      if not Cancelled then
      begin
        { an execute_code script: its own command line, and the env that
          points its `tool` calls at the run's RPC server }
        if FSpawnCmd <> '' then SpawnCmd := FSpawnCmd else SpawnCmd := FCommand;
        if FExecRun <> nil then SpawnEnv := FExecRun.Env else SpawnEnv := nil;
        { tagged as the agent's, and everything it starts with it
          (PasClaw.Shell.Procs: shell_processes, gateway shutdown) }
        AgentEnv := TStringList.Create;
        try
          if SpawnEnv <> nil then AgentEnv.AddStrings(SpawnEnv);
          WithAgentProcEnv(AgentEnv);
          {$IFDEF MSWINDOWS}
          Args.Add('/C'); Args.Add(SpawnCmd);
          Spawned := P.Spawn('cmd.exe', Args, {MergeStderr=}True, FWorkDir, AgentEnv);
          {$ELSE}
          Args.Add('-c'); Args.Add(SpawnCmd);
          Spawned := P.Spawn('/bin/sh', Args, {MergeStderr=}True, FWorkDir, AgentEnv);
          {$ENDIF}
        finally
          AgentEnv.Free;
        end;
        if Spawned then NoteAgentProcess(P.ProcessId);
      end;
      if Cancelled then
        Out_ := 'cancelled before the command started'
      else if not Spawned then
        Out_ := 'failed to spawn the shell'
      else
      begin
        FStateLock.Enter;
        try FProc := P; finally FStateLock.Leave; end;
        { Nothing writes to a job: its stdin reads end-of-file. }
        P.CloseStdin;
        StartT := Now;
        Total := 0;
        while True do
        begin
          N := P.ReadAvailable(Buf, SizeOf(Buf));
          if N > 0 then
          begin
            { Over the cap the job runs on and the rest is dropped; at the
              hard stop it is killed (PasClaw.Platform.AppendCapped). }
            if not AppendCapped(Acc, Buf, N, Total) then Flooded := True;
            { The tail a viewer sees while the command runs. }
            FStateLock.Enter;
            try
              LiveLen := Length(FLiveOut);
              SetLength(FLiveOut, LiveLen + N);
              Move(Buf[0], FLiveOut[LiveLen], N);
              if Length(FLiveOut) > BgOutputViewChars then
                FLiveOut := Copy(FLiveOut, Length(FLiveOut) - BgOutputViewChars, BgOutputViewChars);
            finally
              FStateLock.Leave;
            end;
            if Flooded then begin KillTree; Break; end;
          end
          else if not P.Running then Break;
          if (FTimeoutMs > 0) and (Trunc((Now - StartT) * 86400000.0) >= FTimeoutMs) then
          begin
            TimedOut := True;
            KillTree;
            Break;
          end;
          FStateLock.Enter;
          try Cancelled := FState = bjCancelled; finally FStateLock.Leave; end;
          if Cancelled then begin KillTree; Break; end;
        end;
        while P.Running do Sleep(10);
        { What the command printed between the last empty read and its
          exit is still in the pipe: without this the tail of a short
          command's output was lost now and then. }
        repeat
          N := P.ReadAvailable(Buf, SizeOf(Buf));
        until (N <= 0) or not AppendCapped(Acc, Buf, N, Total);
        Code := P.ExitCode;
        if TimedOut or Flooded then Code := OneShotStoppedExitCode;
        if Acc.Size > 0 then
        begin
          SetLength(Bytes, Acc.Size);
          Acc.Position := 0;
          Acc.ReadBuffer(Bytes[0], Acc.Size);
          Out_ := DecodeShellOutputBytes(Bytes, Length(Bytes));
        end;
        Out_ := Out_ + ShellOutputCapNote(Total, Flooded);
        if TimedOut then
          Out_ := Out_ + Format(' (timed out after %d s)', [(FTimeoutMs + 999) div 1000]);
        Ok := True;
        FStateLock.Enter;
        try FProc := nil; finally FStateLock.Leave; end;
      end;
    finally
      Acc.Free;
      Args.Free;
      P.Free;
    end;
  end;

  (* An execute_code script's run: the process is done with its script
     file and its RPC server, so they go now -- the script deleted, the
     server's port released -- before anyone can read the job as finished. *)
  FStateLock.Enter;
  try
    ExecRun := FExecRun;
    FExecRun := nil;
  finally
    FStateLock.Leave;
  end;
  ExecRun.Free;

  FStateLock.Enter;
  try
    FFinishedAt := Now;
    FExitCode := Code;
    FLiveOut := nil;   { the result below has it all now }
    if FState = bjCancelled then
    begin
      { The cancel path set the state. Nothing delivers a cancelled job's
        result to the model, but what a killed command printed is what
        the operator wants to read in the Background view. }
      if Ok then FResultText := Format('exit=%d'#10'%s', [Code, Out_]);
    end
    else if Ok then
    begin
      FState := bjDone;
      FResultText := Format('exit=%d'#10'%s', [Code, Out_]);
    end
    else
    begin
      FState := bjFailed;
      FErrMsg := Out_;
      if FErrMsg = '' then FErrMsg := 'shell job failed';
    end;
    if FAbandoned then FreeOnTerminate := True;
  finally
    FStateLock.Leave;
  end;
  NotifyDone;
end;

procedure TBgJob.Execute;
var
  Hist: TMessageArray;
  Loop: TToolLoopResult;
  Ok, T: Boolean;
  i: Integer;
  EndState: TBgJobState;
  EndAt: TDateTime;
begin
  if FKind = bjkShell then
  begin
    RunShellJob;
    Exit;
  end;
  Ok := False;
  Loop := Default(TToolLoopResult);   { read below even when the loop never ran }
  try
    { Run this background loop under the parent's checkpoint session so
      its fs_write / fs_edit snapshots fold into the parent's turn (the
      worker thread starts with no context of its own). No-op when the
      parent had checkpoints off. }
    AdoptCheckpointHandle(FCheckpointHandle);
    { For what runs on this thread outside a dispatch (held-out
      scenarios); dispatches set it from the config themselves. }
    SetThreadShellSessionId(FShellSessionId);
    { Who it works for and where, as on the thread that started it. }
    SetCallingAgent(FCallerAgent);
    SetThreadWorkspace(FStoreWorkspace);
    try
      { A follow-up starts from the conversation it continues. }
      SetLength(Hist, Length(FSeedHistory) + 1);
      for i := 0 to High(FSeedHistory) do Hist[i] := FSeedHistory[i];
      { A first run's message may carry the parent's conversation after
        the brief (spawn's `context`); FPrompt, what viewers show, is the
        brief alone. }
      Hist[High(Hist)] := MakeMessage(mrUser, ComposeSpawnPrompt(FPrompt, FContext));
      FStateLock.Enter;
      try
        FMessages := BoundTranscript(Hist, T);
        FTrimmed := T;
        FSeedHistory := nil;   { held by FMessages and Hist from here }
        { this run's part of the conversation starts with its message }
        SetLength(FRunLog, 1);
        FRunLog[0] := Hist[High(Hist)];
        FRunLog[0].Content := CutText(FRunLog[0].Content, BgTranscriptMsgChars);
      finally
        FStateLock.Leave;
      end;
      Ok := RunToolLoop(TLoopCfgBox(FCfg).Cfg, Hist, Loop);
    finally
      { Cleared before the thread ends: Delphi does not finalize a
        string threadvar when its thread exits, so it would leak. }
      SetThreadShellSessionId('');
      SetCallingAgent('');
      SetThreadWorkspace('');
    end;
  except
    on E: Exception do
    begin
      FStateLock.Enter;
      try
        FErrMsg := E.ClassName + ': ' + E.Message;
      finally
        FStateLock.Leave;
      end;
    end;
  end;

  { A provider that refused or could not be reached ends the loop "ok" with
    its error as the content; that job did not do its task. 0 is a provider
    that never sets the status. }
  if Ok and (Loop.LastResp.StatusCode <> 0) and
     ((Loop.LastResp.StatusCode < 200) or (Loop.LastResp.StatusCode >= 300)) then
  begin
    Ok := False;
    FStateLock.Enter;
    try
      FErrMsg := Format('provider status %d: %s', [Loop.LastResp.StatusCode, Loop.Content]);
    finally
      FStateLock.Leave;
    end;
  end;

  (* The end, in three steps, so that nobody sees a finished run whose end
     is not on disk yet -- a turn waiting on it, spawn_wait, the delivery
     to its chat, a follow-up, or a process about to exit:

       1. under the job's lock, everything the run leaves behind is put in
          place, but the job still reads as running (FState, FFinishedAt);
       2. with no lock held, its end is saved -- or not: its chat deleted,
          no record, a write that failed. PersistEnd returns either way;
       3. under the lock again, it becomes done / failed and ended.

     A job told to stop already reads cancelled (FState), and "ended" for
     it is FFinishedAt, which is step 3's too. *)
  EndAt := Now;
  FStateLock.Enter;
  try
    { The loop's own final history -- real call ids, compaction applied --
      over the live copy, whenever it has one: also for a cancelled or
      failed job, whose transcript shows how far it got. }
    if Length(Loop.FinalMessages) > 0 then
    begin
      Hist := Loop.FinalMessages;
      (* FinalMessages stops one message short: the answer is Loop.Content
         and nowhere in the array (Cmd.Agent appends it the same way before
         saving a session). Without it the view would show no answer and a
         follow-up would continue a conversation the subagent never
         finished. Not for a refusal (that text is an error, not a reply)
         and not twice. *)
      if Ok and (not Loop.Cancelled) and (Trim(Loop.Content) <> '') and
         not ((Hist[High(Hist)].Role = mrAssistant) and
              (Hist[High(Hist)].Content = Loop.Content)) then
      begin
        SetLength(Hist, Length(Hist) + 1);
        Hist[High(Hist)] := MakeMessage(mrAssistant, Loop.Content);
      end;
      FMessages := BoundTranscript(Hist, T);
      FTrimmed := T;
    end;
    FFinalSystemPrompt := Loop.FinalSystemPrompt;
    FRunTokensIn  := Loop.TotalUsage.InputTokens;
    FRunTokensOut := Loop.TotalUsage.OutputTokens;
    { The answer closes the run's log, unless the loop's own callback
      already put it there. }
    if Ok and (not Loop.Cancelled) and (Trim(Loop.Content) <> '') and
       (Length(FRunLog) > 0) and (Length(FRunLog) < BgRunLogMaxMessages) and
       not ((FRunLog[High(FRunLog)].Role = mrAssistant) and
            (FRunLog[High(FRunLog)].Content = CutText(Loop.Content, BgTranscriptMsgChars))) then
    begin
      SetLength(FRunLog, Length(FRunLog) + 1);
      FRunLog[High(FRunLog)] := MakeMessage(mrAssistant,
        CutText(Loop.Content, BgTranscriptMsgChars));
    end;
    (* Messages its parent queued that no step took: the run ended first.
       Said with the result -- ahead of it, where a truncated preview still
       shows it -- so the sender knows to send again. *)
    FEnding := True;   { from here a message is refused, not queued }
    FUndelivered := '';
    for i := 0 to High(FNotes) do
      FUndelivered := FUndelivered + sLineBreak + '- ' + FNotes[i];
    FNotes := nil;
    if FUndelivered <> '' then
      FUndelivered := '[NOT DELIVERED] You sent this subagent a message while ' +
        'it was running, but it finished before its next step and never saw ' +
        'it:' + FUndelivered + sLineBreak + 'spawn_send it again to have the ' +
        'subagent act on it.';
    if FState = bjCancelled then
      EndState := bjCancelled   { result discarded by policy }
    else if Ok then
    begin
      EndState    := bjDone;
      FReport     := LoopResultText(Loop);   { never a bare '' for a done job }
      FResultText := FReport;
      if FUndelivered <> '' then
        FResultText := FUndelivered + sLineBreak + sLineBreak + FResultText;
    end
    else
    begin
      EndState := bjFailed;
      if FErrMsg = '' then FErrMsg := 'subagent loop failed';
      if FUndelivered <> '' then
        FErrMsg := FErrMsg + sLineBreak + FUndelivered;
    end;
  finally
    FStateLock.Leave;
  end;
  try
    PersistEnd(EndState, EndAt);
  except
    { it catches its own; whatever happens the job must still end }
  end;
  FStateLock.Enter;
  try
    { Told to stop while its end was being saved: it stays cancelled. }
    if FState <> bjCancelled then FState := EndState;
    FFinishedAt := EndAt;
    { Abandoned by a torn-down coordinator: nobody will ever Free
      us, so self-free on the way out. }
    if FAbandoned then FreeOnTerminate := True;
  finally
    FStateLock.Leave;
  end;
  NotifyDone;
end;

var
  { Jobs whose lock, registry or config were freed while their thread could
    still use them. Only ever 0 since Destroy waits; subagent_bg_tests pins
    that. }
  GFreedWhileRunning: Integer = 0;

function BackgroundJobsFreedWhileRunning: Integer;
begin
  Result := GFreedWhileRunning;
end;

procedure SetShellSpawnGateForTests(Gate: TEvent);
begin
  GShellSpawnGate := Gate;
end;

var
  GFgStartGate: TEvent = nil;   { SetForegroundStartGateForTests }

procedure SetForegroundStartGateForTests(Gate: TEvent);
begin
  GFgStartGate := Gate;
end;

destructor TBgJob.Destroy;
begin
  (* Wait for Execute to end before freeing what it uses. TThread.Destroy
     waits as well, but only after this body has freed everything: the
     coordinator frees a job whose state is no longer bjRunning, and its
     thread can still be running -- a cancelled subagent finishing the
     model call in flight, any job still in NotifyDone -- where it takes
     FStateLock and uses FChildReg and FCfg. Freed first, that was a
     use-after-free; test-subagent-bg once died of it with EThreadError (a
     critical section destroyed or unlocked out from under its thread). A
     job freeing itself (FreeOnTerminate) is past Execute here already, and
     one never started (Suspended) has no thread to wait for. *)
  if (not Finished) and (not Suspended) then
  begin
    Terminate;
    WaitFor;
  end;
  { a job never started still owns its execute_code run }
  FreeAndNil(FExecRun);
  FToolCalls.Free;
  { AtomicIncrement is dcc64's intrinsic (its InterlockedIncrement is in
    Winapi.Windows), as in PasClaw.Workflow.Store. }
  if (not Finished) and (not Suspended) then
    {$IFDEF FPC}InterlockedIncrement(GFreedWhileRunning);{$ELSE}AtomicIncrement(GFreedWhileRunning);{$ENDIF}
  FChildReg.Free;
  FChildDisc.Free;   { non-primary disclosure bound to FChildReg }
  FCfg.Free;
  FStateLock.Free;
  inherited Destroy;
end;

{ ----------------------- coordinator ------------------------------ }

constructor TBackgroundSpawnCoordinator.Create(const ACtx: TSubagentContext;
                                               const ASpecs: TSubagentSpecArray);
var
  i: Integer;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FJobs := TList.Create;
  FStarting := TStringList.Create;
  FSendWhenStarted := TStringList.Create;
  FCtx  := ACtx;
  SetLength(FSpecs, Length(ASpecs));
  for i := 0 to High(ASpecs) do FSpecs[i] := ASpecs[i];
end;

destructor TBackgroundSpawnCoordinator.Destroy;
var
  i: Integer;
  J: TBgJob;
begin
  { Unregister from the drain map first so the hook can't reach a
    half-destroyed coordinator. }
  if (GMapLock <> nil) and (FKey <> '') then
  begin
    GMapLock.Enter;
    try
      i := GMap.IndexOf(FKey);
      if (i >= 0) and (GMap.Objects[i] = Self) then GMap.Delete(i);
    finally
      GMapLock.Leave;
    end;
  end;

  FLock.Enter;
  try
    for i := 0 to FJobs.Count - 1 do
    begin
      J := TBgJob(FJobs[i]);
      J.FStateLock.Enter;
      try
        if J.FState = bjRunning then
        begin
          { Still working: abandon. The job self-frees when its
            Execute completes. Results are lost -- jobs die with
            the session. }
          J.FAbandoned := True;
          J := nil;
        end;
      finally
        if J <> nil then J.FStateLock.Leave
        else TBgJob(FJobs[i]).FStateLock.Leave;
      end;
      if J <> nil then J.Free;   { finished: TThread.Destroy waits trivially }
    end;
    FJobs.Clear;
  finally
    FLock.Leave;
  end;
  FJobs.Free;
  FStarting.Free;
  FSendWhenStarted.Free;
  FLock.Free;
  inherited Destroy;
end;

procedure TBackgroundSpawnCoordinator.BeginStart(const Key: string);
var
  i: Integer;
begin
  if Key = '' then Exit;
  FLock.Enter;
  try
    i := FStarting.IndexOf(Key);
    if i < 0 then FStarting.AddObject(Key, TObject(NativeInt(1)))
    else FStarting.Objects[i] := TObject(NativeInt(FStarting.Objects[i]) + 1);
  finally
    FLock.Leave;
  end;
end;

(* The call has its job now, or failed before it had one. True when the
   operator asked for "send to background" while it was starting. That
   request covers every call of the chat that was starting then, so it is
   forgotten only when the last of them is through. *)
function TBackgroundSpawnCoordinator.EndStart(const Key: string): Boolean;
var
  i, N: Integer;
begin
  Result := False;
  if Key = '' then Exit;
  FLock.Enter;
  try
    Result := FSendWhenStarted.IndexOf(Key) >= 0;
    i := FStarting.IndexOf(Key);
    if i < 0 then Exit;
    N := NativeInt(FStarting.Objects[i]) - 1;
    if N > 0 then FStarting.Objects[i] := TObject(NativeInt(N))
    else
    begin
      FStarting.Delete(i);
      i := FSendWhenStarted.IndexOf(Key);
      if i >= 0 then FSendWhenStarted.Delete(i);
    end;
  finally
    FLock.Leave;
  end;
end;

procedure TBackgroundSpawnCoordinator.SetKey(const Key: string);
var
  i: Integer;
begin
  GMapLock.Enter;
  try
    { Move the registration if the key changed. }
    if FKey <> '' then
    begin
      i := GMap.IndexOf(FKey);
      if (i >= 0) and (GMap.Objects[i] = Self) then GMap.Delete(i);
    end;
    FKey := Key;
    if FKey <> '' then GMap.AddObject(FKey, Self);
  finally
    GMapLock.Leave;
  end;
end;

procedure TBackgroundSpawnCoordinator.SetContext(const ACtx: TSubagentContext);
begin
  FLock.Enter;
  try
    FCtx := ACtx;
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.FindSpec(const N: string;
                                              out S: TSubagentSpec): Boolean;
var
  i: Integer;
begin
  for i := 0 to High(FSpecs) do
    if SameText(FSpecs[i].Name, N) then
    begin
      S := FSpecs[i];
      Exit(True);
    end;
  Result := False;
end;

function TBackgroundSpawnCoordinator.FindJob(const Handle: string): TBgJob;
var
  i, k: Integer;
begin
  Result := nil;
  for i := 0 to FJobs.Count - 1 do
    if TBgJob(FJobs[i]).FHandle = Handle then
      Exit(TBgJob(FJobs[i]));
  { an earlier handle of a conversation brought back from disk }
  for i := 0 to FJobs.Count - 1 do
    for k := 0 to High(TBgJob(FJobs[i]).FAliases) do
      if TBgJob(FJobs[i]).FAliases[k] = Handle then
        Exit(TBgJob(FJobs[i]));
end;

function JobEnded(J: TBgJob): Boolean;
{ Its thread is done, or it never had one (restored from disk). }
begin
  Result := J.Finished or J.FRestored;
end;

function TBackgroundSpawnCoordinator.RunningCount: Integer;
var
  i: Integer;
  J: TBgJob;
begin
  Result := 0;
  for i := 0 to FJobs.Count - 1 do
  begin
    J := TBgJob(FJobs[i]);
    J.FStateLock.Enter;
    try
      { A foreground job holds no background slot. }
      if (J.FState = bjRunning) and not J.FForeground then Inc(Result);
    finally
      J.FStateLock.Leave;
    end;
  end;
end;

function TBackgroundSpawnCoordinator.NewHandle(const Prefix: string): string;
{ 6 hex chars. Unique among the jobs kept: with a history to browse and
  follow-ups addressed by handle, two jobs answering to one would be a
  real mix-up. Caller holds FLock. }
var
  C: TSubagentConv;
begin
  repeat
    Result := Prefix + RandHex(3);
    { nor a subagent's that is saved: its handle outlives this process }
  until (FindJob(Result) = nil) and
        ((Prefix <> 'bg-') or not (FindSubagentConv(Result, C) or
                                   FileExists(SubagentGonePath(Result))));
end;

procedure WireJobLoop(Job: TBgJob; Box: TLoopCfgBox);
{ The loop's callbacks that feed the job's live transcript, and the cancel
  check at its step boundaries. Bound to THIS job -- a follow-up copies
  another job's config and must not keep reporting into that one. }
begin
  Box.Cfg.OnText       := Job.LiveText;
  Box.Cfg.OnToolCall   := Job.LiveToolCall;
  Box.Cfg.OnToolResult := Job.LiveToolResult;
  Box.Cfg.ShouldCancel := Job.CancelAsked;
  Box.Cfg.OnParentNote := Job.TakeParentNotes;
end;

procedure TBackgroundSpawnCoordinator.PruneHistory;
(* Keep at most BackgroundHistoryMax finished jobs: drop the oldest beyond
   that, first among those whose result already reached the model (drained
   or waited for), then the rest. Only a job whose thread has ended (its
   state is final and Free does not wait) and that nobody holds outside
   the lock (spawn_wait) goes. Caller holds FLock. *)
var
  i, Done, Excess, Pass: Integer;
  J: TBgJob;
begin
  Done := 0;
  for i := 0 to FJobs.Count - 1 do
    if JobEnded(TBgJob(FJobs[i])) then Inc(Done);
  Excess := Done - BackgroundHistoryMax;
  for Pass := 0 to 1 do
  begin
    i := 0;
    while (Excess > 0) and (i < FJobs.Count) do
    begin
      J := TBgJob(FJobs[i]);
      if JobEnded(J) and (J.FPins = 0) and ((Pass = 1) or J.FCollected) then
      begin
        FJobs.Delete(i);
        J.Free;
        Dec(Excess);
      end
      else
        Inc(i);
    end;
  end;
end;

function TBackgroundSpawnCoordinator.SlotsInUse: Integer;
begin
  Result := RunningCount + FReserved;
end;

function TBackgroundSpawnCoordinator.MaxJobs: Integer;
begin
  Result := MaxConcurrentBackground;
  if (FCtx.Cfg <> nil) and (FCtx.Cfg.BackgroundJobsMax > 0) then
    Result := FCtx.Cfg.BackgroundJobsMax;
end;

function ParseArgStr(const ArgsJSON, Field: string): string;
var
  Obj: TJsonObject;
begin
  Result := '';
  try
    Obj := TJsonObject.Parse(ArgsJSON);
  except
    Obj := nil;
  end;
  if Obj = nil then Exit;
  try
    Result := Obj.GetStr(Field, '');
  finally
    Obj.Free;
  end;
end;

function ParseArgInt(const ArgsJSON, Field: string; Default: Integer): Integer;
var
  Obj: TJsonObject;
begin
  Result := Default;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
  except
    Obj := nil;
  end;
  if Obj = nil then Exit;
  try
    if Obj.Has(Field) then Result := Obj.GetInt(Field, Default);
  finally
    Obj.Free;
  end;
end;

{ A boolean argument: 1 true, 0 false, -1 absent or not a boolean. }
function ParseArgTriBool(const ArgsJSON, Field: string): Integer;
var
  Obj: TJsonObject;
begin
  Result := -1;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
  except
    Obj := nil;
  end;
  if Obj = nil then Exit;
  try
    if not Obj.Has(Field) then Exit;
    if Obj.GetBool(Field, False) then Result := 1
    else if not Obj.GetBool(Field, True) then Result := 0;
  finally
    Obj.Free;
  end;
end;

function ChatCanOwnSubagents(const Key: string): Boolean;
(* A saved subagent belongs to a chat, and is found again through it: a
   job with no chat (an embedder's bare loop), or one that reports to a
   gateway stats bucket, has nobody to come back to it and is not saved. *)
begin
  Result := (Key <> '') and IsSafeSessionId(Key) and
            (not IsGatewayBucketSessionId(Key)) and (not IsSubagentSessionId(Key));
end;

procedure InitChildLoopCfg(var Cfg: TToolLoopConfig; const Ctx: TSubagentContext;
  const Spec: TSubagentSpec; const Model: string; Mode: TPasClawMode);
{ What a subagent's loop is given whether it starts now or is brought back
  from disk: the parent's provider and fallbacks, its own model, step
  limit and mode. The registry, prompt and callbacks are the caller's. }
var
  MaxIter: Integer;
begin
  MaxIter := Spec.MaxIter;
  if MaxIter <= 0 then MaxIter := DefaultSubagentMaxIter;
  Cfg.Provider      := Ctx.Provider;
  Cfg.Model         := Model;
  Cfg.MaxIterations := MaxIter;
  { The mode's gate is the loop's own: a plan-mode child's mutating
    calls are refused where a plan-mode turn's are. }
  Cfg.Mode          := Mode;
  Cfg.WrapUpExtra   := SubagentWrapUpExtra(Spec, Mode);
  Cfg.Parallel      := True;
  Cfg.Fallbacks     := Ctx.Fallbacks;
  Cfg.FallbackModels := Ctx.FallbackModels;
  Cfg.Options       := DefaultChatOptions;
  ApplyPromptCacheConfig(Cfg.Options, Ctx.PromptCache);
  ApplyThinkingConfig(Cfg.Options);   { as its parent's loop: config.json "thinking" }
end;

function TBackgroundSpawnCoordinator.CallerChat: string;
begin
  Result := CurrentDispatchDrainKey;
  if Result = '' then Result := FKey;
end;

function TBackgroundSpawnCoordinator.IsLiveRun(const Handle: string): Boolean;
var
  J: TBgJob;
begin
  FLock.Enter;
  try
    J := FindJob(Handle);
    Result := False;
    if J = nil then Exit;
    J.FStateLock.Enter;
    try
      Result := (J.FFinishedAt = 0) and not J.FRestored;
    finally
      J.FStateLock.Leave;
    end;
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.FindOwned(const Handle, Owner: string): TBgJob;
(* The one place a tool's handle becomes a job. A job belongs to the chat
   whose turn started it (FDrainKey: that turn's session id, or this
   coordinator's key for a turn with none), and only that chat's turns
   find it -- to any other the handle does not exist, whether the job is
   running, finished, or was brought back from disk by its owner. The
   Background view is the operator's and uses FindJob. *)
begin
  Result := FindJob(Handle);
  if (Result <> nil) and (Result.FDrainKey = Owner) then
    Result.NoticeRecord;   { deleted by another process since? }
  if (Result <> nil) and (Result.FOrphan or (Result.FDrainKey <> Owner)) then
    Result := nil;
end;

function TBackgroundSpawnCoordinator.FindOrRestore(const Handle, Owner: string): TBgJob;
begin
  Result := FindOwned(Handle, Owner);
  { Held here but not Owner's: unknown, and nothing on disk is looked at
    (a handle names one conversation). }
  if (Result = nil) and (FindJob(Handle) = nil) then
    Result := RestoreJob(Handle, Owner);
end;

procedure TBackgroundSpawnCoordinator.OwnerDeleted(const Owner: string);
(* Chat Owner was deleted. Its subagents go with it: one still running is
   told to stop (it ends at its next step and saves nothing), and all of
   them are let go of -- unreachable by handle, never saved, their results
   delivered to nobody. Shell jobs of the chat are left to finish; they
   have no conversation to keep. *)
var
  i: Integer;
  J: TBgJob;
begin
  if Owner = '' then Exit;
  FLock.Enter;
  try
    for i := 0 to FJobs.Count - 1 do
    begin
      J := TBgJob(FJobs[i]);
      if (J.FKind <> bjkSubagent) or (J.FDrainKey <> Owner) or J.FOrphan then Continue;
      J.LetGo('its chat ' + Owner + ' was deleted');
    end;
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.OwnerBusy(const Owner: string): Boolean;
var
  i: Integer;
  J: TBgJob;
begin
  Result := False;
  if Owner = '' then Exit;
  FLock.Enter;
  try
    for i := 0 to FJobs.Count - 1 do
    begin
      J := TBgJob(FJobs[i]);
      if (J.FDrainKey <> Owner) or J.FOrphan then Continue;
      if (J.FState = bjRunning) or not J.FCollected then Exit(True);
    end;
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.RestoreJob(const Handle, Owner: string): TBgJob;
(* A saved conversation as a job: finished, never started, holding what a
   follow-up continues from. One job stands for the whole conversation --
   its latest run -- and answers to every earlier handle of it (FAliases).

   Only for the chat that owns it. What comes back is what was saved: the
   transcript and the system prompt of the last run that ENDED, its mode,
   model, workspace and worktree path. What does not: anything that lived
   in the old process (a shell, a background job of its own), the
   checkpoint session it wrote under, and a result that was never
   delivered -- the job is marked delivered, since its chat can read the
   report with spawn_wait. A run the old process died in the middle of is
   marked failed ("interrupted"); its conversation is the previous run's,
   or empty for a first run. *)
var
  C: TSubagentConv;
  Last: TSubagentRun;
  J: TBgJob;
  Spec: TSubagentSpec;
  Box: TLoopCfgBox;
  Mode, Pinned: TPasClawMode;
  Msgs: TMessageArray;
  SysPrompt, Note, Err: string;
  HaveSpec, HaveTranscript, T: Boolean;
  i, N: Integer;
begin
  Result := nil;
  if not ChatCanOwnSubagents(Owner) then Exit;
  if not LooksLikeSubagentHandle(Handle) then Exit;
  if not FindSubagentConv(Handle, C) then Exit;
  if not SubagentOwnedBy(C, Owner) then Exit;
  Last := SubagentLastRun(C);
  if Last.Handle = '' then Exit;

  { Its latest run is still held here (an earlier one was pruned): that
    job is the conversation, and now answers to this handle too. }
  J := FindJob(Last.Handle);
  if J <> nil then
  begin
    if J.FHandle <> Handle then
    begin
      N := Length(J.FAliases);
      SetLength(J.FAliases, N + 1);
      J.FAliases[N] := Handle;
    end;
    Exit(J);
  end;

  HaveSpec := FindSpec(C.Agent, Spec);
  if not HaveSpec then
  begin
    Spec := DefaultSubagentSpec;
    Spec.Name := C.Agent;
  end;
  (* The saved mode, unless the agent's entry pins a stricter one today:
     a conversation must not keep a mode its agent has since lost. *)
  if not ParseMode(C.Mode, Mode) then Mode := pmBuild;
  if not ResolveChildMode(Spec, ModeName(Mode), False, 'spawn_send', Pinned, Note, Err) then
    if ResolveChildMode(Spec, '', False, 'spawn_send', Pinned, Note, Err) then
      Mode := Pinned
    else
      Mode := pmPlan;

  HaveTranscript := LoadSubagentTranscript(C.Root, Msgs, SysPrompt);

  J := TBgJob.Create(True);   { suspended, and never started }
  J.FStateLock := TCriticalSection.Create;
  J.FRestored  := True;
  J.FKind      := bjkSubagent;
  J.FHandle    := Last.Handle;
  J.FRoot      := C.Root;
  for i := 0 to High(C.Runs) do
    if C.Runs[i].Handle <> Last.Handle then
    begin
      N := Length(J.FAliases);
      SetLength(J.FAliases, N + 1);
      J.FAliases[N] := C.Runs[i].Handle;
    end;
  J.FAgentName := C.Agent;
  J.FPersona   := C.Persona;
  J.FModel     := C.Model;
  J.FPrompt    := Last.Brief;
  J.FRun       := Last.Run;
  if J.FRun < 1 then J.FRun := Length(C.Runs);
  J.FMode      := Mode;
  J.FBaseMode  := Mode;
  J.FDrainKey  := C.Owner;
  J.FPersist   := True;
  J.FRecordPath := SubagentMetaPath(C.Root);
  J.FShellSessionId := C.ShellSession;
  J.FCallerAgent    := C.CallerAgent;
  J.FStoreWorkspace := C.Workspace;
  J.FWorktree  := C.Worktree;
  J.FWorkDir   := C.WorkDir;
  J.FLoopDir   := C.LoopDir;
  J.FForeground := Last.Foreground;
  J.FCollected := True;
  J.FStartedAt := UnixToDateTime(Last.StartedAt, False);
  if Last.FinishedAt > 0 then
    J.FFinishedAt := UnixToDateTime(Last.FinishedAt, False)
  else
    J.FFinishedAt := Now;
  J.FRunTokensIn  := Last.TokensIn;
  J.FRunTokensOut := Last.TokensOut;
  J.FReport     := Last.Report;
  J.FResultText := Last.Report;
  J.FErrMsg     := Last.Error;
  Note := 'It was restored from disk (this process did not run it): its ' +
          'conversation is as saved, and anything it had running -- a shell, ' +
          'a background job -- is gone.';
  if Last.State = 'done' then J.FState := bjDone
  else if Last.State = 'cancelled' then J.FState := bjCancelled
  else if Last.State = 'failed' then J.FState := bjFailed
  else
  begin
    { "running", with nobody running it }
    J.FState := bjFailed;
    J.FErrMsg := 'interrupted: the process running it stopped before it finished';
    if HaveTranscript then
      Note := Note + ' Its last run was interrupted and is not in the ' +
              'conversation; the runs before it are.'
    else
      Note := Note + ' Its only run was interrupted before anything was ' +
              'saved, so there is no conversation to continue: brief it again.';
  end;
  J.FRestoreNote := Note;
  J.FMessages := BoundTranscript(Msgs, T);
  J.FTrimmed  := T;
  J.FFinalSystemPrompt := SysPrompt;

  Box := TLoopCfgBox.Create;
  InitChildLoopCfg(Box.Cfg, FCtx, Spec, C.Model, Mode);
  if Box.Cfg.Model = '' then Box.Cfg.Model := FCtx.DefaultModel;
  if SysPrompt <> '' then Box.Cfg.Options.SystemPrompt := SysPrompt
  else Box.Cfg.Options.SystemPrompt := BuildChildSystemPrompt(Spec, Mode);
  Box.Cfg.Workspace := C.LoopDir;
  Box.Cfg.ShellSessionId := C.ShellSession;
  J.FCfg := Box;

  FJobs.Add(J);
  Inc(J.FPins);        { the caller is about to use it; a prune must not take it }
  try
    PruneHistory;
  finally
    Dec(J.FPins);
  end;
  LogInfo('subagent %s restored from disk: conversation %s, run %d, %d message(s), state %s',
          [J.FHandle, C.Root, J.FRun, Length(Msgs), Last.State]);
  Result := J;
end;

function TBackgroundSpawnCoordinator.StartSubagent(const Ctx: TSubagentContext;
  const Spec: TSubagentSpec; const Tool, AgentName, Prompt, Model, Worktree: string;
  const Opt: TSpawnOptions; Foreground: Boolean; out Job: TBgJob;
  out ErrMsg: string): Boolean;
var
  WorkDir, WtErr: string;
  Box: TLoopCfgBox;
  SysPrompt, DeferredSec: string;
begin
  Result := False;
  Job := nil;
  ErrMsg := '';

  (* A background job claims its slot BEFORE touching the repository.

     The worktree used to be created first and the cap checked after, so
     a spawn the cap was always going to refuse still made a branch and a
     checkout on disk, then returned the capacity error. Checking first
     is not enough on its own -- two spawns in one parallel batch would
     both pass and both create -- so the slot is reserved under the lock,
     the (slow, git) worktree is made outside it, and the reservation
     becomes the job or is handed back. (Codex P2 on #612.) A foreground
     job takes no slot: its turn is waiting on it, as on an inline spawn. *)
  if not Foreground then
  begin
    FLock.Enter;
    try
      if SlotsInUse >= MaxJobs then
      begin
        ErrMsg := Format('%s: %d job(s) already running (cap %d) -- ' +
                         'spawn_wait or spawn_cancel one first',
                         [Tool, SlotsInUse, MaxJobs]);
        Exit;
      end;
      Inc(FReserved);
    finally
      FLock.Leave;
    end;
  end;

  { The worktree is created on the parent's thread, before the job
    exists: a git failure is this call's error, and the path is known
    when the handle is returned. }
  WorkDir := '';
  if Worktree <> '' then
    if not EnsureWorktree(Worktree, WorkDir, WtErr) then
    begin
      if not Foreground then
      begin
        FLock.Enter;
        try
          Dec(FReserved);
        finally
          FLock.Leave;
        end;
      end;
      ErrMsg := Tool + ': ' + WtErr;
      Exit;
    end;

  FLock.Enter;
  try
    if not Foreground then Dec(FReserved);   { the reservation becomes this job, below }

    Job := TBgJob.Create(True);   { suspended }
    Job.FStateLock := TCriticalSection.Create;
    Job.FKind      := bjkSubagent;
    Job.FHandle    := NewHandle('bg-');
    Job.FAgentName := AgentName;
    Job.FPrompt    := Prompt;
    Job.FState     := bjRunning;
    Job.FStartedAt := Now;
    Job.FForeground := Foreground;
    Job.FMode      := Opt.Mode;
    Job.FBaseMode  := Opt.Mode;
    Job.FModeNote  := Opt.ModeNote;
    Job.FContext   := Opt.Context;
    Job.FRun       := 1;
    Job.FPersona   := Opt.Persona;
    Job.FModel     := Model;
    Job.FRoot      := Job.FHandle;
    { Capture on THIS (parent) thread -- the worker thread can't see the
      parent's threadvar-scoped context. }
    Job.FCheckpointHandle := CurrentCheckpointHandle;
    Job.FDrainKey := CurrentDispatchDrainKey;
    if Job.FDrainKey = '' then Job.FDrainKey := FKey;
    Job.FShellSessionId := GetCurrentSessionId;
    Job.FCallerAgent    := CallingAgent;
    Job.FStoreWorkspace := ThreadWorkspace;
    Job.FPersist   := ChatCanOwnSubagents(Job.FDrainKey);
    Job.FChildReg  := BuildFilteredRegistry(Ctx.ParentRegistry, Spec.Tools);
    Box := TLoopCfgBox.Create;
    { Give a child that inherited deferred MCP tools its own registry-bound
      tool_search + "## Deferred Tools" prompt section -- same progressive
      disclosure as the parent. FChildDisc lives as long as the job (freed in
      the job's destructor with FChildReg). }
    SysPrompt := BuildChildSystemPrompt(Spec, Opt.Mode, Opt.PersonaPrompt);
    if (Ctx.Cfg <> nil) and (Length(Job.FChildReg.DeferredNames) > 0) then
    begin
      Job.FChildDisc := RegisterMCPDisclosureTools(Job.FChildReg, Ctx.Cfg, False);
      DeferredSec := BuildDeferredToolsSection(Job.FChildReg);
      if DeferredSec <> '' then
        SysPrompt := SysPrompt + sLineBreak + sLineBreak + DeferredSec;
    end;
    InitChildLoopCfg(Box.Cfg, Ctx, Spec, Model, Opt.Mode);
    Box.Cfg.Registry      := Job.FChildReg;
    Box.Cfg.Options.SystemPrompt := SysPrompt;
    WireJobLoop(Job, Box);
    { The job's thread has no thread-scoped context of its own, so what
      the parent's dispatch had is copied in: the worktree, else the
      parent's thread workspace ('' when it has none = the process-wide
      one), and its shell session. }
    if WorkDir <> '' then Box.Cfg.Workspace := WorkDir
    else Box.Cfg.Workspace := ThreadSandboxWorkspace;
    Job.FLoopDir := Box.Cfg.Workspace;
    Box.Cfg.ShellSessionId := Job.FShellSessionId;
    if WorkDir <> '' then
      Box.Cfg.Options.SystemPrompt := Box.Cfg.Options.SystemPrompt + sLineBreak + sLineBreak +
        'You are working in the git worktree ' + WorkDir + ' (branch ' + Worktree + '). ' +
        'Relative paths and shell commands resolve there. Commit your work on that branch.';
    Job.FCfg := Box;
    Job.FWorkDir  := WorkDir;
    Job.FWorktree := Worktree;
    { On disk before it can finish: the record of its end must be the
      later write. }
    Job.PersistStart;
    { The waiter holds it outside the lock: pinned, so a prune cannot free
      it under the waiter the moment it finishes. }
    if Foreground then Inc(Job.FPins);
    FJobs.Add(Job);
    PruneHistory;
    { Told before the thread starts, so its end can only be told after. }
    Job.FWasForeground := Foreground;
    Job.PublishWaiting(True);
    if Foreground then
      LogInfo('subagent spawn: handle=%s name=%s model=%s mode=%s tools=%d workspace=%s (the turn waits on it)',
              [Job.FHandle, SubagentDisplayName(AgentName, Opt.Persona), Model,
               ModeName(Opt.Mode), Job.FChildReg.Count, WorkDir])
    else
      LogInfo('subagent bg-spawn: handle=%s name=%s model=%s mode=%s tools=%d workspace=%s',
              [Job.FHandle, SubagentDisplayName(AgentName, Opt.Persona), Model,
               ModeName(Opt.Mode), Job.FChildReg.Count, WorkDir]);
    Job.Start;
    Result := True;
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.HandleSpawnBackground(
  const ArgsJSON: string; out ErrMsg: string): string;
var
  AgentName, Prompt, Model, Worktree, PersonaModel: string;
  Spec: TSubagentSpec;
  Ctx: TSubagentContext;
  Job: TBgJob;
  Opt: TSpawnOptions;
  CtxKind: TSpawnContextKind;
  ParentHist: TMessageArray;
begin
  Result := '';
  ErrMsg := '';
  Opt := Default(TSpawnOptions);
  AgentName := ParseArgStr(ArgsJSON, 'agent');
  Prompt    := ParseArgStr(ArgsJSON, 'prompt');
  Worktree  := Trim(ParseArgStr(ArgsJSON, 'worktree'));
  if AgentName = '' then begin ErrMsg := 'spawn_background: agent name required'; Exit; end;
  if Prompt    = '' then begin ErrMsg := 'spawn_background: prompt required'; Exit; end;
  if not FindSpec(AgentName, Spec) then
  begin
    ErrMsg := 'spawn_background: no subagent named "' + AgentName + '"';
    Exit;
  end;
  FLock.Enter;
  try
    Ctx := FCtx;
  finally
    FLock.Leave;
  end;
  if (Worktree <> '') and (not WorktreeArgEnabled(Ctx.Cfg)) then
  begin
    ErrMsg := WorktreeDisabledRefusal('spawn_background');
    Exit;
  end;
  if not CheckSpawnArgs('spawn_background', Spec,
           Trim(ParseArgStr(ArgsJSON, 'mode')), Trim(ParseArgStr(ArgsJSON, 'context')),
           Worktree, Opt.Mode, Opt.ModeNote, CtxKind, ErrMsg) then
    Exit;
  if not CheckSpawnPersona('spawn_background', Spec,
           Trim(ParseArgStr(ArgsJSON, 'persona')), Ctx.Cfg, Opt, PersonaModel, ErrMsg) then
    Exit;
  Model := PersonaModel;   { a "fast" team member: config fast_model }
  if Model = '' then Model := Spec.Model;
  if Model = '' then Model := Ctx.DefaultModel;
  if CtxKind <> sckNone then
  begin
    CurrentDispatchHistory(ParentHist);
    Opt.Context := BuildSpawnContextBlock(CtxKind, ParentHist,
      CurrentDispatchSystemPrompt, SpawnContextBudget(CtxKind, Ctx.Provider, Model));
  end;
  if not StartSubagent(Ctx, Spec, 'spawn_background', AgentName, Prompt, Model,
                       Worktree, Opt, False, Job, ErrMsg) then
    Exit;
  Result := Format('started background subagent "%s" -- handle=%s. ' +
                   'Its result will be delivered to you automatically when ' +
                   'it completes; you can keep working meanwhile, or call ' +
                   'spawn_status("%s") / spawn_wait("%s") explicitly.',
                   [SubagentDisplayName(AgentName, Opt.Persona), Job.FHandle,
                    Job.FHandle, Job.FHandle]);
  if Opt.ModeNote <> '' then
    Result := Result + ' It ' + Opt.ModeNote + '.'
  else if Opt.Mode <> pmBuild then
    Result := Result + ' It runs in ' + ModeLabel(Opt.Mode) + ' mode.';
  if Job.FWorkDir <> '' then
    Result := Result + ' It works in worktree ' + Job.FWorkDir + ' (branch ' + Worktree + ').';
end;

procedure TBackgroundSpawnCoordinator.ReleaseForeground(Job: TBgJob);
var
  Own: Boolean;
begin
  FLock.Enter;
  try
    FJobs.Remove(Job);
    Dec(Job.FPins);
    Job.FStateLock.Enter;
    try
      { Execute decides whether to free itself in the block that sets
        FFinishedAt: before that block, a job marked abandoned frees
        itself on the way out; past it, it is ours to free. }
      Own := Job.FFinishedAt <> 0;
      if not Own then Job.FAbandoned := True;
    finally
      Job.FStateLock.Leave;
    end;
  finally
    FLock.Leave;
  end;
  if Own then Job.Free;   { waits for NotifyDone, which returns at once }
end;

procedure TBackgroundSpawnCoordinator.KeepForeground(Job: TBgJob);
begin
  { FForeground stays set: the job's thread may still be in NotifyDone,
    which reads it to stay quiet about a result its call already has.
    Viewers show a finished job as an ordinary one (FillInfo). }
  FLock.Enter;
  try
    Dec(Job.FPins);
    PruneHistory;
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.RunForeground(const Ctx: TSubagentContext;
  const Spec: TSubagentSpec; const AgentName, Prompt, Model, Worktree: string;
  const Opt: TSpawnOptions; out ErrMsg: string): string;
var
  Job: TBgJob;
  Key, Dummy: string;
  Started, SendNow: Boolean;
  Hs: TStringArray;
  Outcome: TBgDetachOutcome;
begin
  Result := '';
  ErrMsg := '';
  { Starting can take a while (a worktree is a git checkout). The operator
    may ask for "send to background" meanwhile: it is sent the moment it
    has started, and this call returns saying so. }
  Key := CallerChat;
  BeginStart(Key);
  Started := False;
  SendNow := False;
  try
    Started := StartSubagent(Ctx, Spec, 'spawn', AgentName, Prompt, Model, Worktree,
                             Opt, True, Job, ErrMsg);
  finally
    SendNow := EndStart(Key);
  end;
  if not Started then Exit;
  if SendNow then
  begin
    Hs := nil;
    Outcome := bdoNotFound;
    DetachJobs('', Job.FHandle, Hs, Outcome, Dummy);
  end;
  Result := WaitForeground(Job, 'spawn', ErrMsg);
end;

function TBackgroundSpawnCoordinator.WaitForeground(Job: TBgJob; const Tool: string;
  out ErrMsg: string): string;
var
  St: TBgJobState;
  Fg: Boolean;
  Handle, AgentName, Res, Err, WorkDir, Worktree, Dummy, Header: string;
begin
  Result := '';
  ErrMsg := '';
  { Read now: once it is kept or released the job may be pruned. }
  Handle := Job.FHandle;
  AgentName := Job.FAgentName;
  WorkDir := Job.FWorkDir;
  Worktree := Job.FWorktree;
  Header := SpawnResultHeader(Handle, Job.FMode, Job.FModeNote, Job.FRun);
  repeat
    Job.FStateLock.Enter;
    try
      St  := Job.FState;
      Fg  := Job.FForeground;
      Res := Job.FResultText;
      Err := Job.FErrMsg;
      { Finished while waited on: delivered here, never by the drain. }
      if Fg and (St <> bjRunning) then Job.FCollected := True;
    finally
      Job.FStateLock.Leave;
    end;
    if not Fg then
    begin
      { Sent to the background: an ordinary job now, on the list. }
      FLock.Enter;
      try
        Dec(Job.FPins);
      finally
        FLock.Leave;
      end;
      Exit(Format('The operator sent subagent "%s" to the background as job %s. ' +
                  'It is still working; its result will be delivered to you ' +
                  'automatically when it finishes (a [background subagent results] ' +
                  'block). Carry on with the rest of the task without it -- do not ' +
                  'redo its work -- or call spawn_wait("%s") if you cannot go on ' +
                  'without its answer.', [AgentName, Handle, Handle]));
    end;
    if St <> bjRunning then Break;
    if CurrentDispatchCancelled then
    begin
      { The turn was stopped: the subagent goes with it, at its next step. }
      CancelJob(Handle, Dummy);
      ReleaseForeground(Job);
      ErrMsg := Format('%s: stopped with the turn -- subagent "%s" was cancelled',
                       [Tool, AgentName]);
      Exit;
    end;
    Sleep(100);
  until False;

  case St of
    bjDone:
      begin
        { Kept, with its conversation, for spawn_send. }
        KeepForeground(Job);
        Result := Header + sLineBreak + Res;
        if WorkDir <> '' then
          Result := '(worked in worktree ' + WorkDir + ', branch ' + Worktree + ')' +
                    sLineBreak + Result;
      end;
    bjFailed:
      begin
        KeepForeground(Job);
        ErrMsg := Format('%s: subagent "%s" failed', [Tool, AgentName]);
        if Err <> '' then ErrMsg := ErrMsg + ': ' + Err;
      end;
  else
    ReleaseForeground(Job);
    ErrMsg := Format('%s: subagent "%s" was stopped (cancelled from the ' +
                     'Background view)', [Tool, AgentName]);
  end;
end;

procedure TBackgroundSpawnCoordinator.DetachJobs(const Session, Handle: string;
  var Handles: TStringArray; var Outcome: TBgDetachOutcome; var Msg: string);
var
  i: Integer;
  J: TBgJob;
  Match, Fg, Sent: Boolean;
  St: TBgJobState;

  procedure Note(O: TBgDetachOutcome; const Why: string);
  begin
    { the first reason given is kept; a detach anywhere beats them all }
    if Outcome = bdoNotFound then
    begin
      Outcome := O;
      Msg := Why;
    end;
  end;

begin
  FLock.Enter;
  try
    for i := 0 to FJobs.Count - 1 do
    begin
      J := TBgJob(FJobs[i]);
      if Handle <> '' then Match := J.FHandle = Handle
      else Match := (Session <> '') and (J.FDrainKey = Session);
      if not Match then Continue;
      J.FStateLock.Enter;
      try
        Fg := J.FForeground;
        St := J.FState;
        Sent := J.FDetached;
      finally
        J.FStateLock.Leave;
      end;
      if not Fg then
      begin
        { Named, or one of this chat's the operator has sent already and
          that is still at work: a second press is told so. A job that was
          started in the background is not what a chat's press is about. }
        if St <> bjRunning then
        begin
          if Handle <> '' then
            Note(bdoNotRunning, 'Job ' + J.FHandle + ' has already finished.');
        end
        else if Handle <> '' then
          Note(bdoNotForeground, 'Job ' + J.FHandle + ' is already in the background.')
        else if Sent then
          Note(bdoNotForeground, 'It is already in the background (' + J.FHandle + ').');
        Continue;
      end;
      if St <> bjRunning then
      begin
        { Named: say so. Swept up by its chat: a finished `spawn` kept
          for follow-ups is not something that was asked about. }
        if Handle <> '' then
          Note(bdoNotRunning, 'Job ' + J.FHandle + ' has already finished.');
        Continue;
      end;
      { It takes a background slot from now on. }
      if SlotsInUse >= MaxJobs then
      begin
        Note(bdoAtCap, Format('The background is full: %d job(s) running, and %d is ' +
                              'the limit. Wait for one to finish, or stop one.',
                              [SlotsInUse, MaxJobs]));
        Continue;
      end;
      J.FStateLock.Enter;
      try
        J.FForeground := False;
        J.FDetached := True;
        (* An execute_code script: its turn moves on. Its `tool` calls go
           on, answering to this job from now on (TExecuteCodeRun) -- for
           the conversation's own script. A subagent's script reaches the
           subagent's own tool set, which is freed when the subagent ends,
           so its calls are refused instead. *)
        if J.FExecRun <> nil then
          J.FToolsOn := J.FExecRun.SentToBackground(J.FHandle, J.ToolsStopped,
            J.NoteToolCall, J.FExecRun.ToolRegistry = FCtx.ParentRegistry);
      finally
        J.FStateLock.Leave;
      end;
      SetLength(Handles, Length(Handles) + 1);
      Handles[High(Handles)] := J.FHandle;
      J.PublishWaiting(False);
      LogInfo('background jobs: handle=%s sent to the background by the operator', [J.FHandle]);
    end;
    { Nothing of that chat is waited on, but a call that will be is on its
      way: it goes the moment it has started (EndStart). }
    if (Handle = '') and (Session <> '') and (Length(Handles) = 0) and
       (Outcome = bdoNotFound) and (FStarting.IndexOf(Session) >= 0) then
    begin
      if FSendWhenStarted.IndexOf(Session) < 0 then FSendWhenStarted.Add(Session);
      Outcome := bdoPending;
      Msg := 'It is still starting; it goes to the background as soon as it has started.';
    end;
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.HandleShellExec(
  const ArgsJSON: string; out ErrMsg: string): string;
begin
  SetShellRunHook(RunShellForeground);
  try
    Result := Tool_Shell(ArgsJSON, ErrMsg);
  finally
    SetShellRunHook(nil);
  end;
end;

(* One shell_exec command as a job its call waits on. It is on the
   Background list while it runs ("foreground", "can_detach"), and:

     - it finishes: the call gets its exit code and output, exactly what
       the shell backend would have given, and the job is forgotten;
     - the operator sends it to the background: the call returns at once
       with a line saying so, the turn carries on, and the command is an
       ordinary background shell job from then on -- its output arrives in
       a [background shell results] block when it ends;
     - the turn is stopped: the command is killed with it.

   On every shell backend. Off the local one there is no process of ours
   to kill: see RunCommandForeground. *)
function TBackgroundSpawnCoordinator.RunShellForeground(const Cmd, WorkDir: string;
  out ExitCode: Integer; out Output: string): TShellRunOutcome;
begin
  Result := RunCommandForeground(Cmd, WorkDir, nil, ExitCode, Output);
end;

function TBackgroundSpawnCoordinator.HandleExecuteCode(
  const ArgsJSON: string; out ErrMsg: string): string;
begin
  ErrMsg := '';
  if not Assigned(FExecCodeInner) then
  begin
    ErrMsg := 'execute_code is not available';
    Exit('');
  end;
  SetExecuteCodeRunHook(RunExecCodeForeground);
  try
    Result := FExecCodeInner(ArgsJSON, ErrMsg);
  finally
    SetExecuteCodeRunHook(nil);
  end;
end;

(* One execute_code script as a job its call waits on -- the same job, the
   same Background list entry and the same three endings as a shell_exec
   command (RunCommandForeground), on every shell backend. *)
function TBackgroundSpawnCoordinator.RunExecCodeForeground(const Cmd, WorkDir: string;
  Run: TExecuteCodeRun; out ExitCode: Integer; out Output: string): TShellRunOutcome;
begin
  Result := RunCommandForeground(Cmd, WorkDir, Run, ExitCode, Output);
end;

function ExecuteCodeJobLabel(const Lang, Code: string): string;
var
  C: string;
begin
  C := Trim(Code);
  if Length(C) > ExecuteCodeLabelChars then
    C := Copy(C, 1, ExecuteCodeLabelChars) + '...';
  Result := 'execute_code (' + Lang + '): ' + C;
end;

function ExecuteCodeHandOffText(const Handle, SoFar: string; ToolsOn: Boolean): string;
var
  Shown, Tools: string;
begin
  if ToolsOn then
    Tools := 'Its `tool` calls keep working there, under this chat''s rules as they ' +
             'are at each call (one that needs the user''s say-so is put to them, and ' +
             'refused if nobody answers).'
  else
    Tools := 'Its `tool` calls are refused from now on.';
  if SoFar = '' then Shown := '(nothing yet)' else Shown := SoFar;
  Result := Format('execute_code is still running in the background as job %s -- ' +
                   'the operator sent it there. Its output so far:' + sLineBreak +
                   '%s' + sLineBreak +
                   'Its full output (exit code first) will be delivered to you ' +
                   'automatically when it finishes (a [background shell results] ' +
                   'block). Carry on with the rest of the task without it -- do not ' +
                   'run it again. spawn_status("%s") checks on it, spawn_wait("%s") ' +
                   'waits for it, spawn_cancel("%s") stops it. %s',
                   [Handle, Shown, Handle, Handle, Handle, Tools]);
end;

(* What an execute_code script sent to the background has printed so far:
   the tail of its live output, cut to the last MaxChars characters. *)
function LiveOutputSoFar(Job: TBgJob; MaxChars: Integer): string;
var
  B: TBytes;
begin
  Job.FStateLock.Enter;
  try
    B := Copy(Job.FLiveOut, 0, Length(Job.FLiveOut));
  finally
    Job.FStateLock.Leave;
  end;
  if Length(B) = 0 then Exit('');
  Result := DecodeShellOutputBytes(B, Length(B));
  if Length(Result) > MaxChars then
    Result := '...' + Copy(Result, Length(Result) - MaxChars + 1, MaxChars);
end;

function TBackgroundSpawnCoordinator.RunCommandForeground(const Cmd, WorkDir: string;
  Run: TExecuteCodeRun; out ExitCode: Integer; out Output: string): TShellRunOutcome;
var
  Backend: IShellBackend;
  Job: TBgJob;
  St: TBgJobState;
  Fg, Local, ToolsOn: Boolean;
  Handle, Res, Err, Dummy, Key: string;
  P: Integer;
  Hs: TStringArray;
  DetOutcome: TBgDetachOutcome;
begin
  Result := sroDeclined;
  ExitCode := -1;
  Output := '';
  (* Any backend. A command in a container used to be declined here and run
     the usual way, outside the jobs: the chat still showed "Send to
     background" on its line, and the gateway, finding no job, answered that
     no subagent was running. It is a job now on every backend. What
     differs off the local one (FLocalShell False) is that there is no
     process of ours to kill: the job runs the backend's own Exec, its
     output arrives when it ends rather than as it is printed, and stopping
     it only stops waiting for it. *)
  Backend := GetActiveShellBackend;
  Local := (Backend = nil) or SameText(Backend.Name, 'local');
  Key := CallerChat;
  BeginStart(Key);
  if GFgStartGate <> nil then GFgStartGate.WaitFor(10000);

  FLock.Enter;
  try
    Job := TBgJob.Create(True);
    Job.FStateLock := TCriticalSection.Create;
    Job.FKind      := bjkShell;
    Job.FHandle    := NewHandle('sh-');
    Job.FAgentName := 'shell';
    Job.FCommand   := Cmd;
    if Run <> nil then
    begin
      { a viewer reads the script; the job spawns the command that runs it }
      Job.FAgentName := 'execute_code';
      Job.FCommand   := ExecuteCodeJobLabel(Run.Lang, Run.Code);
      Job.FSpawnCmd  := Cmd;
      Job.FExecRun   := Run;
    end;
    Job.FWorkDir   := WorkDir;
    Job.FLocalShell := Local;
    { on this thread: shell_exec's own timeout_sec is a thread-scoped override }
    Job.FTimeoutMs := ToolShellTimeoutMs;
    Job.FState     := bjRunning;
    Job.FStartedAt := Now;
    Job.FForeground := True;
    Job.FCheckpointHandle := CurrentCheckpointHandle;
    Job.FDrainKey := CurrentDispatchDrainKey;
    if Job.FDrainKey = '' then Job.FDrainKey := FKey;
    Job.FShellSessionId := GetCurrentSessionId;
    Job.FChildReg := nil;
    Job.FCfg := nil;
    { held by this call outside the lock: pinned, so a prune cannot free it }
    Inc(Job.FPins);
    FJobs.Add(Job);
    PruneHistory;
    Handle := Job.FHandle;
    { Told before the thread starts, so its end can only be told after. }
    Job.FWasForeground := True;
    Job.PublishWaiting(True);
    Job.Start;
  finally
    FLock.Leave;
  end;
  { "Send to background" asked for while this was starting: sent now. }
  if EndStart(Key) then
  begin
    Hs := nil;
    DetOutcome := bdoNotFound;
    DetachJobs('', Handle, Hs, DetOutcome, Dummy);
  end;

  repeat
    Job.FStateLock.Enter;
    try
      St  := Job.FState;
      Fg  := Job.FForeground;
      Res := Job.FResultText;
      Err := Job.FErrMsg;
      ExitCode := Job.FExitCode;
      { Finished while waited on: delivered here, never by the drain. }
      if Fg and (St <> bjRunning) then Job.FCollected := True;
    finally
      Job.FStateLock.Leave;
    end;
    if not Fg then
    begin
      { Sent to the background: an ordinary job now, on the list. The
        output so far is copied while the job is still pinned: once the
        pin goes, a prune (it may finish at any moment) can free it, so
        Job is not touched after the Dec. }
      ToolsOn := False;
      if Run <> nil then
      begin
        Res := LiveOutputSoFar(Job, ExecuteCodeSoFarChars);
        Job.FStateLock.Enter;
        try ToolsOn := Job.FToolsOn; finally Job.FStateLock.Leave; end;
      end;
      FLock.Enter;
      try
        Dec(Job.FPins);
      finally
        FLock.Leave;
      end;
      if Run <> nil then
      begin
        Output := ExecuteCodeHandOffText(Handle, Res, ToolsOn);
        LogInfo('execute_code: handle=%s sent to the background', [Handle]);
        Exit(sroHandedOff);
      end;
      Output := Format('The operator sent this command to the background as job %s. ' +
                       'It is still running; its output (exit code first) will be ' +
                       'delivered to you automatically when it finishes (a ' +
                       '[background shell results] block). Carry on with the rest ' +
                       'of the task without it -- do not run it again -- or call ' +
                       'spawn_wait("%s") if you cannot go on without its result. ' +
                       'spawn_cancel("%s") kills it.', [Handle, Handle, Handle]);
      LogInfo('shell exec: handle=%s sent to the background', [Handle]);
      Exit(sroHandedOff);
    end;
    if St <> bjRunning then Break;
    if CurrentDispatchCancelled then
    begin
      { The turn was stopped: the command goes with it. }
      CancelJob(Handle, Dummy);
      ReleaseForeground(Job);
      ExitCode := 130;
      if Local then
        Output := 'stopped with the turn: the command was killed'
      else
        Output := 'stopped with the turn: its result is discarded (the command ' +
                  'runs in the shell backend and is not killed from here)';
      Exit(sroRan);
    end;
    Sleep(25);
  until False;

  ReleaseForeground(Job);
  case St of
    bjDone:
      begin
        { the job keeps "exit=N" on line 1; shell_exec writes its own }
        P := Pos(#10, Res);
        if P > 0 then Output := Copy(Res, P + 1, MaxInt) else Output := '';
      end;
    bjFailed:
      begin
        ExitCode := -1;
        Output := Err;
      end;
  else
    begin
      { stopped from the Background view while its call waited }
      ExitCode := 130;
      P := Pos(#10, Res);
      if P > 0 then Output := Copy(Res, P + 1, MaxInt) else Output := '';
      if Local then
        Output := Output + ' (stopped from the Background view)'
      else
        Output := Output + ' (stopped from the Background view: its result is ' +
                  'discarded; the command runs in the shell backend and is not ' +
                  'killed from here)';
    end;
  end;
  Result := sroRan;
end;

function TBackgroundSpawnCoordinator.HandleShellBackground(
  const ArgsJSON: string; out ErrMsg: string): string;
var
  Cmd, Reason, ReqDir, WorkDir: string;
  TimeoutSec: Integer;
  Job: TBgJob;
  Backend: IShellBackend;
begin
  Result := '';
  ErrMsg := '';
  Cmd := ParseArgStr(ArgsJSON, 'command');
  if Cmd = '' then begin ErrMsg := 'shell_background: command required'; Exit; end;
  { a chmod's relative paths are read against the cwd it will run in }
  ReqDir := Trim(ParseArgStr(ArgsJSON, 'cwd'));
  if ReqDir <> '' then SetShellCheckDir(ResolveWorkspacePath(ReqDir));
  try
    if not ShellAllowed(Cmd, Reason) then begin ErrMsg := Reason; Exit; end;
  finally
    SetShellCheckDir('');
  end;

  { Same cwd rules as shell_exec: the workspace by default; an explicit cwd
    must exist and, under restriction, sit inside the workspace. }
  WorkDir := CurrentWorkspace;
  ReqDir := Trim(ParseArgStr(ArgsJSON, 'cwd'));
  if ReqDir <> '' then
  begin
    ReqDir := ResolveWorkspacePath(ReqDir);
    if not DirectoryExists(ReqDir) then
    begin
      ErrMsg := 'shell_background: cwd does not exist: ' + ReqDir;
      Exit;
    end;
    if RestrictionActive and (not PathInsideDirectory(ReqDir, CurrentWorkspace)) then
    begin
      ErrMsg := 'shell_background: cwd outside the workspace while restrict_to_workspace is on: ' + ReqDir;
      Exit;
    end;
    WorkDir := ReqDir;
  end;
  if (WorkDir <> '') and (not DirectoryExists(WorkDir)) then WorkDir := '';
  TimeoutSec := ParseArgInt(ArgsJSON, 'timeout_sec', 0);
  Backend := GetActiveShellBackend;

  FLock.Enter;
  try
    if SlotsInUse >= MaxJobs then
    begin
      ErrMsg := Format('shell_background: %d job(s) already running (cap %d) -- ' +
                       'spawn_wait or spawn_cancel one first', [SlotsInUse, MaxJobs]);
      Exit;
    end;
    Job := TBgJob.Create(True);
    Job.FStateLock := TCriticalSection.Create;
    Job.FKind      := bjkShell;
    Job.FHandle    := NewHandle('sh-');
    Job.FAgentName := 'shell';
    Job.FCommand   := Cmd;
    Job.FWorkDir   := WorkDir;
    Job.FLocalShell := (Backend = nil) or SameText(Backend.Name, 'local');
    if TimeoutSec > 0 then Job.FTimeoutMs := TimeoutSec * 1000
    else Job.FTimeoutMs := EffectiveShellTimeoutMs;
    Job.FState     := bjRunning;
    Job.FStartedAt := Now;
    Job.FCheckpointHandle := CurrentCheckpointHandle;
    Job.FDrainKey := CurrentDispatchDrainKey;
    if Job.FDrainKey = '' then Job.FDrainKey := FKey;
    Job.FShellSessionId := GetCurrentSessionId;
    Job.FChildReg := nil;
    Job.FCfg := nil;
    FJobs.Add(Job);
    PruneHistory;
    LogInfo('shell bg: handle=%s cwd=%s timeout=%dms cmd=%s',
            [Job.FHandle, WorkDir, Job.FTimeoutMs, Copy(Cmd, 1, 120)]);
    Job.Start;
    Result := Format('started background shell -- handle=%s. Its output (exit code first) ' +
                     'is delivered to you automatically when it finishes, as a ' +
                     '[background shell results] block; spawn_status("%s"), ' +
                     'spawn_wait("%s") and spawn_cancel("%s") take this handle too, ' +
                     'and cancel kills the process.',
                     [Job.FHandle, Job.FHandle, Job.FHandle, Job.FHandle]);
  finally
    FLock.Leave;
  end;
end;

function StateLabel(S: TBgJobState): string;
begin
  case S of
    bjRunning:   Result := 'running';
    bjDone:      Result := 'done';
    bjFailed:    Result := 'failed';
    bjCancelled: Result := 'cancelled';
  else           Result := 'unknown';
  end;
end;

function TBackgroundSpawnCoordinator.HandleStatus(
  const ArgsJSON: string; out ErrMsg: string): string;
var
  Handle: string;
  Job: TBgJob;
  ElapsedSec: Int64;
begin
  Result := '';
  ErrMsg := '';
  Handle := ParseArgStr(ArgsJSON, 'handle');
  if Handle = '' then begin ErrMsg := 'spawn_status: handle required'; Exit; end;

  FLock.Enter;
  try
    Job := FindOrRestore(Handle, CallerChat);
    if Job = nil then
    begin
      ErrMsg := 'spawn_status: no job with handle ' + Handle;
      Exit;
    end;
    Job.FStateLock.Enter;
    try
      if Job.FState = bjRunning then
        ElapsedSec := SecondsBetween(Now, Job.FStartedAt)
      else
        ElapsedSec := SecondsBetween(Job.FFinishedAt, Job.FStartedAt);
      if Job.FKind = bjkShell then
        Result := Format('handle=%s shell state=%s elapsed=%ds command=%s',
                         [Job.FHandle, StateLabel(Job.FState), ElapsedSec,
                          Copy(Job.FCommand, 1, 120)])
      else
      begin
        Result := Format('handle=%s agent=%s state=%s elapsed=%ds mode=%s run=%d',
                         [Job.FHandle, Job.FAgentName,
                          StateLabel(Job.FState), ElapsedSec, ModeName(Job.FMode), Job.FRun]);
        if Job.FPersona <> '' then
          Result := Result + ' persona=' + Job.FPersona;
        if Length(Job.FNotes) > 0 then
          Result := Result + Format(' queued_messages=%d', [Length(Job.FNotes)]);
        if Job.FRestored then
          Result := Result + ' restored_from_disk=yes';
        if Job.FContinuedFrom <> '' then
          Result := Result + ' continues=' + Job.FContinuedFrom;
        if Job.FContinuedBy <> '' then
          Result := Result + ' continued_by=' + Job.FContinuedBy;
        if Job.FFinishedAt <> 0 then
          Result := Result + Format(' tokens_in=%d tokens_out=%d',
                                    [Job.FRunTokensIn, Job.FRunTokensOut]);
      end;
      if Job.FState = bjDone then
        Result := Result + sLineBreak +
                  'result preview: ' + Copy(Job.FResultText, 1, 400) +
                  sLineBreak + '(spawn_wait for the full result)';
      if Job.FState = bjFailed then
        Result := Result + sLineBreak + 'error: ' + Job.FErrMsg;
    finally
      Job.FStateLock.Leave;
    end;
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.HandleWait(
  const ArgsJSON: string; out ErrMsg: string): string;
const
  DefaultTimeout = 30;
  MaxTimeout     = 120;
var
  Handle: string;
  TimeoutSec: Integer;
  Job: TBgJob;
  Deadline: TDateTime;
  St: TBgJobState;
begin
  Result := '';
  ErrMsg := '';
  Handle := ParseArgStr(ArgsJSON, 'handle');
  if Handle = '' then begin ErrMsg := 'spawn_wait: handle required'; Exit; end;
  TimeoutSec := ParseArgInt(ArgsJSON, 'timeout_sec', DefaultTimeout);
  if TimeoutSec < 1 then TimeoutSec := 1;
  if TimeoutSec > MaxTimeout then TimeoutSec := MaxTimeout;

  { Pinned while this polls outside the lock: a job that finishes meanwhile
    must not be pruned and freed under us by another spawn. }
  FLock.Enter;
  try
    Job := FindOrRestore(Handle, CallerChat);
    if Job <> nil then Inc(Job.FPins);
  finally
    FLock.Leave;
  end;
  if Job = nil then
  begin
    ErrMsg := 'spawn_wait: no job with handle ' + Handle;
    Exit;
  end;

  try
    Deadline := IncSecond(Now, TimeoutSec);
    repeat
      Job.FStateLock.Enter;
      try
        St := Job.FState;
        if St <> bjRunning then
        begin
          case St of
            bjDone:
              begin
                Job.FCollected := True;  { full result delivered here;
                                           don't re-deliver via drain }
                Result := Job.FResultText;
              end;
            bjFailed:    ErrMsg := 'spawn_wait: job failed: ' + Job.FErrMsg;
            bjCancelled: ErrMsg := 'spawn_wait: job was cancelled';
          end;
          Exit;
        end;
      finally
        Job.FStateLock.Leave;
      end;
      Sleep(150);
    until Now >= Deadline;

    Result := Format('(still running after %ds -- handle=%s; its result will ' +
                     'be delivered automatically when ready, or spawn_wait again)',
                     [TimeoutSec, Handle]);
  finally
    FLock.Enter;
    try
      Dec(Job.FPins);
    finally
      FLock.Leave;
    end;
  end;
end;

function TBackgroundSpawnCoordinator.HandleCancel(
  const ArgsJSON: string; out ErrMsg: string): string;
var
  Handle: string;
  Outcome: TBgCancelOutcome;
begin
  Result := '';
  ErrMsg := '';
  Handle := ParseArgStr(ArgsJSON, 'handle');
  if Handle = '' then begin ErrMsg := 'spawn_cancel: handle required'; Exit; end;
  { Only the caller's own job; one that exists only on disk has nothing
    running to cancel. CancelJob takes the same (re-entrant) lock. }
  FLock.Enter;
  try
    if FindOwned(Handle, CallerChat) = nil then
      Outcome := bcoNotFound
    else
      Outcome := CancelJob(Handle, Result);
  finally
    FLock.Leave;
  end;
  if Outcome = bcoNotFound then
  begin
    Result := '';
    ErrMsg := 'spawn_cancel: no job with handle ' + Handle;
  end;
end;

function TBackgroundSpawnCoordinator.CancelJob(const Handle: string;
                                               out Msg: string): TBgCancelOutcome;
var
  Job: TBgJob;
begin
  Msg := '';
  FLock.Enter;
  try
    Job := FindJob(Handle);
    if Job = nil then Exit(bcoNotFound);
    Job.FStateLock.Enter;
    try
      if Job.FState = bjRunning then
      begin
        Job.FState := bjCancelled;
        { stopped: nothing to send to the background any more (a command in
          a shell backend may run on for a long time before its thread says so) }
        Job.PublishWaiting(False);
        { an execute_code script: no tool call is made for it from now on,
          whether or not its process can be killed from here }
        if Job.FExecRun <> nil then Job.FExecRun.JobStopped;
        if (Job.FKind = bjkShell) and Job.FLocalShell then
        begin
          { A shell job on the local backend has a process to kill. The
            job's own thread does the killing: its run loop polls the
            state every few tens of milliseconds and calls Terminate on
            the process it owns. Not from here -- TProcess is not
            thread-safe, and a Terminate racing the owner's Running /
            ReadAvailable is a double reap. A job whose thread has not
            spawned yet sees the state first and never starts. }
          if Job.FProc <> nil then
            Msg := 'job ' + Handle + ' killed'
          else
            Msg := 'job ' + Handle + ' cancelled before its command started';
          Result := bcoKilled;
        end
        else if Job.FKind = bjkShell then
        begin
          { A shell job on a non-local backend: nothing to kill from here;
            the cancelled marker makes the job discard its result. }
          Msg := 'job ' + Handle + ' marked cancelled; its result will be ' +
                 'discarded (the command runs in the shell backend and ' +
                 'is not killed from here)';
          Result := bcoAdvisory;
        end
        else
        begin
          { A subagent: its loop checks at each step boundary (ShouldCancel)
            and stops there, so a model call already on the wire finishes
            first; the cancelled marker makes Execute discard the result. }
          Msg := 'job ' + Handle + ' marked cancelled; it stops at its next ' +
                 'step (a model call already in flight finishes first) and ' +
                 'its result will be discarded';
          Result := bcoAdvisory;
        end;
      end
      else
      begin
        Msg := 'job ' + Handle + ' already ' + StateLabel(Job.FState);
        Result := bcoAlreadyFinished;
      end;
    finally
      Job.FStateLock.Leave;
    end;
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.DrainFinishedBlock(MaxChars: Integer;
                                                        const Key: string): string;
var
  i: Integer;
  Job: TBgJob;
  Block, ShellBlock, Entry, Preview, Who: string;
begin
  Result := '';
  if MaxChars <= 0 then MaxChars := 8192;
  Block := '';
  ShellBlock := '';
  FLock.Enter;
  try
    for i := 0 to FJobs.Count - 1 do
    begin
      Job := TBgJob(FJobs[i]);
      Job.FStateLock.Enter;
      try
        if Job.FCollected or (Job.FState = bjRunning) or
           (Job.FState = bjCancelled) or Job.FForeground then
          Continue;   { a foreground job's result is its call's }
        if (Key <> '') and (Job.FDrainKey <> Key) then
          Continue;   { another session's job; its own turn will collect it }
        { Its chat deleted by another process, and this a later chat of
          the same id: the result is not that chat's. }
        Job.NoticeRecord;
        if Job.FOrphan then Continue;
        if Job.FKind = bjkShell then
          Who := 'shell "' + Copy(Job.FCommand, 1, 80) + '"'
        else
          Who := 'agent "' + SubagentDisplayName(Job.FAgentName, Job.FPersona) + '"';
        { A follow-up the operator sent from the Background view: the model
          did not start it, so say what it continues. }
        if Job.FContinuedFrom <> '' then
          Who := Who + ', follow-up to ' + Job.FContinuedFrom + ': "' +
                 Utf8SafeTruncate(Job.FPrompt, 200) + '"';
        if Job.FState = bjDone then
        begin
          Preview := Job.FResultText;
          if Length(Preview) > DrainPreviewChars then
            Preview := Copy(Preview, 1, DrainPreviewChars) +
                       Format('... (truncated -- spawn_wait("%s") for the full %d chars)',
                              [Job.FHandle, Length(Job.FResultText)]);
          Entry := Format('- %s (%s) completed:%s%s',
                          [Job.FHandle, Who, sLineBreak, Preview]);
        end
        else  { bjFailed }
          Entry := Format('- %s (%s) FAILED: %s',
                          [Job.FHandle, Who, Job.FErrMsg]);
        if Length(Block) + Length(ShellBlock) + Length(Entry) > MaxChars then Break;
        Job.FCollected := True;
        if Job.FKind = bjkShell then
        begin
          if ShellBlock <> '' then ShellBlock := ShellBlock + sLineBreak;
          ShellBlock := ShellBlock + Entry;
        end
        else
        begin
          if Block <> '' then Block := Block + sLineBreak;
          Block := Block + Entry;
        end;
      finally
        Job.FStateLock.Leave;
      end;
    end;
  finally
    FLock.Leave;
  end;
  if Block <> '' then
    Result := '[background subagent results]' + sLineBreak + Block;
  if ShellBlock <> '' then
  begin
    if Result <> '' then Result := Result + sLineBreak;
    Result := Result + '[background shell results]' + sLineBreak + ShellBlock;
  end;
end;

{ --------------------------- viewers ----------------------------- }

function OutputTail(const S: string; MaxLen: Integer; out Cut: Boolean): string;
{ The last MaxLen characters of S, starting on a character boundary. }
var
  P: Integer;
begin
  Cut := Length(S) > MaxLen;
  if not Cut then Exit(S);
  P := Length(S) - MaxLen + 1;
  {$IFDEF FPC}
  while (P <= Length(S)) and ((Byte(S[P]) and $C0) = $80) do Inc(P);
  {$ELSE}
  if (Ord(S[P]) >= $DC00) and (Ord(S[P]) <= $DFFF) then Inc(P);
  {$ENDIF}
  Result := Copy(S, P, MaxLen);
end;

procedure TBackgroundSpawnCoordinator.FillInfo(J: TBgJob; WithDetail: Boolean;
                                               out Info: TBgJobInfo);
var
  Raw: string;
  B: TBytes;
  i, NL: Integer;
begin
  Info := Default(TBgJobInfo);
  J.FStateLock.Enter;
  try
    Info.Handle    := J.FHandle;
    if J.FKind = bjkShell then Info.Kind := 'shell' else Info.Kind := 'subagent';
    Info.AgentName := J.FAgentName;
    Info.Command   := J.FCommand;
    Info.Prompt    := J.FPrompt;
    Info.State     := StateLabel(J.FState);
    Info.Session   := J.FDrainKey;
    Info.StartedAt := J.FStartedAt;
    Info.FinishedAt := J.FFinishedAt;   { 0 until the thread is done }
    Info.Stopping  := (J.FState = bjCancelled) and (J.FFinishedAt = 0);
    if J.FFinishedAt = 0 then
      Info.ElapsedSec := SecondsBetween(Now, J.FStartedAt)
    else
      Info.ElapsedSec := SecondsBetween(J.FFinishedAt, J.FStartedAt);
    Info.ResultText := J.FResultText;
    Info.ErrMsg     := J.FErrMsg;
    Info.ExitCode   := -1;
    if (J.FKind = bjkShell) and (J.FFinishedAt <> 0) then Info.ExitCode := J.FExitCode;
    Info.Collected  := J.FCollected;
    Info.Killable   := (J.FKind = bjkShell) and J.FLocalShell and (J.FState = bjRunning);
    Info.Worktree   := J.FWorktree;
    Info.ContinuedFrom := J.FContinuedFrom;
    Info.ContinuedBy   := J.FContinuedBy;
    { A `spawn` that finished while its turn waited is kept, and is an
      ordinary finished job to a viewer. }
    Info.Foreground    := J.FForeground and (J.FFinishedAt = 0);
    Info.Detached      := J.FDetached;
    Info.ToolsOn       := J.FToolsOn and (J.FState = bjRunning);
    Info.ToolCallCount := J.FToolCallCount;
    if J.FToolCalls <> nil then Info.ToolCalls := J.FToolCalls.Text;
    if J.FKind = bjkSubagent then
    begin
      Info.Mode := ModeName(J.FMode);
      Info.Persona := J.FPersona;
      Info.Run  := J.FRun;
      Info.TokensIn  := J.FRunTokensIn;
      Info.TokensOut := J.FRunTokensOut;
    end;
    if not WithDetail then Exit;
    if J.FKind = bjkSubagent then
    begin
      { A copy: FMessages goes on changing on the job's thread. }
      Info.Messages := Copy(J.FMessages, 0, Length(J.FMessages));
      Info.Trimmed  := J.FTrimmed;
    end
    else if J.FFinishedAt = 0 then
    begin
      B := Copy(J.FLiveOut, 0, Length(J.FLiveOut));
      { The tail may start inside a character; begin at the next one, or
        the decoder takes the whole tail for a legacy codepage. }
      i := 0;
      while (i < Length(B)) and (i < 3) and ((B[i] and $C0) = $80) do Inc(i);
      if i > 0 then B := Copy(B, i, Length(B) - i);
      if Length(B) > 0 then Info.Output := DecodeShellOutputBytes(B, Length(B));
      Info.OutputTruncated := Length(J.FLiveOut) >= BgOutputViewChars;
    end
    else
    begin
      { The result is "exit=N" then the output; the code is ExitCode. }
      Raw := J.FResultText;
      if Raw = '' then Raw := J.FErrMsg
      else
      begin
        NL := Pos(#10, Raw);
        if (NL > 0) and (Copy(Raw, 1, 5) = 'exit=') then Raw := Copy(Raw, NL + 1, MaxInt);
      end;
      Info.Output := OutputTail(Raw, BgOutputViewChars, Info.OutputTruncated);
    end;
  finally
    J.FStateLock.Leave;
  end;
end;

procedure TBackgroundSpawnCoordinator.AppendInfos(var Arr: TBgJobInfoArray);
var
  i, N: Integer;
begin
  FLock.Enter;
  try
    N := Length(Arr);
    SetLength(Arr, N + FJobs.Count);
    for i := 0 to FJobs.Count - 1 do
      FillInfo(TBgJob(FJobs[i]), False, Arr[N + i]);
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.GetInfo(const Handle: string;
                                             out Info: TBgJobInfo): Boolean;
var
  J: TBgJob;
begin
  FLock.Enter;
  try
    J := FindJob(Handle);
    Result := J <> nil;
    if Result then FillInfo(J, True, Info)
    else Info := Default(TBgJobInfo);
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.ContinueJob(const Handle, Text: string;
  out NewJobHandle, Msg: string): TBgContinueOutcome;
var
  Job: TBgJob;
  How: TBgContinueHow;
begin
  { The Background view's message box: exactly the job named, in the
    background, in the mode its conversation has. }
  How := Default(TBgContinueHow);
  Result := ContinueJobHow(Handle, Text, How, Job, Msg);
  { Read under the lock ContinueJobHow has left: only the handle, which
    it copied for us before the job could be pruned. }
  NewJobHandle := '';
  if Result = bmoStarted then NewJobHandle := Msg;
  if Result = bmoStarted then Msg := '';
end;

function TBackgroundSpawnCoordinator.ContinueJobHow(const Handle, Text: string;
  var How: TBgContinueHow; out Job: TBgJob; out Msg: string): TBgContinueOutcome;
(* A follow-up to a finished subagent: a new job whose history is the old
   job's transcript, whose prompt is Text, and which runs as the old one
   did -- same agent, model, mode, workspace or worktree, shell session,
   checkpoint session and chat (so a background one's result is delivered
   to that chat's next turn, like any job of it). The old job's final
   system prompt is used when it has one: a compaction summary lives
   there. Its step limit is its own: each run counts from zero.

   The transcript is the bounded copy (BoundTranscript): what was cut for
   the view is cut for the follow-up too.

   On bmoStarted, Msg is the new job's handle (the job itself may only be
   used by a foreground caller, who holds a pin on it).

   Everything read off "the job" -- agent, mode, worktree, shell session,
   chat, config, transcript, and whether its caller waited -- is read off
   the run that is continued, which with FollowChain is the latest of the
   conversation, never the one the handle happens to name. That run is
   pinned while the new one is set up: registering the new job prunes the
   history, and the oldest finished job -- which this one may well be --
   is what a prune frees. Nothing is read from it after the pin is let go.

   A failure once the new job exists unregisters and frees it: a job left
   in the list in state running with no thread would hold a slot, and its
   subagent could never be continued again ("still running"). *)
var
  Old, Next, NewJob: TBgJob;
  Spec: TSubagentSpec;
  Box: TLoopCfgBox;
  Hist: TMessageArray;
  SysPrompt, OldHandle, NewHandleStr, AgentName, WorkDir, WtErr: string;
  Busy, Registered: Boolean;
  Hops, Run, N: Integer;
  Mode: TPasClawMode;
begin
  Job := nil;
  How.Foreground := How.Wait = bwForeground;
  How.Note := '';
  Msg := '';
  if Trim(Text) = '' then
  begin
    Msg := 'the message is empty';
    Exit(bmoEmptyText);
  end;
  FLock.Enter;
  try
    { For a chat's own call, what this process no longer holds is looked
      for on disk; the Background view works on what is in memory. }
    if How.OnlyChat <> '' then Old := FindOrRestore(Handle, How.OnlyChat)
    else Old := FindJob(Handle);
    if Old = nil then
    begin
      Msg := 'no job with handle ' + Handle;
      Exit(bmoNotFound);
    end;
    if Old.FKind <> bjkSubagent then
    begin
      Msg := 'job ' + Handle + ' is a shell command, not a subagent: there is ' +
             'no conversation to continue';
      Exit(bmoNotSubagent);
    end;
    { The latest run of the conversation: a handle names the subagent,
      and its newest transcript is the one that holds everything. A link
      to a run the history has dropped ends the walk where it stands. }
    if How.FollowChain then
    begin
      Hops := 0;
      while (Old.FContinuedBy <> '') and (Hops < BackgroundHistoryMax + 1) do
      begin
        Next := FindJob(Old.FContinuedBy);
        if Next = nil then Break;
        Old := Next;
        Inc(Hops);
      end;
    end;
    { Another chat's subagent: unknown, as far as this caller may know.
      Asked of the run that is continued, like everything below. }
    Old.NoticeRecord;
    if (How.OnlyChat <> '') and (Old.FOrphan or (Old.FDrainKey <> How.OnlyChat)) then
    begin
      Msg := 'no job with handle ' + Handle;
      Exit(bmoNotFound);
    end;
    if How.Wait = bwAsLatest then How.Foreground := Old.FForeground;
    OldHandle := Old.FHandle;
    Inc(Old.FPins);
   try
    Old.FStateLock.Enter;
    try
      { Still running, or cancelled but still finishing a model call: its
        transcript is not final yet. }
      Busy := Old.FFinishedAt = 0;
      Hist := Copy(Old.FMessages, 0, Length(Old.FMessages));
      SysPrompt := Old.FFinalSystemPrompt;
      (* Still at work, and the caller would rather be heard than refused:
         the message waits on the job for its next step. Decided and
         queued under the one lock the job's ending takes, so a message is
         either taken by a step or counted as never seen -- not lost
         between the two.

         Not from a read-only turn to a subagent that may act: a follow-up
         from such a turn is forced into plan mode, and a running job's
         mode cannot be lowered, so the message is not sent. And not to a
         job already told to stop. *)
      if Busy and How.QueueIfRunning and (Old.FState = bjRunning) and
         not Old.FEnding then
      begin
        if How.ForcePlan and (Old.FMode <> pmPlan) then
        begin
          Msg := 'this turn is read-only (plan mode, or SPACE before its plan ' +
                 'is written) and subagent ' + OldHandle + ' is running in ' +
                 ModeLabel(Old.FMode) + ' mode, where a message could have it ' +
                 'change things';
          Exit(bmoQueueRefused);
        end;
        N := Length(Old.FNotes);
        SetLength(Old.FNotes, N + 1);
        Old.FNotes[N] := Text;
        Msg := OldHandle;
        LogInfo('subagent %s: message queued for its next step (%d waiting)',
                [OldHandle, N + 1]);
        Exit(bmoQueued);
      end;
    finally
      Old.FStateLock.Leave;
    end;
    if Busy then
    begin
      Msg := 'job ' + OldHandle + ' is still running; message it once it has finished';
      Exit(bmoRunning);
    end;
    How.Note := Old.FRestoreNote;
    (* A conversation back from disk worked in a worktree that is gone:
       make it again from its branch, which holds what was committed, and
       say that what was not is lost. Not in the main checkout instead --
       that is exactly where it was told it would not write. *)
    WorkDir := Old.FWorkDir;
    if Old.FRestored and (Old.FWorktree <> '') and (WorkDir <> '') and
       (not DirectoryExists(WorkDir)) then
    begin
      if How.ForcePlan then
      begin
        Msg := 'its worktree ' + WorkDir + ' is gone, and a read-only turn ' +
               'cannot make it again; send again from a turn that may act';
        Exit(bmoFailed);
      end;
      if not EnsureWorktree(Old.FWorktree, WorkDir, WtErr) then
      begin
        Msg := 'its worktree ' + Old.FWorkDir + ' is gone and could not be ' +
               'made again from branch ' + Old.FWorktree + ': ' + WtErr;
        Exit(bmoFailed);
      end;
      How.Note := How.Note + ' Its worktree was gone and has been made again ' +
                  'from branch ' + Old.FWorktree + ' at ' + WorkDir +
                  ': changes it had not committed are lost.';
      Old.FWorkDir := WorkDir;
      Old.FLoopDir := WorkDir;
      TLoopCfgBox(Old.FCfg).Cfg.Workspace := WorkDir;
    end;
    if not FindSpec(Old.FAgentName, Spec) then
    begin
      Msg := 'no subagent named "' + Old.FAgentName + '" any more';
      Exit(bmoNoSuchAgent);
    end;
    { A waited-on run takes no background slot, like a `spawn`. }
    if (not How.Foreground) and (SlotsInUse >= MaxJobs) then
    begin
      Msg := Format('%d job(s) already running (cap %d); try again when one ' +
                    'has finished', [SlotsInUse, MaxJobs]);
      Exit(bmoAtCap);
    end;

    NewJob := TBgJob.Create(True);   { suspended }
    Registered := False;
   try
    Job := NewJob;
    Job.FStateLock := TCriticalSection.Create;
    Job.FKind      := bjkSubagent;
    Job.FHandle    := NewHandle('bg-');
    Job.FAgentName := Old.FAgentName;
    Job.FPrompt    := Text;
    Job.FState     := bjRunning;
    Job.FStartedAt := Now;
    Job.FForeground := How.Foreground;
    Job.FRun       := Old.FRun + 1;
    Job.FMode      := Old.FBaseMode;
    Job.FBaseMode  := Old.FBaseMode;
    Job.FCheckpointHandle := Old.FCheckpointHandle;
    Job.FDrainKey  := Old.FDrainKey;
    Job.FShellSessionId := Old.FShellSessionId;
    Job.FWorkDir   := Old.FWorkDir;
    Job.FWorktree  := Old.FWorktree;
    Job.FCallerAgent := Old.FCallerAgent;
    Job.FStoreWorkspace := Old.FStoreWorkspace;
    Job.FPersona   := Old.FPersona;
    Job.FModel     := Old.FModel;
    Job.FLoopDir   := Old.FLoopDir;
    Job.FRoot      := Old.FRoot;
    Job.FPersist   := Old.FPersist and not Old.FOrphan;
    Job.FRecordPath := Old.FRecordPath;
    Job.FRecordGone := Old.FRecordGone;
    (* A follow-up the operator sends to a subagent whose chat was deleted
       (the Background view still shows it) is as cut off as what it
       continues: no chat reaches it and its result is delivered to none. *)
    if Old.FOrphan then
    begin
      Job.FOrphan := True;
      Job.FCollected := True;
    end;
    { A run back from disk wrote under a checkpoint session that is gone:
      this one writes under its sender's. }
    if Old.FRestored then Job.FCheckpointHandle := CurrentCheckpointHandle;
    Job.FSeedHistory := Hist;
    Job.FContinuedFrom := OldHandle;
    Job.FChildReg  := BuildFilteredRegistry(FCtx.ParentRegistry, Spec.Tools);
    { The old job's loop settings (model, mode, iterations, fallbacks,
      prompt options, workspace, shell session) on a registry of its own:
      the old job owns its registry and may be pruned while this one runs. }
    Box := TLoopCfgBox.Create;
    Box.Cfg := TLoopCfgBox(Old.FCfg).Cfg;
    Box.Cfg.Registry := Job.FChildReg;
    if (FCtx.Cfg <> nil) and (Length(Job.FChildReg.DeferredNames) > 0) then
      Job.FChildDisc := RegisterMCPDisclosureTools(Job.FChildReg, FCtx.Cfg, False);
    if SysPrompt <> '' then Box.Cfg.Options.SystemPrompt := SysPrompt;
    (* Sent from a read-only turn: this run is plan mode, whatever the
       conversation runs in -- and only this run: the next follow-up from
       a turn that may act goes back to the conversation's own mode. The
       loop's gate is what holds; the prompt's mode section is swapped so
       the model is told the same thing. *)
    if How.ForcePlan and (Job.FMode <> pmPlan) then
    begin
      Job.FMode := pmPlan;
      Job.FModeNote := 'this run was in plan mode (read-only), because the turn ' +
                       'that sent it is read-only';
    end;
    if Box.Cfg.Mode <> Job.FMode then
    begin
      Box.Cfg.Mode := Job.FMode;
      Box.Cfg.Options.SystemPrompt :=
        RetargetModeSection(Box.Cfg.Options.SystemPrompt, Job.FMode);
    end;
    WireJobLoop(Job, Box);
    Job.FCfg := Box;
    { What is said about it afterwards, copied while it is certainly
      there: a background job may finish and be pruned the moment it
      starts. }
    NewHandleStr := Job.FHandle;
    AgentName := Job.FAgentName;
    Run := Job.FRun;
    Mode := Job.FMode;
    Old.FStateLock.Enter;
    try
      Old.FContinuedBy := NewHandleStr;
    finally
      Old.FStateLock.Leave;
    end;
    { The waiter holds it outside the lock, as for a `spawn`. }
    if How.Foreground then Inc(Job.FPins);
    FJobs.Add(Job);
    Registered := True;
    Job.FWasForeground := How.Foreground;
    Job.PublishWaiting(True);
    Job.PersistStart;   { before it can finish; see StartSubagent }
    if Old.FSaveLost or (Old.FPersist and not Job.FPersist) then
    begin
      Old.FPersist := False;
      Job.FSaveLost := True;
      How.Note := Trim(How.Note + ' The saved record of this subagent is gone ' +
                  '(past its retention, or removed), so from here on it is ' +
                  'not saved: it is kept in memory only, and a restart ' +
                  'forgets it.');
    end;
    { Old is pinned, so this cannot free the run being continued: the
      handle the caller just used stays good. }
    PruneHistory;
    Job.Start;
   except
    on E: Exception do
    begin
      if Registered then FJobs.Remove(NewJob);
      Old.FStateLock.Enter;
      try
        if Old.FContinuedBy = NewJob.FHandle then Old.FContinuedBy := '';
      finally
        Old.FStateLock.Leave;
      end;
      NewJob.Free;   { never started: nothing to wait for }
      Job := nil;
      Msg := 'the follow-up could not be started: ' + E.Message;
      Exit(bmoFailed);
    end;
   end;
    Msg := NewHandleStr;
    Result := bmoStarted;
   finally
    Dec(Old.FPins);
   end;
    LogInfo('subagent follow-up: handle=%s continues=%s name=%s run=%d mode=%s history=%d',
            [NewHandleStr, OldHandle, AgentName, Run, ModeName(Mode), Length(Hist)]);
  finally
    FLock.Leave;
  end;
end;

function TBackgroundSpawnCoordinator.HandleSend(const ArgsJSON: string;
  out ErrMsg: string): string;
var
  Handle, Text, BgArg, NewHandle, Msg, Gone: string;
  Job: TBgJob;
  How: TBgContinueHow;
begin
  Result := '';
  ErrMsg := '';
  Handle := Trim(ParseArgStr(ArgsJSON, 'handle'));
  Text   := ParseArgStr(ArgsJSON, 'message');
  if Handle = '' then begin ErrMsg := 'spawn_send: handle required'; Exit; end;
  if Trim(Text) = '' then begin ErrMsg := 'spawn_send: message required'; Exit; end;

  Gone := 'spawn_send: no subagent with handle ' + Handle + ' in this chat. ' +
          'Subagent conversations are saved for as long as the chat that ' +
          'started them, so this one was never this chat''s. ' +
          'spawn_list shows what there is; or start a new one with spawn, and ' +
          'put what it needs to know in the brief.';
  (* Only the chat that started a subagent may continue it. A gateway's
     coordinator holds every chat's jobs, and a follow-up runs with the
     job's own workspace, lane and agent identity: a handle seen from
     another chat must not be a way into those. It reads as unknown. *)
  How := Default(TBgContinueHow);
  How.FollowChain := True;
  How.OnlyChat := CurrentDispatchDrainKey;
  if How.OnlyChat = '' then How.OnlyChat := FKey;
  (* Wait as the run that is continued was waited on -- the latest run of
     the conversation, which ContinueJobHow finds, not the one this handle
     names: after a follow-up sent to the background, the first handle
     still names the subagent, and its first run was waited on. Said
     outright (a boolean, or the word from a model that quotes it), it is
     as said. *)
  How.Wait := bwAsLatest;
  BgArg := LowerCase(Trim(ParseArgStr(ArgsJSON, 'background')));
  if BgArg = '' then
    case ParseArgTriBool(ArgsJSON, 'background') of
      1: BgArg := 'true';
      0: BgArg := 'false';
    end;
  if BgArg = 'true' then How.Wait := bwBackground
  else if BgArg = 'false' then How.Wait := bwForeground;
  { A child never gets more than the turn that starts it -- or restarts it. }
  How.ForcePlan := CurrentDispatchReadOnly;
  { Still running: the message waits for its next step. }
  How.QueueIfRunning := True;

  case ContinueJobHow(Handle, Text, How, Job, Msg) of
    bmoStarted: ;
    bmoQueued:
      begin
        Result := Format('queued for subagent %s, which is still running: it ' +
                         'reads your message at its next step, as a note from ' +
                         'you (no new run, no new handle). If it finishes ' +
                         'before that, its result will say the message was not ' +
                         'delivered.', [Msg]);
        Exit;
      end;
    bmoQueueRefused:
      begin
        ErrMsg := 'spawn_send: ' + Msg + '. Nothing was sent. spawn_wait for ' +
                  'it to finish and send then (that run will be in plan mode), ' +
                  'or spawn_cancel it.';
        Exit;
      end;
    bmoNotFound:
      begin
        ErrMsg := Gone;
        Exit;
      end;
    bmoRunning:
      begin
        ErrMsg := 'spawn_send: that subagent is ending -- it was told to stop ' +
                  'and is finishing its last step, or its run is over and ' +
                  'is being saved (' + Msg + '). Nothing was sent. ' +
                  'spawn_wait for it, then send again.';
        Exit;
      end;
  else
    ErrMsg := 'spawn_send: ' + Msg;
    Exit;
  end;
  NewHandle := Msg;

  if How.Foreground then
  begin
    Result := WaitForeground(Job, 'spawn_send', ErrMsg);
    if (How.Note <> '') and (Result <> '') then
      Result := '(' + How.Note + ')' + sLineBreak + Result;
    Exit;
  end;
  Result := Format('sent to subagent %s -- it runs again as handle=%s, with its ' +
                   'conversation so far. Its report will be delivered to you ' +
                   'automatically when it finishes; spawn_wait("%s") if you need ' +
                   'it now.', [Handle, NewHandle, NewHandle]);
  if How.Note <> '' then Result := Result + ' ' + How.Note;
  if How.ForcePlan then
    Result := Result + ' This run is in plan mode (read-only): the turn sending ' +
              'it is read-only.';
end;

function TBackgroundSpawnCoordinator.HandleList(const ArgsJSON: string;
  out ErrMsg: string): string;
const
  DefaultLimit = 10;
  MaxLimit     = 50;
var
  Query, State, Owner, Caller, Rows: string;
  Limit, Total, i, N: Integer;
  Convs: TSubagentConvArray;
  J: TBgJob;
begin
  ErrMsg := '';
  if ParseArgTriBool(ArgsJSON, 'personas') = 1 then
    Exit('Team members a subagent can start as -- spawn or spawn_background ' +
         'with persona "<team>/<member>":' + sLineBreak + SpawnPersonaRoster);
  Query := ParseArgStr(ArgsJSON, 'query');
  State := LowerCase(Trim(ParseArgStr(ArgsJSON, 'state')));
  Limit := ParseArgInt(ArgsJSON, 'limit', DefaultLimit);
  if Limit < 1 then Limit := 1;
  if Limit > MaxLimit then Limit := MaxLimit;
  if (State <> '') and (State <> 'running') and (State <> 'done') and
     (State <> 'failed') and (State <> 'cancelled') and (State <> 'interrupted') then
  begin
    ErrMsg := 'spawn_list: unknown state "' + State + '" -- running, done, ' +
              'failed, cancelled or interrupted';
    Exit('');
  end;
  Owner := CallerChat;
  if ChatCanOwnSubagents(Owner) then
    Convs := ListSubagentConvs
  else
  begin
    (* No chat to own a saved one (a turn with no session, an embedder's
       bare loop): what this process holds for that same caller, shaped
       the same way, newest first. *)
    Caller := Owner;
    Owner := 'here';
    FLock.Enter;
    try
      SetLength(Convs, 0);
      for i := FJobs.Count - 1 downto 0 do
      begin
        J := TBgJob(FJobs[i]);
        if J.FKind <> bjkSubagent then Continue;
        if J.FDrainKey = Caller then J.NoticeRecord;
        if J.FOrphan or (J.FDrainKey <> Caller) then Continue;
        N := Length(Convs);
        SetLength(Convs, N + 1);
        J.FStateLock.Enter;
        try
          Convs[N] := ConvHeadOf(J);
          Convs[N].Owner := Owner;
          Convs[N].Root := J.FHandle;
          Convs[N].UpdatedAt := DateTimeToUnix(J.FStartedAt, False);
          Convs[N].Exists := True;
          SetLength(Convs[N].Runs, 1);
          Convs[N].Runs[0] := RunRecordOf(J);
        finally
          J.FStateLock.Leave;
        end;
      end;
    finally
      FLock.Leave;
    end;
  end;
  Rows := SubagentRowsText(Convs, Owner, Query, State, Limit, IsLiveRun, Total);
  if Total = 0 then
  begin
    if (Trim(Query) <> '') or (State <> '') then
      Exit('(no subagent of this chat matches)');
    Exit('(this chat has started no subagent)');
  end;
  Result := 'handle  state  last active  runs  agent  mode  topic' + sLineBreak + Rows;
  if Total > Limit then
    Result := Result + sLineBreak + Format('(%d of %d -- narrow it with query, ' +
              'or raise limit)', [Limit, Total]);
  Result := Result + sLineBreak + 'session_read session_id=<handle> reads one; ' +
            'spawn_send continues one.';
end;

{ Every coordinator, under GMapLock, which the caller holds. The lock keeps
  a key-registered coordinator from being destroyed while it is used
  (Destroy unregisters under it first); the module-owned ones live until
  finalization. Lock order is GMapLock, then a coordinator's FLock --
  nothing takes them the other way round. }
procedure CollectCoordinators(L: TList);
var
  i: Integer;
begin
  for i := 0 to GMap.Count - 1 do
    if L.IndexOf(GMap.Objects[i]) < 0 then L.Add(GMap.Objects[i]);
  if GCoordinators <> nil then
    for i := 0 to GCoordinators.Count - 1 do
      if L.IndexOf(GCoordinators[i]) < 0 then L.Add(GCoordinators[i]);
end;

function JobSortsBefore(const A, B: TBgJobInfo): Boolean;
{ Running (and still-stopping) first, then newest first. }
var
  ALive, BLive: Boolean;
begin
  ALive := A.FinishedAt = 0;
  BLive := B.FinishedAt = 0;
  if ALive <> BLive then Exit(ALive);
  Result := A.StartedAt > B.StartedAt;
end;

function ListBackgroundJobs: TBgJobInfoArray;
var
  L: TList;
  i, j: Integer;
  Tmp: TBgJobInfo;
begin
  Result := nil;
  if GMapLock = nil then Exit;
  L := TList.Create;
  try
    GMapLock.Enter;
    try
      CollectCoordinators(L);
      for i := 0 to L.Count - 1 do
        TBackgroundSpawnCoordinator(L[i]).AppendInfos(Result);
    finally
      GMapLock.Leave;
    end;
  finally
    L.Free;
  end;
  { Insertion sort: a few dozen entries. }
  for i := 1 to High(Result) do
  begin
    Tmp := Result[i];
    j := i - 1;
    while (j >= 0) and JobSortsBefore(Tmp, Result[j]) do
    begin
      Result[j + 1] := Result[j];
      Dec(j);
    end;
    Result[j + 1] := Tmp;
  end;
end;

function GetBackgroundJob(const Handle: string; out Info: TBgJobInfo): Boolean;
var
  L: TList;
  i: Integer;
begin
  Result := False;
  Info := Default(TBgJobInfo);
  if (GMapLock = nil) or (Handle = '') then Exit;
  L := TList.Create;
  try
    GMapLock.Enter;
    try
      CollectCoordinators(L);
      for i := 0 to L.Count - 1 do
        if TBackgroundSpawnCoordinator(L[i]).GetInfo(Handle, Info) then Exit(True);
    finally
      GMapLock.Leave;
    end;
  finally
    L.Free;
  end;
end;

{ GSubagentOwnerDeletedHook: every coordinator of this process. }
procedure SubagentOwnerDeleted(const Owner: string);
var
  L: TList;
  i: Integer;
begin
  if GMapLock = nil then Exit;
  L := TList.Create;
  try
    GMapLock.Enter;
    try
      CollectCoordinators(L);
      for i := 0 to L.Count - 1 do
        TBackgroundSpawnCoordinator(L[i]).OwnerDeleted(Owner);
    finally
      GMapLock.Leave;
    end;
  finally
    L.Free;
  end;
end;

{ GSubagentOwnerBusyFn: any coordinator of this process. }
function SubagentOwnerBusy(const Owner: string): Boolean;
var
  L: TList;
  i: Integer;
begin
  Result := False;
  if GMapLock = nil then Exit;
  L := TList.Create;
  try
    GMapLock.Enter;
    try
      CollectCoordinators(L);
      for i := 0 to L.Count - 1 do
        if TBackgroundSpawnCoordinator(L[i]).OwnerBusy(Owner) then Exit(True);
    finally
      GMapLock.Leave;
    end;
  finally
    L.Free;
  end;
end;

function CancelBackgroundJob(const Handle: string; out Msg: string): TBgCancelOutcome;
var
  L: TList;
  i: Integer;
begin
  Result := bcoNotFound;
  Msg := 'no job with handle ' + Handle;
  if (GMapLock = nil) or (Handle = '') then Exit;
  L := TList.Create;
  try
    GMapLock.Enter;
    try
      CollectCoordinators(L);
      for i := 0 to L.Count - 1 do
      begin
        Result := TBackgroundSpawnCoordinator(L[i]).CancelJob(Handle, Msg);
        if Result <> bcoNotFound then Exit;
      end;
      Msg := 'no job with handle ' + Handle;
    finally
      GMapLock.Leave;
    end;
  finally
    L.Free;
  end;
end;

function CancelBackgroundScriptsOf(const Session: string): Integer;
var
  Jobs: TBgJobInfoArray;
  i: Integer;
  Msg: string;
begin
  Result := 0;
  if Session = '' then Exit;
  Jobs := ListBackgroundJobs;
  for i := 0 to High(Jobs) do
    if (Jobs[i].Session = Session) and (Jobs[i].State = 'running') and
       (Jobs[i].Kind = 'shell') and (Jobs[i].AgentName = 'execute_code') then
      if CancelBackgroundJob(Jobs[i].Handle, Msg) in [bcoKilled, bcoAdvisory] then
        Inc(Result);
end;

function ContinueBackgroundJob(const Handle, Text: string;
                               out NewHandle, Msg: string): TBgContinueOutcome;
var
  L: TList;
  i: Integer;
begin
  Result := bmoNotFound;
  NewHandle := '';
  Msg := 'no job with handle ' + Handle;
  if (GMapLock = nil) or (Handle = '') then Exit;
  L := TList.Create;
  try
    GMapLock.Enter;
    try
      CollectCoordinators(L);
      for i := 0 to L.Count - 1 do
      begin
        Result := TBackgroundSpawnCoordinator(L[i]).ContinueJob(Handle, Text, NewHandle, Msg);
        if Result <> bmoNotFound then Exit;
      end;
      Msg := 'no job with handle ' + Handle;
    finally
      GMapLock.Leave;
    end;
  finally
    L.Free;
  end;
end;

function DetachBackgroundJobs(const Session, Handle: string;
                              out Handles: TStringArray; out Msg: string): TBgDetachOutcome;
var
  L: TList;
  i: Integer;
begin
  Result := bdoNotFound;
  Handles := nil;
  Msg := '';
  if GMapLock = nil then Exit;
  if (Handle = '') and (Session = '') then
  begin
    Msg := 'Name a job, or the chat whose waiting subagent or command to send.';
    Exit;
  end;
  L := TList.Create;
  try
    GMapLock.Enter;
    try
      CollectCoordinators(L);
      for i := 0 to L.Count - 1 do
        TBackgroundSpawnCoordinator(L[i]).DetachJobs(Session, Handle, Handles, Result, Msg);
    finally
      GMapLock.Leave;
    end;
  finally
    L.Free;
  end;
  if Length(Handles) > 0 then
  begin
    Result := bdoDetached;
    Msg := 'sent to the background:';
    for i := 0 to High(Handles) do Msg := Msg + ' ' + Handles[i];
  end
  else if Result = bdoNotFound then
  begin
    if Handle <> '' then Msg := 'There is no job with the handle ' + Handle + '.'
    else Msg := BgNothingWaitingText;
  end;
end;

function BgDetachReason(Outcome: TBgDetachOutcome; ByHandle: Boolean): string;
begin
  case Outcome of
    bdoDetached:      Result := '';
    bdoNotForeground: Result := 'background';
    bdoNotRunning:    Result := 'finished';
    bdoAtCap:         Result := 'at_cap';
    bdoPending:       Result := 'starting';
  else
    if ByHandle then Result := 'not_found' else Result := 'nothing_waiting';
  end;
end;

function SendWaitingSubagentsAway(out Handles: TStringArray; out Msg: string): Boolean;
var
  Jobs: TBgJobInfoArray;
  Hs: TStringArray;
  M: string;
  i, j: Integer;
begin
  Handles := nil;
  Msg := '';
  Jobs := ListBackgroundJobs;
  for i := 0 to High(Jobs) do
    if Jobs[i].Foreground and (Jobs[i].FinishedAt = 0) then
    begin
      if DetachBackgroundJobs('', Jobs[i].Handle, Hs, M) = bdoDetached then
        for j := 0 to High(Hs) do
        begin
          SetLength(Handles, Length(Handles) + 1);
          Handles[High(Handles)] := Hs[j];
        end
      else if Msg = '' then
        Msg := M;
    end;
  Result := Length(Handles) > 0;
  if Result then
  begin
    Msg := 'sent to the background:';
    for i := 0 to High(Handles) do Msg := Msg + ' ' + Handles[i];
    Msg := Msg + ' -- the turn carries on, and its result comes back when it is done';
  end
  else if Msg = '' then
    Msg := 'nothing is waiting on a subagent or a command';
end;

function BackgroundCarryOnLine(const Agents, Handles: array of string): string;
var
  i: Integer;
  Who, Agent: string;
begin
  Who := '';
  for i := 0 to High(Handles) do
  begin
    Agent := '';
    if i <= High(Agents) then Agent := Agents[i];
    if Agent = '' then Agent := 'subagent';
    if Who <> '' then Who := Who + ', ';
    Who := Who + Agent + ' (' + Handles[i] + ')';
  end;
  Result := '[Background] ' + Who + ' finished. Its result is with you now; carry on.';
end;

function FormatBackgroundJobsText: string;
var
  Jobs: TBgJobInfoArray;
  i: Integer;
  What, St: string;
begin
  Jobs := ListBackgroundJobs;
  if Length(Jobs) = 0 then
    Exit('no background jobs -- the model starts them with spawn_background ' +
         '(a subagent) or shell_background (a command)');
  Result := '';
  for i := 0 to High(Jobs) do
  begin
    if Jobs[i].Kind = 'shell' then
      What := 'shell: ' + Utf8SafeTruncate(Jobs[i].Command, 60)
    else
      What := SubagentDisplayName(Jobs[i].AgentName, Jobs[i].Persona) + ': ' +
              Utf8SafeTruncate(StringReplace(Jobs[i].Prompt, #10, ' ', [rfReplaceAll]), 60);
    St := Jobs[i].State;
    if Jobs[i].Stopping then St := 'stopping';
    if (Jobs[i].Kind = 'shell') and (Jobs[i].ExitCode >= 0) then
      St := St + Format(' exit=%d', [Jobs[i].ExitCode]);
    if Result <> '' then Result := Result + sLineBreak;
    Result := Result + Format('  %-9s  %-16s %5ds  %s', [Jobs[i].Handle, St,
                              Jobs[i].ElapsedSec, What]);
  end;
end;

function BackgroundJobsSummary: string;
var
  Jobs: TBgJobInfoArray;
  i, Live, Done: Integer;
  Names: string;
begin
  Jobs := ListBackgroundJobs;
  Live := 0;
  Done := 0;
  Names := '';
  for i := 0 to High(Jobs) do
    if Jobs[i].FinishedAt = 0 then
    begin
      Inc(Live);
      if Names <> '' then Names := Names + ', ';
      Names := Names + Jobs[i].Handle + ' ' + Jobs[i].AgentName;
    end
    else
      Inc(Done);
  if Live + Done = 0 then Exit('no background jobs');
  Result := Format('background: %d running, %d finished', [Live, Done]);
  if Names <> '' then Result := Result + ' -- ' + Names;
end;

{ ------------------- drain hook + registration -------------------- }

function DrainByKey(const Key: string; MaxChars: Integer): string;
(* Called at the top of each loop iteration with the loop's
   BackgroundDrainKey. Two shapes of caller:
     - TUI / CLI: one coordinator per process, SetKey(session) called, so
       the map lookup finds it and every job it holds belongs to that
       session.
     - gateway / serve: one coordinator shared by every session, no key
       set. Jobs are stamped with the spawning dispatch's drain key, so
       walk every coordinator and take only the jobs stamped with ours.
   The map path is kept first because it is the cheap one; the walk picks
   up what the map cannot know about. Each job is delivered once either
   way (FCollected). *)
var
  i: Integer;
  Coord: TBackgroundSpawnCoordinator;
  Part: string;
  Coords: TList;
begin
  Result := '';
  if (Key = '') or (GMapLock = nil) then Exit;
  if MaxChars <= 0 then MaxChars := 8192;
  Coords := TList.Create;
  try
    GMapLock.Enter;
    try
      i := GMap.IndexOf(Key);
      if i >= 0 then Coords.Add(GMap.Objects[i]);
      if GCoordinators <> nil then
        for i := 0 to GCoordinators.Count - 1 do
          if Coords.IndexOf(GCoordinators[i]) < 0 then Coords.Add(GCoordinators[i]);
    finally
      GMapLock.Leave;
    end;
    { Drain outside the map lock -- DrainFinishedBlock takes the
      coordinator + job locks and there's no need to serialise map
      lookups behind a potentially slow drain. }
    for i := 0 to Coords.Count - 1 do
    begin
      Coord := TBackgroundSpawnCoordinator(Coords[i]);
      Part := Coord.DrainFinishedBlock(MaxChars - Length(Result), Key);
      if Part = '' then Continue;
      if Result = '' then Result := Part
      else Result := Result + sLineBreak + Part;
      if Length(Result) >= MaxChars then Break;
    end;
  finally
    Coords.Free;
  end;
end;

function RegisterBackgroundSpawnTools(Reg: TToolRegistry;
                                      const Ctx: TSubagentContext;
                                      const Specs: TSubagentSpecArray)
                                      : TBackgroundSpawnCoordinator;
var
  T, ShT: TTool;
  Names: string;
  i: Integer;
begin
  Result := nil;
  if Reg = nil then Exit;

  Result := TBackgroundSpawnCoordinator.Create(Ctx, Specs);
  if GCoordinators = nil then GCoordinators := TList.Create;
  GCoordinators.Add(Result);
  { `spawn` on this registry runs through us (ForegroundSpawnRunner). }
  Reg.BackgroundJobs := Result;

  Names := '';
  for i := 0 to High(Specs) do
  begin
    if Names <> '' then Names := Names + ', ';
    Names := Names + '"' + Specs[i].Name + '"';
  end;

  (* spawn_background is the only tool here that needs a subagent to
     spawn, so it is the only one Specs gates. shell_background and the
     three handle verbs are shell features that happen to share this
     coordinator's handle space, and gating the whole routine on Specs
     meant subagents_enabled:false silently took the background shell
     away with them -- which the docs describe as a shell tool with no
     such dependency. (Codex P2 on #619.) *)
  if Length(Specs) > 0 then
  begin
    T.Name        := 'spawn_background';
    { Leans on `spawn` for the brief's checklist rather than repeat it:
      both are in every request. }
    T.Description := '`spawn` in the BACKGROUND: same arguments and the same ' +
                     'kind of brief, but it returns a handle at once and you ' +
                     'keep working. The report is delivered to you when it ' +
                     'finishes (a [background subagent results] block). For ' +
                     'slow work you do not need before your next step. ' +
                     'Available subagents: ' + Names + '. ' +
                     'Cap: ' + IntToStr(MaxConcurrentBackground) + ' concurrent.';
    { worktree is advertised only when the feature is on -- a property
      the handler would refuse is worse than none. }
    if WorktreeArgEnabled(Ctx.Cfg) then
      T.Schema :=
        '{"type":"object","properties":{' +
        '"agent":{"type":"string","description":"Name of the subagent to spawn."},' +
        '"prompt":' + SpawnPromptParamJSON + ',' +
        '"worktree":{"type":"string","description":"Optional git branch: run the subagent in a worktree for it (created if needed), so parallel jobs edit separate checkouts."},' +
        '"mode":' + SpawnModeParamJSON + ',' +
        '"context":' + SpawnContextParamJSON + ',' +
        '"persona":' + SpawnPersonaParamJSON + '},' +
        '"required":["agent","prompt"]}'
    else
      T.Schema :=
        '{"type":"object","properties":{' +
        '"agent":{"type":"string","description":"Name of the subagent to spawn."},' +
        '"prompt":' + SpawnPromptParamJSON + ',' +
        '"mode":' + SpawnModeParamJSON + ',' +
        '"context":' + SpawnContextParamJSON + ',' +
        '"persona":' + SpawnPersonaParamJSON + '},' +
        '"required":["agent","prompt"]}';
    T.Handler     := nil;
    T.HandlerObj  := Result.HandleSpawnBackground;
    T.IsCore      := True;
    T.Category    := tcMutating;
    Reg.Register(T);

    T.Name        := 'spawn_send';
    T.Description := 'Send a subagent a follow-up message, by any handle of ' +
                     'it (they are saved, so after a restart too). Finished, ' +
                     'it runs again with its conversation intact and gives a ' +
                     'new report, so it need not be briefed again. Still ' +
                     'running, the message is queued and it reads it at its ' +
                     'next step.';
    T.Schema      :=
      '{"type":"object","properties":{' +
      '"handle":{"type":"string","description":"The subagent''s handle."},' +
      '"message":{"type":"string","description":"What it should do next."},' +
      '"background":{"type":"boolean","description":"true: return at once; false: wait for the report. Default: as its last run."}},' +
      '"required":["handle","message"]}';
    T.Handler     := nil;
    T.HandlerObj  := Result.HandleSend;
    T.IsCore      := True;
    T.Category    := tcMutating;
    Reg.Register(T);

    T.Name        := 'spawn_list';
    T.Description := 'Find this chat''s earlier subagents by topic: handle, ' +
                     'state, when, runs, agent, mode and one line of what each ' +
                     'was for. Then session_read or spawn_send by handle.';
    T.Schema      :=
      '{"type":"object","properties":{' +
      '"query":{"type":"string","description":"Words from its brief or report."},' +
      '"state":{"type":"string","description":"running, done, failed, cancelled or interrupted."},' +
      '"limit":{"type":"integer","description":"Default 10, max 50."},' +
      '"personas":{"type":"boolean","description":"true: list the team members a subagent can start as, instead."}}}';
    T.Handler     := nil;
    T.HandlerObj  := Result.HandleList;
    T.IsCore      := True;
    T.Category    := tcReadOnly;
    Reg.Register(T);
  end;

  (* shell_exec, when this registry has it: the same tool, its command run
     as a job the call waits on, so it can be sent to the background while
     it runs. The description and schema stay shell_exec's own. *)
  if Reg.FindStatic('shell_exec', ShT) then
  begin
    ShT.Handler    := nil;
    ShT.HandlerObj := Result.HandleShellExec;
    Reg.Register(ShT);
  end;

  (* execute_code, likewise: its script run as a job the call waits on.
     The registry's own handler stays the one that runs the call (it is
     bound to this registry, which its tool-RPC server dispatches to);
     only the spawn goes through the job. *)
  if Reg.FindStatic('execute_code', ShT) and Assigned(ShT.HandlerObj) then
  begin
    Result.FExecCodeInner := ShT.HandlerObj;
    ShT.Handler    := nil;
    ShT.HandlerObj := Result.HandleExecuteCode;
    Reg.Register(ShT);
  end;

  T.Name        := 'shell_background';
  T.Description := 'Run a shell command in the BACKGROUND and keep working -- ' +
                   'returns an sh-<hex> handle immediately instead of blocking ' +
                   'like shell_exec. Output (exit code on line 1) is delivered ' +
                   'to you automatically when it finishes, as a [background shell ' +
                   'results] block; spawn_status / spawn_wait / spawn_cancel take ' +
                   'the handle, and cancel kills the process. Same denylist, cwd ' +
                   'rules and default timeout as shell_exec. Use it for builds, ' +
                   'test suites and anything else you do not need before your ' +
                   'next step.';
  T.Schema      :=
    '{"type":"object","properties":{' +
    '"command":{"type":"string","description":"Shell command to run."},' +
    '"cwd":{"type":"string","description":"Directory to run in. Defaults to the workspace."},' +
    '"timeout_sec":{"type":"integer","description":"Wall-clock limit in seconds; killed with exit=124 on expiry. Default: shell_timeout_sec."}},' +
    '"required":["command"]}';
  T.Handler     := nil;
  T.HandlerObj  := Result.HandleShellBackground;
  T.IsCore      := True;
  T.Category    := tcMutating;
  Reg.Register(T);

  T.Name        := 'spawn_status';
  T.Description := 'Check on a background job started with spawn_background ' +
                   'or shell_background. Returns state (running / done / ' +
                   'failed / cancelled), elapsed seconds, and a result ' +
                   'preview when done.';
  T.Schema      :=
    '{"type":"object","properties":{' +
    '"handle":{"type":"string","description":"Handle returned by spawn_background."}},' +
    '"required":["handle"]}';
  T.Handler     := nil;
  T.HandlerObj  := Result.HandleStatus;
  T.IsCore      := True;
  T.Category    := tcReadOnly;
  Reg.Register(T);

  T.Name        := 'spawn_wait';
  T.Description := 'Block until a background job (subagent or shell) finishes ' +
                   '(or timeout_sec elapses, default 30, max 120) and return ' +
                   'its FULL result. Use when you''ve run out of other ' +
                   'work and need the answer now, or when a delivered ' +
                   'preview was truncated.';
  T.Schema      :=
    '{"type":"object","properties":{' +
    '"handle":{"type":"string","description":"Handle returned by spawn_background."},' +
    '"timeout_sec":{"type":"integer","minimum":1,"maximum":120,' +
                   '"description":"Max seconds to wait (default 30)."}},' +
    '"required":["handle"]}';
  T.Handler     := nil;
  T.HandlerObj  := Result.HandleWait;
  T.IsCore      := True;
  T.Category    := tcReadOnly;
  Reg.Register(T);

  T.Name        := 'spawn_cancel';
  T.Description := 'Cancel a background job. A shell job is killed. A ' +
                   'subagent stops at its next step (a model call already ' +
                   'in flight finishes first); its result is discarded.';
  T.Schema      :=
    '{"type":"object","properties":{' +
    '"handle":{"type":"string","description":"Handle returned by spawn_background."}},' +
    '"required":["handle"]}';
  T.Handler     := nil;
  T.HandlerObj  := Result.HandleCancel;
  T.IsCore      := True;
  T.Category    := tcMutating;
  Reg.Register(T);
end;

procedure RegisterSubagentTools(Cfg: TConfig; Provider: ILLMProvider;
                                Reg: TToolRegistry; const DefaultModel: string);
var
  Ctx: TSubagentContext;
  Specs: TSubagentSpecArray;
begin
  if (Reg = nil) or (Provider = nil) then Exit;
  Specs := ResolveSubagentSpecs(Cfg);   { empty when subagents are disabled }
  Ctx.Provider       := Provider;
  Ctx.Fallbacks      := ResolveFallbacks(Cfg, Ctx.FallbackModels);
  Ctx.ParentRegistry := Reg;
  Ctx.DefaultModel   := DefaultModel;
  Ctx.PromptCache    := Cfg.PromptCache;
  Ctx.Cfg            := Cfg;
  { `spawn` needs a subagent; the background tools include the shell
    ones, which do not -- see the note in RegisterBackgroundSpawnTools. }
  if Length(Specs) > 0 then RegisterSpawnTool(Reg, Ctx, Specs);
  RegisterBackgroundSpawnTools(Reg, Ctx, Specs);
end;

(* GSpawnRunner: `spawn` through the coordinator whose tools are on the
   same registry (TToolRegistry.BackgroundJobs), so it can be sent to the
   background. None there (an embedder that registered `spawn` alone):
   Handled = False, and the spawn tool runs it inline as it always did. *)
function ForegroundSpawnRunner(const Ctx: TSubagentContext; const Spec: TSubagentSpec;
  const AgentName, Prompt, Model, Worktree: string; const Opt: TSpawnOptions;
  out Handled: Boolean; out ErrMsg: string): string;
var
  Coord: TObject;
begin
  Result := '';
  ErrMsg := '';
  Handled := False;
  if Ctx.ParentRegistry = nil then Exit;
  Coord := Ctx.ParentRegistry.BackgroundJobs;
  if not (Coord is TBackgroundSpawnCoordinator) then Exit;
  Handled := True;
  Result := TBackgroundSpawnCoordinator(Coord).RunForeground(Ctx, Spec, AgentName,
              Prompt, Model, Worktree, Opt, ErrMsg);
end;

procedure FreeCoordinators;
var
  i: Integer;
begin
  if GCoordinators = nil then Exit;
  for i := 0 to GCoordinators.Count - 1 do
    TBackgroundSpawnCoordinator(GCoordinators[i]).Free;
  GCoordinators.Free;
  GCoordinators := nil;
end;

initialization
  GMap     := TStringList.Create;
  GMapLock := TCriticalSection.Create;
  GDoneHookLock := TCriticalSection.Create;
  GBackgroundDrainHook := DrainByKey;
  GSpawnRunner := ForegroundSpawnRunner;
  GSubagentOwnerDeletedHook := SubagentOwnerDeleted;
  GSubagentOwnerBusyFn := SubagentOwnerBusy;

finalization
  GSubagentOwnerDeletedHook := nil;
  GSubagentOwnerBusyFn := nil;
  GSpawnRunner := nil;
  GBackgroundDrainHook := nil;
  SetBackgroundDoneHook(nil);
  FreeCoordinators;
  GMap.Free;
  GMapLock.Free;
  GMapLock := nil;
  { Nil but deliberately NOT freed. A job thread can outlive this unit --
    the TUI hands a slow worker to the OS via FreeOnTerminate -- and
    freeing the lock it may be about to take is the very use-after-free
    this dispatcher exists to prevent. Nil makes Set/Fire bail out
    ("no hook"); leaking one critical section at process exit is
    harmless, and the TUI leaks FToolActivityLock for the same reason. }
  GDoneHook     := nil;
  GDoneHookLock := nil;

end.
