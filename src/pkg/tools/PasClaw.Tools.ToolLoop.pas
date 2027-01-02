{
  PasClaw.Tools.ToolLoop - the core agent loop. Repeatedly calls the LLM
  with the running message history; if the response contains tool_calls,
  dispatches each through the registry, appends the tool result as a tool
  message, and continues. Mirrors pkg/tools/toolloop.go.
}
unit PasClaw.Tools.ToolLoop;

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
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,
  PasClaw.Tools.Registry,
  PasClaw.Agent.Compact,
  PasClaw.Agent.Prune,
  PasClaw.Agent.Hooks,
  PasClaw.Agent.Mode,
  PasClaw.Agent.Steering,
  PasClaw.Identity,
  PasClaw.Stream.Reliability,
  PasClaw.Permissions,   { the ordered allow/deny/ask gate + TPermAskFn }
  PasClaw.MCP.Elicit,    { TMCPElicitationHandler -- Elicitor below }
  PasClaw.Config.Guide,  { TGuideConfig / TGuideTurnStats -- guided runs }
  PasClaw.Config;   { TConfig + SetActiveConfig for the per-dispatch override }

type
  { A piece of a reply as the model writes it; First marks a round's first. }
  TToolLoopTextDeltaFn = procedure(const Delta: string; First: Boolean) of object;
  (* Usage the loop has run up since it last handed any on: the tokens of
     the provider calls made since then, and the tool calls dispatched and
     truncation bytes saved meanwhile. True = written down (the session's
     meta.stats on disk), so the loop counts it as persisted; False = not,
     and it is handed on again, summed with what follows. *)
  TToolLoopRunningStatsFn = function(const Usage: TUsageInfo;
                                     ToolCalls, TruncatedBytes: Int64): Boolean of object;

  TToolLoopConfig = record
    Provider:      ILLMProvider;
    Registry:      TToolRegistry;
    Model:         string;
    (* Model was chosen for THIS turn on purpose -- a slash skill's
       `model:` -- so the auto-router leaves the turn alone
       (ApplyAutoRoute). Routing would replace it with the easy model,
       and re-applying it afterwards would send a model name meant for
       this provider to the cheap one. False (the Default) routes as
       before. *)
    ModelPinned:   Boolean;
    MaxIterations: Integer;
    Options:       TChatOptions;
    OnText:        procedure(const S: string) of object;   { streaming-ish stdout }
    (* The reply as the model writes it, for a caller that shows text as it
       arrives (an editor under `pasclaw acp`). When set and the provider
       streams (SupportsStreaming), each round's first request is made with
       ChatStream and every piece of text is passed here as it comes. A
       round whose text arrived this way is not passed to OnText as well --
       unless the round ended with something other than what was streamed
       (a retry or a fallback answered instead), and then OnText gets it as
       usual. Retries and fallbacks are not streamed. nil = OnText only,
       once per round, as before. *)
    OnTextDelta:   TToolLoopTextDeltaFn;
    (* The model's thinking as it streams (Anthropic thinking, a compatible
       server's reasoning_content), piece by piece, a round's first marked.
       It is not part of the reply and never reaches OnText or the history.
       Either this or OnTextDelta makes a round stream; with this alone the
       round's text still goes to OnText whole. nil = thinking not shown.

       A round that was not streamed (ThoughtsAfterRound, a provider that
       does not stream, a retry or a fallback) passes the thinking its
       response carried here in one piece, marked First, once the round
       has answered. When a stream showed thinking and then failed (or
       said nothing) and a retry or a fallback is asked instead, an EMPTY
       Delta marked First is passed at once: the round's thinking starts
       over, and what was shown for it goes. The answer's own thinking, if
       it has any, then follows marked First as for any round.
       Either way each round's thinking is also kept, capped,
       on the assistant message the round adds to the history
       (TMessage.Thinking) and, for the round that answered, in
       TToolLoopResult.FinalThinking. *)
    OnThoughtDelta: TToolLoopTextDeltaFn;
    (* OnThoughtDelta alone does not make a round stream: the request goes
       out as it does with no callback at all, and what thinking the
       response carries is passed on after the round. For a caller that
       wants thinking shown without changing how the provider is called
       (the gateway while "thinking" is "default"). *)
    ThoughtsAfterRound: Boolean;
    (* Every provider call of the loop is streamed when the provider can
       stream (SupportsStreaming), with or without a callback that shows
       the text: bytes flow while the model writes, so a long answer (a
       big file written by a model thinking hard) never sits silent past
       the transport's wait for the next bytes. Retries and fallbacks are
       streamed too, shown to nobody. True asks the old way: one plain
       request per call, the whole reply at once -- for a caller that
       needs exactly that (a test of the plain path). *)
    NoStreamCalls: Boolean;
    OnToolCall:    procedure(const Name, ArgsJSON: string) of object;
    OnToolResult:  procedure(const Name, ResultText, Err: string) of object;
    (* Session stats while the turn runs. Called after every provider call
       (the wrap-up's included) with what has not been persisted yet, so a
       caller can add it to the session's meta.stats at once: a turn that
       runs for half an hour shows its tokens, and so its cost, as it goes
       instead of only when it ends. What a call returns True for is in
       TToolLoopResult.PersistedUsage / PersistedToolCalls /
       PersistedTruncatedBytes, and the end of the turn adds only the rest
       (UnpersistedTurnStats), so every token is counted once. nil = the
       end of the turn counts everything, as before. *)
    OnRunningStats: TToolLoopRunningStatsFn;
    (* Cooperative cancellation. Asked at every SAFE BOUNDARY -- before
       a provider call, and after a tool batch has fully joined -- and
       never anywhere else.

       Deliberately cooperative rather than an abort. The points where
       this is consulted are the points where the turn's state is
       consistent: the history is coherent, no tool is half-written, no
       batch is half-joined. Killing between a file write and the board
       update would leave exactly the mess an operator hitting stop is
       trying to avoid, so the loop stops at the next boundary instead
       and hands back everything it has -- FinalMessages included, so
       the caller persists a real transcript rather than losing the
       work done so far.

       What it therefore CANNOT interrupt is a single provider call
       already on the wire; that is what the stream idle timeout is
       for. What it CAN stop is the thing that actually runs away: a
       loop grinding through its iteration budget. *)
    ShouldCancel:  function: Boolean of object;
    (* Messages for this loop from whoever started it, sent while it runs:
       a subagent's parent (spawn_send to a running subagent). Asked at
       each step's top; a non-empty answer is folded into THAT provider
       call's system prompt, like steering and for the same reason, under
       a heading that says who it is from. The callee marks what it
       returns as delivered -- the loop asks once per step. nil = none. *)
    OnParentNote:  function: string of object;
    (* Compaction: when the running history (system prompt included)
       estimates above CompactOpts.ThresholdTokens, summarise the older
       portion via Provider.Chat and fold it into LiveOptions.SystemPrompt
       before the next round; a provider context-overflow error triggers
       the same pass reactively, with one retry. CompactEnabled gates the
       whole thing -- the record default is off; every call site sets it
       from the config's "compaction" block, whose default is on.
       CompactOpts carries the knobs (threshold, retention budget,
       recent-message floor, summary budget, OnBefore flush hook) --
       semantics live with PasClaw.Agent.Compact. *)
    CompactEnabled: Boolean;
    CompactOpts:    TCompactOptions;
    (* The model the compaction summary is written with. Summarising a
       transcript is background work a small model does as well as the
       flagship; callers set this from BackgroundModelFor(Cfg). Empty =
       Model, the pre-background_model behaviour. *)
    CompactModel:   string;
    (* LLM-guided pruning, ahead of compaction. A strong model names the
       parts of the history that no longer matter and they are deleted;
       what it does not name survives byte for byte, so pruning is
       lossless for everything that stays -- which is why it runs FIRST
       and compaction only picks up what it could not fix. Off unless
       the config says otherwise, and gated on PruneMinIterations so it
       cannot run on every iteration once the threshold is crossed.
       PruneModel is the plan-shaped model (Cfg.PlanModel); empty falls
       back to the loop's own. *)
    PruneEnabled:       Boolean;
    PruneMinIterations: Integer;
    PruneOpts:          TPruneOptions;
    (* Parallel tool dispatch. When True, RunToolLoop partitions each
       round's tool calls into batches: consecutive tcReadOnly calls
       (see PasClaw.Tools.Types.TToolCategory) form one parallel batch
       and run on dedicated worker threads; each tcMutating call is a
       batch of one and runs serially. When False, every call runs
       serially in array order -- same as the pre-parallel behaviour.
       Default False on the record (zero-init); the CLI and the
       built-in components flip it on explicitly. *)
    Parallel:       Boolean;
    (* Provider fallback chain. When the primary Provider returns a
       retryable error (StatusCode = 0 / -1 / 408 / 429 / 5xx),
       RunToolLoop walks Fallbacks in order, calling Chat on each
       until one succeeds (StatusCode 2xx) or all fail. Empty
       array -- same as the old behaviour, primary failure surfaces
       directly. Callers populate from TConfig.Fallbacks by
       resolving each name through NewProviderFromConfig (see
       PasClaw.Providers.Factory.ResolveFallbacks). The named
       TLLMProviderArray type -- not an inline `array of ILLMProvider`
       -- is required because dcc64 enforces strict named-type matching
       on dynamic-array assignments. *)
    Fallbacks:      TLLMProviderArray;
    (* Optional per-fallback model override, parallel to Fallbacks by
       index. When FallbackModels[i] is non-empty it is the model used
       for Fallbacks[i] instead of that provider's GetDefaultModel; an
       empty entry (or an index past the end of this array) falls through
       to the GetDefaultModel -> Cfg.Model behaviour. Left empty by most
       callers -- the catalog GetDefaultModel path is correct out of the
       box. The auto-router populates [0] with the caller's pre-route
       model when it prepends the original primary, so a routing-fooled
       turn retries the primary with the model the caller actually
       requested (--model / TUI picker / request model) rather than the
       primary's catalog default. *)
    FallbackModels: TStringArray;
    (* Hook callbacks for observe / veto / transform / steer. See
       PasClaw.Agent.Hooks for the TPasClawHook base class and the
       four virtuals embedders override (BeforeTurn, BeforeToolCall,
       AfterToolResult, OnError). Hooks fire on the main thread in
       array order even when tool dispatch is parallel -- same
       ordering guarantees the legacy OnToolCall / OnToolResult
       events have. RunToolLoop doesn't own the hooks; caller
       lifetime applies. *)
    Hooks:          TPasClawHookArray;
    (* Canonical sender identity for the turn. Channels populate this
       from the inbound payload (Slack user id, Matrix MXID, Telegram
       message.from.id, email From, etc.); the CLI sets cli:<$USER>.
       Default zero record means "unknown / not propagated" --
       surfaces as '(unknown)' in logs. The allowlist gate
       (PasClaw.Identity.IsAllowedSender) runs at the CHANNEL
       boundary BEFORE RunToolLoop; by the time the loop is called,
       the operator has already approved this sender. RunToolLoop
       copies Identity onto every registered TPasClawHook before
       dispatching so hook subclasses can read `Self.Identity` to
       gate per-tool / per-turn behaviour. *)
    Identity:       TIdentity;
    (* Mid-loop steering: the queue key for PasClaw.Agent.Steering.
       When non-empty, RunToolLoop drains the queue at iteration top
       and folds pending messages into history as mrSystem turns
       ("[user steering]: ..."), so the LLM's next round-trip sees
       the user's course-correction without aborting the loop or
       discarding tool results so far. Empty key = steering disabled
       (CLI / cron one-shot paths don't bother).
       Cmd.Agent sets this to Session.Meta.Id (always present since
       PR #117); channels can set their own per-conversation key
       when wiring concurrent polling. *)
    SteeringKey:    string;
    (* Background-subagent drain key. Symmetric with SteeringKey:
       PasClaw.Agent.SubagentBg registers itself in a key->coordinator
       map under THIS string; at each iteration top RunToolLoop calls
       GBackgroundDrainHook(BackgroundDrainKey) and folds any
       finished-and-not-yet-delivered results into the system prompt
       so the model sees them automatically. Empty key = no
       background subagents installed for this session. Cmd.Agent
       sets this to Session.Meta.Id, same as SteeringKey. *)
    BackgroundDrainKey: string;
    (* Progress ledger opt-out. The loop tallies what the model has
       actually done this turn (files written, its todo_write checklist)
       and folds a compact, CACHE-STABLE block into each iteration's
       system prompt from iteration 2 onward -- the goal stays in front
       of the model on long turns (anti goal-drift), and a "you have
       written nothing yet" progress check fires after several tool
       calls with zero mutating calls. On a max-iterations stop the
       full tally lands in Loop.LedgerSummary so FormatMaxIterNotice
       can tell a resumed turn what NOT to redo. Default False = ledger
       on everywhere (managed-record zero); embedders and tests that
       want the pre-ledger prompt shape set True. *)
    DisableProgressLedger: Boolean;
    (* Step-limit wrap-up opt-out. When the loop reaches MaxIterations and
       the model's last response still asked for tools, the loop makes one
       more provider call -- tool_choice "none", plus LimitWrapUpInstruction
       as a trailing user message -- so the model can say what it finished,
       what is left and the next step. That text becomes Loop.Content and
       Loop.WrapUpDone is set; HitMaxIterations stays True. Default False =
       on wherever config allows it (max_iterations_wrapup, default true);
       True switches it off for this loop whatever config says. *)
    DisableLimitWrapUp: Boolean;
    (* Repeat-read skip (PasClaw.Tools.ReadTrack). A read_file of lines this
       turn already put in front of the model -- an earlier read, its own
       write_file, an edit_file's "now reads" snippet -- of a file whose
       bytes have not changed since, while that earlier message is still in
       the history as it was, gets a short note pointing at it instead of
       the text again. "force":true on the read always gets the text.
       Default False = on wherever config allows it (repeat_read_skip,
       default true); True switches it off for this loop. *)
    DisableRepeatReadSkip: Boolean;
    (* Read-streak note: after this many read-only calls in a row in a
       turn that can write (read_file, grep_files, find_files, list_dir,
       code_outline, tool_output_get, a shell command that only reads),
       one note on the tool result, once per turn, asks the model to start
       writing if it knows enough. 0 (the default) = config's
       read_streak_nudge (default 10; 0 there is off); below 0 = off for
       this loop. *)
    ReadStreakNudgeAfter: Integer;
    (* Announced-step nudge opt-out. A reply in the middle of a task that
       only announces its next step -- "Now the phase-1 HTTP test." -- and
       calls no tool ended the turn there, the work undone (seen live: a
       build run stopped on exactly that line). The loop now answers such a
       reply once per turn with AnnouncedStepNudgeText and goes on; what
       counts as one is AnnouncesNextStep, and it is only looked at when
       this turn has already run tools, in build mode. True switches it
       off for this loop. *)
    DisableAnnouncedStepNudge: Boolean;
    (* Added to LimitWrapUpInstruction on that call, after a space: how
       this loop wants the wrap-up shaped. A subagent names its report
       headings here, so a run stopped at its step limit still answers in
       the shape its parent reads. '' (the default) adds nothing. *)
    WrapUpExtra: string;
    (* Tool output truncation cap in bytes. When > 0, RunToolLoop
       runs each tool's ResultText through StashAndMaybeTruncate
       (PasClaw.Tools.OutputCache) before appending it to history:
       results exceeding the cap get replaced with a head + tail
       snippet and a handle the model can dereference via the
       `tool_output_get` tool. 0 (default) leaves output verbatim --
       same as the pre-PR behaviour. Callers wanting the savings
       set this to ~8192 and register the OutputCache tool on the
       same registry. *)
    ToolOutputCap:  Integer;
    (* Held-out verification (PasClaw.Agent.Verify). When ScenariosDir is
       set, the loop runs the scenarios there after the model's final
       answer, with the sandbox workspace as cwd; a failing round is fed
       back as one more user turn and the loop continues, for at most
       VerifyMaxRounds rounds (0 = DefaultVerifyMaxRounds). The result
       records rounds, pass/fail counts and Verified. *)
    ScenariosDir:    string;
    VerifyMaxRounds: Integer;
    (* Guided runs (PasClaw.Agent.Guide). When Guide.Enabled, the loop asks
       the guide before each tool call (a refuse rule cancels it), after
       each result (a firing rule adds a note to it), and when the model
       answers without a tool call (finish rules, the finish gate and the
       self-review may send it back to work, a bounded number of times).
       The Default is off; subagent loops leave it off. "enabled":
       "auto" and "models" pick the turns (GuideWantedFor). *)
    Guide:           TGuideConfig;
    (* Where each guided turn is logged for `pasclaw maintain`
       (GuideTurnLogPath of the workspace); '' logs nothing. *)
    GuideLog:        string;
    (* Who answers when a permission rule says "ask". Called on the
       dispatching thread and expected to block until a human answers
       (TUI footer, CLI prompt, gateway permission_request event, the
       component's OnAsk). nil means nobody is there, and an ask rule
       then refuses: it must never quietly become allow. "Allow for
       this session" is remembered under SteeringKey. *)
    OnAsk:          TPermAskFn;
    (* Who answers when an MCP server asks the user for input during one of
       this loop's tool calls (MCP elicitation: a form to fill in, or a URL
       to visit). Published on the dispatching thread like Workspace below,
       so the MCP client finds it whichever thread runs the call. nil (the
       Default) means nobody is there: the request is declined and the model
       is told what was asked -- the gateway, one-shot runs, subagents and
       ACP all leave it nil. The REPLs set the console handler. Not owned. *)
    Elicitor:       TMCPElicitationHandler;
    (* The directory this loop's tools work in, when it is not the
       process-wide sandbox workspace: a subagent given a git worktree.
       DispatchOneToolCall sets it as the thread's sandbox workspace
       around every dispatch (loop thread and parallel workers alike)
       and restores the previous value after, so relative paths, the
       write boundary and the shell cwd all point here. '' = inherit. *)
    Workspace:      string;
    (* The shell backend session this loop's commands run in, when it is
       not the process-wide one: a session of `pasclaw acp`, which runs
       several at once, or a background job working for one. Set as the
       thread's shell session id around every dispatch, as Workspace is.
       The docker backend keys its container on it. '' = inherit. *)
    ShellSessionId: string;
    (* Bounded same-provider retry on a transient HTTP status, and on a
       transport failure that says the connection stalled or broke (a read
       timeout, "Operation too slow", a reset -- IsTransientTransportFailure).
       0 disables. Populated from TConfig; see the field comments there for
       why other status <= 0 answers (no handler, an unknown host) are not
       retried. *)
    ProviderRetryAttempts:  Integer;
    ProviderRetryBackoffMs: Integer;
    { The longest wait a provider may ask for (TLLMResponse.RetryAfterMs)
      that the retry still honours; a longer one skips the retry. 0 means
      DefaultProviderRetryMaxWaitMs, so a loop built without it can't end
      up sleeping for a daily quota's hours. }
    ProviderRetryMaxWaitMs: Integer;
    (* Stream-reliability knobs. When EmptyRetryAttempts > 0 the
       loop's primary Provider.Chat goes through ChatWithEmptyRetry,
       which retries empty-turn responses (Content='' + no tool
       calls + finish_reason='stop') up to N times with exponential
       backoff. Fallback-walk semantics are unchanged -- the retry
       fires on the primary provider only, BEFORE the fallback walk
       sees the response. Zero attempts (default record value)
       means single-shot behaviour, same as pre-PR. The other
       fields (StreamIdleTimeoutMs, ToolCallRepairEnabled) don't
       apply to the synchronous tool loop -- they're surfaced by
       gateway / channel paths that drive ChatStream directly. *)
    StreamReliability: TStreamReliabilityConfig;
    (* Plan / Build mode (PR #290). pmBuild (zero / default) preserves
       the historical full-access behaviour; pmPlan refuses any tool
       whose Category = tcMutating at dispatch time with a clear
       "switch to build mode" message in the tool result. The CLI / TUI
       set this per-process; the gateway sets it per-request from the
       JSON body's "mode" field. The system prompt also gets a "PLAN
       MODE" addendum when pmPlan -- see PasClaw.Agent.Prompt. *)
    Mode: TPasClawMode;
    (* Optional in-memory config published to tool handlers for this run.
       When non-nil, DispatchOneToolCall sets it as the thread-scoped active
       config around each tool call, so tools that would otherwise LoadConfig
       from disk (web_search, send_message, memory, kb) honour it via
       LoadEffectiveConfig. Set by TPasClawAgent (its FConfig) so a
       code-configured / no-disk embed reaches the tools; nil for the CLI,
       TUI, and bare gateway, which keep the LoadConfig disk hot-reload. *)
    ActiveConfig: TConfig;
  end;

  TToolLoopResult = record
    Content:     string;
    Iterations:  Integer;
    LastResp:    TLLMResponse;
    (* Aggregate usage across every provider call this loop made.
       LastResp only carries the final iteration's usage; a multi-tool
       turn that runs 4 provider calls would otherwise hide the cache
       reads / writes / token counts from the first 3 calls. Callers
       surfacing per-turn metrics (CLI /status, gateway response usage
       block) should read TotalUsage, not LastResp.Usage. Codex P2 on
       PR #118. *)
    TotalUsage:  TUsageInfo;
    (* How many tool results were diverted into the OutputCache during
       this loop, plus the total bytes saved (sum of original sizes
       minus the in-context replacement sizes). Surfaced by the TUI's
       /stats overlay so the operator can see the savings; zero when
       Cfg.ToolOutputCap = 0. *)
    Truncations:        Integer;
    TruncatedBytesSaved: Int64;
    (* Aggregate count of tool calls dispatched across the loop's
       iterations. Lets callers persisting per-session stats
       attribute "how chatty was this turn" without re-walking the
       message history. Zero on a single-shot response that needed
       no tool use. *)
    ToolCallsDispatched: Int64;
    (* What of TotalUsage / ToolCallsDispatched / TruncatedBytesSaved the
       Cfg.OnRunningStats callback already wrote to the session while the
       turn ran. Zero without the callback. The end of the turn adds
       TotalUsage minus this (UnpersistedTurnStats), not TotalUsage. *)
    PersistedUsage:          TUsageInfo;
    PersistedToolCalls:      Int64;
    PersistedTruncatedBytes: Int64;
    (* The final history at the moment RunToolLoop returns, with all
       in-flight compactions applied. Interactive callers (Cmd.Agent's
       RunInteractive, the TUI) read this back into their own message
       array so the NEXT turn starts from the compacted state instead
       of re-summarising the original transcript on every prompt
       (Codex PR #87 P2). Includes assistant + tool messages produced
       during the loop; leading mrSystem entries that compaction lifted
       into Options.SystemPrompt are NOT in this list. *)
    FinalMessages:    TMessageArray;
    FinalSystemPrompt: string;
    (* What the model thought in the round that gave Content, capped as
       TMessage.Thinking is; '' when it returned none. The rounds before
       it carry theirs on their assistant messages in FinalMessages. A
       caller that saves Content as the reply's message sets this as that
       message's Thinking. *)
    FinalThinking:    string;
    (* Set True when the loop stopped because it reached Cfg.MaxIterations
       while the model still wanted to call tools -- i.e. the task is most
       likely UNFINISHED, not a clean stop. Callers surface a "stopped at
       the limit -- reply to continue" notice (FormatMaxIterNotice) instead
       of presenting the partial output as a completed answer. *)
    HitMaxIterations: Boolean;
    (* Held-out verification outcome. VerifyRounds = 0 when no scenarios
       were configured. Verified is True only when the last round passed
       every scenario; VerifyReport is the one-line summary of that round
       (surfaces print it beside the answer). *)
    VerifyRounds:  Integer;
    VerifyPassed:  Integer;
    VerifyFailed:  Integer;
    Verified:      Boolean;
    VerifyReport:  string;
    (* What the guide did this turn: rule firings, the gate, the review.
       Guide.Active is False when Cfg.Guide was off. *)
    Guide:         TGuideTurnStats;
    (* Set True when ShouldCancel asked the loop to stop. Distinct from
       HitMaxIterations: that one means "unfinished, probably needs
       another turn", this one means "an operator stopped it", and a
       caller should say so rather than presenting partial output as a
       finished answer OR as a limit it can retry past. *)
    Cancelled: Boolean;
    (* Where it stopped, for the notice: 'before the model call' or
       'after N tool call(s)'. *)
    CancelledAt: string;
    (* Set True when a BeforeTurn hook ended the turn (ContinueTurn :=
       False) -- the gateway's hook does when the client that asked has
       gone. LastResp then still carries the tool calls of the round before,
       as it does at the step limit, so a caller that tells a limit stop by
       those pending calls must look here first: this turn did not run out
       of steps, and HitMaxIterations stays False. *)
    StoppedByHook: Boolean;
    (* Distinct tool names from the final (never-fed-back) model response
       when HitMaxIterations -- the "what it was doing when it stopped"
       detail for the notice. Empty otherwise. *)
    PendingToolNames: TArray<string>;
    (* True when HitMaxIterations and the step-limit wrap-up call produced
       the summary now in Content. False when the wrap-up was off, failed,
       or the turn did not hit the limit -- Content is then whatever the
       last tool-calling response said, as before. LastResp is that
       tool-calling response either way; the wrap-up call's tokens are
       in TotalUsage. *)
    WrapUpDone: Boolean;
    (* Progress-ledger tally formatted for the max-iter notice: files
       written, commands run (with exit codes), files read, checklist
       state. FormatMaxIterNotice appends it with a "do NOT redo this on
       continue" instruction, so a resumed turn picks up where it stopped
       instead of re-exploring. Empty on a clean stop or when
       Cfg.DisableProgressLedger. *)
    LedgerSummary: string;
  end;

type
  PToolLoopConfig = ^TToolLoopConfig;

{ The BackgroundDrainKey of the dispatch in flight on the calling thread,
  '' outside one. spawn_background stamps each job with it so a gateway,
  which runs many sessions through one registry, delivers each job's result
  to the session that started it. }
function CurrentDispatchDrainKey: string;

(* The conversation the dispatch in flight on the calling thread belongs
   to: the loop's SteeringKey, which every surface sets to the session id
   (the gateway to X-PasClaw-Session, the CLI to its session), else its
   BackgroundDrainKey. '' outside a tool loop's own dispatch, or for a
   loop that names no conversation. *)
function CurrentDispatchSessionKey: string;

(* True when the loop whose dispatch is in flight on the calling thread has
   been told to stop: its ShouldCancel says so (the operator pressed Stop,
   the client went away). False outside a dispatch, or for a loop with no
   ShouldCancel. A tool that waits a long time on other work -- `spawn`,
   waiting on its subagent -- asks this so it stops with its turn instead
   of holding the turn until that work is done. *)
function CurrentDispatchCancelled: Boolean;

(* The mode of the loop whose dispatch is in flight on the calling thread;
   pmBuild outside one. *)
function CurrentDispatchMode: TPasClawMode;

(* True when that loop is refusing mutating tools right now: plan mode, or
   SPACE mode before its plan is written -- the two conditions LoopAdmits
   tests, read the same way on the same thread. False outside a dispatch.
   `spawn` asks, so a subagent never gets more than the turn that starts
   it: under a read-only turn the child runs in plan mode. *)
function CurrentDispatchReadOnly: Boolean;

(* The system prompt that loop is running with at this moment -- a
   compaction made earlier in the turn has folded its summary in -- or ''
   outside a tool loop's own dispatch. Read with
   PasClaw.Agent.Compact.CompactionSummaryBlock by a tool that hands the
   conversation on (spawn's `context`). *)
function CurrentDispatchSystemPrompt: string;

(* The tools the plan and SPACE gates let through although they are
   mutating: the ones that start or continue a subagent. They do not need
   the gate because they carry it -- each reads CurrentDispatchReadOnly and
   runs its child in plan mode under such a turn, where the same gate
   refuses the child's own mutating calls. *)
function IsModeCarryingSpawnTool(const Name: string): Boolean;

(* A name for the turn (one RunToolLoop) whose dispatch is in flight on the
   calling thread: the same for every call that turn makes, different for
   the next turn and after a restart. '' outside a tool loop's dispatch.
   The desktop's screen tools send it with each request, so the desktop
   can tell the person's input before a turn began working its screen
   from input while it is. *)
function CurrentDispatchTurnId: string;

(* Ask the operator about the call dispatching on this thread, exactly as a
   permissions "ask" rule would -- the same question, the same "allow for
   this session" memory (keyed by tool and resource), the same refusals --
   but with a reason the tool writes itself. For a tool that can only say
   what a call would do once it has looked: the desktop's screen tools
   find the control first, and ask about that control. True = allowed;
   False with Refusal, the text the model reads as the tool's result.
   Outside a tool loop's dispatch there is nobody to ask: False. *)
function DispatchAskOperator(const ToolName, ArgsJSON, Reason: string;
  out Refusal: string): Boolean;

type
  (* Told about a tool call that ran and did not fail, on the dispatching
     thread while the call is still current -- so CurrentDispatchSessionKey
     answers for it. For a side effect that follows a successful call (a
     file written into a project's app links the conversation to the
     project); it must be cheap and must not raise. Refused calls and
     failed ones are not reported. *)
  TToolDispatchedHook = procedure(const ToolName, ArgsJSON: string);

var
  OnToolDispatched: TToolDispatchedHook = nil;

(* The conversation of the turn dispatching on this thread, for a tool that
   reads the work so far rather than the outside world -- the advisor, which
   hands it to a second model. Hist is a copy of the loop's running history:
   the turn's messages up to and including the assistant message that made
   the call. Results of the calls in that same round are not in it yet.

   False, with Hist empty, outside a tool loop's own dispatch: an
   execute_code script's RPC call, a workflow step, an MCP client, a test
   calling RunTool directly. Those have no conversation to hand over. *)
function CurrentDispatchHistory(out Hist: TMessageArray): Boolean;

(* Count one more use of Key in the turn dispatching on this thread and
   return the new count -- 1 the first time. A turn is one RunToolLoop call:
   the next user message starts at zero again, and a subagent's loop counts
   on its own. Calls running side by side in one parallel batch each count
   once. 0 outside a tool loop's own dispatch (see CurrentDispatchHistory).
   For a tool with a per-turn budget: the advisor's max_calls_per_turn. *)
function BumpTurnCounter(const Key: string): Integer;

(* The mode a conversation is in now: the mode of the turn it started
   most recently (RunToolLoop notes it under the loop's SteeringKey).
   Fallback when it has started none in this process. What a background
   script's tool calls are gated by -- a chat switched to plan mode after
   the script was sent away refuses what a plan-mode turn would. *)
function SessionModeNow(const Key: string; Fallback: TPasClawMode): TPasClawMode;
procedure NoteSessionMode(const Key: string; Mode: TPasClawMode);

{ An IToolDispatcher applying this loop's gates (see PasClaw.Tools.Registry.
  IToolDispatcher). The RPC path obtains one via GCaptureDispatcher inside a
  dispatch; this is the direct constructor for tests. }
function MakeLoopDispatcher(const Cfg: TToolLoopConfig): IToolDispatcher;

function RunToolLoop(const Cfg: TToolLoopConfig;
                     var Messages: array of TMessage;
                     out Loop: TToolLoopResult): Boolean;

(* Turns running in this process right now: RunToolLoop calls, a
   subagent's own loop included. *)
function ActiveToolLoops: Integer;

(* For work no turn may see half done (the gateway taking an MCP server's
   tools back): when no turn runs, holds new ones off -- RunToolLoop waits
   -- until ReleaseToolLoops, and returns True. False, nothing held, while
   a turn runs or another hold is on. Counting is not enough: a turn can
   start between a check of ActiveToolLoops and the work. *)
function TryHoldToolLoops: Boolean;
procedure ReleaseToolLoops;

(* For a runtime workspace switch. A turn that is not pinned to a
   workspace (SetThreadWorkspace) -- a chat, an MCP ask -- resolves its
   memory, sessions and sandbox through the ACTIVE one on every call, so
   a switch under it would land the rest of its work in the other
   workspace. Pinned work (board jobs, standing agents and their teams,
   cron, background subagents) keeps its own and does not count. When no
   such turn runs, holds new ones off -- RunToolLoop waits -- until
   ReleaseWorkspaceSwitch, and returns True; False, nothing held, while
   one runs or another hold is on. *)
function TryHoldWorkspaceSwitch: Boolean;
procedure ReleaseWorkspaceSwitch;

type
  TToolLoopsIdleHook = procedure of object;

var
  (* Called when the last running turn ends -- the count drops to 0 --
     on that turn's thread, after its loop returned. For work that must
     wait until no turn runs: the gateway applies MCP server changes here,
     so a turn never sees a server's tools change under it. Exceptions
     are caught. Set and cleared by its owner; nil when nobody waits. *)
  OnToolLoopsIdle: TToolLoopsIdleHook = nil;

(* The compaction options a loop calling Model on Provider runs with,
   CompactModel writing the summary on the same provider ('' = Model):
   Opts resolved (ResolveCompactOptions) against the windows Provider's
   model list or its overflow refusal gave
   (PasClaw.Providers.Models.KnownContextWindow; Provider is the entry
   name, PasClaw.Providers.Intf.ProviderEntryName). Opts.WindowTokens,
   the operator's context_window, wins -- except where the server's own
   refusal said less, which is the limit it enforces. What the loop runs
   every iteration, and what /v1/context reports. *)
function ResolveLoopCompactOptions(const Opts: TCompactOptions;
                                   const Provider, Model, CompactModel: string): TCompactOptions;

{ The textual result of a finished loop. Loop.Content is the final assistant
  text, but it is EMPTY when the loop ended on a tool-call round or hit
  MaxIterations without a closing text turn -- which makes a subagent's
  spawn_wait return a bare "(no output)" even though the job ran. Fall back to
  the last non-empty assistant text in history, then to a clear note explaining
  there was no final answer (so callers never surface emptiness as success). }
function LoopResultText(const Loop: TToolLoopResult): string;

const
  (* What the model is told on the step-limit wrap-up call. It rides as a
     trailing user message on that one request and is never kept in the
     history. Exported so tests assert on it rather than on a copy. *)
  AnnouncedStepMaxChars = 160;
  (* The one user message the loop adds after a reply that only announced
     its next step (AnnouncesNextStep). It must never trap a model that was
     in fact done: answering is always allowed. *)
  AnnouncedStepNudgeText =
    '[You said what you would do next but called no tool, so nothing ' +
    'happened and the turn would end here. If that step still needs doing, ' +
    'do it now with a tool call. If the task is finished, give your final ' +
    'answer instead.]';
  LimitWrapUpInstruction =
    '[step limit reached] You have used every tool step allowed for this ' +
    'turn, so no more tools can run now. Do not call any tools. Reply with ' +
    'a short summary: what you completed, what is still unfinished, and ' +
    'the exact next step to take when the work continues.';

{ Build the operator-facing "stopped at the tool-iteration limit" notice
  from a finished loop result, or '' when the loop did NOT hit the cap (so
  callers can append it unconditionally). MaxIter is the configured cap;
  HowToRaise is a surface-specific hint for lifting it (e.g.
  '--max-iter on `pasclaw serve`', or '' to omit that clause).

  Resumable says whether THIS caller carries conversation history forward:
    True  (interactive CLI, session-backed TUI, gateway clients that resend
          the message array) -> "reply continue to resume from here".
    False (one-shot CLI without --session, the line-based TUI that rebuilds
          the history from the current input each turn) -> there is nothing
          to resume into, so the notice tells the user to raise the cap and
          re-run instead of promising a continue that would start fresh. }
function FormatMaxIterNotice(const Loop: TToolLoopResult; MaxIter: Integer;
                            const HowToRaise: string; Resumable: Boolean): string;

(* True when Reply reads as the model saying what it will do next rather
   than answering: one short line (at most AnnouncedStepMaxChars, no line
   break, no question, one sentence) that opens the way an announcement
   does -- "Now", "Next", "Let me", "Let's", "I'll", "I will", "I'm going
   to", "Then", "On to", "Moving on" -- and ends in ".", ":" or "...".
   A line that says something is finished ("done", "complete", "pass",
   "works", "fixed", "ready", ...) is not one, nor "Let me know ...".
   Pure, for the test; the loop also asks that the turn has run tools. *)
function AnnouncesNextStep(const Reply: string): Boolean;

(* What of the turn's counters is not in the session yet: TotalUsage,
   ToolCallsDispatched and TruncatedBytesSaved minus what
   Cfg.OnRunningStats already persisted while the turn ran. What the end
   of a turn adds to meta.stats -- all of it when there was no callback. *)
procedure UnpersistedTurnStats(const Loop: TToolLoopResult; out Usage: TUsageInfo;
                               out ToolCalls, TruncatedBytes: Int64);

{ The same idea for a loop an operator stopped: the notice to append when
  Cfg.ShouldCancel said yes, and '' when it did not (so callers can append
  it unconditionally, like the one above).

  Kept apart from the max-iteration notice on purpose. Both stops leave the
  work unfinished, but they mean opposite things to whoever reads them: the
  cap says "it needed more room, give it more", and this says "you stopped
  it, nothing is wrong". Telling an operator who just hit pause to raise a
  limit would be nonsense, and dressing a deliberate stop up as a failure
  sends people looking for a bug that is not there.

  HowToResume is the surface's own wording for starting again (e.g.
  '`pasclaw team resume`'), or '' to leave the clause off. }
function FormatCancelledNotice(const Loop: TToolLoopResult;
                               const Why, HowToResume: string): string;

{ Shrink a tool-call's JSON arguments for REPLAY in history: any top-level
  string value longer than Threshold bytes is replaced with a short "<elided
  N bytes ...>" stub, keeping small fields (path, flags) intact. Used to stop
  a model's own large write_file/apply_patch content from being re-shipped
  verbatim on every subsequent turn (measured: a 24 KB index.html write
  ballooned each later request by ~27 KB). Returns the input unchanged when
  it is already small, unparseable, or has no oversized string field. The
  live tool DISPATCH always uses the original arguments -- only the copy kept
  in message history is shrunk. Exposed for tests. }
function ElideLargeToolArgs(const ArgsJSON: string; Threshold: Integer): string;

type
  (* Late-bound hook so PasClaw.Tools.ToolLoop doesn't have to
     `uses` PasClaw.Agent.SubagentBg (which itself calls
     RunToolLoop -- a circular dep). The background-subagent unit
     assigns this in its initialization. Returns a formatted
     "[background subagent results]" block when one or more jobs
     bound to Key have finished since the last drain, '' otherwise.
     MaxChars bounds the total block size. *)
  TBackgroundDrainFn = function(const Key: string; MaxChars: Integer): string;

var
  GBackgroundDrainHook: TBackgroundDrainFn = nil;

type
  { A batch is indices into the round's ToolCalls; the array is the
    round's execution plan. In the interface because the partitioner
    below is exported for tests. }
  TToolBatch      = array of Integer;
  TToolBatchArray = array of TToolBatch;

{ Partition a round's calls into batches that may run together. Public for
  tests: which tools share a batch is a correctness property (a writer in a
  shared batch is a data race), and asserting the flags that feed the
  decision is weaker than asserting the decision. }
function PartitionToolBatches(const Calls: array of TToolCall;
                              Reg: TToolRegistry): TToolBatchArray;

{ Copy of Hist with the current date/time appended to the trailing user
  message; the input is never mutated. Public for tests -- WHERE the clock
  lands is the part with a cost attached (the system block carries the
  cache_control breakpoint), so it is worth asserting rather than assuming. }
function HistWithTurnClock(const Hist: TMessageArray;
                           const Stamp: string): TMessageArray;

(* Record Stamp as the clock of the latest non-empty user message when it
   has none yet (TMessage.Clock). A message already sent keeps the clock
   it went out with, so a later turn sends it byte for byte as before.
   The loop calls this on the history it persists, before each call. *)
procedure StampTurnClock(var Hist: TMessageArray; const Stamp: string);

(* Did the provider itself refuse, as opposed to the model answering?

   StatusCode is the signal rather than sniffing the text: providers set
   200 on success, -1 on socket/TLS/DNS failure, and the real code on an
   HTTP error. 0 means a provider that never sets it, so it is not
   treated as a failure. On refusal the loop's Content carries the
   provider's own message, which is the only useful thing to say -- and
   which is not a reply, so a caller must not keep it as one. *)
function ProviderRefused(const Loop: TToolLoopResult; out Msg: string): Boolean;

{ Remove a turn-clock suffix, returning S unchanged when there is none.

  Anything that asserts on the exact text a provider received now has to cope
  with the stamp: it is appended to the outbound copy, so a scripted or fake
  provider legitimately sees `body + clock`. Stripping through this function
  rather than hand-matching the format keeps the shape defined in exactly one
  place -- a test that spells it out itself silently rots the day the format
  moves. }
function StripTurnClock(const S: string): string;

(* SP without the turn's volatile parts (the working state, the working
   directory's listing), which go in Moved: the system prompt a call-note
   provider (ICallNote) is sent, with Moved for its call note. Public so a
   side call that wants the turn's cached prefix (the gateway's next-prompt
   suggestion) can send the same prompt. *)
function WithoutTurnVolatile(const SP: string; out Moved: string): string;

implementation

uses
  SyncObjs,                 { TCriticalSection -- TDispatchTurn's counters }
  DateUtils,                { MilliSecondOfTheDay -- a turn's id }
  PasClaw.Logger,
  PasClaw.JSON,
  PasClaw.Hashline,
  PasClaw.Tools.Types,
  PasClaw.Tools.OutputCache,
  PasClaw.Tools.ReadTrack,  { repeat-read skip + the read-streak note }
  PasClaw.Condense.JSON,
  PasClaw.Promptware,       { injection scan on tool results -- chokepoint 1 }
  PasClaw.Tools.PlanWrite,  { ResolvePlanPath -- the SPACE-mode gate key }
  PasClaw.Agent.Verify,     { held-out scenarios after the final answer }
  PasClaw.Agent.Guide,      { guided runs: rules, the finish gate, the self-review }
  PasClaw.Tools.Sandbox,    { SetThreadSandboxWorkspace -- Cfg.Workspace per dispatch;
                              CurrentWorkspace -- the scenarios' cwd }
  PasClaw.Shell.Backend,    { SetThreadShellSessionId -- Cfg.ShellSessionId per dispatch }
  PasClaw.Utils,            { NowStampWithZone -- the per-turn clock }
  PasClaw.Providers.Models, { KnownContextWindow / NoteContextLimit -- compaction's window }
  PasClaw.Session.Store,    { IsSafeSessionId -- whether a loop has a saved record to point at }
  PasClaw.Workspaces,       { ThreadWorkspace -- whether a loop is pinned (TryHoldWorkspaceSwitch) }
  PasClaw.Otel;             (* agent.turn / chat / execute_tool spans.
                               All helpers are no-ops when OTel is
                               disabled, so the wiring costs ~5 ns per
                               call in the default-off shape. *)

type
  { Passes a streamed round's text on to Cfg.OnTextDelta and keeps it, so
    the round's end knows what was already shown. }
  TLoopTextStreamer = class
    Fn, ThoughtFn: TToolLoopTextDeltaFn;
    Text: string;            { the text passed to Fn this round }
    Thought: Boolean;        { thinking passed to ThoughtFn this round }
    ThoughtText: string;     { that thinking }
    procedure OnChunk(const C: TStreamChunk);
  end;

procedure TLoopTextStreamer.OnChunk(const C: TStreamChunk);
begin
  if C.Text = '' then Exit;
  if (C.Kind = 'text') and Assigned(Fn) then
  begin
    Fn(C.Text, Text = '');
    Text := Text + C.Text;
  end
  else if (C.Kind = 'thinking') and Assigned(ThoughtFn) then
  begin
    ThoughtFn(C.Text, not Thought);
    Thought := True;
    ThoughtText := ThoughtText + C.Text;
  end;
end;

type
  (* What a tool can learn about the turn it runs in (CurrentDispatchHistory,
     BumpTurnCounter). One per RunToolLoop call, owned by it.

     Hist points at RunToolLoop's own history variable rather than holding a
     copy, so a turn that never calls such a tool pays nothing. Reading it
     from a tool is safe because nothing writes the history while tools run:
     the loop thread either runs the call itself or waits for the batch's
     workers, and appends results only after they have all joined. *)
  TDispatchTurn = class
  private
    FLock: TCriticalSection;
    FCounts: TStringList;    { Key=count, guarded by FLock: parallel workers bump it }
  public
    Hist: ^TMessageArray;
    SysPrompt: ^string;      { the loop's live system prompt; CurrentDispatchSystemPrompt }
    Id: string;              { CurrentDispatchTurnId }
    constructor Create;
    destructor Destroy; override;
    function Bump(const Key: string): Integer;
  end;

var
  GTurnSeq: Integer = 0;

constructor TDispatchTurn.Create;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FCounts := TStringList.Create;
  { The millisecond of the day keeps a restarted process's turns apart
    from the ones a desktop may still remember. }
  { AtomicIncrement is dcc64's intrinsic; FPC spells it InterlockedIncrement. }
  Id := 't' + IntToHex(MilliSecondOfTheDay(Now) and $FFFFFF, 6) + '-' +
        IntToStr({$IFDEF FPC}InterlockedIncrement(GTurnSeq){$ELSE}AtomicIncrement(GTurnSeq){$ENDIF});
end;

destructor TDispatchTurn.Destroy;
begin
  FCounts.Free;
  FLock.Free;
  inherited Destroy;
end;

function TDispatchTurn.Bump(const Key: string): Integer;
begin
  FLock.Acquire;
  try
    Result := StrToIntDef(FCounts.Values[Key], 0) + 1;
    FCounts.Values[Key] := IntToStr(Result);
  finally
    FLock.Release;
  end;
end;

type
  { Per-call work unit. The same record is filled in by a worker thread
    (parallel) or by an inline call (serial), then read by the main
    loop to append the tool_result to history. Workers never touch the
    history array directly -- race-free by construction. }
  TToolCallDispatch = record
    Call:       TToolCall;
    { The turn this call belongs to, published to the handler's thread for
      CurrentDispatchHistory / BumpTurnCounter. nil on the paths that have
      no turn (the script RPC and workflow dispatchers). }
    Turn:       TDispatchTurn;
    ResultText: string;
    Err:        string;
    { Set True when a BeforeToolCall hook short-circuited the tool;
      ResultText holds the synthetic answer. Workers check this and
      skip dispatch -- the synthetic result is what gets appended to
      history. }
    Cancelled:  Boolean;
    { Set True when a gate (plan / space mode, a permission rule, a declined
      ask) refused the call. ResultText then holds the refusal, Err stays
      empty -- right for the model, which should read why; a caller that
      chains results (a workflow) reads this to stop instead. }
    Refused:    Boolean;
  end;
  PToolCallDispatch = ^TToolCallDispatch;

  { Worker thread that runs one tool call's PreflightToolCall +
    Registry.RunTool + hashline retry logic, writes the result back
    into a TToolCallDispatch slot, exits. FreeOnTerminate is False --
    the main thread WaitFor's then Free's each worker in array order. }
  TToolCallWorker = class(TThread)
  private
    FCfg:  TToolLoopConfig;
    FSlot: PToolCallDispatch;
  protected
    procedure Execute; override;
  public
    constructor Create(const ACfg: TToolLoopConfig; ASlot: PToolCallDispatch);
  end;


{ Provider error classes worth retrying on a fallback: network/TLS
  errors (StatusCode <= 0 -- provider couldn't talk to the upstream),
  request-timeout (408), rate-limit (429), and any 5xx. Anything
  else (4xx auth / invalid request) is a configuration bug the
  fallback wouldn't fix. }
function IsRetryableStatus(Status: Integer): Boolean;
begin
  Result := (Status <= 0) or (Status = 408) or (Status = 429) or
            ((Status >= 500) and (Status < 600));
end;

{ Statuses where the SERVER explicitly said "try again": request timeout,
  rate limit, and 5xx. Narrower than IsRetryableStatus on purpose -- that one
  also accepts status <= 0, which covers permanent local misconfiguration as
  readily as a transient socket reset, and retrying a relay with no gateway
  just delays the same answer. Fallbacks remain the answer for "this provider
  is down". }
function IsTransientHttpStatus(Status: Integer): Boolean;
begin
  Result := (Status = 408) or (Status = 429) or
            ((Status >= 500) and (Status < 600));
end;

(* A call that got no answer (status <= 0) because the connection stalled
   or broke on the way, not because nothing could be sent: the read waited
   past its limit (libcurl's "Operation too slow", Indy's read timeout), the
   peer reset or closed the connection mid-answer, the TLS stream ended
   early. Asking again is worth it -- the same request usually goes through.
   A refusal that will repeat (no TLS handler, an unknown host, a relay with
   no gateway, connection refused) is not in the list: retrying it only
   delays the same answer. Status > 0 is never a transport failure. *)
function IsTransientTransportFailure(Status: Integer; const Text: string): Boolean;
const
  Marks: array[0..17] of string = (
    'too slow', 'timed out', 'timeout', 'time-out',
    'connection reset', 'reset by peer', 'econnreset', '# 10054', '# 104',
    'connection closed', 'closed gracefully', 'broken pipe', 'unexpected eof',
    'empty reply', 'transfer closed', 'recv failure', 'send failure',
    'stream broke off');
var
  L: string;
  i: Integer;
begin
  Result := False;
  if Status > 0 then Exit;
  L := LowerCase(Text);
  for i := Low(Marks) to High(Marks) do
    if Pos(Marks[i], L) > 0 then Exit(True);
end;

(* One provider call, streamed when the loop streams and the provider can,
   with nothing shown: the bytes keep the connection alive while a long
   answer is written. For a retry or a fallback, which answers in place of
   what a stream may already have shown. *)
(* SP (the persistent prompt Base plus this iteration's folds) with the
   ledger right after Base -- where the fold always went, ahead of the
   recovery nudge, the background results and the steering. *)
function WithLedger(const SP, Base, Ledger: string): string;
var
  Tail: string;
begin
  if Ledger = '' then Exit(SP);
  if Copy(SP, 1, Length(Base)) <> Base then
  begin
    Result := SP;
    if Result <> '' then Result := Result + sLineBreak + sLineBreak;
    Exit(Result + Ledger);
  end;
  Tail := Copy(SP, Length(Base) + 1, MaxInt);
  Result := Base;
  if Result <> '' then Result := Result + sLineBreak + sLineBreak;
  Result := Result + Ledger;
  if (Tail <> '') and (Copy(Tail, 1, Length(sLineBreak)) <> sLineBreak) then
    Result := Result + sLineBreak + sLineBreak;
  Result := Result + Tail;
end;

(* SP without the parts that change from turn to turn -- the working-state
   block (WorkingStateHeader and its lines) and the working directory's
   listing (the WorkspaceListingLabel line) -- which are put in Moved,
   for the call note. Anything else stays where it is. Trimmed, so the
   blank line a block was joined with does not stay behind either: the
   prompt reads the same whether this turn had a working state or not. *)
function WithoutTurnVolatile(const SP: string; out Moved: string): string;
var
  L: TStringList;
  i: Integer;
  Line: string;
  InState: Boolean;

  procedure Take(const S: string);
  begin
    if Moved <> '' then Moved := Moved + sLineBreak;
    Moved := Moved + S;
  end;

begin
  Moved := '';
  if (Pos(WorkingStateHeader, SP) = 0) and (Pos(WorkspaceListingLabel, SP) = 0) then
    Exit(Trim(SP));
  L := TStringList.Create;
  try
    L.Text := SP;
    InState := False;
    i := 0;
    while i < L.Count do
    begin
      Line := L[i];
      if InState and ((Copy(Line, 1, 17) = 'Recently edited: ') or
                      (Copy(Line, 1, 12) = 'Last shell: ') or
                      (Copy(Line, 1, 17) = 'Last tool error: ')) then
      begin
        Take(Line);
        L.Delete(i);
        Continue;
      end;
      InState := False;
      if Line = WorkingStateHeader then
      begin
        if Moved <> '' then Take('');
        Take(Line);
        L.Delete(i);
        InState := True;
        Continue;
      end;
      if Copy(Line, 1, Length(WorkspaceListingLabel)) = WorkspaceListingLabel then
      begin
        if Moved <> '' then Take('');
        Take('The working directory''s t' + Copy(Line, 2, MaxInt));
        L.Delete(i);
        Continue;
      end;
      Inc(i);
    end;
    Result := Trim(L.Text);
  finally
    L.Free;
  end;
end;

(* The call note: the turn's volatile prompt parts, its clock and the
   progress ledger, a blank line apart. *)
function JoinCallNote(const Volatile, Clock, Ledger: string): string;
begin
  Result := Volatile;
  if Trim(Clock) <> '' then
  begin
    if Result <> '' then Result := Result + sLineBreak + sLineBreak;
    Result := Result + '[current date/time: ' + Clock + ']';
  end;
  if Ledger <> '' then
  begin
    if Result <> '' then Result := Result + sLineBreak + sLineBreak;
    Result := Result + Ledger;
  end;
end;

{ Hist and Opts for a call to P: the note shape when P takes a call note. }
procedure CallShape(const P: ILLMProvider;
                    const PlainHist, NoteHist: TMessageArray;
                    const PlainOpts, NoteOpts: TChatOptions;
                    out Hist: TMessageArray; out Opts: TChatOptions);
begin
  if ProviderTakesCallNote(P) then
  begin
    Hist := NoteHist;
    Opts := NoteOpts;
  end
  else
  begin
    Hist := PlainHist;
    Opts := PlainOpts;
  end;
end;

function QuietProviderCall(const Cfg: TToolLoopConfig; P: ILLMProvider;
                           const Hist: array of TMessage;
                           const Tools: array of TToolDefinition;
                           const Model: string;
                           const Options: TChatOptions): TLLMResponse;
begin
  if (not Cfg.NoStreamCalls) and P.SupportsStreaming then
    Result := P.ChatStream(Hist, Tools, Model, Options, nil)
  else
    Result := P.Chat(Hist, Tools, Model, Options);
end;

const
  DefaultProviderRetryMaxWaitMs = 60000;

{ Sleep Ms, in short slices, and stop early when the loop is cancelled.
  False when it was. A wait a provider asked for can be most of a
  minute; Stop must not sit behind it. }
function WaitUnlessCancelled(const Cfg: TToolLoopConfig; Ms: Integer): Boolean;
var
  Slice: Integer;
begin
  Result := True;
  while Ms > 0 do
  begin
    if Assigned(Cfg.ShouldCancel) and Cfg.ShouldCancel() then Exit(False);
    if Ms > 200 then Slice := 200 else Slice := Ms;
    Sleep(Slice);
    Dec(Ms, Slice);
  end;
end;

function IsPatchFormatError(const Err: string): Boolean;
var
  L: string;
begin
  L := LowerCase(Err);
  Result := (Pos('patch parse:', L) > 0) or
            (Pos('patch preflight:', L) > 0) or
            (Pos('unsupported inline payload token', L) > 0);
end;

function NormalizePatchForCompare(const S: string): string;
var
  i: Integer;
  C: Char;
begin
  Result := '';
  SetLength(Result, Length(S));
  for i := 1 to Length(S) do
  begin
    C := S[i];
    if (C <> #13) and (C <> #10) and (C <> #9) and (C <> ' ') then
      Result[i] := C
    else
      Result[i] := #0;
  end;
  Result := StringReplace(Result, #0, '', [rfReplaceAll]);
end;

function CanonicalizeHashlinePatch(const Patch: string;
                                   out Canonical: string;
                                   out HasUnsupportedTokens: Boolean): Boolean;
var
  Sections: THLSectionArray;
  ParseErr: string;
  i, j: Integer;
  E: THLEdit;
  Sb: TStringBuilder;
begin
  Canonical := '';
  HasUnsupportedTokens := False;
  if not ParseHashlinePatch(Patch, Sections, ParseErr) then Exit(False);
  Sb := TStringBuilder.Create;
  try
    for i := 0 to High(Sections) do
    begin
      if i > 0 then Sb.Append(#10);
      if Sections[i].HasFileHash then
        Sb.Append(FormatHashlineHeader(Sections[i].Path, Sections[i].FileHash))
      else
        Sb.Append(HL_FILE_PREFIX + Sections[i].Path);
      Sb.Append(#10);
      for j := 0 to High(Sections[i].Edits) do
      begin
        E := Sections[i].Edits[j];
        Sb.Append(IntToStr(E.Anchor.LineNum)).Append(HL_LINE_BODY_SEP).Append(#10);
        case E.PayloadKind of
          hpkReplace: Sb.Append(HL_PAYLOAD_REPLACE);
          hpkAbove:   Sb.Append(HL_PAYLOAD_ABOVE);
          hpkBelow:   Sb.Append(HL_PAYLOAD_BELOW);
        else
          HasUnsupportedTokens := True;
          Sb.Append(HL_PAYLOAD_REPLACE);
        end;
        Sb.Append(E.Text).Append(#10);
      end;
    end;
    Canonical := Sb.ToString;
  finally
    Sb.Free;
  end;
  Result := True;
end;

function PreflightToolCall(const Name, ArgsJSON: string; out Err: string): Boolean;
var
  Obj: TJsonObject;
  Patch, VErr: string;
begin
  Result := True;
  Err := '';
  { edit_file (canonical) + fs_edit_hashline (back-compat alias) can carry a
    hashline patch; str-replace calls have no `patch` key and fall through
    the `Patch = ''` guard below untouched. }
  if (Name <> 'edit_file') and (Name <> 'fs_edit_hashline') then Exit;
  Obj := TJsonObject.Parse(ArgsJSON);
  if Obj = nil then
  begin
    Err := 'invalid JSON arguments for edit_file';
    Exit(False);
  end;
  try
    Patch := Obj.GetStr('patch', '');
  finally
    Obj.Free;
  end;
  if Patch = '' then Exit;
  if not ValidateHashlinePatchGrammar(Patch, VErr) then
  begin
    Err := 'patch preflight: ' + VErr + ' (remediation: regenerate patch with ¶path#hash header, anchor line like "N:" or "N-M:", then payload lines prefixed by |/↑/↓ only)';
    Exit(False);
  end;
end;

function MakeAssistantWithToolCalls(const Content: string;
                                    const Calls: array of TToolCall): TMessage;
var
  i: Integer;
begin
  Result.Role       := mrAssistant;
  Result.Content    := Content;
  Result.Name       := '';
  Result.ToolCallId := '';
  SetLength(Result.ToolCalls, Length(Calls));
  for i := 0 to High(Calls) do Result.ToolCalls[i] := Calls[i];
  Result.Thinking := '';
  Result.ReasoningCarry := '';
end;

(* The stream's response is given up -- it failed, or said nothing, and a
   retry or a fallback is asked instead. Whatever thinking the stream
   showed is not the round's any more: the listener is told at once, with
   an empty piece marked First ("this round's thinking starts over"), so a
   reader does not watch a failed attempt's thinking while the next one
   runs, and it is forgotten here: from now on StreamedThought holds
   thinking only while the stream's own response is the one that answers,
   so it can neither be kept as another attempt's thinking nor make that
   attempt's own look already shown. *)
procedure RetractStreamedThought(const Cfg: TToolLoopConfig;
                                 var StreamedThought: string);
begin
  if StreamedThought = '' then Exit;
  StreamedThought := '';
  if Assigned(Cfg.OnThoughtDelta) then Cfg.OnThoughtDelta('', True);
end;

function MakeToolResult(const ToolCallId, Content: string): TMessage;
begin
  Result := MakeMessage(mrTool, Content);
  Result.ToolCallId := ToolCallId;
end;

function ElideLargeToolArgs(const ArgsJSON: string; Threshold: Integer): string;
var
  Obj: TJsonObject;
  Keys: TStringList;
  i: Integer;
  K, V: string;
  Changed: Boolean;
begin
  Result := ArgsJSON;
  { Cheap-out: if the whole arg blob is under the threshold, no single
    string field can exceed it either. }
  if Length(ArgsJSON) <= Threshold then Exit;
  Obj := TJsonObject.Parse(ArgsJSON);
  if Obj = nil then Exit;   { not an object / malformed -- leave verbatim }
  try
    Changed := False;
    Keys := Obj.Keys;
    try
      for i := 0 to Keys.Count - 1 do
      begin
        K := Keys[i];
        { NEVER elide fields a post-dispatch consumer parses back out of the
          replayed/persisted history: `patch` (Session.Store working-state +
          the web UI's apply_patch file list read the envelope from it) and
          `command` (working-state's LastShell). They're normally small; the
          bloat we're targeting is the `content` blob of a big write_file. }
        if SameText(K, 'patch') or SameText(K, 'command') then Continue;
        { GetStr returns '' for non-string values (numbers, bools, nested
          objects), so only large STRING fields -- content / new_text / code
          -- are ever elided; path and flags survive. }
        V := Obj.GetStr(K, '');
        if Length(V) > Threshold then
        begin
          Obj.PutStr(K, Format('<elided: %d bytes; call read_file to get the current content>',
                               [Length(V)]));
          Changed := True;
        end;
      end;
    finally
      Keys.Free;
    end;
    if Changed then Result := Obj.ToJSON;
  finally
    Obj.Free;
  end;
end;

function ArgPathField(const ArgsJSON: string): string;
{ The `path` string field of a tool-call's JSON args, or '' when absent /
  unparseable. Self-contained so the supersession helpers below don't depend
  on LedgerArg (defined later in the unit). }
var
  Obj: TJsonObject;
begin
  Result := '';
  Obj := TJsonObject.Parse(ArgsJSON);
  if Obj = nil then Exit;
  try Result := Obj.GetStr('path', ''); finally Obj.Free; end;
end;

function ToolCallNameForId(const Hist: TMessageArray; const CallId: string;
                           out Path: string): string;
{ Find the tool_call with Id=CallId across Hist's assistant turns; return its
  tool name and (out) its `path` argument. '' name when not found. }
var
  i, k: Integer;
begin
  Result := ''; Path := '';
  if CallId = '' then Exit;
  for i := 0 to High(Hist) do
    if Hist[i].Role = mrAssistant then
      for k := 0 to High(Hist[i].ToolCalls) do
        if Hist[i].ToolCalls[k].Id = CallId then
        begin
          Result := Hist[i].ToolCalls[k].Func.Name;
          Path := ArgPathField(Hist[i].ToolCalls[k].Func.Arguments);
          Exit;
        end;
end;

{ Run one tool call: PreflightToolCall → Registry.RunTool → fs_edit_hashline
  retry on format errors. Writes ResultText / Err into the dispatch slot.
  Pure with respect to shared state (uses per-call HTTP clients, reads
  the registry's name table read-only, calls thread-safe LogWarn), so it
  is safe to call from a worker thread alongside other DispatchOneToolCall
  invocations against different ToolCall inputs. Callers fire
  OnToolCall / OnToolResult on the main thread before / after; we
  deliberately don't invoke them in here to keep the worker stateless
  with respect to the embedder's event-handler thread affinity. }
(* SPACE-mode gate state (docs/space-mode-plan.md).

   True = the plan exists, mutating tools may dispatch. A threadvar
   rather than a field because DispatchOneToolCall receives Cfg by
   const from two kinds of caller, and loop-scoped mutable state has
   no home in that signature. The threading works out exactly:

     - mutating tools dispatch SERIALLY on the loop thread (the
       parallel batch path is read-only tools on worker threads), so
       every gate READ happens on the thread that owns the flag;
     - plan_write is NoParallel (Tools.Types), so the gate WRITE
       happens on the loop thread too;
     - read-only tools never consult the gate, so the worker threads'
       own (default-False) instances are never read.

   RunToolLoop initialises it UNCONDITIONALLY at entry -- gateway
   handler threads are reused across requests, so a stale True from
   the previous request must never leak into a new session -- and
   restores the caller's value in its finally, so a nested loop (a
   subagent running in-thread, possibly under a different thread
   workspace) cannot clobber its parent's gate. Seeding is
   PlanFileHasContent -- PLAN.md present AND non-blank -- so a
   resumed session with a real plan starts unlocked, while an empty
   file left by a crash or a touch(1) does not wave everything
   through (Codex P2 on PR #595). Same precedent as
   SetThreadWorkspace. *)
threadvar
  GSpacePlanDone: Boolean;
  (* True while the call dispatching on this thread is one the operator
     was just shown and allowed because the ask-before level is "always".
     DispatchAskOperator reads it so a tool that asks its own question
     (the desktop's click and type) does not ask a second time about the
     call the person has that moment said yes to. Saved and restored
     around a dispatch like the two below; never set by a session allow
     or by a rule. *)
  GAlwaysAskAllowed: Boolean;
  (* The config of the dispatch in flight on this thread, published for
     the duration of the handler. Two readers: CaptureLoopDispatcher, so
     execute_code can hand its RPC server a dispatcher that applies these
     same gates; and CurrentDispatchDrainKey, so spawn_background can stamp
     a job with the session it must report back to. Borrowed pointer into
     RunToolLoop's frame; valid only while the handler runs, which is the
     only time it is read. *)
  GDispatchingCfg: PToolLoopConfig;
  { The turn of the dispatch in flight on this thread, beside the config
    above and with the same lifetime: set for the duration of the handler. }
  GDispatchingTurn: TDispatchTurn;
  (* The call dispatching on this thread, name and arguments, for the
     question the sandbox asks about it (InterpreterAskOnThisThread), and
     whether that question was already answered yes for this call: a
     script is checked more than once on its way to running. Same lifetime
     as the config above. *)
  GDispatchingName: string;
  GDispatchingArgs: string;
  GInterpreterAllowed: Boolean;

function CurrentDispatchDrainKey: string;
begin
  if GDispatchingCfg = nil then Result := ''
  else Result := GDispatchingCfg^.BackgroundDrainKey;
end;

function CurrentDispatchSessionKey: string;
begin
  if GDispatchingCfg = nil then Exit('');
  Result := GDispatchingCfg^.SteeringKey;
  if Result = '' then Result := GDispatchingCfg^.BackgroundDrainKey;
end;

function CurrentDispatchCancelled: Boolean;
begin
  Result := False;
  if (GDispatchingCfg = nil) or not Assigned(GDispatchingCfg^.ShouldCancel) then Exit;
  try
    Result := GDispatchingCfg^.ShouldCancel();
  except
    Result := False;
  end;
end;

function CurrentDispatchTurnId: string;
begin
  if GDispatchingTurn = nil then Result := ''
  else Result := GDispatchingTurn.Id;
end;

function CurrentDispatchMode: TPasClawMode;
begin
  if GDispatchingCfg = nil then Result := pmBuild
  else Result := GDispatchingCfg^.Mode;
end;

function CurrentDispatchReadOnly: Boolean;
begin
  Result := (GDispatchingCfg <> nil) and
            ((GDispatchingCfg^.Mode = pmPlan) or
             ((GDispatchingCfg^.Mode = pmSpace) and (not GSpacePlanDone)));
end;

function CurrentDispatchSystemPrompt: string;
var
  T: TDispatchTurn;
begin
  T := GDispatchingTurn;
  if (T = nil) or (T.SysPrompt = nil) then Result := ''
  else Result := T.SysPrompt^;
end;

function IsModeCarryingSpawnTool(const Name: string): Boolean;
begin
  Result := (Name = 'spawn') or (Name = 'spawn_background') or (Name = 'spawn_send');
end;

function CurrentDispatchHistory(out Hist: TMessageArray): Boolean;
var
  T: TDispatchTurn;
begin
  Hist := nil;
  T := GDispatchingTurn;
  Result := (T <> nil) and (T.Hist <> nil);
  if Result then Hist := Copy(T.Hist^, 0, Length(T.Hist^));
end;

function BumpTurnCounter(const Key: string): Integer;
begin
  if GDispatchingTurn = nil then Result := 0
  else Result := GDispatchingTurn.Bump(Key);
end;

{ True = proceed. False = refused; Refusal holds the tool result. }
(* Why a call needs the operator's say-so when no rule has spoken: a
   standing agent's tool (TTool.AskOutsideAgents) on an ordinary chat's
   turn, or a call the consent probe names on ANY turn. '' = it does not.
   A standing agent uses its own tools unasked -- starting the team was
   the say-so -- but what the probe guards (starting another team) is not
   one of them. *)
function OutsideAgentConsent(const Cfg: TToolLoopConfig;
  const ToolName, ArgsJSON: string): string;
var
  T: TTool;
  Obj: TJsonObject;
  Action: string;
begin
  Result := '';
  if (not IsAgentTurn) and (Cfg.Registry <> nil) and Cfg.Registry.Find(ToolName, T) and
     T.AskOutsideAgents then
  begin
    Action := '';
    try
      Obj := TJsonObject.Parse(ArgsJSON);
      try
        if Obj <> nil then Action := Trim(Obj.GetStr('action', ''));
      finally
        Obj.Free;
      end;
    except
      Action := '';
    end;
    if ToolName = 'agent' then
      Result := 'This chat wants to work with standing agents (agent ' + Action +
                ') -- creating them, messaging them, asking for decisions.'
    else
      Result := 'This chat wants to manage the project board (' + ToolName + ' ' +
                Action + ') -- the work a team''s agents do.';
    Result := Result + ' Allow for this session to stop being asked here; a ' +
              'permissions "allow" rule for "' + ToolName + '" stops it for good.';
    Exit;
  end;
  if Assigned(ConsentProbe) then Result := ConsentProbe(ToolName, ArgsJSON);
end;

(* The question itself, for a call no rule has already answered: the
   session's earlier "allow for this session" first, then the asker. *)
function AskOperatorFor(const Cfg: TToolLoopConfig;
  const ToolName, ArgsJSON, Res, Why: string; out Refusal: string): Boolean;
begin
  Result := True;
  Refusal := '';
  if SessionAllowed(Cfg.SteeringKey, ToolName, Res) then Exit;
  if not Assigned(Cfg.OnAsk) then
  begin
    Refusal := PermissionAskRefusal(ToolName, Res, True);
    Exit(False);
  end;
  case Cfg.OnAsk(ToolName, ArgsJSON, Res, Why) of
    aaAllowOnce: ;
    aaAllowSession: RememberSessionAllow(Cfg.SteeringKey, ToolName, Res);
    aaNobody:
      begin
        Refusal := PermissionAskRefusal(ToolName, Res, True);
        Result := False;
      end;
  else
    Refusal := PermissionAskRefusal(ToolName, Res, False);
    Result := False;
  end;
end;

function DispatchAskOperator(const ToolName, ArgsJSON, Reason: string;
  out Refusal: string): Boolean;
begin
  Refusal := '';
  { Ask-before "never": this is an optional ask, so it is skipped.
    "always": the gate has just asked about this very call. }
  if (AskBeforeLevel = abNever) or GAlwaysAskAllowed then Exit(True);
  if GDispatchingCfg = nil then
  begin
    Refusal := PermissionAskRefusal(ToolName, ResourceOf(ToolName, ArgsJSON), True);
    Exit(False);
  end;
  Result := AskOperatorFor(GDispatchingCfg^, ToolName, ArgsJSON,
                           ResourceOf(ToolName, ArgsJSON), Reason, Refusal);
end;

(* PasClaw.Tools.Sandbox.OnInterpreterAsk: with restrict_to_workspace on
   and the local backend, a script in a language the shell rules do not
   read, or a shell command that starts an interpreter, asks the operator.
   Asked as DispatchAskOperator asks, so it behaves as the other built-in
   questions do: "allow for this session" covers the same tool and
   resource again; a permissions "allow" rule does not answer it (the rule
   list is consulted before the tool runs, this inside it); ask-before
   "never" lets it through unasked and "always" has just asked about this
   very call; with nobody to ask it is refused. Outside a dispatch the
   call is named shell_exec, the commonest caller. *)
function InterpreterAskOnThisThread(const Question: string; out Refusal: string): Boolean;
var
  Tool: string;
begin
  Refusal := '';
  if GInterpreterAllowed then Exit(True);
  Tool := GDispatchingName;
  if Tool = '' then Tool := 'shell_exec';
  Result := DispatchAskOperator(Tool, GDispatchingArgs, Question, Refusal);
  if Result and (GDispatchingCfg <> nil) then GInterpreterAllowed := True;
end;

(* "Changes something", for the ask-before level "always": a registered
   tool that is not read-only -- the same line plan mode draws. A name
   the registry does not know is not asked about; it fails as "no such
   tool" a moment later. *)
function ToolChangesSomething(const Cfg: TToolLoopConfig; const ToolName: string): Boolean;
var
  T: TTool;
begin
  Result := (Cfg.Registry <> nil) and Cfg.Registry.Find(ToolName, T) and
            (T.Category = tcMutating);
end;

function PermissionGate(const Cfg: TToolLoopConfig; const ToolName, ArgsJSON: string;
                        out Refusal: string): Boolean;
var
  Res, Why: string;
  Dec: TPermDecision;
  Level: TAskBeforeLevel;
  ByLevel: Boolean;
begin
  Result := True;
  Refusal := '';
  Level := AskBeforeLevel;
  ByLevel := False;
  Res := ResourceOf(ToolName, ArgsJSON);
  Dec := Decide(ToolName, Res);
  { No rule has an opinion: the operator's say-so may still be needed. An
    "allow" rule answered it in advance; a "deny" refuses as always. }
  Why := '';
  if Dec.Effect = peNone then
  begin
    Why := OutsideAgentConsent(Cfg, ToolName, ArgsJSON);
    if Why <> '' then Dec.Effect := peAsk;
  end;
  (* The ask-before level (permissions_ask_before), over what the rules
     said. It only ever moves between "ask" and "go ahead": a deny is
     out of its reach either way.
       always  a call that would have gone ahead unasked -- no rule, or
               an "allow" -- is asked first when the tool changes
               something.
       never   an "ask" goes ahead unasked. Not one from policies.json:
               that file exists so that config.json, which this level
               lives in, cannot loosen it. *)
  if (Level = abAlways) and (Dec.Effect in [peNone, peAllow]) and
     ToolChangesSomething(Cfg, ToolName) then
  begin
    Dec.Effect := peAsk;
    Why := AskBeforeAlwaysReason;
    ByLevel := True;
  end
  else if (Level = abNever) and (Dec.Effect = peAsk) and (not Dec.FromPolicy) then
    Dec.Effect := peAllow;
  case Dec.Effect of
    peDeny:
      begin
        Refusal := PermissionRefusal(ToolName, Res, Dec);
        Result := False;
      end;
    peAsk:
      begin
        if Why = '' then Why := PermissionAskReason(Dec);
        Result := AskOperatorFor(Cfg, ToolName, ArgsJSON, Res, Why, Refusal);
        if Result and ByLevel then GAlwaysAskAllowed := True;
      end;
  end;
end;

(* The gates a call meets before it runs: plan mode, space mode, then the
   ordered permission rules. False with the refusal -- which reaches the
   model verbatim as the tool's result -- when one of them says no. Shared
   by DispatchOneToolCall and the dispatcher's Admit, so a workflow's MCP
   node meets exactly the gates a direct call does. *)
function LoopAdmits(const Cfg: TToolLoopConfig; const Name, ArgsJSON: string;
                    out Refusal: string): Boolean;
var
  PlanTool: TTool;
begin
  Refusal := '';
  (* Plan mode dispatch gate (PR #290). Before any preflight or registry
     lookup, refuse mutating tools when Cfg.Mode = pmPlan. The refusal
     becomes the tool result the model sees, so the model can plan
     around the missing capability or report it to the operator. We
     look up the tool to read its Category; an unknown name falls
     through to the existing "no such tool" handling so plan mode
     doesn't change the unknown-tool error message. Plan-mode refusal
     lands in the result (not an error) so the "switch to build mode"
     hint reaches the model verbatim. *)
  if (Cfg.Mode = pmPlan) and (Cfg.Registry <> nil)
     and (not IsModeCarryingSpawnTool(Name))
     and Cfg.Registry.Find(Name, PlanTool)
     and (PlanTool.Category = tcMutating) then
  begin
    Refusal := PlanModeRefusal(Name);
    Exit(False);
  end;
  (* SPACE-mode gate: mutating tools are refused until the plan is
     written. plan_write itself is tcReadOnly (deliberately -- see its
     unit comment) so the unlock passes this gate, as do all the
     Search-phase tools. *)
  if (Cfg.Mode = pmSpace) and (not GSpacePlanDone)
     and (Cfg.Registry <> nil)
     and (not IsModeCarryingSpawnTool(Name))
     and Cfg.Registry.Find(Name, PlanTool)
     and (PlanTool.Category = tcMutating) then
  begin
    Refusal := SpaceModeRefusal(Name);
    Exit(False);
  end;
  (* Ordered permissions (PasClaw.Permissions). After the mode gates,
     before preflight: policies.json first, then config.json's rules,
     last match wins. Deny and a declined ask land in the refusal, like
     the mode refusals, so the explanation reaches the model verbatim. An
     allow here is only an opinion -- the sandbox denylist and the family
     switches still run inside the tool. *)
  Result := PermissionGate(Cfg, Name, ArgsJSON, Refusal);
end;

procedure DispatchOneToolCall(const Cfg: TToolLoopConfig;
                               var D: TToolCallDispatch);
var
  RetryArgs, Patch, CanonicalPatch, N1, N2: string;
  ArgsObj: TJsonObject;
  HasUnsup: Boolean;
  SavedCfg: PToolLoopConfig;
  SavedTurn: TDispatchTurn;
  SavedWs, SavedSid: string;
  SavedGate, SavedAsked, SavedInterp: Boolean;
  SavedName, SavedArgs: string;
  SavedElicitor: TMCPElicitationHandler;
begin
  { Publish this run's config to the dispatching thread (loop thread for
    serial/mutating tools, worker thread for parallel read-only ones) so any
    tool that calls LoadEffectiveConfig (web_search / send_message / memory /
    kb) honours it. nil => LoadEffectiveConfig falls back to disk LoadConfig.
    Cleared in the finally so it never lingers past this call. }
  SetActiveConfig(Cfg.ActiveConfig);
  SavedCfg := GDispatchingCfg;
  GDispatchingCfg := @Cfg;
  { The turn, the same way. Saved and restored rather than cleared, like
    the config pointer: a tool that dispatches others nests. }
  SavedTurn := GDispatchingTurn;
  GDispatchingTurn := D.Turn;
  SavedGate := DispatchGatePassed;
  SetDispatchGatePassed(False);
  SavedAsked := GAlwaysAskAllowed;
  GAlwaysAskAllowed := False;
  SavedName := GDispatchingName;
  SavedArgs := GDispatchingArgs;
  SavedInterp := GInterpreterAllowed;
  GDispatchingName := D.Call.Func.Name;
  GDispatchingArgs := D.Call.Func.Arguments;
  GInterpreterAllowed := False;
  SavedWs := ThreadSandboxWorkspace;
  if Cfg.Workspace <> '' then SetThreadSandboxWorkspace(Cfg.Workspace);
  SavedSid := ThreadShellSessionId;
  if Cfg.ShellSessionId <> '' then SetThreadShellSessionId(Cfg.ShellSessionId);
  { Always set, nil included: a worker thread must not inherit an answer
    path from whatever ran on it before. }
  SavedElicitor := ThreadMCPElicitationHandler;
  SetThreadMCPElicitationHandler(Cfg.Elicitor);
  try
  D.Err        := '';
  D.ResultText := '';
  RetryArgs    := D.Call.Func.Arguments;
  { Mode gates and permission rules (LoopAdmits). A refusal lands in
    ResultText with Err empty, so the explanation reaches the model
    verbatim rather than wrapped as "ERROR: ..."; the tool never ran,
    which is not an error from the loop's point of view. }
  if not LoopAdmits(Cfg, D.Call.Func.Name, RetryArgs, D.ResultText) then
  begin
    D.Refused := True;
    Exit;
  end;
  { Through the gate: what it asked was answered yes. The tool reads this
    to tell a gated call from one that never met the gate (restored in
    the finally -- a tool that dispatches others nests). }
  SetDispatchGatePassed(True);
  if not PreflightToolCall(D.Call.Func.Name, RetryArgs, D.Err) then
    D.ResultText := ''
  else if Cfg.Registry <> nil then
    D.ResultText := Cfg.Registry.RunTool(D.Call.Func.Name, RetryArgs, D.Err)
  else
    D.Err := 'no tool registry';

  { SPACE-mode unlock: a successful plan_write opens the gate for the
    rest of this loop. Serial dispatch (plan_write is NoParallel), so
    this write races nothing. Checked on every mode, cost of one
    compare -- gating it on pmSpace would just risk the flag being
    stale if a caller flips mode mid-config. }
  if (D.Err = '') and SameText(D.Call.Func.Name, 'plan_write') then
    GSpacePlanDone := True;

  if ((D.Call.Func.Name = 'edit_file') or (D.Call.Func.Name = 'fs_edit_hashline'))
     and IsPatchFormatError(D.Err) then
  begin
    LogWarn('tool-retry attempt=1 strategy=raw_hashline normalized_patch_len=%d has_unsupported_tokens=%s class=format_error',
      [Length(NormalizePatchForCompare(RetryArgs)), BoolToStr(False, True)]);
    ArgsObj := TJsonObject.Parse(RetryArgs);
    Patch := '';
    if ArgsObj <> nil then
    begin
      try
        Patch := ArgsObj.GetStr('patch', '');
      finally
        ArgsObj.Free;
      end;
    end;
    if (Patch <> '') and CanonicalizeHashlinePatch(Patch, CanonicalPatch, HasUnsup) then
    begin
      ArgsObj := TJsonObject.Create;
      try
        ArgsObj.PutStr('patch', CanonicalPatch);
        RetryArgs := ArgsObj.ToJSON;
      finally
        ArgsObj.Free;
      end;
      N1 := NormalizePatchForCompare(Patch);
      N2 := NormalizePatchForCompare(CanonicalPatch);
      LogWarn('tool-retry attempt=2 strategy=strict_hashline_formatter normalized_patch_len=%d has_unsupported_tokens=%s class=format_error',
        [Length(N2), BoolToStr(HasUnsup, True)]);
      D.Err := '';
      if not PreflightToolCall(D.Call.Func.Name, RetryArgs, D.Err) then
        D.ResultText := ''
      else if Cfg.Registry <> nil then
        D.ResultText := Cfg.Registry.RunTool(D.Call.Func.Name, RetryArgs, D.Err)
      else
        D.Err := 'no tool registry';
      if IsPatchFormatError(D.Err) and (N1 = N2) then
        D.Err := 'format_error: deterministic fallback exhausted; two consecutive retries had equivalent normalized patch content. ' +
                 'Regenerate patch intent or use safer apply-patch/unified-diff edit path.';
    end
    else
      D.Err := 'format_error: unable to canonicalize patch for deterministic retry; regenerate patch intent or use safer apply-patch/unified-diff edit path. original=' + D.Err;
  end;
  { Still inside the dispatch: GDispatchingCfg names this call's
    conversation for the hook. }
  if (D.Err = '') and Assigned(OnToolDispatched) then
    try
      OnToolDispatched(D.Call.Func.Name, RetryArgs);
    except
      on E: Exception do
        LogWarn('tool hook after %s: %s', [D.Call.Func.Name, E.Message]);
    end;
  finally
    SetDispatchGatePassed(SavedGate);
    GAlwaysAskAllowed := SavedAsked;
    GDispatchingName := SavedName;
    GDispatchingArgs := SavedArgs;
    GInterpreterAllowed := SavedInterp;
    if Cfg.Workspace <> '' then SetThreadSandboxWorkspace(SavedWs);
    if Cfg.ShellSessionId <> '' then SetThreadShellSessionId(SavedSid);
    GDispatchingTurn := SavedTurn;
    SetThreadMCPElicitationHandler(SavedElicitor);
    GDispatchingCfg := SavedCfg;
    SetActiveConfig(nil);
  end;
end;

constructor TToolCallWorker.Create(const ACfg: TToolLoopConfig;
                                    ASlot: PToolCallDispatch);
begin
  inherited Create(True);  { suspended; main thread calls Start after all workers in the batch are constructed }
  FreeOnTerminate := False;
  FCfg  := ACfg;
  FSlot := ASlot;
end;

procedure TToolCallWorker.Execute;
begin
  { Skip dispatch entirely when a BeforeToolCall hook already
    short-circuited this call. The slot's ResultText holds the
    hook's synthetic reply; nothing else for the worker to do. }
  if FSlot^.Cancelled then Exit;
  try
    DispatchOneToolCall(FCfg, FSlot^);
  except
    on E: Exception do
    begin
      FSlot^.ResultText := '';
      FSlot^.Err        := 'worker exception: ' + E.ClassName + ': ' + E.Message;
    end;
  end;
end;

{ Partition a round's tool calls into batches that are safe to run in
  parallel within each batch. Read-only tools (Category = tcReadOnly)
  coalesce into one batch; each mutating tool is its own batch of one.
  Tools not found in the registry are treated as tcMutating (safe
  default -- applies to skill / MCP tools and to any handler that
  forgot to set the Category field). Order is preserved across
  batches, so the agent loop appends tool_results in the same order
  the model emitted tool_use blocks.

  Calls is declared as an open array rather than `TToolCallArray`
  because the source is `TLLMResponse.ToolCalls`, which the providers
  record as an inline `array of TToolCall` -- Delphi 12 dcc64 enforces
  strict named-type matching on dynamic-array parameters and rejects
  the bare-array → TToolCallArray pass-through with E2010. FPC happens
  to accept it either way, but the open-array form compiles cleanly
  under both. }

{ Collect every mrSystem entry's content from Hist (in array order),
  return them concatenated with blank-line separators. Read-only --
  does NOT modify Hist.

  Used by the steering fold so an embedder's in-history system
  policy is visible through LiveOptions.SystemPrompt (which the
  provider builders DO ship) when steering makes that slot non-empty.
  An earlier draft drained Hist destructively, but that made the
  policy unrecoverable if a BeforeTurn hook later reset
  SystemPrompt to '' for ephemeral-steering semantics (Codex P2 on
  PR #114). Keeping mrSystem in Hist means: when SystemPrompt is
  set, the provider drops in-history mrSystem (using the consolidated
  SystemPrompt); when SystemPrompt is empty, the provider includes
  the in-history mrSystem (so the policy still ships). Either way
  the policy reaches the model.

  Caller responsibility: read CopyHistorySystem ONLY when
  LiveOptions.SystemPrompt is empty. Once SystemPrompt has the
  policy embedded (after the first fold), subsequent folds should
  append steering without re-reading Hist to avoid duplicating the
  policy text. }
function CopyHistorySystem(const Hist: TMessageArray): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(Hist) do
    if Hist[i].Role = mrSystem then
    begin
      if Result <> '' then Result := Result + sLineBreak + sLineBreak;
      Result := Result + Hist[i].Content;
    end;
end;

const
  { The one place the turn-clock shape is written down. HistWithTurnClock
    appends it and StripTurnClock removes it; nothing else should spell it. }
  TurnClockPrefix = sLineBreak + sLineBreak + '[current date/time: ';

function HistWithTurnClock(const Hist: TMessageArray;
                           const Stamp: string): TMessageArray;
(* Return a copy of the history with Stamp appended to the LAST non-empty
   user message. Nothing is written back: the caller's Hist is what gets
   persisted, and a transcript should not accumulate a stamp per turn.

   The search runs BACKWARD rather than looking only at the final message.
   Once the first response dispatches a tool the history ends in mrTool
   results, so a last-message-only test stamps nothing from iteration 2
   onward -- and since the stamp is never persisted, every subsequent
   stateless request would carry no clock at all. That loses the time on
   exactly the requests that produce the final answer, which is most turns
   (Codex P1, PR #543). The trailing tool-result run is left untouched, so
   tool_use/tool_result pairing is unaffected.

   Stamp is passed IN, computed once per turn by the caller, rather than
   read from the clock here. Re-reading it per iteration would change an
   early message's bytes on every call; there is no message-level
   cache_control in the Anthropic provider, but several providers cache
   message prefixes implicitly, and a value that ticks mid-turn would
   defeat that for no benefit -- the model does not need second-accurate
   time while it is working.

   WHY IT GOES HERE AND NOT IN THE SYSTEM PROMPT
   ---------------------------------------------
   The system block carries the cache_control breakpoint (see
   PasClaw.Providers.Anthropic.BuildRequest), so a clock in the system
   prompt would invalidate the provider's prefix cache on EVERY call --
   which is exactly why the progress ledger's header states "NO counters,
   no timestamps" as a hard constraint. The messages array sits after both
   the system and last-tool breakpoints, so a value that changes every turn
   costs nothing there.

   WHY AN EXISTING USER MESSAGE AND NOT A NEW ONE
   ----------------------------------------------
   A trailing mrSystem message would be hoisted into the system prompt by
   the Anthropic provider (it scans Messages for the first mrSystem when
   Options.SystemPrompt is empty) -- straight back into the cached prefix.
   A brand-new mrUser message appended after tool results would sit between
   a tool_use and its tool_result. Extending the message that is already
   there avoids both.

   Result: every request in the turn carries the clock, and all of them
   carry the SAME reading, so the bytes stay stable across iterations. *)
var
  i: Integer;
  Latest: Boolean;
begin
  Result := Copy(Hist, 0, Length(Hist));   { true copy: element-wise }
  (* Every user message that went out with a clock goes out with the same
     one again (TMessage.Clock): an earlier turn's question carries the
     time it was asked, not today's, and its bytes never change -- before,
     the stamp moved to each new turn's message, so the next turn rewrote
     message 0 and every request's prefix differed from the last one's.
     The latest user message without one (a history the loop did not
     stamp: a caller's own copy, a session from before the field) gets
     Stamp, as it always did. *)
  Latest := True;
  for i := High(Result) downto 0 do
    if (Result[i].Role = mrUser) and (Trim(Result[i].Content) <> '') then
    begin
      if Result[i].Clock <> '' then
      begin
        Result[i].Content := Result[i].Content + TurnClockPrefix +
                             Result[i].Clock + ']';
        { The copy is the wire form: the clock is in its text now, and an
          estimate of it (MessageTokens) must not count it twice. }
        Result[i].Clock := '';
      end
      else if Latest and (Trim(Stamp) <> '') then
        Result[i].Content := Result[i].Content + TurnClockPrefix + Stamp + ']';
      Latest := False;
    end;
end;

procedure StampTurnClock(var Hist: TMessageArray; const Stamp: string);
var
  i: Integer;
begin
  if Trim(Stamp) = '' then Exit;
  for i := High(Hist) downto 0 do
    if (Hist[i].Role = mrUser) and (Trim(Hist[i].Content) <> '') then
    begin
      if Hist[i].Clock = '' then Hist[i].Clock := Stamp;
      Exit;
    end;
end;

function ProviderRefused(const Loop: TToolLoopResult; out Msg: string): Boolean;
begin
  Msg := '';
  Result := (Loop.LastResp.StatusCode <> 0) and
            ((Loop.LastResp.StatusCode < 200) or (Loop.LastResp.StatusCode > 299));
  if not Result then Exit;
  Msg := Trim(Loop.Content);
  if Msg = '' then
    Msg := Format('the provider call failed (status %d)',
                  [Loop.LastResp.StatusCode]);
end;

function StripTurnClock(const S: string): string;
var
  P, Close_: Integer;
begin
  Result := S;
  { A loop, and a search for the closing bracket rather than an assumption
    that the stamp ends the string: the clock is appended to a MESSAGE, but
    callers assert on text that quotes messages -- a spawn_wait status embeds
    the stamped prompt with more text after it. The stamp carries no nested
    brackets, so the first ] after the marker closes it. }
  repeat
    P := Pos(TurnClockPrefix, Result);
    if P <= 0 then Exit;
    Close_ := P + Length(TurnClockPrefix);
    while (Close_ <= Length(Result)) and (Result[Close_] <> ']') do Inc(Close_);
    if Close_ > Length(Result) then Exit;   { unterminated -- leave it alone }
    Delete(Result, P, Close_ - P + 1);
  until False;
end;

function PartitionToolBatches(const Calls: array of TToolCall;
                              Reg: TToolRegistry): TToolBatchArray;
var
  i: Integer;
  IsRO: Boolean;
  T: TTool;
  Cur: TToolBatch;

  procedure FlushCur;
  begin
    if Length(Cur) > 0 then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Cur;
      SetLength(Cur, 0);
    end;
  end;

begin
  SetLength(Result, 0);
  SetLength(Cur, 0);
  for i := 0 to High(Calls) do
  begin
    { Category alone is not the concurrency answer: several tools are
      labelled tcReadOnly so they pass the plan-mode gate while still
      writing shared state (plan_write's PLAN.md, memory_search's
      SyncDir reindex). SerialOnly is what those declare, and a tool
      needs BOTH properties to earn a shared batch. }
    IsRO := False;
    if (Reg <> nil) and Reg.Find(Calls[i].Func.Name, T)
       and (T.Category = tcReadOnly) and (not T.SerialOnly) then
      IsRO := True;
    if IsRO then
    begin
      SetLength(Cur, Length(Cur) + 1);
      Cur[High(Cur)] := i;
    end
    else
    begin
      { Flush the in-flight read-only batch (if any), then emit a
        batch-of-one for the mutating call. }
      FlushCur;
      SetLength(Cur, 1);
      Cur[0] := i;
      FlushCur;
    end;
  end;
  FlushCur;
end;

function CollectToolNames(const Calls: array of TToolCall): TArray<string>;
{ Distinct tool names in first-seen order. Small N (a single model turn's
  tool calls), so a linear dedupe is fine. }
var
  i, j: Integer;
  Nm: string;
  Seen: Boolean;
begin
  SetLength(Result, 0);
  for i := 0 to High(Calls) do
  begin
    Nm := Calls[i].Func.Name;
    if Nm = '' then Continue;
    Seen := False;
    for j := 0 to High(Result) do
      if Result[j] = Nm then begin Seen := True; Break; end;
    if Seen then Continue;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Nm;
  end;
end;

function LoopResultText(const Loop: TToolLoopResult): string;
var
  i: Integer;
begin
  Result := Loop.Content;
  { A wrap-up summary is the model's own account of an UNFINISHED run. Say
    so after it, or whoever reads this -- a parent agent, for a subagent --
    takes a tidy summary for a completed task. }
  if Loop.HitMaxIterations and Loop.WrapUpDone and (Trim(Result) <> '') then
    Exit(Result + sLineBreak + sLineBreak +
         Format('[stopped at the %d-step limit before finishing: the text ' +
                'above is its own summary of where it got to -- raise ' +
                'max_iterations or give it the remaining work as a new task]',
                [Loop.Iterations]));
  if Trim(Result) <> '' then Exit;
  { Empty Content. Recover the last assistant text from history ONLY when the
    loop ended on a tool call (HitMaxIterations) -- there the final turn was a
    tool call rather than a closing answer, so the most recent assistant text
    is the best "what it produced before it ran out". A CLEAN stop with empty
    Content is different: the model deliberately ended its turn with no text and
    no tool call, so scanning back for earlier progress text ("let me check
    X...") would misreport that throwaway line as the completed answer. Leave
    the clean empty stop to the no-answer note below. }
  if Loop.HitMaxIterations then
    for i := High(Loop.FinalMessages) downto Low(Loop.FinalMessages) do
      if (Loop.FinalMessages[i].Role = mrAssistant)
         and (Trim(Loop.FinalMessages[i].Content) <> '') then
        Exit(Loop.FinalMessages[i].Content);
  { Genuinely no usable text -- explain rather than return ''. }
  if Loop.HitMaxIterations then
    Result := Format('(no final answer: hit the %d-iteration limit after %d tool call(s) -- raise max_iterations or narrow the task)',
                     [Loop.Iterations, Integer(Loop.ToolCallsDispatched)])
  else
    Result := Format('(no final answer: the agent ended its turn without producing text, after %d iteration(s) and %d tool call(s))',
                     [Loop.Iterations, Integer(Loop.ToolCallsDispatched)]);
end;

function AnnouncesNextStep(const Reply: string): Boolean;
const
  Openers: array[0..12] of string = (
    'now ', 'now, ', 'next ', 'next, ', 'next:', 'let me ', 'let''s ',
    'i''ll ', 'i will ', 'i''m going to ', 'then ', 'on to ', 'moving on');
  Finished: array[0..17] of string = (
    'done', 'complete', 'finished', 'pass', 'works', 'working', 'fixed',
    'ready', 'succeed', 'success', 'all set', 'in place', 'green',
    'let me know', 'resolved', 'that''s it', 'nothing left', 'no further');
var
  T, L: string;
  i: Integer;
  Last: Char;
  Opens: Boolean;
begin
  Result := False;
  T := Trim(Reply);
  if (T = '') or (Length(T) > AnnouncedStepMaxChars) then Exit;
  if (Pos(#10, T) > 0) or (Pos(#13, T) > 0) or (Pos('?', T) > 0) then Exit;
  { one sentence: nothing ends before the last character }
  if (Pos('. ', T) > 0) or (Pos('! ', T) > 0) or (Pos('; ', T) > 0) then Exit;
  Last := T[Length(T)];
  if not CharInSet(Last, ['.', ':']) then Exit;
  L := LowerCase(T);
  Opens := False;
  for i := Low(Openers) to High(Openers) do
    if Copy(L, 1, Length(Openers[i])) = Openers[i] then
    begin
      Opens := True;
      Break;
    end;
  if not Opens then Exit;
  for i := Low(Finished) to High(Finished) do
    if Pos(Finished[i], L) > 0 then Exit;
  Result := True;
end;

procedure UnpersistedTurnStats(const Loop: TToolLoopResult; out Usage: TUsageInfo;
                               out ToolCalls, TruncatedBytes: Int64);
begin
  Usage := Default(TUsageInfo);
  Usage.InputTokens        := Loop.TotalUsage.InputTokens        - Loop.PersistedUsage.InputTokens;
  Usage.OutputTokens       := Loop.TotalUsage.OutputTokens       - Loop.PersistedUsage.OutputTokens;
  Usage.CacheReadTokens    := Loop.TotalUsage.CacheReadTokens    - Loop.PersistedUsage.CacheReadTokens;
  Usage.CacheCreatedTokens := Loop.TotalUsage.CacheCreatedTokens - Loop.PersistedUsage.CacheCreatedTokens;
  ToolCalls      := Loop.ToolCallsDispatched - Loop.PersistedToolCalls;
  TruncatedBytes := Loop.TruncatedBytesSaved - Loop.PersistedTruncatedBytes;
end;

(* After a provider call: hand Cfg.OnRunningStats what the turn has run up
   since the last hand-over, and mark it persisted when the callback wrote
   it. A callback that raises costs the turn nothing: it is logged and the
   counters are handed on again next time. *)
procedure HandOnRunningStats(const Cfg: TToolLoopConfig; var Loop: TToolLoopResult);
var
  U: TUsageInfo;
  TC, TB: Int64;
begin
  if not Assigned(Cfg.OnRunningStats) then Exit;
  UnpersistedTurnStats(Loop, U, TC, TB);
  if (U.InputTokens = 0) and (U.OutputTokens = 0) and (U.CacheReadTokens = 0) and
     (U.CacheCreatedTokens = 0) and (TC = 0) and (TB = 0) then Exit;
  try
    if Cfg.OnRunningStats(U, TC, TB) then
    begin
      Loop.PersistedUsage          := Loop.TotalUsage;
      Loop.PersistedToolCalls      := Loop.ToolCallsDispatched;
      Loop.PersistedTruncatedBytes := Loop.TruncatedBytesSaved;
    end;
  except
    on E: Exception do
      LogWarn('stats: running session stats not written: %s', [E.Message]);
  end;
end;

function FormatMaxIterNotice(const Loop: TToolLoopResult; MaxIter: Integer;
  const HowToRaise: string; Resumable: Boolean): string;
var
  Names: string;
  i: Integer;
begin
  Result := '';
  if not Loop.HitMaxIterations then Exit;
  { The model wrote its own summary (the wrap-up call): what it did, what
    is left and the next step are already in the answer this follows, so
    one line is enough -- that the turn stopped short, and what to do. }
  if Loop.WrapUpDone then
  begin
    if Resumable then
    begin
      Result := Format('[stopped at the %d-step limit -- reply "continue" ' +
                       'to carry on', [MaxIter]);
      if HowToRaise <> '' then
        Result := Result + ', or raise the limit (' + HowToRaise + ')';
    end
    else
    begin
      Result := Format('[stopped at the %d-step limit -- this turn does ' +
                       'not carry over; ', [MaxIter]);
      if HowToRaise <> '' then
        Result := Result + 'raise the limit (' + HowToRaise + ') and re-run to finish'
      else
        Result := Result + 'raise the iteration limit and re-run to finish';
    end;
    Result := Result + ']';
    Exit;
  end;
  Names := '';
  for i := 0 to High(Loop.PendingToolNames) do
  begin
    if Names <> '' then Names := Names + ', ';
    Names := Names + Loop.PendingToolNames[i];
  end;
  Result := Format(
    '[stopped: hit the tool-call limit of %d iteration(s) while still ' +
    'working -- this task is probably unfinished]', [MaxIter]);
  if Names <> '' then
    Result := Result + sLineBreak +
      'It was mid-way through: ' + Names + '.';
  { Progress ledger (A2): tell the RESUMED turn what already happened so
    "continue" picks up at the next step instead of re-reading the same
    files and re-running the same commands -- the observed failure mode
    was a model that restarted exploration after every cap. The block
    rides in the notice (which lands in the assistant turn and therefore
    in the carried-over history), so it needs no storage of its own and
    works identically for CLI, TUI and gateway callers. }
  if Loop.LedgerSummary <> '' then
    Result := Result + sLineBreak +
      'Work already completed before the stop -- do NOT redo any of it ' +
      'when continuing:' + sLineBreak + Loop.LedgerSummary;
  if Resumable then
  begin
    { History carries over -- a follow-up turn resumes from here. }
    Result := Result + sLineBreak +
      'Reply "continue" to resume from here (the conversation carries over)';
    if HowToRaise <> '' then
      Result := Result + ', or raise the limit (' + HowToRaise + ')';
    Result := Result + '.';
  end
  else
  begin
    { Stateless caller: there is nothing to "continue" into -- a fresh
      request would start over without the tool history -- so point the
      user at raising the cap and re-running. }
    Result := Result + sLineBreak + 'This turn does not carry over -- ';
    if HowToRaise <> '' then
      Result := Result + 'raise the limit (' + HowToRaise + ') and re-run to finish.'
    else
      Result := Result + 'raise the iteration limit and re-run to finish.';
  end;
end;

function FormatCancelledNotice(const Loop: TToolLoopResult;
                               const Why, HowToResume: string): string;
begin
  Result := '';
  if not Loop.Cancelled then Exit;
  Result := '[stopped by the operator';
  if Trim(Why) <> '' then Result := Result + ': ' + Trim(Why);
  Result := Result + ']';
  if Loop.CancelledAt <> '' then
    Result := Result + sLineBreak + 'It stopped ' + Loop.CancelledAt +
              ', so nothing was left half-done.';
  { Same ledger, same reason as above: whatever DID happen before the stop
    is real work, and a resumed turn that redoes it is worse than one that
    never started. The difference is only in the framing -- this one is
    reporting to a person, not instructing a model mid-task. }
  if Loop.LedgerSummary <> '' then
    Result := Result + sLineBreak +
      'Done before the stop -- do NOT redo any of it when continuing:' +
      sLineBreak + Loop.LedgerSummary;
  if Trim(HowToResume) <> '' then
    Result := Result + sLineBreak + 'Pick it up again with ' +
              Trim(HowToResume) + '.';
end;

{ ===== Progress ledger (goal anchor + resume summary) ====================

  Tallies what the model has ACTUALLY done during one RunToolLoop call.
  Two consumers:

    1. Per-iteration fold (FormatLedgerBlock) -- a compact block appended
       ephemerally to the system prompt from iteration 2 onward. Its job
       is salience, not information: everything in it is already in the
       history, but on long turns the goal and the "have I produced
       anything yet?" signal drift out of the model's focus -- the
       observed failure was 50 tool calls of competent exploration that
       never wrote the deliverable until a human intervened.

       CACHE STABILITY IS A HARD CONSTRAINT here: the fold lands in the
       system prompt, which is the very first thing in the provider
       request, so any byte that changes per-iteration would invalidate
       the provider's prefix cache on EVERY call. The block therefore
       carries NO counters or other per-iteration volatiles -- only the
       goal (constant per turn), the files-written list (changes only on
       iterations that write, which are rare relative to reads), the
       model's own checklist (changes only when it calls todo_write) and
       a STICKY nudge whose wording never varies once triggered. Between
       changes the folded system prompt is byte-identical across
       iterations and the prefix cache keeps hitting.

    2. Max-iter summary (FormatLedgerSummary -> Loop.LedgerSummary) --
       the full tally including commands + read files, appended to
       FormatMaxIterNotice so a "continue" resumes instead of
       re-exploring. End-of-turn, so no cache concern; this is where the
       detail lives. }
type
  TProgressLedger = record
    Goal:          string;            { last substantive user message, squashed }
    FilesWritten:  TArray<string>;    { unique, capped }
    FilesRead:     TArray<string>;    { unique names, capped; ReadsTotal counts all }
    ReadsTotal:    Integer;
    Commands:      TArray<string>;    { "cmd -- exit=N", keep-last, capped }
    Checklist:     string;            { verbatim from the model's last todo_write }
    MutatingCalls: Integer;
    TotalCalls:    Integer;
  end;

const
  LedgerGoalMax      = 300;    { chars of goal echoed per iteration }
  LedgerMaxFiles     = 12;
  LedgerMaxReads     = 15;     { read NAMES kept for the resume summary }
  LedgerMaxCmds      = 6;
  LedgerChecklistMax = 1200;
  { After this many tool calls with zero mutating calls, the fold adds the
    "start writing or answer now" progress check. }
  LedgerNudgeAfter   = 8;

function LedgerSquash(const S: string; MaxLen: Integer): string;
{ One-line, bounded: collapse whitespace runs, truncate with ellipsis.
  Pre-truncates so a pathological multi-megabyte input doesn't feed the
  O(n) StringReplace passes. }
var
  W: string;
begin
  W := Utf8SafeTruncate(S, MaxLen * 4);
  W := StringReplace(W, #13, ' ', [rfReplaceAll]);
  W := StringReplace(W, #10, ' ', [rfReplaceAll]);
  W := StringReplace(W, #9,  ' ', [rfReplaceAll]);
  while Pos('  ', W) > 0 do
    W := StringReplace(W, '  ', ' ', [rfReplaceAll]);
  W := Trim(W);
  if Length(W) > MaxLen then W := Utf8SafeTruncate(W, MaxLen) + '...';
  Result := W;
end;

procedure LedgerAddUnique(var A: TArray<string>; const S: string; Cap: Integer);
var
  i: Integer;
begin
  if S = '' then Exit;
  for i := 0 to High(A) do
    if A[i] = S then Exit;
  if Length(A) >= Cap then Exit;
  SetLength(A, Length(A) + 1);
  A[High(A)] := S;
end;

procedure LedgerPushCmd(var A: TArray<string>; const S: string);
{ Keep-LAST semantics -- the most recent commands are the useful ones for
  a resume ("the last build failed with exit=2"). }
var
  i: Integer;
begin
  if S = '' then Exit;
  if Length(A) >= LedgerMaxCmds then
  begin
    for i := 0 to High(A) - 1 do A[i] := A[i + 1];
    A[High(A)] := S;
  end
  else
  begin
    SetLength(A, Length(A) + 1);
    A[High(A)] := S;
  end;
end;

function LedgerArg(const ArgsJSON, Key: string): string;
var
  Obj: TJsonObject;
begin
  Result := '';
  if Trim(ArgsJSON) = '' then Exit;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
    if Obj = nil then Exit;
    try
      Result := Obj.GetStr(Key, '');
    finally
      Obj.Free;
    end;
  except
    Result := '';
  end;
end;

function ExtractLoopGoal(const Messages: array of TMessage): string;
{ The task this turn is anchored to: the last SUBSTANTIVE user message.
  Trailing micro-turns ("continue", "yes", "ok") are skipped so a resumed
  run anchors to the real task, not to the word "continue"; when every
  user turn is tiny, the last one wins as a fallback. }
var
  i: Integer;
  T, Fallback: string;
begin
  Fallback := '';
  for i := High(Messages) downto Low(Messages) do
    if Messages[i].Role = mrUser then
    begin
      T := Trim(Messages[i].Content);
      if Fallback = '' then Fallback := T;
      if Length(T) >= 24 then
        Exit(LedgerSquash(T, LedgerGoalMax));
    end;
  Result := LedgerSquash(Fallback, LedgerGoalMax);
end;

function LedgerPatchFirstPath(const Patch: string): string;
{ Target path from a hashline patch header (first line: <prefix>path#hash). }
var
  Line: string;
  P: Integer;
begin
  Line := Patch;
  P := Pos(#10, Line);
  if P > 0 then Line := Copy(Line, 1, P - 1);
  Line := Trim(StringReplace(Line, #13, '', [rfReplaceAll]));
  if Copy(Line, 1, Length(HL_FILE_PREFIX)) = HL_FILE_PREFIX then
    Line := Copy(Line, Length(HL_FILE_PREFIX) + 1, MaxInt);
  P := Pos(HL_FILE_HASH_SEP, Line);
  if P > 0 then Line := Copy(Line, 1, P - 1);
  Result := Trim(Line);
end;

procedure LedgerCollectApplyPatchPaths(var L: TProgressLedger; const Patch: string);
{ Every Add/Update/Move target in a Codex-format apply_patch envelope. }
var
  Rest, Line: string;
  P: Integer;

  procedure TryPrefix(const Pref: string);
  begin
    if Copy(Line, 1, Length(Pref)) = Pref then
      LedgerAddUnique(L.FilesWritten,
        LedgerSquash(Copy(Line, Length(Pref) + 1, MaxInt), 120), LedgerMaxFiles);
  end;

begin
  Rest := StringReplace(Patch, #13, '', [rfReplaceAll]);
  while Rest <> '' do
  begin
    P := Pos(#10, Rest);
    if P > 0 then
    begin
      Line := Copy(Rest, 1, P - 1);
      Delete(Rest, 1, P);
    end
    else
    begin
      Line := Rest;
      Rest := '';
    end;
    TryPrefix('*** Add File: ');
    TryPrefix('*** Update File: ');
    TryPrefix('*** Move to: ');
  end;
end;

procedure LedgerHarvest(var L: TProgressLedger;
                        const Dispatches: array of TToolCallDispatch;
                        Reg: TToolRegistry; PlanMode: Boolean);
{ Fold one dispatch round into the tally. Failed calls (Err set) and
  hook-cancelled calls count as calls but record no progress; in plan
  mode file-write recording is skipped entirely (mutating tools are
  refused at dispatch, so their "result" is the refusal text). }
var
  i, P: Integer;
  Nm, Args, S, ExitLine: string;
  T: TTool;
begin
  for i := 0 to High(Dispatches) do
  begin
    Nm := Dispatches[i].Call.Func.Name;
    if Nm = '' then Continue;
    Inc(L.TotalCalls);
    { Mutating classification via the registry's own category so MCP /
      skill tools count too; todo_write is tcReadOnly by design, so
      checklist upkeep never masquerades as progress. }
    if (not PlanMode) and (Dispatches[i].Err = '')
       and (not Dispatches[i].Cancelled)
       and (Reg <> nil) and Reg.Find(Nm, T) and (T.Category = tcMutating) then
      Inc(L.MutatingCalls);
    if (Dispatches[i].Err <> '') or Dispatches[i].Cancelled then Continue;
    Args := Dispatches[i].Call.Func.Arguments;

    if (Nm = 'write_file') or (Nm = 'append_file') or (Nm = 'fs_write') then
    begin
      if not PlanMode then
        LedgerAddUnique(L.FilesWritten,
          LedgerSquash(LedgerArg(Args, 'path'), 120), LedgerMaxFiles);
    end
    else if (Nm = 'edit_file') or (Nm = 'fs_edit_hashline') then
    begin
      if not PlanMode then
      begin
        S := LedgerArg(Args, 'path');
        if S = '' then S := LedgerPatchFirstPath(LedgerArg(Args, 'patch'));
        LedgerAddUnique(L.FilesWritten, LedgerSquash(S, 120), LedgerMaxFiles);
      end;
    end
    else if Nm = 'apply_patch' then
    begin
      if not PlanMode then
        LedgerCollectApplyPatchPaths(L, LedgerArg(Args, 'patch'));
    end
    else if (Nm = 'read_file') or (Nm = 'fs_read') then
    begin
      Inc(L.ReadsTotal);
      LedgerAddUnique(L.FilesRead,
        LedgerSquash(LedgerArg(Args, 'path'), 120), LedgerMaxReads);
    end
    else if (Nm = 'shell_exec') or (Nm = 'execute_code') then
    begin
      if Nm = 'shell_exec' then S := LedgerArg(Args, 'command')
                           else S := LedgerArg(Args, 'code');
      S := LedgerSquash(S, 60);
      { shell results lead with "exit=N" on the first line. }
      ExitLine := Dispatches[i].ResultText;
      P := Pos(#10, ExitLine);
      if P > 0 then ExitLine := Copy(ExitLine, 1, P - 1);
      if Copy(ExitLine, 1, 5) = 'exit=' then
        S := S + ' -- ' + Trim(ExitLine);
      LedgerPushCmd(L.Commands, S);
    end
    else if Nm = 'todo_write' then
    begin
      S := LedgerArg(Args, 'checklist');
      if Trim(S) <> '' then L.Checklist := Utf8SafeTruncate(S, LedgerChecklistMax);
    end;
  end;
end;

(* What the turn persists, as against what it keeps live. Two rewrites that
   shrink the record wait for the end of the turn, because made mid-turn
   they cost more than they save:

     - an earlier read_file of a path a later write or edit changed becomes
       a one-line stub (StubReadsBefore). Rewriting a message the
       provider already cached throws away the cache from that message
       on, and it took away the model's view of the file -- so it read the
       file again after every edit, and paid for the cache again each time.
     - a large write's `content` is elided (ElideLargeToolArgs at
       ToolArgReplayThreshold). In the turn it is kept up to
       ToolArgInTurnKeep, so the model can still see what it just wrote
       instead of being told to read it back.

   Landed lists the writes and edits that landed this turn, in order: the
   call id and the `path` argument. The live history is not changed. *)
const
  { A tool-call argument string bigger than this is elided from the history
    the turn hands back to be saved and replayed by later turns (the live
    dispatch always uses the full args): a model's own 24 KB write_file
    content is not re-shipped on every later turn. }
  ToolArgPersistThreshold = 2048;
  { Within the turn, only arguments bigger than this are elided from the
    live history. Below it the model keeps what it just wrote in view;
    replaying it is a cache read, far cheaper than reading the file back. }
  ToolArgInTurnKeep = 16384;

type
  TLandedWrite = record
    CallId: string;
    Path:   string;
  end;
  TLandedWrites = array of TLandedWrite;

procedure StubReadsBefore(var Hist: TMessageArray; const Path: string;
                          BeforeIdx: Integer);
const
  StubMark = '[superseded read_file';
var
  i: Integer;
  Nm, RPath: string;
begin
  if Path = '' then Exit;
  if BeforeIdx > Length(Hist) then BeforeIdx := Length(Hist);
  for i := 0 to BeforeIdx - 1 do
    if (Hist[i].Role = mrTool) and (Hist[i].ToolCallId <> '')
       and (Length(Hist[i].Content) > 200)
       and (Pos(StubMark, Hist[i].Content) = 0) then
    begin
      Nm := ToolCallNameForId(Hist, Hist[i].ToolCallId, RPath);
      if ((Nm = 'read_file') or (Nm = 'fs_read')) and (RPath = Path) then
        Hist[i].Content := Format('%s %s result -- the file was changed by a ' +
          'later tool call, so this content is stale; re-read it if you need ' +
          'the current version]', [StubMark, Path]);
    end;
end;

function PersistableHist(const Hist: TMessageArray;
                         const Landed: TLandedWrites): TMessageArray;
var
  i, k, w: Integer;
begin
  Result := nil;
  SetLength(Result, Length(Hist));
  for i := 0 to High(Hist) do Result[i] := Hist[i];
  { Stub each read made stale by a write that came after it. }
  for w := 0 to High(Landed) do
    for i := 0 to High(Result) do
      if (Result[i].Role = mrTool) and (Result[i].ToolCallId = Landed[w].CallId) then
      begin
        StubReadsBefore(Result, Landed[w].Path, i);
        Break;
      end;
  { Elide big args (not a signed call's: see the in-turn pass). }
  for i := 0 to High(Result) do
    if (Result[i].Role = mrAssistant) and (Length(Result[i].ToolCalls) > 0) then
    begin
      { ToolCalls is a dynamic array shared with Hist's copy: give this
        message its own before changing it, so the live history keeps its
        arguments whole. }
      Result[i].ToolCalls := Copy(Result[i].ToolCalls, 0, Length(Result[i].ToolCalls));
      for k := 0 to High(Result[i].ToolCalls) do
        if Result[i].ToolCalls[k].ProviderSignature = '' then
          Result[i].ToolCalls[k].Func.Arguments :=
            ElideLargeToolArgs(Result[i].ToolCalls[k].Func.Arguments,
                               ToolArgPersistThreshold);
    end;
end;

function IsReadTool(const Name: string): Boolean;
begin
  Result := (Name = 'read_file') or (Name = 'fs_read');
end;

{ The arguments of tool call CallId as the live history holds them. }
function HistArgsFor(const Hist: TMessageArray; const CallId: string): string;
var
  i, k: Integer;
begin
  Result := '';
  for i := High(Hist) downto 0 do
    if Hist[i].Role = mrAssistant then
      for k := 0 to High(Hist[i].ToolCalls) do
        if Hist[i].ToolCalls[k].Id = CallId then
          Exit(Hist[i].ToolCalls[k].Func.Arguments);
end;

{ Repeat-read skip and the read-streak note, as the loop and config ask. }
function RepeatReadSkipWanted(const Cfg: TToolLoopConfig): Boolean;
begin
  if Cfg.DisableRepeatReadSkip then Exit(False);
  if Cfg.ActiveConfig <> nil then
    Result := Cfg.ActiveConfig.RepeatReadSkip
  else
    Result := RepeatReadSkipEnabled;
end;

function ReadStreakNudgeAt(const Cfg: TToolLoopConfig): Integer;
begin
  if Cfg.ReadStreakNudgeAfter < 0 then Exit(0);
  if Cfg.ReadStreakNudgeAfter > 0 then Exit(Cfg.ReadStreakNudgeAfter);
  if Cfg.ActiveConfig <> nil then
    Result := Cfg.ActiveConfig.ReadStreakNudge
  else
    Result := ReadStreakNudgeDefault;
  if Result < 0 then Result := 0;
end;

function LedgerJoin(const A: TArray<string>; const Sep: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(A) do
  begin
    if Result <> '' then Result := Result + Sep;
    Result := Result + A[i];
  end;
end;

function FormatLedgerBlock(const L: TProgressLedger; PlanMode: Boolean): string;
{ The per-iteration fold. See the cache-stability constraint in the
  section header: NO counters, no timestamps -- only slow-changing state,
  so consecutive iterations usually produce a byte-identical system
  prompt and the provider prefix cache keeps hitting. }
begin
  Result := '';
  if L.TotalCalls = 0 then Exit;
  Result := '[progress ledger -- this turn so far]';
  if L.Goal <> '' then
    Result := Result + sLineBreak + 'Goal: ' + L.Goal;
  if Length(L.FilesWritten) > 0 then
    Result := Result + sLineBreak +
      'Files written/edited: ' + LedgerJoin(L.FilesWritten, ', ')
  else
    Result := Result + sLineBreak + 'Files written/edited: (none yet)';
  if L.Checklist <> '' then
    Result := Result + sLineBreak +
      'Your checklist (rewrite with todo_write as steps complete):' +
      sLineBreak + L.Checklist;
  { Sticky wording: once triggered it never varies (no counts), so the
    fold stays cache-stable while the condition holds. It clears itself
    the moment a mutating call lands -- that iteration rewrites the
    files line anyway. Plan mode is exempt: producing no files is the
    entire point of plan mode. }
  if (not PlanMode) and (L.MutatingCalls = 0)
     and (L.TotalCalls >= LedgerNudgeAfter) then
    Result := Result + sLineBreak +
      'Progress check: many tool calls so far and nothing written. If this ' +
      'task requires producing code or files, start writing now (write_file ' +
      'first, then extend with edit_file / append_file); if it is a ' +
      'read-only question, stop exploring and give your final answer.';
end;

function FormatLedgerSummary(const L: TProgressLedger): string;
{ The end-of-turn tally for FormatMaxIterNotice -- full detail, including
  the read-file names a resumed turn must not re-read. }
begin
  Result := '';
  if L.TotalCalls = 0 then Exit;
  if Length(L.FilesWritten) > 0 then
    Result := 'wrote: ' + LedgerJoin(L.FilesWritten, ', ')
  else
    Result := 'wrote: (nothing yet)';
  if Length(L.Commands) > 0 then
    Result := Result + sLineBreak + 'ran: ' + LedgerJoin(L.Commands, '; ');
  if L.ReadsTotal > 0 then
  begin
    Result := Result + sLineBreak + Format('read %d file(s)', [L.ReadsTotal]);
    if Length(L.FilesRead) > 0 then
    begin
      Result := Result + ': ' + LedgerJoin(L.FilesRead, ', ');
      if L.ReadsTotal > Length(L.FilesRead) then Result := Result + ', ...';
    end;
  end;
  if L.Checklist <> '' then
    Result := Result + sLineBreak + 'checklist state:' + sLineBreak + L.Checklist;
end;

function IsRetryableNoToolFinish(const FR: string): Boolean;
{ finish_reasons that make a no-tool-call turn a FAILURE to recover from
  rather than a finished answer. Two shapes, same remedy (retry + a nudge
  toward a real tool call / chunked writes):
    - Output-ceiling truncation: 'length' (OpenAI, and Gemini which maps its
      native MAX_TOKENS here) or 'max_tokens' (Anthropic's raw stop_reason).
    - Gemini's MALFORMED_FUNCTION_CALL: the model emitted a function call it
      couldn't serialise -- classically one oversized argument (a whole file
      crammed into write_file.content). When it ALSO produced narration text
      (Content<>''), the provider-level empty-turn retry
      (PasClaw.Stream.Reliability.IsEmptyTurn, which requires Content='')
      does not fire, so without this the turn exits with the half-narration
      and nothing on disk (observed live with Gemini 3.5 Flash). }
begin
  Result := SameText(FR, 'length')
         or SameText(FR, 'max_tokens')
         or SameText(FR, 'MALFORMED_FUNCTION_CALL');
end;

function HasWritingTool(const Tools: TToolDefinitionArray): Boolean;
{ True when at least one file-writing tool is on offer this turn. The
  truncation nudge steers the model toward write_file/append_file/etc, so
  it only makes sense when such a tool actually exists. In a no-tools or
  read-only session (Registry=nil, UseTools=False, plan mode) a truncated
  no-tool-call turn is just a long text answer -- its content IS the
  deliverable and must be returned, not retried against absent tools. }
const
  Writers: array[0..5] of string = (
    'write_file', 'append_file', 'edit_file', 'apply_patch',
    'fs_write', 'fs_edit_hashline');
var
  i, j: Integer;
begin
  Result := False;
  for i := 0 to High(Tools) do
    for j := Low(Writers) to High(Writers) do
      if SameText(Tools[i].Name, Writers[j]) then Exit(True);
end;

function CompactModelOf(const Cfg: TToolLoopConfig): string;
begin
  if Trim(Cfg.CompactModel) <> '' then Result := Trim(Cfg.CompactModel)
  else Result := Cfg.Model;
end;

function ResolveLoopCompactOptions(const Opts: TCompactOptions;
                                   const Provider, Model, CompactModel: string): TCompactOptions;
var
  O: TCompactOptions;
  W, SW: Integer;
  Src, SumSrc: string;
begin
  O := Opts;
  W := KnownContextWindow(Provider, Model, Src);
  if (Src = 'learned') and (O.WindowTokens > W) then O.WindowTokens := W;
  if (Trim(CompactModel) = '') or SameText(CompactModel, Model) then
  begin
    SW := O.WindowTokens;
    if SW <= 0 then SW := W;
  end
  else
    SW := KnownContextWindow(Provider, CompactModel, SumSrc);
  Result := ResolveCompactOptions(O, W, SW);
end;

(* The saved conversation this loop belongs to, for the compaction
   summary's pointer to its record: the loop's SteeringKey, which every
   surface sets to the session id. '' when it has none of its own (a
   gateway stats bucket, an unnamed loop). *)
function RecordSessionOf(const Cfg: TToolLoopConfig): string;
begin
  Result := Cfg.SteeringKey;
  if (Result = '') or (not IsSafeSessionId(Result)) or
     IsGatewayBucketSessionId(Result) then
    Result := '';
end;

(* A compacted conversation's earlier turns are in its record, and the
   summary says so; the two tools that reach the record are loaded rather
   than left behind tool_search, so the model can act on the pointer at
   once. Revealing is a no-op for a tool that is not deferred. *)
procedure RevealRecordTools(const Cfg: TToolLoopConfig);
begin
  if (Cfg.Registry = nil) or (RecordSessionOf(Cfg) = '') then Exit;
  Cfg.Registry.Reveal('session_search');
  Cfg.Registry.Reveal('session_read');
end;

{ This loop's compaction options, looked up every iteration: cheap, and
  an overflow earlier in the turn may just have taught the window. }
function CompactOptsOf(const Cfg: TToolLoopConfig): TCompactOptions;
begin
  Result := ResolveLoopCompactOptions(Cfg.CompactOpts, ProviderEntryName(Cfg.Provider),
                                      Cfg.Model, CompactModelOf(Cfg));
  Result.RecordNote := CompactRecordNote(RecordSessionOf(Cfg));
end;

{ ----------------------- gated dispatch for the tool RPC ----------------- }

type
  (* IToolDispatcher over this loop's config: what an execute_code script's
     `pasclaw __tool` goes through instead of a bare Registry.RunTool. Holds
     a COPY of the config (interfaces and arrays are refcounted, so the copy
     keeps the provider and hooks alive) because the RPC server runs it on
     Indy threads after the capturing dispatch has moved on. Applies, in
     the loop's order: BeforeToolCall hooks (a Cancel becomes the result),
     DispatchOneToolCall (mode gates, preflight, the handler),
     AfterToolResult hooks, the promptware scan, and the output cap. Not
     applied: the per-turn read dedup and the JSON condenser -- those are
     about what rides in the model's history, and a script's intermediate
     result does not. *)
  TLoopDispatcher = class(TInterfacedObject, IToolDispatcher, IToolGate,
                          IBackgroundableDispatcher)
  private
    FCfg: TToolLoopConfig;
    { set by ForBackground: this one serves a job, not a turn }
    FBackground: Boolean;
    FJobHandle: string;
    FStopped: TToolStoppedFn;
    FNote: TToolCallNoteFn;
    function JobStopped: Boolean;
    function JobAsk(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
  public
    constructor Create(const ACfg: TToolLoopConfig);
    function DispatchTool(const Name, ArgsJSON: string; out ErrMsg: string): string;
    function ForBackground(const JobHandle: string; Stopped: TToolStoppedFn;
                           Note: TToolCallNoteFn): IToolDispatcher;
    { IToolGate: the same gates, for a caller that makes the call itself. }
    function Admit(const Name, ArgsJSON: string; out Refusal: string): Boolean;
    procedure Finish(const Name, ArgsJSON: string; var ResultText, ErrMsg: string);
    function DispatchChecked(const Name, ArgsJSON: string; out Refused: Boolean;
                             out ErrMsg: string): string;
  end;

constructor TLoopDispatcher.Create(const ACfg: TToolLoopConfig);
begin
  inherited Create;
  FCfg := ACfg;
end;

const
  BackgroundJobStoppedRefusal =
    'refused: the background job this script runs in was stopped; no more tool calls are made for it.';

function OneLine(const S: string; Max: Integer): string;
begin
  Result := StringReplace(StringReplace(S, #13, ' ', [rfReplaceAll]), #10, ' ', [rfReplaceAll]);
  if Length(Result) > Max then Result := Utf8SafeTruncate(Result, Max - 3) + '...';
end;

function TLoopDispatcher.JobStopped: Boolean;
begin
  Result := Assigned(FStopped) and FStopped();
end;

(* A background job's "ask": nobody waits on a turn for it, so it goes to
   whoever the surface can show it to, in the job's name. No surface, no
   answer, a timeout, or the job stopped meanwhile: not allowed. *)
function TLoopDispatcher.JobAsk(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
var
  Ask: TBackgroundAskFn;
begin
  Ask := GBackgroundAsk;
  if not Assigned(Ask) then Exit(aaNobody);
  Result := Ask(ToolName, ArgsJSON, Resource, Reason, FJobHandle, JobStopped);
  if JobStopped then Result := aaDeny;
end;

function TLoopDispatcher.ForBackground(const JobHandle: string; Stopped: TToolStoppedFn;
  Note: TToolCallNoteFn): IToolDispatcher;
var
  B: TLoopDispatcher;
  i, n: Integer;
begin
  B := TLoopDispatcher.Create(FCfg);
  Result := B;
  B.FBackground := True;
  B.FJobHandle := JobHandle;
  B.FStopped := Stopped;
  B.FNote := Note;
  { Everything that pointed into the turn goes: its stream, its Stop, its
    asker, its elicitor. The job's own take their place where there is one. }
  B.FCfg.OnText := nil;
  B.FCfg.OnTextDelta := nil;
  B.FCfg.OnThoughtDelta := nil;
  B.FCfg.OnToolCall := nil;
  B.FCfg.OnToolResult := nil;
  B.FCfg.OnParentNote := nil;
  B.FCfg.Elicitor := nil;
  B.FCfg.ShouldCancel := B.JobStopped;
  B.FCfg.OnAsk := B.JobAsk;
  n := 0;
  SetLength(B.FCfg.Hooks, Length(FCfg.Hooks));
  for i := 0 to High(FCfg.Hooks) do
    if (FCfg.Hooks[i] <> nil) and not FCfg.Hooks[i].TurnBound then
    begin
      B.FCfg.Hooks[n] := FCfg.Hooks[i];
      Inc(n);
    end;
  SetLength(B.FCfg.Hooks, n);
end;

function TLoopDispatcher.DispatchTool(const Name, ArgsJSON: string;
                                      out ErrMsg: string): string;
var
  D: TToolCallDispatch;
  Truncated: Boolean;
  Cfg: TToolLoopConfig;
  Outcome: string;
begin
  Result := '';
  ErrMsg := '';
  D := Default(TToolCallDispatch);
  D.Call.Id := 'rpc';
  D.Call.Func.Name := Name;
  D.Call.Func.Arguments := ArgsJSON;
  Cfg := FCfg;
  if FBackground then
  begin
    { Stopped: nothing more is done for this job, whatever is asked. }
    if JobStopped then
    begin
      if Assigned(FNote) then FNote(Name, ArgsJSON, 'refused: the job was stopped');
      Exit(BackgroundJobStoppedRefusal);
    end;
    { The rules of now: the mode the chat is in at this call. }
    Cfg.Mode := SessionModeNow(Cfg.SteeringKey, Cfg.Mode);
  end;
  if Length(Cfg.Hooks) > 0 then
    HooksBeforeToolCall(Cfg.Hooks, D.Call, D.Cancelled, D.ResultText);
  if not D.Cancelled then
    DispatchOneToolCall(Cfg, D);
  if Length(Cfg.Hooks) > 0 then
    HooksAfterToolResult(Cfg.Hooks, D.Call, D.ResultText, D.Err);
  if FBackground then
  begin
    if D.Err <> '' then Outcome := 'error: ' + OneLine(D.Err, 200)
    else if D.Refused or D.Cancelled then Outcome := OneLine(D.ResultText, 200)
    else Outcome := 'ok: ' + IntToStr(Length(D.ResultText)) + ' chars';
    if (D.Refused or D.Cancelled) and (Copy(Outcome, 1, 8) <> 'refused:') then
      Outcome := 'refused: ' + Outcome;
    LogInfo('background job %s: script tool call %s -> %s', [FJobHandle, Name, Outcome]);
    if Assigned(FNote) then
      try
        FNote(Name, ArgsJSON, Outcome);
      except
        on E: Exception do LogWarn('background job %s: tool call note: %s', [FJobHandle, E.Message]);
      end;
  end;
  if D.Err <> '' then
  begin
    ErrMsg := D.Err;
    Exit;
  end;
  Result := MaybeFlagPromptware(D.ResultText, 'tool output (' + Name + ', via script)');
  if (Cfg.ToolOutputCap > 0) and (Length(Result) > Cfg.ToolOutputCap) then
    Result := StashAndMaybeTruncate(Result, Cfg.ToolOutputCap, Truncated);
end;

function TLoopDispatcher.DispatchChecked(const Name, ArgsJSON: string;
  out Refused: Boolean; out ErrMsg: string): string;
var
  D: TToolCallDispatch;
begin
  Result := '';
  ErrMsg := '';
  D := Default(TToolCallDispatch);
  D.Call.Id := 'rpc';
  D.Call.Func.Name := Name;
  D.Call.Func.Arguments := ArgsJSON;
  if Length(FCfg.Hooks) > 0 then
    HooksBeforeToolCall(FCfg.Hooks, D.Call, D.Cancelled, D.ResultText);
  if D.Cancelled then
  begin
    Refused := True;
    if D.ResultText = '' then D.ResultText := 'refused: a BeforeToolCall hook cancelled ' + Name;
    Exit(D.ResultText);
  end;
  DispatchOneToolCall(FCfg, D);
  Refused := D.Refused;
  if Refused then Exit(D.ResultText);
  if Length(FCfg.Hooks) > 0 then
    HooksAfterToolResult(FCfg.Hooks, D.Call, D.ResultText, D.Err);
  if D.Err <> '' then
  begin
    ErrMsg := D.Err;
    Exit;
  end;
  { No output cap here, unlike DispatchTool: a workflow step's output is the
    next step's input (selectors read into it), not text for the model's
    context, and a truncated JSON result breaks the chain. The workflow's
    own result is capped like any tool result where it reaches the model. }
  Result := MaybeFlagPromptware(D.ResultText, 'tool output (' + Name + ', via workflow)');
end;

function TLoopDispatcher.Admit(const Name, ArgsJSON: string; out Refusal: string): Boolean;
var
  Call: TToolCall;
  Cancelled: Boolean;
  Synthetic: string;
  SavedAsked, Admitted: Boolean;
begin
  { The gate's "the operator just said yes to this call" belongs to a
    dispatch (DispatchOneToolCall); an admission on its own must not
    leave it set for whatever this thread dispatches next. }
  SavedAsked := GAlwaysAskAllowed;
  Admitted := LoopAdmits(FCfg, Name, ArgsJSON, Refusal);
  GAlwaysAskAllowed := SavedAsked;
  if not Admitted then Exit(False);
  if Length(FCfg.Hooks) > 0 then
  begin
    Call := Default(TToolCall);
    Call.Id := 'rpc';
    Call.Func.Name := Name;
    Call.Func.Arguments := ArgsJSON;
    Cancelled := False;
    Synthetic := '';
    HooksBeforeToolCall(FCfg.Hooks, Call, Cancelled, Synthetic);
    if Cancelled then
    begin
      Refusal := Synthetic;
      if Refusal = '' then Refusal := 'refused: a BeforeToolCall hook cancelled ' + Name;
      Exit(False);
    end;
  end;
  Result := True;
end;

procedure TLoopDispatcher.Finish(const Name, ArgsJSON: string; var ResultText, ErrMsg: string);
var
  Call: TToolCall;
begin
  if Length(FCfg.Hooks) > 0 then
  begin
    Call := Default(TToolCall);
    Call.Id := 'rpc';
    Call.Func.Name := Name;
    Call.Func.Arguments := ArgsJSON;
    HooksAfterToolResult(FCfg.Hooks, Call, ResultText, ErrMsg);
  end;
  if ErrMsg = '' then
    ResultText := MaybeFlagPromptware(ResultText, 'tool output (' + Name + ', via workflow)');
end;

{ A dispatcher with no loop behind it (THeadlessDispatcherFn): a zeroed
  config is build mode, no hooks, and no OnAsk -- so the permission rules
  apply and an `ask` is refused, there being no one to ask. }
function HeadlessLoopDispatcher(Reg: TObject): IToolDispatcher;
var
  Cfg: TToolLoopConfig;
begin
  Cfg := Default(TToolLoopConfig);
  Cfg.Registry := TToolRegistry(Reg);
  Result := TLoopDispatcher.Create(Cfg);
end;

{ GAskOperator: the asker of the turn dispatching on this thread. }
function AskOperatorOnThisThread(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
var
  Cfg: PToolLoopConfig;
begin
  Cfg := GDispatchingCfg;
  { Ask-before "always": the gate has just asked about this very call,
    arguments and all, and was told yes. Not a second question. }
  if GAlwaysAskAllowed then Exit(aaAllowOnce);
  if (Cfg = nil) or not Assigned(Cfg^.OnAsk) then Exit(aaNobody);
  if SessionAllowed(Cfg^.SteeringKey, ToolName, Resource) then Exit(aaAllowSession);
  Result := Cfg^.OnAsk(ToolName, ArgsJSON, Resource, Reason);
  if Result = aaAllowSession then
    RememberSessionAllow(Cfg^.SteeringKey, ToolName, Resource);
end;

var
  GSessionModes: TStringList = nil;      { Key=ord(mode); under GSessionModesLock }
  GSessionModesLock: TCriticalSection = nil;

procedure NoteSessionMode(const Key: string; Mode: TPasClawMode);
begin
  if (Key = '') or (GSessionModesLock = nil) then Exit;
  GSessionModesLock.Acquire;
  try
    if GSessionModes = nil then
    begin
      GSessionModes := TStringList.Create;
      GSessionModes.CaseSensitive := True;
    end;
    { a process that has seen a great many chats forgets the oldest }
    if (GSessionModes.Count > 4096) and (GSessionModes.IndexOfName(Key) < 0) then
      GSessionModes.Delete(0);
    GSessionModes.Values[Key] := IntToStr(Ord(Mode));
  finally
    GSessionModesLock.Release;
  end;
end;

function SessionModeNow(const Key: string; Fallback: TPasClawMode): TPasClawMode;
var
  V: Integer;
begin
  Result := Fallback;
  if (Key = '') or (GSessionModesLock = nil) then Exit;
  GSessionModesLock.Acquire;
  try
    if GSessionModes = nil then Exit;
    V := StrToIntDef(GSessionModes.Values[Key], -1);
    if (V >= Ord(Low(TPasClawMode))) and (V <= Ord(High(TPasClawMode))) then
      Result := TPasClawMode(V);
  finally
    GSessionModesLock.Release;
  end;
end;

function CaptureLoopDispatcher: IToolDispatcher;
begin
  if GDispatchingCfg = nil then Result := nil
  else Result := TLoopDispatcher.Create(GDispatchingCfg^);
end;

{ Exposed for tests: the dispatcher a loop with this config would hand out. }
function MakeLoopDispatcher(const Cfg: TToolLoopConfig): IToolDispatcher;
begin
  Result := TLoopDispatcher.Create(Cfg);
end;

var
  GActiveLoops: Integer = 0;
  GActiveLoopsLock: TCriticalSection = nil;
  GLoopsHeld: Boolean = False;         { TryHoldToolLoops: new turns wait }
  GFloatingLoops: Integer = 0;         { of those, ones not pinned to a workspace }
  GFloatingHeld: Boolean = False;      { TryHoldWorkspaceSwitch: new unpinned turns wait }

function TryHoldToolLoops: Boolean;
begin
  GActiveLoopsLock.Acquire;
  try
    Result := (GActiveLoops = 0) and not GLoopsHeld;
    if Result then GLoopsHeld := True;
  finally
    GActiveLoopsLock.Release;
  end;
end;

procedure ReleaseToolLoops;
begin
  GActiveLoopsLock.Acquire;
  try
    GLoopsHeld := False;
  finally
    GActiveLoopsLock.Release;
  end;
end;

function TryHoldWorkspaceSwitch: Boolean;
begin
  GActiveLoopsLock.Acquire;
  try
    Result := (GFloatingLoops = 0) and not GFloatingHeld;
    if Result then GFloatingHeld := True;
  finally
    GActiveLoopsLock.Release;
  end;
end;

procedure ReleaseWorkspaceSwitch;
begin
  GActiveLoopsLock.Acquire;
  try
    GFloatingHeld := False;
  finally
    GActiveLoopsLock.Release;
  end;
end;

function ActiveToolLoops: Integer;
begin
  GActiveLoopsLock.Acquire;
  try
    Result := GActiveLoops;
  finally
    GActiveLoopsLock.Release;
  end;
end;

function RunToolLoopCounted(const Cfg: TToolLoopConfig;
                            var Messages: array of TMessage;
                            out Loop: TToolLoopResult): Boolean; forward;

function RunToolLoop(const Cfg: TToolLoopConfig;
                     var Messages: array of TMessage;
                     out Loop: TToolLoopResult): Boolean;
var
  Left: Integer;
  Hook: TToolLoopsIdleHook;
  Counted, Floating: Boolean;
begin
  { Counted only while nothing is held. A hold lasts as long as an MCP
    apply or a workspace switch, so the wait is short, and a sleep rather
    than an event: this unit's initialization runs in programs built
    without thread support, where an event cannot be created. A loop
    with no workspace pin on its thread follows the active workspace,
    so a switch waits for it (TryHoldWorkspaceSwitch). }
  Floating := ThreadWorkspace = '';
  { what a background script of this chat is gated by from now on }
  NoteSessionMode(Cfg.SteeringKey, Cfg.Mode);
  repeat
    GActiveLoopsLock.Acquire;
    try
      Counted := (not GLoopsHeld) and not (Floating and GFloatingHeld);
      if Counted then
      begin
        Inc(GActiveLoops);
        if Floating then Inc(GFloatingLoops);
      end;
    finally
      GActiveLoopsLock.Release;
    end;
    if not Counted then Sleep(10);
  until Counted;
  try
    Result := RunToolLoopCounted(Cfg, Messages, Loop);
  finally
    GActiveLoopsLock.Acquire;
    try
      Dec(GActiveLoops);
      if Floating then Dec(GFloatingLoops);
      Left := GActiveLoops;
    finally
      GActiveLoopsLock.Release;
    end;
    if Left = 0 then
    begin
      Hook := OnToolLoopsIdle;
      if Assigned(Hook) then
      try
        Hook;
      except
        on E: Exception do
          LogWarn('tool loop: the idle hook failed: %s', [E.Message]);
      end;
    end;
  end;
end;

{ Does this loop wrap up at its step limit? The loop's own opt-out first,
  then the config it runs under: an embedder's in-memory one when it
  published one, else the process-wide mirror of max_iterations_wrapup. }
function WrapUpWanted(const Cfg: TToolLoopConfig): Boolean;
begin
  if Cfg.DisableLimitWrapUp then Exit(False);
  if Cfg.ActiveConfig <> nil then
    Result := Cfg.ActiveConfig.MaxIterationsWrapUp
  else
    Result := LimitWrapUpEnabled;
end;

(* The step-limit wrap-up call: CallHist plus LimitWrapUpInstruction, tools
   switched off. True when the model answered with text and nothing else;
   Resp is filled either way, so the caller can count the tokens.

   Tools off means tool_choice "none" with the tool list still sent, not an
   empty list. Three reasons: the history is full of tool calls, and some
   servers refuse those when the request declares no tools; the list is
   part of the cached prefix, so dropping it would pay for the whole turn
   again on the one call meant to be cheap; and every provider here has a
   way to say it. A server that ignores the setting and calls a tool
   anyway is a failed wrap-up -- the call is not run.

   The instruction goes after the turn clock, as a message of its own, so
   the messages before it are byte-identical to the last round's and the
   prefix cache still hits. It is a user message because providers drop a
   system message from the history when a system prompt is set.

   Nothing is shown until the answer is accepted. The call is not
   streamed to the caller: text handed on as it arrived could not be
   taken back when the model went on to call a tool, the call failed
   part way, or the operator stopped it -- the user would have read a
   summary that is in neither Loop.Content nor the saved conversation.
   So the reply is held whole, checked, and then delivered once: through
   OnTextDelta for a caller that streams (as one piece -- it is a short
   summary), else through OnText. The call's thinking is not passed on. *)
function RunLimitWrapUp(const Cfg: TToolLoopConfig;
                        const Provider: ILLMProvider; const Model: string;
                        const CallHist: TMessageArray;
                        const Tools: TToolDefinitionArray;
                        const Options: TChatOptions;
                        out Resp: TLLMResponse): Boolean;
var
  Msgs: TMessageArray;
  Opts: TChatOptions;
  i: Integer;
begin
  Result := False;
  Resp := Default(TLLMResponse);
  SetLength(Msgs, Length(CallHist) + 1);
  for i := 0 to High(CallHist) do Msgs[i] := CallHist[i];
  if Trim(Cfg.WrapUpExtra) <> '' then
    Msgs[High(Msgs)] := MakeMessage(mrUser, LimitWrapUpInstruction + ' ' + Trim(Cfg.WrapUpExtra))
  else
    Msgs[High(Msgs)] := MakeMessage(mrUser, LimitWrapUpInstruction);
  Opts := Options;
  Opts.ToolChoice := 'none';
  LogInfo('toolloop: step limit reached (%d) -- asking for a wrap-up, tools off',
          [Cfg.MaxIterations]);
  try
    Resp := Provider.Chat(Msgs, Tools, Model, Opts);
  except
    on E: Exception do
    begin
      LogWarn('toolloop: wrap-up call raised: %s: %s', [E.ClassName, E.Message]);
      Resp := Default(TLLMResponse);
      Resp.StatusCode := -1;
      Exit;
    end;
  end;
  if (Resp.StatusCode < 200) or (Resp.StatusCode >= 300) then
  begin
    LogWarn('toolloop: wrap-up call failed (status=%d) -- leaving the turn ' +
            'as the step limit left it', [Resp.StatusCode]);
    Exit;
  end;
  if Length(Resp.ToolCalls) > 0 then
  begin
    LogWarn('toolloop: the model called %d tool(s) on the wrap-up call ' +
            'despite tool_choice none -- not run', [Length(Resp.ToolCalls)]);
    Exit;
  end;
  if Trim(Resp.Content) = '' then
  begin
    LogWarn('toolloop: wrap-up call returned no text', []);
    Exit;
  end;
  { An operator who pressed Stop while it was being written did not ask
    for a summary; the turn stays the plain limit stop. }
  if Assigned(Cfg.ShouldCancel) and Cfg.ShouldCancel() then
  begin
    LogInfo('toolloop: stopped during the wrap-up call -- summary dropped', []);
    Exit;
  end;
  { Accepted: now, and only now, the caller sees it. The same choice of
    callback the loop's own rounds make. }
  if Assigned(Cfg.OnTextDelta) and Provider.SupportsStreaming then
    Cfg.OnTextDelta(Resp.Content, True)
  else if Assigned(Cfg.OnText) then
    Cfg.OnText(Resp.Content);
  Result := True;
end;

function RunToolLoopCounted(const Cfg: TToolLoopConfig;
                            var Messages: array of TMessage;
                            out Loop: TToolLoopResult): Boolean;
const
  { Per-iteration steering cap. Picoclaw and nanobot both bound this
    around 4-5 to keep a runaway pusher from growing Hist unbounded.
    Drained messages beyond the cap are logged + dropped. }
  MaxSteeringPerTurn = 4;
  { Truncation-recovery budget. A turn that hits the output ceiling with
    no tool call gets a corrective nudge and a bounded number of retries
    before the loop gives up and returns whatever partial text it has. }
  MaxTruncRetries = 2;
  RecoveryNudgeText =
    '[your previous reply produced no usable tool call -- it was cut off at ' +
    'the output-token limit, or the function call was too large to parse -- ' +
    'so NOTHING was saved]' + sLineBreak +
    'Do NOT write file contents or code as prose in your reply, and do NOT ' +
    'cram a whole file into one tool call. To create or change a file, call ' +
    'a tool: write_file (whole file), append_file (add to the end -- build a ' +
    'large file across several turns so no single call is too big), or ' +
    'edit_file / apply_patch (targeted changes). Emit ONE tool call now and ' +
    'keep any prose to one short line.';
var
  Iter, i, bi, j, fbi, sti: Integer;
  RetryAttempt, BackoffMs, MaxWaitMs: Integer;
  RetryCancelled: Boolean;
  Tools: TToolDefinitionArray;
  FallbackModel: string;
  Resp: TLLMResponse;
  Hist: TMessageArray;
  CallHist: TMessageArray;   { Hist + the turn clock; never persisted }
  TurnClock: string;         { stamped once per turn -- see HistWithTurnClock }
  LiveOptions: TChatOptions;
  (* The two shapes of this iteration's call (CallShape): for a provider
     that takes a call note, the history as stored and a system prompt
     without what changes between calls, with the note beside them; for
     any other, the clock in the history and the ledger in the system
     prompt, as always. CallHist/CallOpts is the primary's. *)
  PlainHist, NoteHist: TMessageArray;
  PlainOpts, NoteOpts, CallOpts: TChatOptions;
  Dispatches: array of TToolCallDispatch;
  Batches: TToolBatchArray;
  Batch: TToolBatch;
  Workers: array of TToolCallWorker;
  Steering, BatchSteering, HistSystem, LastProviderErrText, BgBlock, PersistentSP: string;
  StreamedText: string;      { this round's text already passed to OnTextDelta }
  StreamedThought: string;   { this round's thinking already passed to OnThoughtDelta }
  RoundThinking: string;     { what the round's answer thought, capped, to keep }
  Streamer: TLoopTextStreamer;
  Nm: string;   { supersession: the current dispatch's tool name }
  Ledger: TProgressLedger;
  LedgerBlock: string;
  ReadTrack: TReadTracker;   { what this turn already showed the model (ReadTrack) }
  ReadSkip: Boolean;         { RepeatReadSkipWanted, once per turn }
  ToolCallNo: Integer;       { this turn's tool calls so far, for "N calls ago" }
  StreakAt, ReadStreak: Integer;   { read-streak note: threshold, current run }
  StreakNoted: Boolean;      { the note fires once per turn }
  StreakMut: Boolean;        { the registry calls this tool mutating }
  StreakTool: TTool;
  Landed: TLandedWrites;     { writes that landed: their reads are stubbed at the end }
  LoopCanWrite: Boolean;     { build-shaped turn: not plan mode, a writing tool offered }
  Stub: string;              { the repeat-read note for this call }
  ReadStubbed: Boolean;      { this call's read became that note }
  Steers: TSteeringMessageArray;
  TruncRetries: Integer;      { truncation-recovery: retries spent so far }
  AnnounceNudges: Integer;    { announced-step nudges sent this turn (at most 1) }
  VerifyRound, VerifyMax: Integer;   { held-out scenario rounds run / allowed }
  VerifyResults: TScenarioResults;
  TruncNudgePending: Boolean; { fold the corrective nudge next iteration }
  OverflowRetries: Integer;   { reactive-compaction retries spent so far }
  LastPruneIter: Integer;     { 0 = never; the "not every turn" gate }
  PruneInfo: TPruneResult;
  PruneEvery: Integer;
  ForcedCompactOpts: TCompactOptions;
  LoopCompactOpts: TCompactOptions;   { CompactOptsOf, this iteration }
  CallModel: string;                  { the model whose answer Resp is }
  CallProvider: string;               { and the provider entry that served it }
  AnswerProvider: ILLMProvider;       { the provider that answered this iteration }
  WrapResp: TLLMResponse;             { the step-limit wrap-up call's answer }
  LearnedWindow: Integer;             { what an overflow refusal stated }
  PreCompactLen: Integer;
  InContext: string;       { tool output cap (#PR new): in-context
                             body that lands in Hist after the
                             optional StashAndMaybeTruncate pass }
  OrigBody:  string;       { snapshot of the raw tool result before
                             reversible condensation, so the original
                             can be stashed for tool_output_get }
  OrigLen:   Integer;
  Truncated: Boolean;
  SavedSpaceGate: Boolean;   { SPACE gate: caller's value, restored in finally }
  TurnSpan, ChatSpan, ToolSpan: TOtelSpan;
  Turn: TDispatchTurn;       { what this turn's tools may read: CurrentDispatchHistory }
  Guide: TGuideTurn;         { guided runs; nil when Cfg.Guide is off }
  GuideModel, GuideWhy: string;   { whether this turn is guided ("auto", "models") }
  GuideNote, GuideText: string;
  RevMsgs: TMessageArray;    { the self-review's own, fresh conversation }
  RevSys, RevModel: string;
  RevOpts: TChatOptions;
  RevResp: TLLMResponse;
  RevTools: TToolDefinitionArray;
  RevProv: ILLMProvider;
begin
  (* Clear the WHOLE result, not the handful of fields this used to
     name. `out` finalises the managed fields and leaves the rest
     holding whatever the caller's variable held -- and callers reuse
     one variable across turns, so the flags were not garbage, they
     were the LAST turn's answer.

     That was a live bug, found by the cancellation tests below. The
     interactive agent declares Loop once and runs every prompt through
     it. HitMaxIterations is set when a turn runs out of iterations and
     cleared on no path a normal turn takes -- so one capped turn made
     the CLI print "stopped at the tool-call limit -- reply continue" on
     every later turn in that session, including turns that answered
     perfectly. Cancelled would have inherited the same fault the day it
     shipped. One assignment, and every field starts each turn honest. *)
  Loop := Default(TToolLoopResult);

  if Cfg.Provider = nil then Exit(False);

  { SPACE-mode gate: initialise unconditionally (handler threads are
    reused across gateway requests; last request's True must not leak)
    and remember the caller's value for the nested-loop case. Seeded
    from PLAN.md existence so a resumed SPACE session with a plan on
    disk starts unlocked -- see the threadvar's comment. }
  SavedSpaceGate := GSpacePlanDone;
  GSpacePlanDone := PlanFileHasContent;

  { openclaw.agent.turn span (tier-1 instrumentation point). Wraps
    the whole tool loop -- everything below up to the final
    Result := True / Result := False flows through this span.
    Pascal's Exit cleanly traverses try/finally, so every
    Exit(True) / Exit(False) deeper in the loop still finishes
    the span. TurnSpan is nil when OTel is off; all Set/Finish
    helpers tolerate nil. }
  TurnSpan := StartSpan('openclaw.agent.turn', oskInternal, '');
  Guide := nil;
  Turn := TDispatchTurn.Create;
  Turn.Hist := @Hist;
  Turn.SysPrompt := @LiveOptions.SystemPrompt;
  try
    SetAttrStr(TurnSpan, 'gen_ai.request.model',  Cfg.Model);
    SetAttrStr(TurnSpan, 'gen_ai.operation.name', 'chat');
    SetAttrInt(TurnSpan, 'openclaw.max_iterations', Cfg.MaxIterations);
    if Cfg.Provider <> nil then
      SetAttrStr(TurnSpan, 'gen_ai.provider.name', Cfg.Provider.GetName);

  { Annotate the log stream once per turn with the canonical sender
    id (picoclaw parity -- pkg/identity). Hooks and post-hoc audit
    tooling can grep for `identity=` to attribute actions. Empty
    canonical id means CLI / cron / embedder use without a
    populated TIdentity -- we skip the log line to keep noise low. }
  if CanonicalOf(Cfg.Identity) <> '' then
    LogDebug('toolloop start identity=%s', [FormatIdentity(Cfg.Identity)]);

  { Copy input messages to a growable history. }
  SetLength(Hist, Length(Messages));
  for i := 0 to High(Messages) do Hist[i] := Messages[i];

  { Local mutable copy of Cfg.Options so compaction can fold the
    summary into LiveOptions.SystemPrompt without touching the
    caller's const Cfg. The provider call uses LiveOptions, not
    Cfg.Options, from here on. }
  LiveOptions := Cfg.Options;
  { A conversation compacted in an earlier turn (its summary is in the
    prompt it resumes with) keeps the tools that reach its record. }
  if HasCompactionSummary(LiveOptions.SystemPrompt) then
    RevealRecordTools(Cfg);

  if Cfg.Registry <> nil then
    Tools := Cfg.Registry.ToProviderDefs
  else
    SetLength(Tools, 0);

  { Progress ledger: anchor this turn to its goal once, up front. The
    tally itself accumulates per dispatch round below. }
  Ledger := Default(TProgressLedger);
  if not Cfg.DisableProgressLedger then
    Ledger.Goal := ExtractLoopGoal(Messages);
  ReadTrackClear(ReadTrack);
  { resolve tracked paths where this loop's tools resolve them }
  ReadTrack.Workspace := Cfg.Workspace;
  ReadSkip := RepeatReadSkipWanted(Cfg);
  ToolCallNo := 0;
  StreakAt := ReadStreakNudgeAt(Cfg);
  ReadStreak := 0;
  StreakNoted := False;
  SetLength(Landed, 0);
  TruncRetries := 0;
  AnnounceNudges := 0;
  if Cfg.Guide.Enabled and (Cfg.Provider <> nil) then
  begin
    GuideModel := Cfg.Model;
    if GuideModel = '' then GuideModel := Cfg.Provider.GetDefaultModel;
    if GuideWantedFor(Cfg.Guide, Cfg.Provider.GetName, GuideModel, GuideWhy) then
      Guide := TGuideTurn.Create(Cfg.Guide, Cfg.Workspace, ExtractBrief(Messages))
    else
      LogInfo('guide: off for this turn (%s)', [GuideWhy]);
  end;
  VerifyRound := 0;
  VerifyMax := Cfg.VerifyMaxRounds;
  if VerifyMax <= 0 then VerifyMax := DefaultVerifyMaxRounds;
  TruncNudgePending := False;
  OverflowRetries := 0;
  LastPruneIter := 0;
  PruneEvery := Cfg.PruneMinIterations;
  if PruneEvery < 1 then PruneEvery := 1;

  Iter := 0;
  { When progressive disclosure is on (PasClaw.MCP.Disclosure), the
    model can call tool_search mid-loop to reveal deferred tools.
    Reveal mutates the registry's FRevealed set; the next
    ToProviderDefs call will then include the newly-revealed tools.
    We re-snapshot Tools inside the iter loop (just before each
    provider call) so a reveal at iter N becomes visible at iter
    N+1. Cheap -- ToProviderDefs is an array copy under one CS. }
  { Stamp the per-turn identity onto every registered hook so
    override implementations can read `Self.Identity` from any of
    the BeforeTurn / BeforeToolCall / AfterToolResult / OnError
    virtuals -- the alternative (threading TIdentity through every
    hook signature) would break every existing TPasClawHook
    subclass. Codex P2 on PR #119. Identity is per-loop, not
    per-iteration, so set once before the loop. }
  for i := 0 to High(Cfg.Hooks) do
    if Cfg.Hooks[i] <> nil then
      Cfg.Hooks[i].Identity := Cfg.Identity;
  { One reading per turn, like Identity above: every iteration of this
    turn shows the model the same time, so the stamped message stays
    byte-identical across iterations and implicit prefix caches keep
    hitting. Sub-minute drift while the model works is below the
    resolution this is used at. }
  TurnClock := NowStampWithZone;
  { Explicit, because a cancel on the very first boundary reads Resp
    before any provider call has filled it. FPC zeroes the managed
    fields of a local record and leaves the rest alone, so this was
    only accidentally safe; say it instead of relying on it. }
  Resp := Default(TLLMResponse);
  AnswerProvider := Cfg.Provider;
  CallModel := Cfg.Model;
  while Iter < Cfg.MaxIterations do
  begin
    Inc(Iter);
    LogDebug('toolloop iteration %d / %d', [Iter, Cfg.MaxIterations]);

    (* Boundary 1: before the provider call. The history is coherent
       here and nothing is in flight, so stopping costs only the turn
       that has not started. This is the check that catches a loop
       grinding through its iteration budget. *)
    if Assigned(Cfg.ShouldCancel) and Cfg.ShouldCancel() then
    begin
      LogInfo('toolloop: cancelled before iteration %d', [Iter]);
      Loop.Content     := Resp.Content;
      Loop.Iterations  := Iter - 1;
      Loop.Cancelled   := True;
      Loop.CancelledAt := 'before the model call';
      Loop.FinalMessages     := PersistableHist(Hist, Landed);
      Loop.FinalSystemPrompt := LiveOptions.SystemPrompt;
      { Same tally the max-iteration stop hands back, and needed here for
        the same reason: a stopped turn that is later resumed must not
        redo the files it already wrote. }
      if not Cfg.DisableProgressLedger then
        Loop.LedgerSummary := FormatLedgerSummary(Ledger);
      Exit(True);
    end;

    { Pre-call compaction. NeedsCompact is a cheap token estimate;
      only when it trips do we pay for a summariser round.
      CompactMessages may rewrite Hist AND modify
      LiveOptions.SystemPrompt -- the summary folds into the system
      prompt because both OpenAI and Anthropic builders silently
      drop in-message mrSystem entries when SystemPrompt is set
      (Codex PR #87 P1). Returns verbatim on summariser failure,
      so a broken summary can never wipe live context.

      Moved BEFORE the ephemeral drains (steering / bg) so
      compaction's persistent rebuild of SystemPrompt happens on a
      clean baseline. The ephemeral folds below get snapshot-and-
      restored around the provider call so they don't pollute
      Loop.FinalSystemPrompt (which Cmd.Agent persists across
      turns). Codex P2 on PR #211. }
    (* Prune BEFORE compaction, and not every turn.

       Pruning is lossless for everything that survives it -- the
       transcript keeps its own words -- so it is always the better
       trade when it is enough on its own, and a session is usually
       oversized because of a few enormous tool results rather than
       because the conversation is long. Deleting those often puts the
       history back under the compaction threshold, and the turn keeps
       a real transcript instead of a summary of one.

       Rate-limited on top of the threshold: once the history is big it
       stays big, so an unguarded check would spend a strong-model call
       every single iteration, and the second pass in a row has almost
       nothing left to find. *)
    if Cfg.PruneEnabled and
       ((LastPruneIter = 0) or (Iter - LastPruneIter >= PruneEvery)) and
       NeedsPrune(Hist, LiveOptions.SystemPrompt,
                  Cfg.PruneOpts.ThresholdTokens) then
    begin
      LastPruneIter := Iter;
      Hist := PruneMessages(Cfg.Provider, Cfg.Model, Hist,
                            Cfg.PruneOpts, PruneInfo);
    end;

    if Cfg.CompactEnabled then
    begin
      LoopCompactOpts := CompactOptsOf(Cfg);
      if NeedsCompact(Hist, LiveOptions.SystemPrompt, Tools,
                      LoopCompactOpts.ThresholdTokens) then
      begin
        Hist := CompactMessages(Cfg.Provider, CompactModelOf(Cfg), Hist,
                                 LiveOptions, LoopCompactOpts);
        if HasCompactionSummary(LiveOptions.SystemPrompt) then
          RevealRecordTools(Cfg);
      end;
    end;

    { Snapshot the persistent SystemPrompt so we can restore it
      after Provider.Chat -- everything compaction did above is
      meant to survive into Loop.FinalSystemPrompt; everything the
      ephemeral drains do below is one-turn-only. }
    PersistentSP := LiveOptions.SystemPrompt;

    { Progress-ledger fold (A1). Ephemeral like the drains below --
      restored to PersistentSP after the provider call. Skipped on
      iteration 1: there is no progress to report yet, and keeping the
      first call's system prompt pristine preserves the cross-turn
      prefix-cache hit (the block only exists on iterations >= 2 and is
      deliberately cache-stable across them; see FormatLedgerBlock). }
    (* Made here, placed at the call (CallShape): in the system prompt
       right after its persistent part, as before, or -- for a provider
       that takes a call note -- in the note, where a ledger that changes
       on every iteration that writes a file does not move the system
       prompt and with it the whole cached history. *)
    LedgerBlock := '';
    if (not Cfg.DisableProgressLedger) and (Iter > 1) then
      LedgerBlock := FormatLedgerBlock(Ledger, Cfg.Mode = pmPlan);

    { No-tool-call recovery fold. A prior iteration ended with no usable tool
      call for a recoverable reason (output-ceiling truncation or a malformed
      function call -- see the no-tool-call branch below); fold a corrective
      nudge into THIS iteration's system prompt, then clear the flag so a
      later clean turn doesn't carry it. Ephemeral like the ledger --
      restored to PersistentSP after the provider call. }
    if TruncNudgePending then
    begin
      if LiveOptions.SystemPrompt <> '' then
        LiveOptions.SystemPrompt := LiveOptions.SystemPrompt + sLineBreak + sLineBreak;
      LiveOptions.SystemPrompt := LiveOptions.SystemPrompt + RecoveryNudgeText;
      TruncNudgePending := False;
    end;

    { Mid-loop steering: drain any user follow-ups that arrived
      while we were busy (CLI `pasclaw steer <id> "..."`, channels
      with concurrent polling) and fold each into LiveOptions.
      SystemPrompt as a "[user steering received mid-turn]" addendum
      so the next provider call's `system` field carries them.

      We CANNOT append mrSystem to Hist here -- the OpenAI builder
      (PasClaw.Providers.OpenAI.pas:148-151) and Anthropic
      (PasClaw.Providers.Anthropic.pas:170-172) and Gemini all skip
      in-history mrSystem entries when Options.SystemPrompt is
      already populated (which it is on the CLI path,
      BuildLoopConfig always sets it). The drain would then
      permanently consume the queue without the model ever seeing
      the correction. Folding into SystemPrompt is the same channel
      compaction uses for the same reason. (Codex P1 on PR #120.)

      Cap at MaxSteeringPerTurn so a runaway pusher can't grow the
      system prompt unbounded; the cap matches nanobot's
      _MAX_INJECTIONS_PER_TURN sanity bound. Cache breakpoint
      invalidates for the steering turn -- acceptable cost. }
    { Background-subagent drain. Same channel as steering -- fold
      into LiveOptions.SystemPrompt because providers skip in-
      history mrSystem when SystemPrompt is set. Folded BEFORE
      steering so a user steering message that mentions the result
      arrives logically after the result the model sees. Late-bound
      hook to break the circular dep; assigned by
      PasClaw.Agent.SubagentBg.initialization.

      Drained results are EPHEMERAL: they go to this provider call
      only, then LiveOptions.SystemPrompt is restored to
      PersistentSP just before the next iteration. The
      drain-once contract inside the coordinator (FCollected) is
      no longer the only line of defence -- Codex P2 on PR #211. }
    if (Cfg.BackgroundDrainKey <> '') and Assigned(GBackgroundDrainHook) then
    begin
      BgBlock := GBackgroundDrainHook(Cfg.BackgroundDrainKey, 8192);
      if BgBlock <> '' then
      begin
        if LiveOptions.SystemPrompt <> '' then
          LiveOptions.SystemPrompt := LiveOptions.SystemPrompt + sLineBreak + sLineBreak;
        LiveOptions.SystemPrompt := LiveOptions.SystemPrompt + BgBlock;
      end;
    end;

    (* A note from the agent that started this loop. Folded like the
       background block: this call only, never the persistent prompt, so a
       later run of the same conversation does not inherit an old "stop". *)
    if Assigned(Cfg.OnParentNote) then
    begin
      try
        BgBlock := Cfg.OnParentNote();
      except
        BgBlock := '';
      end;
      if BgBlock <> '' then
      begin
        if LiveOptions.SystemPrompt <> '' then
          LiveOptions.SystemPrompt := LiveOptions.SystemPrompt + sLineBreak + sLineBreak;
        LiveOptions.SystemPrompt := LiveOptions.SystemPrompt + BgBlock;
      end;
    end;

    if Cfg.SteeringKey <> '' then
    begin
      Steers := DrainSteering(Cfg.SteeringKey, MaxSteeringPerTurn);
      if Length(Steers) > 0 then
      begin
        if LiveOptions.SystemPrompt <> '' then
          LiveOptions.SystemPrompt := LiveOptions.SystemPrompt + sLineBreak + sLineBreak;
        LiveOptions.SystemPrompt := LiveOptions.SystemPrompt +
          '[user steering received mid-turn]';
        for sti := 0 to High(Steers) do
        begin
          LogDebug('steering[%s] injecting: %s',
                   [Cfg.SteeringKey, Copy(Steers[sti].Text, 1, 80)]);
          LiveOptions.SystemPrompt := LiveOptions.SystemPrompt +
            sLineBreak + '- ' + Steers[sti].Text;
        end;
      end;
    end;

    { Fire BeforeTurn hooks. Embedder can mutate Hist (e.g. inject
      a system note based on out-of-band state) or set
      ContinueTurn := False to abort the loop gracefully with
      whatever content was last accumulated. }
    if (Length(Cfg.Hooks) > 0) and (not HooksBeforeTurn(Cfg.Hooks, Hist)) then
    begin
      Loop.Content    := Resp.Content;   { last response, possibly empty }
      Loop.StoppedByHook := True;        { a hook's stop, not the step limit }
      Loop.Iterations := Iter;
      Loop.FinalMessages    := PersistableHist(Hist, Landed);
      Loop.FinalSystemPrompt := LiveOptions.SystemPrompt;
      Exit(True);
    end;

    { Wrapping Cfg.Provider.Chat in try/except: most provider
      implementations classify network / TLS / parse failures
      themselves and return StatusCode := -1, but an unexpected
      exception (out-of-memory in CollapseSSE, malformed JSON the
      builder doesn't catch, Indy raising EIdSocketError on a
      torn-down TLS handshake) used to propagate out and bypass
      the OnError hook entirely. Now any raised exception turns
      into a synthetic -1 response -- the fallback walk continues
      and the post-walk HooksOnError check fires with the
      diagnostic text out-of-band. (Codex P2 on PR #113.)

      Diagnostic text goes into LastProviderErrText (local),
      NOT into Resp.Content. If we stashed exception text in
      Resp.Content, the outer "no tool calls, exit cleanly" path
      would surface it as Loop.Content -- i.e. as the assistant's
      reply to the user, leaking internal parser / socket / TLS
      details through to the caller. Hook embedders that want the
      diagnostic still get it via OnError. (Codex P2 on PR #114.) }
    LastProviderErrText := '';
    { Refresh the per-request tools array. tool_search reveals MCP
      tools by mutating the registry; the next provider call needs
      the updated def list so a newly-revealed schema is callable
      without waiting a full user turn. ToProviderDefs holds the
      registry CS for the duration of one array copy, which is
      microseconds even for fat MCP catalogs. }
    if Cfg.Registry <> nil then
      Tools := Cfg.Registry.ToProviderDefs;

    { The clock rides in the messages array, after the cache breakpoints --
      see HistWithTurnClock. Built ONCE per iteration, here, so the primary
      call and every fallback below send the same history: a fallback
      answers the turn just as the primary would. Hist itself is untouched,
      so the persisted transcript stays clean. }
    (* A provider that takes the clock in its call note (after the last
       cache mark) never sees it in a message, so only the others record
       it on the message: from then on that message goes out with the same
       stamp on every request, the history stays append-only across turns
       and an implicit prefix cache keeps matching. *)
    if not ProviderTakesCallNote(Cfg.Provider) then
      StampTurnClock(Hist, TurnClock);
    PlainHist := HistWithTurnClock(Hist, TurnClock);
    PlainOpts := LiveOptions;
    PlainOpts.SystemPrompt := WithLedger(LiveOptions.SystemPrompt, PersistentSP,
                                         LedgerBlock);
    NoteHist := Copy(Hist, 0, Length(Hist));
    NoteOpts := LiveOptions;
    NoteOpts.SystemPrompt := WithoutTurnVolatile(LiveOptions.SystemPrompt,
                                                 NoteOpts.CallNote);
    NoteOpts.CallNote := JoinCallNote(NoteOpts.CallNote, TurnClock, LedgerBlock);
    CallShape(Cfg.Provider, PlainHist, NoteHist, PlainOpts, NoteOpts,
              CallHist, CallOpts);

    { gen_ai chat span (tier-2 instrumentation). Wraps the actual
      provider request -- naming follows openclaw / Langfuse so
      backend dashboards recognise the span shape. Token counts
      are stamped on success; status flips to error on a non-2xx
      StatusCode or an exception. }
    ChatSpan := StartSpan('chat ' + Cfg.Model, oskClient, '');
    try
      SetAttrStr(ChatSpan, 'gen_ai.operation.name', 'chat');
      SetAttrStr(ChatSpan, 'gen_ai.request.model',  Cfg.Model);
      SetAttrStr(ChatSpan, 'gen_ai.provider.name',  Cfg.Provider.GetName);
      SetAttrInt(ChatSpan, 'openclaw.turn.iteration', Iter);
      StreamedText := '';
      StreamedThought := '';
      try
        if (Assigned(Cfg.OnTextDelta) or
            (Assigned(Cfg.OnThoughtDelta) and not Cfg.ThoughtsAfterRound) or
            not Cfg.NoStreamCalls) and
           Cfg.Provider.SupportsStreaming then
        begin
          { Streamed: the caller sees the text (and thinking) as it is
            written -- and a caller that shows neither still gets bytes
            flowing, so a long answer does not stall the transport. Thinking
            the caller wants after the round (ThoughtsAfterRound, no text
            callback) is not passed on live: the round's end passes it. }
          Streamer := TLoopTextStreamer.Create;
          try
            Streamer.Fn := Cfg.OnTextDelta;
            if Assigned(Cfg.OnTextDelta) or not Cfg.ThoughtsAfterRound then
              Streamer.ThoughtFn := Cfg.OnThoughtDelta;
            Resp := Cfg.Provider.ChatStream(CallHist, Tools, Cfg.Model,
                                            CallOpts, Streamer.OnChunk);
          finally
            StreamedText := Streamer.Text;
            StreamedThought := Streamer.ThoughtText;
            Streamer.Free;
          end;
          { An empty turn showed nothing, so it can be asked again, as
            ChatWithEmptyRetry does for an unstreamed one. }
          if (StreamedText = '') and (Cfg.StreamReliability.EmptyRetryAttempts > 0) and
             (Resp.StatusCode >= 200) and (Resp.StatusCode < 300) and IsEmptyTurn(Resp) then
          begin
            { another request answers the round }
            RetractStreamedThought(Cfg, StreamedThought);
            Resp := ChatWithEmptyRetry(Cfg.Provider, CallHist, Tools, Cfg.Model,
                                        CallOpts, Cfg.StreamReliability);
          end;
        end
        else
          { Empty-turn auto-retry. When StreamReliability.EmptyRetryAttempts
            is 0 (default record zero, the legacy shape) ChatWithEmptyRetry
            is a one-shot call -- identical to the pre-PR behaviour. }
          Resp := ChatWithEmptyRetry(Cfg.Provider, CallHist,
                                      Tools, Cfg.Model,
                                      CallOpts, Cfg.StreamReliability);
      except
        on E: Exception do
        begin
          LogWarn('provider Chat raised: %s: %s', [E.ClassName, E.Message]);
          Resp := Default(TLLMResponse);
          Resp.StatusCode := -1;
          LastProviderErrText := Cfg.Provider.GetName + ': '
                                 + E.ClassName + ': ' + E.Message;
          SetStatus(ChatSpan, oscError, E.ClassName + ': ' + E.Message);
        end;
      end;
    finally
      SetAttrInt(ChatSpan, 'http.response.status_code',  Resp.StatusCode);
      SetAttrInt(ChatSpan, 'gen_ai.usage.input_tokens',  Resp.Usage.InputTokens);
      SetAttrInt(ChatSpan, 'gen_ai.usage.output_tokens', Resp.Usage.OutputTokens);
      if Resp.FinishReason <> '' then
        SetAttrStr(ChatSpan, 'gen_ai.response.finish_reason', Resp.FinishReason);
      if (Resp.StatusCode >= 200) and (Resp.StatusCode < 300) then
        SetStatus(ChatSpan, oscOk, '')
      else if ChatSpan <> nil then
        SetStatus(ChatSpan, oscError,
                  'provider status ' + IntToStr(Resp.StatusCode));
      FinishSpan(ChatSpan);
    end;
    { Provider fallback. Retryable conditions: HTTP 408 / 429 / 5xx,
      and StatusCode <= 0 (network / TLS / pre-HTTP failure that the
      provider couldn't classify). Walk Cfg.Fallbacks in order until
      one returns a 2xx.

      Model selection per fallback: ask the fallback's own
      GetDefaultModel -- anthropic-only model names ("claude-opus-4-7")
      passed verbatim to an OpenAI fallback would fail at the remote
      API and trigger the next fallback even when the chain was
      otherwise healthy. A non-empty Cfg.FallbackModels[fbi] overrides
      this entirely -- that is how the auto-router preserves the caller's
      explicitly requested model when it prepends the original primary as
      Fallbacks[0]. Otherwise we only fall back to Cfg.Model when the
      fallback explicitly returns '' for its GetDefaultModel. }
    (* Same-provider retry before the fallback walk. A 429 means "you are
       going too fast", not "this provider is broken" -- switching providers
       on it wastes a healthy primary and, with no fallbacks configured, used
       to fall through to the no-tool-call nudge path and get retried by
       accident. Bounded, with the backoff doubling per attempt. *)
    (* The wait between tries is our own backoff, or what the provider
       asked for when that is longer: a per-minute limit says "retry in
       37s", and retrying after 750 ms and 1.5 s just spent both tries
       inside the same minute. A wait longer than ProviderRetryMaxWaitMs
       (a daily quota says hours) gets no retry at all. *)
    CallModel := Cfg.Model;   { whose answer Resp is -- a fallback's, after the walk }
    CallProvider := ProviderEntryName(Cfg.Provider);
    AnswerProvider := Cfg.Provider;
    RetryAttempt := 0;
    RetryCancelled := False;
    MaxWaitMs := Cfg.ProviderRetryMaxWaitMs;
    if MaxWaitMs <= 0 then MaxWaitMs := DefaultProviderRetryMaxWaitMs;
    while (IsTransientHttpStatus(Resp.StatusCode) or
           IsTransientTransportFailure(Resp.StatusCode,
                                       LastProviderErrText + ' ' + Resp.Content))
          and (RetryAttempt < Cfg.ProviderRetryAttempts) do
    begin
      if Resp.RetryAfterMs > MaxWaitMs then
      begin
        LogWarn('provider returned status=%d and asks to wait %d s -- longer ' +
                'than provider_retry_max_wait_ms (%d ms), so no retry',
                [Resp.StatusCode, (Resp.RetryAfterMs + 999) div 1000, MaxWaitMs]);
        Break;
      end;
      Inc(RetryAttempt);
      BackoffMs := Cfg.ProviderRetryBackoffMs;
      for i := 2 to RetryAttempt do BackoffMs := BackoffMs * 2;
      if Resp.RetryAfterMs > BackoffMs then BackoffMs := Resp.RetryAfterMs;
      LogWarn('provider returned status=%d -- retry %d/%d after %d ms',
              [Resp.StatusCode, RetryAttempt, Cfg.ProviderRetryAttempts,
               BackoffMs]);
      if not WaitUnlessCancelled(Cfg, BackoffMs) then
      begin
        RetryCancelled := True;
        Break;
      end;
      { the retry answers, not the stream }
      RetractStreamedThought(Cfg, StreamedThought);
      try
        Resp := QuietProviderCall(Cfg, Cfg.Provider, CallHist, Tools,
                                  Cfg.Model, CallOpts);
        LastProviderErrText := '';
      except
        on E: Exception do
        begin
          LogWarn('provider retry raised: %s: %s', [E.ClassName, E.Message]);
          LastProviderErrText := E.Message;
          Resp := Default(TLLMResponse);
          Resp.StatusCode := -1;
          Break;   { an exception is not the transient the server promised }
        end;
      end;
    end;

    if IsRetryableStatus(Resp.StatusCode) and (Length(Cfg.Fallbacks) > 0)
       and not RetryCancelled then
    begin
      LogWarn('provider primary returned status=%d, walking %d fallback(s)',
              [Resp.StatusCode, Length(Cfg.Fallbacks)]);
      for fbi := 0 to High(Cfg.Fallbacks) do
      begin
        if Cfg.Fallbacks[fbi] = nil then Continue;
        if (fbi <= High(Cfg.FallbackModels)) and (Cfg.FallbackModels[fbi] <> '') then
          FallbackModel := Cfg.FallbackModels[fbi]
        else
        begin
          FallbackModel := Cfg.Fallbacks[fbi].GetDefaultModel;
          if FallbackModel = '' then FallbackModel := Cfg.Model;
        end;
        LogDebug('fallback %d: trying %s with model=%s',
                 [fbi, Cfg.Fallbacks[fbi].GetName, FallbackModel]);
        CallModel := FallbackModel;
        CallProvider := ProviderEntryName(Cfg.Fallbacks[fbi]);
        { a fallback answers, not the stream }
        RetractStreamedThought(Cfg, StreamedThought);
        AnswerProvider := Cfg.Fallbacks[fbi];
        try
          { CallHist, not Hist: a fallback answers the turn just as the
            primary would, and dropping the clock here would lose it during
            exactly the outages and rate limits that engage fallbacks
            (Codex P2, PR #543). }
          { in the shape this fallback takes }
          CallShape(Cfg.Fallbacks[fbi], PlainHist, NoteHist, PlainOpts, NoteOpts,
                    CallHist, CallOpts);
          Resp := QuietProviderCall(Cfg, Cfg.Fallbacks[fbi], CallHist, Tools,
                                    FallbackModel, CallOpts);
          { Successful call clears the diagnostic -- only the LAST failed
            attempt's text should surface to hooks. }
          LastProviderErrText := '';
        except
          on E: Exception do
          begin
            LogWarn('fallback %s Chat raised: %s: %s',
                    [Cfg.Fallbacks[fbi].GetName, E.ClassName, E.Message]);
            Resp := Default(TLLMResponse);
            Resp.StatusCode := -1;
            LastProviderErrText := Cfg.Fallbacks[fbi].GetName + ': '
                                   + E.ClassName + ': ' + E.Message;
          end;
        end;
        if not IsRetryableStatus(Resp.StatusCode) then
        begin
          LogWarn('fallback hit: %s status=%d',
                  [Cfg.Fallbacks[fbi].GetName, Resp.StatusCode]);
          Break;
        end;
      end;
    end;
    { Restore SystemPrompt to its pre-drain state so the next
      iteration -- and Loop.FinalSystemPrompt, which Cmd.Agent
      persists as Session.Meta.SystemPromptOverride -- carry only
      the compaction-stable baseline, not the ephemeral bg drain or
      steering folds. Codex P2 on PR #211: without this, a
      [background subagent results] block delivered once on turn N
      would get baked into the persisted SystemPrompt and replayed
      on turns N+1, N+2, etc., causing unbounded prompt growth and
      stale result repetition. }
    LiveOptions.SystemPrompt := PersistentSP;

    (* Reactive compaction: the provider says the request itself was
       too big. The proactive check above runs on a 4-chars-per-token
       estimate that runs LOW on token-dense content (CJK, base64,
       minified code), and when it is wrong the call comes back as a
       context-overflow 400 that no fallback can fix -- every
       provider gets the same oversized request. Until now that was a
       dead end; the turn failed with the estimator's error.

       So when the final status after the fallback walk classifies as
       an overflow, compact with the threshold forced and run the
       iteration again. Once per loop: if the retry still overflows,
       something is genuinely too big for the window -- likely a
       single message the cut cannot drop -- and the error should
       surface rather than spin. The retry is only taken when
       compaction actually shrank the history, for the same reason.

       Ordered after the PersistentSP restore, deliberately: the
       forced compaction folds its summary into the persistent
       baseline (where it belongs, and where the next iteration's
       ephemeral drains stack on top of it), not into this
       iteration's already-decorated prompt. This firing at all means
       the estimator was wrong -- LogWarn, so it shows up. *)
    if Cfg.CompactEnabled and (OverflowRetries < 1) and
       ((Resp.StatusCode < 200) or (Resp.StatusCode >= 300)) and
       (IsContextOverflowError(Resp.StatusCode, Resp.Content) or
        IsContextOverflowError(Resp.StatusCode, LastProviderErrText)) then
    begin
      Inc(OverflowRetries);
      { The refusal usually states the limit: remember it for the model
        that refused, so the proactive check compacts before it from
        now on instead of meeting it again. }
      LearnedWindow := ParseContextLimit(Resp.Content);
      if LearnedWindow = 0 then LearnedWindow := ParseContextLimit(LastProviderErrText);
      if LearnedWindow > 0 then
      begin
        NoteContextLimit(CallProvider, CallModel, LearnedWindow);
        LogInfo('compact: %s on %s refused over its %d-token window -- ' +
                'compacting below that from now on',
                [CallModel, CallProvider, LearnedWindow]);
      end;
      ForcedCompactOpts := CompactOptsOf(Cfg);
      ForcedCompactOpts.ThresholdTokens := 1;
      { Same model choice as the proactive pass above. }
      PreCompactLen := Length(Hist);
      Hist := CompactMessages(Cfg.Provider, CompactModelOf(Cfg), Hist,
                               LiveOptions, ForcedCompactOpts);
      if Length(Hist) < PreCompactLen then
      begin
        RevealRecordTools(Cfg);
        LogWarn('compact: reactive pass after context overflow (status=%d), ' +
                '%d -> %d msgs -- retrying the call',
                [Resp.StatusCode, PreCompactLen, Length(Hist)]);
        Continue;
      end;
      LogWarn('compact: context overflow (status=%d) but nothing left to ' +
              'compact -- surfacing the error', [Resp.StatusCode]);
    end;

    Loop.LastResp := Resp;
    { Roll up usage across every provider call in this loop (incl.
      successful fallbacks). Per-iteration cache writes and reads
      from intermediate tool-using turns would otherwise be lost
      when /status / FormatTokenLine read only LastResp. Codex P2
      on PR #118. }
    Inc(Loop.TotalUsage.InputTokens,        Resp.Usage.InputTokens);
    Inc(Loop.TotalUsage.OutputTokens,       Resp.Usage.OutputTokens);
    Inc(Loop.TotalUsage.CacheReadTokens,    Resp.Usage.CacheReadTokens);
    Inc(Loop.TotalUsage.CacheCreatedTokens, Resp.Usage.CacheCreatedTokens);
    { and into the session now, not only when the turn ends }
    HandOnRunningStats(Cfg, Loop);

    { Provider failure surfaces to hooks. After the fallback walk
      above, fire OnError(hsProviderCall) whenever the final status
      isn't a 2xx -- including non-positive codes (StatusCode <= 0)
      which the HTTP helper uses to flag pre-HTTP failures: DNS
      lookup miss, TLS handshake refusal, socket reset, no
      OpenSSL IO handler. Earlier this guard required StatusCode > 0
      and silently skipped exactly those cases -- the ones an audit
      / alerting hook most wants to see. (Codex P2 on PR #111.) }
    if (Length(Cfg.Hooks) > 0) and
       ((Resp.StatusCode < 200) or (Resp.StatusCode >= 300)) then
    begin
      { Diagnostic preference order:
          1. LastProviderErrText  -- exception text we caught above.
                                    Highest priority because we know
                                    it's our own structured failure
                                    and won't leak into Loop.Content.
          2. Resp.Content         -- typically the provider's error
                                    JSON body on a non-2xx HTTP
                                    response. Useful telemetry; we
                                    don't filter it because the
                                    provider returned it deliberately.
          3. Just status=%d       -- nothing else available. }
      if LastProviderErrText <> '' then
        HooksOnError(Cfg.Hooks, hsProviderCall,
                      Format('provider returned status=%d: %s',
                             [Resp.StatusCode, LastProviderErrText]))
      else if Resp.Content <> '' then
        HooksOnError(Cfg.Hooks, hsProviderCall,
                      Format('provider returned status=%d: %s',
                             [Resp.StatusCode, Resp.Content]))
      else
        HooksOnError(Cfg.Hooks, hsProviderCall,
                      Format('provider returned status=%d', [Resp.StatusCode]));
    end;

    (* A provider that could not answer is not a model turn. Stop here.

       Until now a hard provider failure fell through into the normal
       response handling: its error text became Resp.Content, the empty
       ToolCalls array took the no-tool-call branch, and an empty
       FinishReason made that branch's retry guard fire -- so the loop
       nudged and retried against a provider that was never going to
       answer, burned every iteration, and then reported "hit the
       tool-call limit while still working -- this task is probably
       unfinished". Every part of that is wrong: no work happened, the
       task is not merely unfinished, and the suggested remedy
       (--max-iterations N) buys N more identical failures.

       Reproduced with the relay provider and no gateway: the CLI holds no
       relay queue -- it lives in the gateway process -- so Chat() returns
       StatusCode -1 with an explanatory string, and `pasclaw agent` spun
       the full iteration budget before blaming the budget.

       Placed after the fallback walk and the reactive-compaction retry, so
       both still get their chance; this only fires once nothing else can
       rescue the call. The status stays on Loop.LastResp for callers that
       want to distinguish it. *)
    if (Resp.StatusCode < 200) or (Resp.StatusCode >= 300) then
    begin
      if LastProviderErrText <> '' then
        Loop.Content := LastProviderErrText
      else if Trim(Resp.Content) <> '' then
        Loop.Content := Resp.Content
      else
        Loop.Content := Format('provider returned status=%d and no content',
                               [Resp.StatusCode]);
      LogWarn('toolloop: provider call failed (status=%d) -- stopping the ' +
              'turn rather than retrying a provider that cannot answer',
              [Resp.StatusCode]);
      Loop.LastResp          := Resp;
      Loop.Iterations        := Iter;
      Loop.FinalMessages     := PersistableHist(Hist, Landed);
      Loop.FinalSystemPrompt := LiveOptions.SystemPrompt;
      { Explicitly NOT HitMaxIterations: nothing was in flight, so there is
        no pending work to continue and no budget to raise. }
      Loop.HitMaxIterations  := False;
      Exit(True);
    end;

    (* The round's thinking, for a reader. A streamed round has shown it
       already, piece by piece -- when the stream's own response is the one
       that answered. A round answered by anything else (not streamed, or a
       retry or a fallback after the stream failed) hands over what ITS
       response carried, in one piece marked First. What a failed stream
       showed before it broke off is not the answer's thinking: it was
       taken back when the stream's response was given up
       (RetractStreamedThought), and is not kept. Kept, capped, with the round's message
       below -- never in Content, so it is not the reply, is not sent back
       to a model as text, and is not what gets read aloud. *)
    RoundThinking := Resp.Thinking;
    if RoundThinking = '' then RoundThinking := StreamedThought;
    if (StreamedThought = '') and (RoundThinking <> '') and
       Assigned(Cfg.OnThoughtDelta) then
      Cfg.OnThoughtDelta(RoundThinking, True);
    RoundThinking := CapThinking(RoundThinking);

    { Stream the text part to the caller now so they can show progress --
      unless it was already shown as it was written. }
    if Resp.Content <> '' then
    begin
      if (StreamedText <> '') and
         (Copy(Resp.Content, 1, Length(StreamedText)) = StreamedText) then
      begin
        if (Length(Resp.Content) > Length(StreamedText)) and Assigned(Cfg.OnTextDelta) then
          Cfg.OnTextDelta(Copy(Resp.Content, Length(StreamedText) + 1, MaxInt), False);
      end
      else if Assigned(Cfg.OnText) then
        Cfg.OnText(Resp.Content);
    end;

    if Length(Resp.ToolCalls) = 0 then
    begin
      { No usable tool call for a recoverable reason: the model hit the
        output ceiling (finish=length / max_tokens) OR emitted a malformed
        function call (finish=MALFORMED_FUNCTION_CALL) -- most often while
        narrating code as prose, or cramming a whole file into one oversized
        call -- so nothing was saved. Do NOT treat this as a finished answer
        (the old behaviour returned the half-written ramble as Loop.Content
        and the turn silently produced no file). Fold a corrective nudge and
        retry, bounded by MaxTruncRetries. The partial content is dropped
        (not appended to Hist) so the ramble doesn't bloat the retry.

        Gate on a writing tool being available and build mode: the nudge
        steers toward write_file/append_file, so in a no-tools / read-only /
        plan session the text is the deliverable and must be returned as-is
        rather than dropped and retried against tools that don't exist. }
      if IsRetryableNoToolFinish(Resp.FinishReason) and (TruncRetries < MaxTruncRetries)
         and (Cfg.Mode <> pmPlan) and HasWritingTool(Tools) then
      begin
        Inc(TruncRetries);
        TruncNudgePending := True;
        LogWarn('toolloop: unrecoverable turn (finish=%s) with no tool call; ' +
                'nudging toward tool use, retry %d/%d',
                [Resp.FinishReason, TruncRetries, MaxTruncRetries]);
        Continue;
      end;
      (* A reply that only announces its next step ("Now the phase-1 HTTP
         test.") in the middle of a task: the model meant to call a tool
         and did not, and the turn would end with the work undone. Keep
         the line in the history and answer it once with
         AnnouncedStepNudgeText -- do it, or say you are done -- then go
         on. Only when THIS turn has already run tools (tool results carried
         in from an earlier turn do not count), in build mode with tools on
         offer, on an ordinary stop; once per turn. *)
      if (not Cfg.DisableAnnouncedStepNudge) and (AnnounceNudges < 1) and
         (Cfg.Mode <> pmPlan) and (Length(Tools) > 0) and
         (Loop.ToolCallsDispatched > 0) and
         not SameText(Resp.FinishReason, 'error') and
         AnnouncesNextStep(Resp.Content) then
      begin
        Inc(AnnounceNudges);
        LogInfo('toolloop: the reply only announced a next step (%s) and ' +
                'called no tool -- asking once for the call or a final answer',
                [LedgerSquash(Resp.Content, 80)]);
        SetLength(Hist, Length(Hist) + 2);
        Hist[High(Hist) - 1] := MakeMessage(mrAssistant, Resp.Content);
        Hist[High(Hist) - 1].Thinking := RoundThinking;
        Hist[High(Hist)]     := MakeMessage(mrUser, AnnouncedStepNudgeText);
        Continue;
      end;
      (* Guided runs: the finish rules and the finish gate first (did a
         check pass after the last edit?), then, once they are satisfied,
         the self-review -- a fresh conversation with the same provider and
         model that sees only the brief and the diff. Each sends the model
         back with one user message, a bounded number of times (max_fires,
         finish_gate_nudges, max_repairs), so this cannot loop. *)
      if Guide <> nil then
      begin
        if Guide.OnFinish(GuideText) then
        begin
          SetLength(Hist, Length(Hist) + 2);
          Hist[High(Hist) - 1] := MakeMessage(mrAssistant, Resp.Content);
          Hist[High(Hist) - 1].Thinking := RoundThinking;
          Hist[High(Hist)]     := MakeMessage(mrUser, GuideText);
          Continue;
        end;
        if Guide.ReviewWanted and
           not (Assigned(Cfg.ShouldCancel) and Cfg.ShouldCancel()) then
        begin
          Guide.ReviewRequest(RevMsgs, RevSys);
          RevOpts := Default(TChatOptions);
          RevOpts.SystemPrompt  := RevSys;
          RevOpts.MaxTokens     := LiveOptions.MaxTokens;
          RevOpts.Temperature   := LiveOptions.Temperature;
          RevOpts.ThinkingLevel := LiveOptions.ThinkingLevel;
          SetLength(RevTools, 0);
          RevProv := AnswerProvider;
          if RevProv = nil then RevProv := Cfg.Provider;
          RevModel := CallModel;
          if RevModel = '' then RevModel := Cfg.Model;
          LogInfo('toolloop: guide self-review (%s, fresh context)', [RevModel]);
          try
            RevResp := RevProv.Chat(RevMsgs, RevTools, RevModel, RevOpts);
          except
            on E: Exception do
            begin
              LogWarn('toolloop: self-review call raised: %s', [E.Message]);
              RevResp := Default(TLLMResponse);
              RevResp.StatusCode := -1;
            end;
          end;
          Inc(Loop.TotalUsage.InputTokens,        RevResp.Usage.InputTokens);
          Inc(Loop.TotalUsage.OutputTokens,       RevResp.Usage.OutputTokens);
          Inc(Loop.TotalUsage.CacheReadTokens,    RevResp.Usage.CacheReadTokens);
          Inc(Loop.TotalUsage.CacheCreatedTokens, RevResp.Usage.CacheCreatedTokens);
          HandOnRunningStats(Cfg, Loop);
          if Guide.ReviewDone((RevResp.StatusCode >= 200) and (RevResp.StatusCode < 300),
                              RevResp.Content, RevResp.Usage, GuideText) then
          begin
            SetLength(Hist, Length(Hist) + 2);
            Hist[High(Hist) - 1] := MakeMessage(mrAssistant, Resp.Content);
            Hist[High(Hist) - 1].Thinking := RoundThinking;
            Hist[High(Hist)]     := MakeMessage(mrUser, GuideText);
            Continue;
          end;
        end;
      end;
      (* Held-out verification: the model says it is done; the operator's
         scenarios decide. A failing round becomes one more user turn and
         the loop goes round again (bounded). The final answer that
         preceded the feedback stays in the history, so the model can see
         what it claimed. The last allowed round's result is returned
         either way -- callers read Loop.Verified. *)
      if (Cfg.ScenariosDir <> '') and (VerifyRound < VerifyMax) then
      begin
        Inc(VerifyRound);
        Loop.Verified := RunScenarios(Cfg.ScenariosDir, CurrentWorkspace, VerifyResults);
        Loop.VerifyRounds := VerifyRound;
        Loop.VerifyPassed := CountPassed(VerifyResults);
        Loop.VerifyFailed := Length(VerifyResults) - Loop.VerifyPassed;
        { No scenario to run is a configuration mistake: Verified is False
          (RunScenarios), the summary says so, and nothing goes back to
          the model -- it has nothing to fix. }
        if Length(VerifyResults) = 0 then
          Loop.VerifyReport := FormatNoScenariosSummary(Cfg.ScenariosDir)
        else
          Loop.VerifyReport := FormatVerificationSummary(VerifyResults, VerifyRound, VerifyMax);
        LogInfo('toolloop: %s', [Loop.VerifyReport]);
        if (not Loop.Verified) and (VerifyRound < VerifyMax) and (Length(VerifyResults) > 0) then
        begin
          SetLength(Hist, Length(Hist) + 2);
          Hist[High(Hist) - 1] := MakeMessage(mrAssistant, Resp.Content);
          Hist[High(Hist) - 1].Thinking := RoundThinking;
          Hist[High(Hist)]     := MakeMessage(mrUser,
                                    FormatVerificationFeedback(VerifyResults, VerifyRound, VerifyMax));
          Continue;
        end;
      end;
      Loop.Content    := Resp.Content;
      Loop.FinalThinking := RoundThinking;
      Loop.Iterations := Iter;
      Loop.FinalMessages    := PersistableHist(Hist, Landed);
      Loop.FinalSystemPrompt := LiveOptions.SystemPrompt;
      Exit(True);
    end;

    { Append the assistant turn (text + tool calls) and dispatch each call. }
    SetLength(Hist, Length(Hist) + 1);
    Hist[High(Hist)] := MakeAssistantWithToolCalls(Resp.Content, Resp.ToolCalls);
    { What it thought before these calls, for a reader; and the reasoning
      the provider wants back with their results (TMessage.ReasoningCarry),
      which only the provider that wrote it sends. }
    Hist[High(Hist)].Thinking := RoundThinking;
    Hist[High(Hist)].ReasoningCarry := Resp.ReasoningCarry;

    { Allocate one dispatch slot per tool call upfront so workers can hold
      a pointer to a slot without worrying about array reallocation. }
    SetLength(Dispatches, Length(Resp.ToolCalls));
    Inc(Loop.ToolCallsDispatched, Length(Resp.ToolCalls));
    for i := 0 to High(Resp.ToolCalls) do
    begin
      Dispatches[i].Call       := Resp.ToolCalls[i];
      Dispatches[i].Turn       := Turn;
      Dispatches[i].ResultText := '';
      Dispatches[i].Err        := '';
      Dispatches[i].Cancelled  := False;
    end;

    { Shrink oversized argument blobs in the HISTORY copy of the assistant
      turn so a model's own large write content isn't replayed verbatim on
      every subsequent provider call. Dispatches[] already holds the full
      args (copied above), so the live tool run is unaffected -- only what
      gets re-sent (and persisted into Loop.FinalMessages) is trimmed.

      SKIP calls that carry a ProviderSignature: Gemini 3 signs the
      functionCall (thoughtSignature) and the Gemini builder echoes that
      signature back on replay. Mutating the arguments would send a
      different payload under the old signature, which Gemini rejects as an
      invalidly-signed turn -- and dropping the signature 400s too (Gemini
      requires it). Signed calls keep their exact args + signature. }
    for i := 0 to High(Hist[High(Hist)].ToolCalls) do
      if Hist[High(Hist)].ToolCalls[i].ProviderSignature = '' then
        Hist[High(Hist)].ToolCalls[i].Func.Arguments :=
          ElideLargeToolArgs(Hist[High(Hist)].ToolCalls[i].Func.Arguments,
                             ToolArgInTurnKeep);

    { Partition into batches: read-only calls fan out concurrently
      within a batch when Cfg.Parallel is on; mutating calls each
      get a batch of one and stay serial. Order across batches is
      preserved, so tool_results land in Hist in the same order the
      model emitted them. }
    Batches := PartitionToolBatches(Resp.ToolCalls, Cfg.Registry);

    for bi := 0 to High(Batches) do
    begin
      Batch := Batches[bi];

      { Phase 1: fire OnToolCall + BeforeToolCall hooks for every
        call in the batch on the main thread, in array order, before
        any worker starts. Embedders rely on OnToolCall firing
        before its matching OnToolResult and on the announcements
        appearing in the same order the model produced the tool_use
        blocks. A BeforeToolCall hook that sets Cancel := True marks
        the slot Cancelled -- workers + serial path both skip
        dispatch, and the synthetic result becomes the tool_result. }
      for j := 0 to High(Batch) do
      begin
        if Assigned(Cfg.OnToolCall) then
          Cfg.OnToolCall(Dispatches[Batch[j]].Call.Func.Name,
                          Dispatches[Batch[j]].Call.Func.Arguments);
        if Length(Cfg.Hooks) > 0 then
          HooksBeforeToolCall(Cfg.Hooks, Dispatches[Batch[j]].Call,
                               Dispatches[Batch[j]].Cancelled,
                               Dispatches[Batch[j]].ResultText);
        { A guide rule with "do":"refuse" cancels the call the same way. }
        if (Guide <> nil) and (not Dispatches[Batch[j]].Cancelled) then
          if Guide.BeforeCall(Dispatches[Batch[j]].Call, GuideText) then
          begin
            Dispatches[Batch[j]].Cancelled := True;
            Dispatches[Batch[j]].ResultText := GuideText;
          end;
      end;

      if Cfg.Parallel and (Length(Batch) > 1) then
      begin
        { Parallel batch: spawn one TThread per call, suspended; Start
          all in array order; WaitFor all in array order; Free each
          worker after WaitFor. Cancelled slots short-circuit inside
          the worker's Execute -- see TToolCallWorker.Execute. }
        SetLength(Workers, Length(Batch));
        for j := 0 to High(Batch) do
          Workers[j] := TToolCallWorker.Create(Cfg, @Dispatches[Batch[j]]);
        for j := 0 to High(Workers) do
          Workers[j].Start;
        for j := 0 to High(Workers) do
        begin
          Workers[j].WaitFor;
          Workers[j].Free;
        end;
        SetLength(Workers, 0);
      end
      else
      begin
        { Serial batch (or Parallel disabled): just run inline on the
          main thread. Same DispatchOneToolCall the workers use, so
          fs_edit_hashline retry semantics are identical. Skip
          cancelled slots -- synthetic result already in ResultText.

          execute_tool span (tier-3 instrumentation). Parent is the
          enclosing agent.turn span via the threadvar stack. Tool
          spans only emit on the serial path -- parallel-worker
          dispatch doesn't share the parent's threadvar context yet;
          a follow-up PR threads the W3C traceparent through workers. }
        for j := 0 to High(Batch) do
          if not Dispatches[Batch[j]].Cancelled then
          begin
            ToolSpan := StartSpan('execute_tool ' +
                                  Dispatches[Batch[j]].Call.Func.Name,
                                  oskInternal, '');
            try
              SetAttrStr(ToolSpan, 'openclaw.tool.name',
                         Dispatches[Batch[j]].Call.Func.Name);
              SetAttrStr(ToolSpan, 'openclaw.tool.call_id',
                         Dispatches[Batch[j]].Call.Id);
              DispatchOneToolCall(Cfg, Dispatches[Batch[j]]);
              if Dispatches[Batch[j]].Err <> '' then
                SetStatus(ToolSpan, oscError, Dispatches[Batch[j]].Err)
              else
                SetStatus(ToolSpan, oscOk, '');
              SetAttrInt(ToolSpan, 'openclaw.tool.result_bytes',
                         Length(Dispatches[Batch[j]].ResultText));
            finally
              FinishSpan(ToolSpan);
            end;
          end;
      end;

      { Phase 2: fire AfterToolResult hooks + OnToolResult event +
        append tool_result messages on the main thread, in array
        order, AFTER the whole batch has joined. AfterToolResult
        hooks can rewrite ResultText/ErrMsg AND contribute steering
        notes that get concatenated and appended as a system
        message after the tool_result batch lands. }
      BatchSteering := '';
      for j := 0 to High(Batch) do
      begin
        if Length(Cfg.Hooks) > 0 then
        begin
          Steering := HooksAfterToolResult(Cfg.Hooks,
                                            Dispatches[Batch[j]].Call,
                                            Dispatches[Batch[j]].ResultText,
                                            Dispatches[Batch[j]].Err);
          if Steering <> '' then
          begin
            if BatchSteering <> '' then BatchSteering := BatchSteering + sLineBreak + sLineBreak;
            BatchSteering := BatchSteering + Steering;
          end;
        end;
        if Assigned(Cfg.OnToolResult) then
          Cfg.OnToolResult(Dispatches[Batch[j]].Call.Func.Name,
                           Dispatches[Batch[j]].ResultText,
                           Dispatches[Batch[j]].Err);
        { The guide reads the raw result (before condensation and the cap);
          its note, if a rule fired, is added to the message below. }
        GuideNote := '';
        if Guide <> nil then
          GuideNote := Guide.AfterResult(Dispatches[Batch[j]].Call,
                                         Dispatches[Batch[j]].ResultText,
                                         Dispatches[Batch[j]].Err,
                                         Dispatches[Batch[j]].Cancelled,
                                         (Cfg.Mode <> pmPlan) and
                                         (Dispatches[Batch[j]].Err = '') and
                                         (not Dispatches[Batch[j]].Cancelled));
        { Tool failure surfaces to hooks. Fires whether the handler
          raised (worker caught it into Err) or PreflightToolCall
          rejected the args. Hooks see Stage = hsDuringToolCall.
          (Codex P2 on PR #110.) }
        if (Length(Cfg.Hooks) > 0) and (Dispatches[Batch[j]].Err <> '') then
          HooksOnError(Cfg.Hooks, hsDuringToolCall,
                        Format('tool "%s": %s',
                               [Dispatches[Batch[j]].Call.Func.Name,
                                Dispatches[Batch[j]].Err]));
        Inc(ToolCallNo);
        ReadStubbed := False;
        SetLength(Hist, Length(Hist) + 1);
        if Dispatches[Batch[j]].Err <> '' then
          Hist[High(Hist)] := MakeToolResult(Dispatches[Batch[j]].Call.Id,
                                              'ERROR: ' + Dispatches[Batch[j]].Err)
        else
        begin
          { JSON-aware condensation, gated on the reversible-condensation
            switch (Codex PR #289 P1). When CondenseReversibleEnabled
            is False the stash footer no-ops, but MaybeCondenseJSON was
            still rewriting a 200 KB JSON tool result into a structural
            summary -- and without the footer the model lost any way
            to retrieve the original bytes. Skip the condenser
            entirely so "off" means the raw JSON reaches the model,
            not condensed-without-recovery.

            When the switch IS on: a tool that returned a 200 KB
            JSON array of mostly-repetitive rows collapses to a
            structural summary (first N + "...K more items" + last 1)
            the model can still reason about, which is usually small
            enough to skip the byte-budget truncate below entirely.
            No-op when the body doesn't parse as JSON or when
            condensation wouldn't shrink it. See PasClaw.Condense.JSON.

            Reversible condensation (CCR, headroom-inspired): when
            MaybeCondenseJSON actually shrinks the body, stash the
            original under a handle so the model can call
            tool_output_get to retrieve it. The model defaults to the
            structural view; the escape hatch is one tool call away. }
          if CondenseReversibleEnabled then
          begin
            OrigBody := Dispatches[Batch[j]].ResultText;
            Dispatches[Batch[j]].ResultText :=
              MaybeCondenseJSON(OrigBody);
            Dispatches[Batch[j]].ResultText :=
              AttachReversibleStashFooter(OrigBody,
                                          Dispatches[Batch[j]].ResultText);
          end;

          { Repeat-read skip -- before promptware/cap so the short note
            skips both. The text the read returned is compared with the
            file now and with what this turn already showed. }
          if ReadSkip and IsReadTool(Dispatches[Batch[j]].Call.Func.Name) then
            if ReadTrackCheck(ReadTrack, Hist,
                              Dispatches[Batch[j]].Call.Func.Arguments,
                              Dispatches[Batch[j]].ResultText, ToolCallNo, Stub) then
            begin
              Dispatches[Batch[j]].ResultText := Stub;
              ReadStubbed := True;
            end;

          { Promptware chokepoint 1 of 3: tool output is the widest
            door for indirect prompt injection (fetched pages, read
            files, MCP responses). A pattern hit prepends a warning
            banner -- annotate, never block; see PasClaw.Promptware.
            Runs after condensation (scan the bytes the model will
            actually see) and before the byte-cap below (so the
            banner survives truncation's head slice). }
          Dispatches[Batch[j]].ResultText :=
            MaybeFlagPromptware(Dispatches[Batch[j]].ResultText,
                                'tool output (' +
                                Dispatches[Batch[j]].Call.Func.Name + ')');

          { Cap large successful tool outputs (errors stay verbatim --
            they're already short and the head/tail split would just
            obscure the actual failure). The handle goes into the
            in-context replacement; the full bytes live in the
            process-lifetime OutputCache for tool_output_get to
            dereference. Cap = 0 disables (legacy behaviour). }
          if (Cfg.ToolOutputCap > 0)
             and (Length(Dispatches[Batch[j]].ResultText) > Cfg.ToolOutputCap) then
          begin
            OrigLen := Length(Dispatches[Batch[j]].ResultText);
            InContext := StashAndMaybeTruncate(Dispatches[Batch[j]].ResultText,
                                               Cfg.ToolOutputCap, Truncated);
            if Truncated then
            begin
              Inc(Loop.Truncations);
              Inc(Loop.TruncatedBytesSaved, OrigLen - Length(InContext));
            end;
            Hist[High(Hist)] := MakeToolResult(Dispatches[Batch[j]].Call.Id, InContext);
          end
          else
            Hist[High(Hist)] := MakeToolResult(Dispatches[Batch[j]].Call.Id,
                                                Dispatches[Batch[j]].ResultText);

          { Path-keyed supersession (post-SUCCESS only): a write/edit that
            actually landed makes any EARLIER read_file result of the same
            path stale -- stub it so those obsolete bytes don't replay on
            every later turn. Runs here, in the Err='' branch and only when
            the call wasn't cancelled, so a denied (plan mode) / hook-
            cancelled / sandbox-rejected write leaves the last valid read
            intact (Codex P2 on #426). Patch-carrying writers keep their
            reads (path lives in the patch body, and the pre-image may still
            be wanted). }
          if (Cfg.Mode <> pmPlan) and (not Dispatches[Batch[j]].Cancelled) then
          begin
            { We're in the Err='' branch, so the tool didn't error; sandbox /
              validation failures set Err and never reach here. The one
              Err=''-but-didn't-land case is a plan-mode refusal (its message
              lands in ResultText, Err empty -- see DispatchOneToolCall), so
              gate on pmPlan explicitly. This mirrors the ledger's own
              "mutating call landed" predicate. }
            Nm := Dispatches[Batch[j]].Call.Func.Name;
            if (Nm = 'write_file') or (Nm = 'append_file')
               or (Nm = 'edit_file') or (Nm = 'fs_write') then
            begin
              { The stub itself waits for the end of the turn
                (PersistableHist): see TLandedWrite. }
              SetLength(Landed, Length(Landed) + 1);
              Landed[High(Landed)].CallId := Dispatches[Batch[j]].Call.Id;
              Landed[High(Landed)].Path :=
                ArgPathField(Dispatches[Batch[j]].Call.Func.Arguments);
              if ReadSkip and ((Nm = 'write_file') or (Nm = 'fs_write')) then
                ReadTrackNoteWrite(ReadTrack, Dispatches[Batch[j]].Call.Id,
                  Dispatches[Batch[j]].Call.Func.Arguments,
                  HistArgsFor(Hist, Dispatches[Batch[j]].Call.Id), ToolCallNo)
              else if ReadSkip and (Nm = 'edit_file') then
                ReadTrackNoteEdit(ReadTrack, Dispatches[Batch[j]].Call.Id,
                  Dispatches[Batch[j]].Call.Func.Arguments,
                  Hist[High(Hist)].Content, ToolCallNo);
            end;
          end;
        end;

        { A guide rule's note rides on the result it is about: nothing is
          added anywhere when no rule fired. }
        if GuideNote <> '' then
          Hist[High(Hist)].Content := Hist[High(Hist)].Content + #10#10 + GuideNote;

        { The read streak: K read-only calls in a row in a turn that can
          write get one note, once per turn, on the result that makes K. }
        LoopCanWrite := (StreakAt > 0) and (Cfg.Mode <> pmPlan)
          and not ((Cfg.Mode = pmSpace) and (not GSpacePlanDone))
          and HasWritingTool(Tools);
        if LoopCanWrite then
        begin
          StreakMut := (Cfg.Registry <> nil) and
            Cfg.Registry.Find(Dispatches[Batch[j]].Call.Func.Name, StreakTool) and
            (StreakTool.Category = tcMutating);
          case StreakEffect(Dispatches[Batch[j]].Call.Func.Name,
                            Dispatches[Batch[j]].Call.Func.Arguments, StreakMut) of
            seCount: Inc(ReadStreak);
            seReset: ReadStreak := 0;
          end;
          if (not StreakNoted) and (ReadStreak >= StreakAt) then
          begin
            StreakNoted := True;
            Hist[High(Hist)].Content := Hist[High(Hist)].Content + #10#10 +
              ReadStreakNoteText(ReadStreak);
          end;
        end;

        { A read that reached the history whole is a span for later reads
          (after the note, so its length is the message's own). }
        if ReadSkip and (not ReadStubbed) and (Dispatches[Batch[j]].Err = '')
           and (not Dispatches[Batch[j]].Cancelled)
           and IsReadTool(Dispatches[Batch[j]].Call.Func.Name) then
          ReadTrackNoteRead(ReadTrack, Dispatches[Batch[j]].Call.Id,
            Dispatches[Batch[j]].Call.Func.Arguments,
            Hist[High(Hist)].Content, ToolCallNo);
      end;

      { Phase 3: if any hook contributed a steering note, fold it
        into LiveOptions.SystemPrompt so the next iteration's LLM
        round-trip sees it.

        WHY THE SYSTEM PROMPT, NOT mrSystem IN HISTORY:
          The PasClaw.Providers.OpenAI / Anthropic / Gemini builders
          explicitly DROP in-history mrSystem entries whenever the
          ChatOptions.SystemPrompt slot is non-empty -- they ship one
          consolidated system prompt via that slot, not via the
          messages array, so an mrSystem appended to Hist gets
          silently dropped on the next provider call. TPasClawAgent.
          ChatHistory always populates Cfg.Options.SystemPrompt via
          BuildSystemPrompt, so the default component path always
          hits this case. Routing steering through SystemPrompt
          keeps it visible on every provider. (Codex P1 on PR #110.)

          Side effect: steering accumulates across iterations, which
          is the picoclaw semantic -- each new tool result can add
          context that the model carries through to the end of the
          loop. If an embedder wants ephemeral per-batch steering
          they can reset SystemPrompt in BeforeTurn. }
      if BatchSteering <> '' then
      begin
        { Copy any mrSystem messages from Hist into SystemPrompt
          when (and only when) SystemPrompt is currently empty.
          Reasoning:

            * SystemPrompt empty + mrSystem in Hist: provider
              builders ship the mrSystem entries as the system
              prompt. We want our steering to ride along with the
              policy, so we copy the policy text into SystemPrompt
              first, then append steering. After this call,
              SystemPrompt is non-empty and the provider builders
              drop in-history mrSystem on the next round (using
              SystemPrompt instead). The Hist mrSystem entries
              stay PUT -- non-destructive copy -- so if a BeforeTurn
              hook later resets SystemPrompt to '' for the
              ephemeral-steering pattern, the policy is still
              available in Hist and ships again via the in-history
              channel. (Codex P2 on PR #114.)

            * SystemPrompt non-empty: it already contains the
              policy (folded on the first pass) plus prior steering.
              Just append the new steering. Re-reading Hist here
              would duplicate the policy text on every fold.

          Either way the policy reaches the model. }
        if (LiveOptions.SystemPrompt = '') then
        begin
          HistSystem := CopyHistorySystem(Hist);
          if HistSystem <> '' then
            LiveOptions.SystemPrompt := HistSystem;
        end;
        if LiveOptions.SystemPrompt <> '' then
          LiveOptions.SystemPrompt := LiveOptions.SystemPrompt
                                      + sLineBreak + sLineBreak
                                      + BatchSteering
        else
          LiveOptions.SystemPrompt := BatchSteering;
      end;
    end;

    { Progress-ledger harvest: fold this round's dispatches into the
      tally AFTER all batches joined, so the next iteration's fold (and
      a max-iter summary) see them. }
    if not Cfg.DisableProgressLedger then
      LedgerHarvest(Ledger, Dispatches, Cfg.Registry, Cfg.Mode = pmPlan);

    (* Boundary 2: the tool results are IN the history. Every worker
       has joined, every result is appended, the ledger has them. This
       is the other moment the turn is consistent -- and the one that
       matters for "stop it now", because the expensive thing a runaway
       turn does is start another round after its tools came back. *)
    if Assigned(Cfg.ShouldCancel) and Cfg.ShouldCancel() then
    begin
      LogInfo('toolloop: cancelled after iteration %d (%d tool call(s))',
              [Iter, Integer(Loop.ToolCallsDispatched)]);
      Loop.Content     := Resp.Content;
      Loop.Iterations  := Iter;
      Loop.Cancelled   := True;
      Loop.CancelledAt := Format('after %d tool call(s)',
                                 [Integer(Loop.ToolCallsDispatched)]);
      Loop.FinalMessages     := PersistableHist(Hist, Landed);
      Loop.FinalSystemPrompt := LiveOptions.SystemPrompt;
      if not Cfg.DisableProgressLedger then
        Loop.LedgerSummary := FormatLedgerSummary(Ledger);
      Exit(True);
    end;
  end;

  { Max iterations exhausted; return whatever we last got. The loop only
    reaches here with Resp still carrying tool calls (a tool-less response
    Exit(True)s above), so this is the "ran out of room mid-task" stop --
    flag it and capture what it was doing so callers can offer a continue. }
  Loop.Content    := Resp.Content;
  Loop.Iterations := Iter;
  Loop.FinalMessages    := PersistableHist(Hist, Landed);
  Loop.FinalSystemPrompt := LiveOptions.SystemPrompt;
  Loop.HitMaxIterations := Length(Resp.ToolCalls) > 0;
  if not Cfg.DisableProgressLedger then
    Loop.LedgerSummary := FormatLedgerSummary(Ledger);
  if Loop.HitMaxIterations then
    Loop.PendingToolNames := CollectToolNames(Resp.ToolCalls);

  (* Step-limit wrap-up. The last round's tools ran and their results are
     in Hist, but the model never got to read them or say anything: the
     turn used to end here, on a tool result. Give it one more call, with
     tools switched off, to write what it finished, what is left and the
     next step.

     Everything above is already the old outcome, so a wrap-up that does
     not work out changes nothing: the fields stay as they are and the
     caller prints the same notice as before. Only usage is added either
     way -- the tokens were spent.

     One call, outside the loop: no retry, no fallback walk, no reactive
     compaction, so nothing here can go round again. It asks the provider
     that answered the last round, since that one is known to be up. A
     stopped turn never gets here -- both cancel boundaries Exit above. *)
  if Loop.HitMaxIterations and WrapUpWanted(Cfg) and (AnswerProvider <> nil) then
  begin
    { The same proactive pass the next iteration would have run, so a
      history the last tool results pushed over the window is compacted
      rather than refused. }
    if Cfg.CompactEnabled then
    begin
      LoopCompactOpts := CompactOptsOf(Cfg);
      if NeedsCompact(Hist, LiveOptions.SystemPrompt, Tools,
                      LoopCompactOpts.ThresholdTokens) then
      begin
        Hist := CompactMessages(Cfg.Provider, CompactModelOf(Cfg), Hist,
                                 LiveOptions, LoopCompactOpts);
        if HasCompactionSummary(LiveOptions.SystemPrompt) then
          RevealRecordTools(Cfg);
        Loop.FinalMessages     := PersistableHist(Hist, Landed);
        Loop.FinalSystemPrompt := LiveOptions.SystemPrompt;
      end;
    end;
    if RunLimitWrapUp(Cfg, AnswerProvider, CallModel,
                      HistWithTurnClock(Hist, TurnClock), Tools,
                      LiveOptions, WrapResp) then
    begin
      { LastResp stays the tool-calling response: callers tell a limit
        stop from a finished turn by its pending calls (the gateway sets
        finish_reason=length on them). }
      Loop.Content    := WrapResp.Content;
      Loop.WrapUpDone := True;
    end;
    Inc(Loop.TotalUsage.InputTokens,        WrapResp.Usage.InputTokens);
    Inc(Loop.TotalUsage.OutputTokens,       WrapResp.Usage.OutputTokens);
    Inc(Loop.TotalUsage.CacheReadTokens,    WrapResp.Usage.CacheReadTokens);
    Inc(Loop.TotalUsage.CacheCreatedTokens, WrapResp.Usage.CacheCreatedTokens);
    HandOnRunningStats(Cfg, Loop);
  end;
  Result := True;
  finally
    { Roll the final per-turn telemetry into the span before
      flushing. Iterations + total token usage are the two
      numbers anyone looking at a trace will want first; the
      provider already has per-call counters on each chat span. }
    SetAttrInt(TurnSpan, 'openclaw.iterations', Loop.Iterations);
    SetAttrInt(TurnSpan, 'gen_ai.usage.input_tokens',  Loop.TotalUsage.InputTokens);
    SetAttrInt(TurnSpan, 'gen_ai.usage.output_tokens', Loop.TotalUsage.OutputTokens);
    if not Result then SetStatus(TurnSpan, oscError, 'agent turn returned false');
    FinishSpan(TurnSpan);
    GSpacePlanDone := SavedSpaceGate;
    { what the guide did, on the result and in the process totals }
    if Guide <> nil then
    begin
      Loop.Guide := Guide.Stats;
      GuideStatsAccumulate(Loop.Guide);
      GuideLogTurn(Cfg.GuideLog, DateTimeToUnix(Now, False), Cfg.Provider.GetName,
                   GuideModel, Loop.Guide);
      FreeAndNil(Guide);
    end;
    { Every batch has joined by now (a parallel batch waits for all its
      workers), so no handler still holds it. }
    Turn.Free;
  end;
end;

initialization
  GActiveLoopsLock := TCriticalSection.Create;
  GSessionModesLock := TCriticalSection.Create;
  { The tool RPC asks for a gated dispatcher through this hook rather than
    using this unit directly -- PasClaw.Tools.RPC sits below the loop. }
  GCaptureDispatcher := @CaptureLoopDispatcher;
  GHeadlessDispatcher := @HeadlessLoopDispatcher;
  GAskOperator := @AskOperatorOnThisThread;
  OnInterpreterAsk := @InterpreterAskOnThisThread;

finalization
  GCaptureDispatcher := nil;
  GHeadlessDispatcher := nil;
  GAskOperator := nil;
  OnInterpreterAsk := nil;
  OnToolLoopsIdle := nil;
  FreeAndNil(GActiveLoopsLock);
  FreeAndNil(GSessionModes);
  FreeAndNil(GSessionModesLock);

end.
