(*
  PasClaw.TUI - terminal UI for `pasclaw tui`.

  Two implementations behind the same TTUI class shape:

    {$IFNDEF FPC}  Delphi build: positioned full-screen TUI built on
                   MVCFramework.Console (vendored in
                   src/pkg/vendor/dmvcframework/, Apache-2.0). Two
                   panes -- session list on the left, chat scrollback +
                   input on the right -- themed via ConsoleThemeDefault.
                   Per-frame redraw (~30 fps), KeyPressed/GetKey loop,
                   background TRunToolLoopThread for the LLM call so
                   the chat pane stays responsive (spinner + steering
                   counter visible while the loop runs).

    {$IFDEF FPC}   FPC build: original line-based ANSI renderer.
                   Works in any vt100-class terminal including
                   tmux/screen scrollback. No external deps. Session
                   integration not wired here -- `pasclaw tui` on FPC
                   stays in-memory; Delphi build gets the full session
                   list / persistence. (Cmd_TUI_Run sets SessionId
                   regardless; the FPC branch ignores it.)

  Both share the same loop shape (TRunToolLoopThread + DoneEvent).
  The differences are visual + how chat history is presented.
*)
unit PasClaw.TUI;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, SyncObjs,              { TCriticalSection for the background-done flash }
  Classes,                         { TStringList -- FBgAway, the subagents sent away }
  PasClaw.Providers.Intf,
  PasClaw.Providers.Types,
  PasClaw.Providers.Models,        { TModelInfoArray is referenced from the
                                     TTUI class declaration (FModelMenuModels);
                                     Delphi requires the type to be visible
                                     from the interface section's uses, not
                                     just the implementation's. FPC was
                                     permissive about this; dcc64 is not. }
  PasClaw.Permissions,             { TAskAnswer -- the footer permissions asker }
  PasClaw.Skills.Loader,           { TSkillSpecArray -- prompt skills as slash commands }
  PasClaw.Skills.Slash,
  PasClaw.Tools.ToolLoop,          { TToolLoopResult -- referenced by the
                                     AccumulateLoopStats method declaration
                                     in the TTUI class; same dcc64
                                     visibility rule as the line above. }
  PasClaw.Tools.Registry,
  PasClaw.Agent.Mode,              { TPasClawMode for the FMode field. }
  PasClaw.Agent.SubagentBg,        { TBackgroundSpawnCoordinator -- the
                                     BgCoordinator public field below; same
                                     dcc64 interface-visibility rule as the
                                     types above. }
  PasClaw.Config,                  { TConfig -- the FRouteCfg auto-router
                                     snapshot field + RouteConfig method
                                     declared on TTUI; same interface-
                                     visibility rule as the types above. }
  PasClaw.Session.Store,
  PasClaw.Agent.Prompt;      { BuildSystemPrompt -- the TUI turn sees what the CLI turn sees }

type
  {$IFNDEF FPC}
  TFocus = (foSessions, foChat);
  {$ENDIF}

  TTUI = class
  private
    FProvider: ILLMProvider;
    FRegistry: TToolRegistry;
    FModel:    string;
    FQuit:     Boolean;
    (* Plan / Build mode (PR #290). Cycled by Ctrl-B (regardless of
       which pane is focused); surfaced in the header bar; threaded
       into LoopCfg.Mode so the dispatch gate in Tools.ToolLoop sees
       it. Default pmBuild so the TUI's historical full-access
       behaviour is preserved. *)
    FMode:     TPasClawMode;
    { Lazily-loaded config snapshot reused by the per-turn auto-router so we
      don't stat+read+parse config.json on every turn (the previous code did
      LoadConfig + Free per turn, even with the router disabled). Loaded once
      on the first turn; freed in teardown (Delphi destructor / FPC Run exit).
      Router config is set out-of-band -- config file / CLI, never the TUI --
      so a session-lifetime snapshot is correct and matches the CLI's
      session-scoped easy-provider cache. }
    FRouteCfg: TConfig;
    { Background-job completions arrive on the job's thread; they are
      parked here and flashed from the UI loop. }
    FBgFlashLock:    TCriticalSection;
    FBgFlashPending: string;
    (* Sending a running subagent to the background. FSpawnOpen counts the
       `spawn` calls the turn in flight is waiting on (tool callbacks, on the
       loop's thread). FBgAway holds what this TUI sent away, handle=session:
       when one is done and the TUI is idle on that session, the chat
       carries on with its result. FBgCheckDue says a job finished or a turn
       ended, so it is worth looking. All under FBgFlashLock but FBgAway,
       which only the UI thread touches. *)
    FSpawnOpen:  Integer;
    FBgAway:     TStringList;
    FBgCheckDue: Boolean;
    FBgLastCheck: TDateTime;
    { A permissions "ask" in flight. The loop thread parks the request
      here and waits on FAskEvent; the UI loop shows it in the footer and
      answers from HandleKey (Delphi build). The FPC line build reads the
      answer from stdin on the loop thread instead -- its UI thread is
      blocked in DoneEvent.WaitFor during a turn. }
    FAskLock:        TCriticalSection;
    FAskPending:     Boolean;
    FAskLine:        string;
    FAskAnswer:      TAskAnswer;
    FAskEvent:       TEvent;
    { NB: RouteConfig is declared further down, after every field -- dcc64
      (E2169) forbids a field definition after a method/property in the same
      visibility section, and the build branches below add more fields. }
    {$IFNDEF FPC}
    { positioned-TUI state -- see Run() for the per-frame loop }
    FFocus:             TFocus;
    FSession:           TSession;
    FSessions:          TSessionMetaArray;
    FSelSessIdx:        Integer;
    FSessScroll:        Integer;
    FChatScroll:        Integer;       { lines back from the bottom; 0 = pinned to latest }
    FInputBuf:          string;
    FUtf8Pending:       string;        { POSIX only: bytes of a UTF-8 sequence still being assembled,
                                         one byte per Char -- GetKey there yields one raw byte per call }
    FUtf8Need:          Integer;       { POSIX only: continuation bytes still expected }
    FLoopThread:        TObject;       { TRunToolLoopThread -- opaque here to avoid forward-decl gymnastics }
    FLoopStartedAt:     TDateTime;
    FSpinnerFrame:      Integer;
    FConfirmDelete:     Boolean;
    FLastSessRefresh:   TDateTime;
    FLastResizeW:       Integer;
    FLastResizeH:       Integer;
    FStatusFlash:       string;        { one-line transient message shown in footer }
    FStatusFlashUntil:  TDateTime;
    FLoopSessionId:     string;        { id of the session that originated the
                                         in-flight loop -- Codex P1 on PR #122:
                                         if the user swaps sessions while a
                                         loop is running, the result must land
                                         in the ORIGINATING session, never in
                                         whatever FSession now points at }
    FPendingCheckpointRewire: Boolean;  { Codex P2 on PR #221: when the operator
                                          switches sessions while a tool loop is
                                          still running, the loop's FS-write
                                          hooks would otherwise see the new
                                          session's globals and write snapshots
                                          under the WRONG session. Defer the
                                          checkpoints rewire until
                                          PollLoopWorker observes loop
                                          completion; set this flag in
                                          SelectSession to remind ourselves. }
    FMenuOpen:          Boolean;       { theme picker overlay active }
    FMenuSelIdx:        Integer;       { highlighted theme in the menu }
    FMenuOrigTheme:     string;        { theme name to revert to on Escape }
    FCurrentTheme:      string;        { last-applied theme name (committed) }
    { Model picker overlay -- opens on `/model`. Parallel state to the
      theme menu rather than refactoring `FMenuOpen` into a kind enum.
      Only one menu is open at a time; OpenModelMenu / OpenThemeMenu
      assert that and close the other if needed. }
    FModelMenuOpen:     Boolean;
    FModelMenuSelIdx:   Integer;
    FModelMenuModels:   TModelInfoArray;
    FModelMenuProvider: string;        { provider name for cache lookup +
                                         the "no cache -- run refresh" hint }
    FModelMenuSource:   string;        { one-liner under the title, e.g.
                                         "cached 3 days ago" }
    FModelMenuOrigModel: string;       { revert to on Esc }
    { Async /v1/models refresh kicked off by /model when the cache
      is empty / missing. Spec/Base/Key were already resolved when
      the thread was spawned -- we just hold them long enough to
      finish on the main thread (SaveCachedModels + open overlay).
      Polling lives in Run() right next to PollLoopWorker. }
    FModelRefreshThread:   TObject;    { TModelRefreshThread; opaque to
                                         avoid forward decls }
    FModelRefreshProvider: string;
    FModelRefreshStartedAt: TDateTime;
    { Per-session accumulators surfaced by the /stats overlay. Token
      and tool counters roll up TToolLoopResult.TotalUsage +
      Loop.Truncations as turns complete in PollLoopWorker; tool
      call counts come from the OnToolCall hook plumbed onto every
      LoopCfg the TUI builds. FStatsStartedAt is the wall-clock
      start of the TUI session, used for the "elapsed" line. }
    FStatsStartedAt:     TDateTime;
    FStatsUsage:         TUsageInfo;
    FStatsTurns:         Integer;
    FStatsTruncations:   Integer;
    FStatsBytesSaved:    Int64;
    FStatsToolCallNames: array of string;
    FStatsToolCallCount: array of Integer;
    FStatsOpen:          Boolean;
    { Live tool activity for the in-flight turn. The tool loop runs on a
      background worker, so OnToolCall/OnToolResult fire off-thread and append
      here under FToolActivityLock; DrawChatPane (UI thread) reads it while
      FLoopThread <> nil. Cleared at the start of each turn; once the turn
      finishes the full transcript renders the tool messages instead.
      FToolActivityLock is TObject (a TCriticalSection) to keep SyncObjs out of
      the interface uses -- same opaque-field trick as FLoopThread. }
    FToolActivityLock:   TObject;
    FToolActivity:       TArray<string>;
    procedure DrawFrame;
    procedure DrawHeaderBar(W: Integer);
    procedure DrawSessionPane(X, Y, W, H: Integer);
    procedure DrawChatPane(X, Y, W, H: Integer);
    procedure DrawFooterBar(Y, W: Integer);
    procedure DrawThemeMenu;
    procedure DrawModelMenu;
    procedure OpenModelMenu;
    procedure OpenModelOverlay(const Provider: string;
                               const R: TModelDiscoveryResult);
    procedure StartModelRefresh(const Provider: string);
    procedure PollModelRefresh;
    function  ActiveProviderName: string;
    procedure HandleModelMenuKey(Key: Integer);
    procedure ApplyModelSelection(const ModelId: string);
    procedure DrawStatsOverlay;
    procedure OpenStatsOverlay;
    procedure RecordToolCall(const Name: string);
    procedure AccumulateLoopStats(const Loop: TToolLoopResult);
    procedure HandleKey(Key: Integer);
    procedure HandleSessionKey(Key: Integer);
    procedure HandleChatKey(Key: Integer);
    procedure HandleMenuKey(Key: Integer);
    procedure OpenThemeMenu;
    procedure ApplyTheme(const Name: string; ForcePreview: Boolean);
    procedure SubmitInput;
    { TurnModel: a slash skill's model: for this turn only, '' = FModel.
      A parameter, not a field, so it cannot outlive the turn it was
      typed for -- see SubmitInput. }
    procedure StartTurn(const UserText, TurnModel: string);
    procedure PollLoopWorker;
    procedure RefreshSessions;
    procedure SelectSession(Id: string);
    procedure StartNewSession;
    procedure RewireCheckpoints;
    procedure HandleUndoCommand(const Args: string);
    procedure HandleInitCommand(const Args: string);
    procedure HandleRedoCommand(const Args: string);
    procedure DeleteSelectedSession;
    procedure PersistSession;
    procedure Flash(const Msg: string);
    function CurrentSpinnerChar: Char;
    { Off-thread tool hooks: append a live call/result line to FToolActivity. }
    procedure LiveToolCall(const Name, ArgsJSON: string);
    procedure LiveToolResult(const Name, ResultText, Err: string);
    {$ENDIF}
    {$IFDEF FPC}
    { Legacy line-based REPL surface, used by the FPC build only.
      The Delphi build's positioned TUI handles slash commands
      inline inside SubmitInput, so these methods would never be
      called -- declaring them on the Delphi side just triggered
      H2219 "unused private symbol". }
    procedure DrawHeader;
    procedure ShowHelp;
    procedure ShowTools;
    procedure HandleSlashCommand(const Cmd: string);
    procedure HandleUndoCommand(const Args: string);
    procedure HandleInitCommand(const Args: string);
    procedure HandleRedoCommand(const Args: string);
    { TurnModel as for StartTurn: a slash skill's model:, '' = FModel. }
    procedure HandleUserInput(const Text, TurnModel: string);
    { Live tool activity for the line-based REPL: print each call/result as it
      happens (the worker fires these while the main thread blocks in WaitFor,
      so it's the sole stdout writer -- no locking needed). }
    procedure LiveToolCallLine(const Name, ArgsJSON: string);
    procedure LiveToolResultLine(const Name, ResultText, Err: string);
    {$ENDIF}
    { Common to both builds; declared here (after all fields) so dcc64's
      field-before-method rule isn't broken by the conditional field blocks
      above. Lazily loads + caches FRouteCfg for the per-turn auto-router. }
    function RouteConfig: TConfig;
    procedure DrainBackgroundFlash;   { both builds: parks -> footer flash }
    { Both builds: a spawn call began (IsCall) or came back, on the loop thread. }
    procedure NoteSpawn(const Name: string; IsCall: Boolean);
    function SpawnWaiting: Boolean;
    { Send the subagent the running turn waits on to the background; what
      happened, as a line to show. Session is the chat it belongs to. }
    function SendSubagentAway(const Session: string): string;
    (* A chat to carry on: True with Text when subagents this TUI sent away
       from Session are done and their results have not reached it. *)
    function BgCarryOn(const Session: string; out Text: string): Boolean;
    function TakeBgCheckDue: Boolean;
  public
    (* Operator's prompt-cache settings. Defaults to default-on (matches
       DefaultChatOptions). Cmd_TUI_Run copies Cfg.PromptCache into this
       after construction so `prompt_cache.enabled: false` in config.json
       turns caching off here too -- see PasClaw.Config.ApplyPromptCacheConfig
       and Codex P2 on PR #118. *)
    PromptCacheEnabled: Boolean;
    (* The config name of the provider the TUI was started on ('' = the
       default). Cmd_TUI_Run sets it from --provider. BackgroundModelOn
       uses it so background_model -- a name on the DEFAULT provider -- is
       never handed to a different provider's endpoint. *)
    ProviderName: string;
    PromptCacheTTL:     string;
    { Per-edit checkpoints. Cmd_TUI_Run forwards Cfg.CheckpointsEnabled
      and Cfg.CheckpointsKeepLast here so onboarding's opt-in survives
      into the live TUI loop. When the operator switches sessions the
      TUI rewires the checkpoints module to the new session's subdir
      so /undo stays bound to whatever's on screen. }
    CheckpointsEnabled:    Boolean;
    CheckpointsKeepLast:   Integer;
    { Per-turn distilled memory. Cmd_TUI_Run forwards Cfg.MemoryDistillEnabled
      here; when on, each finished turn background-distils the latest
      exchange into the fact store (PasClaw.Memory.AutoDistill). }
    MemoryDistillEnabled:  Boolean;
    (* When True, the assistant's reply is run through
       PasClaw.Markdown.Render before being printed -- headings and
       fenced code blocks get ANSI styling, raw stars and hashes
       disappear. On by default for the TUI; Cmd_TUI_Run forwards
       Cfg.RenderMarkdown here. *)
    RenderMarkdownEnabled: Boolean;
    (* Initial session to load. Empty = auto-allocate a fresh id (Delphi
       branch only; FPC branch ignores it). Cmd_TUI_Run forwards
       --session here, mirroring `pasclaw agent --session <id>`. *)
    SessionId:          string;
    (* Initial colour theme. One of:
         'default' (default) | 'navy' | 'matrix' | 'sunset' | 'ocean' |
         'midnight' | 'classic'
       Unknown names fall back silently to 'default'. Cmd_TUI_Run
       forwards --theme here. Live switching via the in-TUI menu
       (/theme) does NOT persist back -- this PR is the picker UX
       only; durable per-user theme config is a follow-up. FPC branch
       ignores. *)
    ThemeName:          string;
    (* Background-subagent coordinator created by Cmd_TUI_Run when
       config.json declares subagents (same gate as the synchronous
       spawn tool). Nil when no subagents configured. NOT owned by
       the TUI -- PasClaw.Agent.SubagentBg's module finalization
       reaps coordinators; freeing here too would double-free.
       StartTurn binds it to the active session id each turn so
       completed jobs deliver to whichever session the operator is
       currently driving (jobs themselves keep running across
       session switches -- they belong to the process, not the
       session pane selection). *)
    BgCoordinator:      TBackgroundSpawnCoordinator;
    { Installed skills; prompt skills answer to /name in the chat input
      (PasClaw.Skills.Slash). Set by Cmd.TUI after loading manifests. }
    Skills:             TSkillSpecArray;
    constructor Create(Provider: ILLMProvider; Registry: TToolRegistry; const Model: string);
    {$IFNDEF FPC}destructor Destroy; override;{$ENDIF}
    procedure Run;
    { SetBackgroundDoneHook target: a spawn_background / shell_background
      job finished. Called on the job's thread, so it only parks the line;
      the UI loop flashes it. The model gets the result itself at the top
      of its next turn through the drain. }
    procedure BackgroundDone(const Key, Handle, Summary: string);
    { TPermAskFn for the loop config: a permissions "ask" rule matched.
      Blocks the calling (loop) thread until the operator answers or
      permissions_ask_timeout_sec passes (then deny). }
    function AskPermission(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
    { True while an ask is waiting for a key; HandleKey and the footer read it. }
    function AskPending(out Line: string): Boolean;
    procedure AnswerAsk(Answer: TAskAnswer);
  end;

implementation

uses
  PasClaw.Workspaces,
  PasClaw.MCP.Elicit,              { ConsoleElicitationHandler -- MCP forms/URLs on the line REPL }
  DateUtils,
  PasClaw.CliUI,
  PasClaw.LineEdit,                { ReadEditedLine -- the line-mode REPL's prompt }
  PasClaw.Agent.SuggestLocal,      { TerminalSuggestion -- its next prompt's grey guess }
  PasClaw.Utils,                   { VisibleLength + PadVisibleRight +
                                     TruncateVisible -- the ANSI-aware
                                     width helpers RenderMsgLines and
                                     DrawChatPane use. FPC happened to
                                     resolve them through a transitive
                                     import chain (CliUI's impl uses
                                     Utils); dcc64 doesn't, so the
                                     import has to be explicit here. }
  PasClaw.Logger,
  { PasClaw.Tools.ToolLoop now lives in the interface uses (above) so
    dcc64 can see TToolLoopResult from the TTUI class declaration. }
  PasClaw.Tools.OutputCache,       { GetOutputCacheStats -- surfaced
                                     in /stats overlay }
  PasClaw.Tools.Shell.Filters,     { ShellFilterCalls / BytesSaved
                                     -- also surfaced in /stats }
  PasClaw.Promptware,              { PromptwareScans / Hits -- ditto }
  PasClaw.Agent.Steering,
  PasClaw.Checkpoints,             { InitCheckpoints / BeginTurn / UndoTurns
                                     -- /undo slash command + per-turn
                                     snapshot bookkeeping. }
  PasClaw.Memory.AutoDistill,      { opt-in per-turn fact distillation }
  PasClaw.Cmd.Init,                { Cmd_Init_Run -- /init slash command
                                     delegates to the same code path as
                                     `pasclaw init` on the CLI. }
  PasClaw.Markdown.Render,
  PasClaw.Providers.Catalog,       { TProviderSpec -- for TModelRefreshThread }
  PasClaw.Agent.Advisor,           { /advisor -- the second model the agent consults }
  PasClaw.Agent.AutoRouter.Apply   { ApplyAutoRoute -- cheap per-turn routing.
                                     PasClaw.Config moved to the interface uses
                                     (TConfig is now referenced by the TTUI
                                     class declaration). }
  { PasClaw.Providers.Models is in the interface uses already -- needed
    from there so dcc64 can see TModelInfoArray when it compiles the
    TTUI class declaration. }
  {$IFNDEF FPC}
  , Math, StrUtils,
  MVCFramework.Console, LoggerPro.AnsiColors
  {$ENDIF}
  {$IFDEF FPC}{$IFDEF UNIX}
  , BaseUnix                       { fpSelect -- the line REPL reads /bg mid-turn }
  {$ENDIF}{$ENDIF}
  ;

const
  { The TUI's step limit when config's max_iterations names none. }
  TUIDefaultMaxIter = 6;

type
  TRunToolLoopThread = class(TThread)
  private
    FCfg: TToolLoopConfig;
    FMsgs: array of TMessage;
    FLoop: TToolLoopResult;
    FOk: Boolean;
    FErr: string;
    FDone: TEvent;
    { Checkpoint context captured on the UI thread (which called BeginTurn),
      adopted in Execute so fs_write/fs_edit snapshots on THIS worker thread
      land in the active session's turn. Without it the threadvar-scoped
      context is nil here and TUI edits would never snapshot. }
    FCheckpointHandle: TObject;
  protected
    procedure Execute; override;
  public
    constructor Create(const ACfg: TToolLoopConfig; const AMsgs: array of TMessage);
    destructor Destroy; override;
    property LoopResult: TToolLoopResult read FLoop;
    property Ok: Boolean read FOk;
    property Err: string read FErr;
    property DoneEvent: TEvent read FDone;
  end;

  { Background /v1/models discovery for the TUI's `/model` overlay.
    Same shape as TRunToolLoopThread -- Execute drives a single
    synchronous call (DiscoverModels), TEvent signals completion,
    the main Run() loop polls every frame. Lets us auto-refresh the
    cache when /model is hit with an empty / missing cache without
    freezing the UI thread on the HTTP round-trip. }
  TModelRefreshThread = class(TThread)
  private
    FSpec: TProviderSpec;
    FBase, FKey: string;
    FResult: TModelDiscoveryResult;
    FDone: TEvent;
  protected
    procedure Execute; override;
  public
    constructor Create(const ASpec: TProviderSpec; const ABase, AKey: string);
    destructor Destroy; override;
    property DiscoveryResult: TModelDiscoveryResult read FResult;
    property DoneEvent: TEvent read FDone;
  end;

function ResolveRequestTimeoutSeconds: Integer;
var
  V: string;
  N: Integer;
begin
  Result := 120;
  V := Trim(SysUtils.GetEnvironmentVariable('PASCLAW_REQUEST_TIMEOUT'));
  if V = '' then Exit;
  if TryStrToInt(V, N) and (N > 0) then
    Result := N;
end;

constructor TRunToolLoopThread.Create(const ACfg: TToolLoopConfig; const AMsgs: array of TMessage);
var
  i: Integer;
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FCfg := ACfg;
  SetLength(FMsgs, Length(AMsgs));
  for i := 0 to High(AMsgs) do
    FMsgs[i] := AMsgs[i];
  FDone := TEvent.Create(nil, True, False, '');
  { Constructor runs on the UI thread, where BeginTurn just set the current
    context -- capture it here so Execute can re-adopt it on the worker. }
  FCheckpointHandle := CurrentCheckpointHandle;
end;

destructor TRunToolLoopThread.Destroy;
begin
  FDone.Free;
  inherited Destroy;
end;

procedure TRunToolLoopThread.Execute;
begin
  try
    { Inherit the UI thread's checkpoint session so this worker's file
      writes snapshot into the turn BeginTurn opened. No-op when off. }
    AdoptCheckpointHandle(FCheckpointHandle);
    FOk := RunToolLoop(FCfg, FMsgs, FLoop);
  except
    on E: Exception do
    begin
      FOk := False;
      FErr := E.Message;
    end;
  end;
  FDone.SetEvent;
end;

constructor TModelRefreshThread.Create(const ASpec: TProviderSpec;
                                       const ABase, AKey: string);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FSpec := ASpec;
  FBase := ABase;
  FKey  := AKey;
  FDone := TEvent.Create(nil, True, False, '');
end;

destructor TModelRefreshThread.Destroy;
begin
  FDone.Free;
  inherited Destroy;
end;

procedure TModelRefreshThread.Execute;
begin
  try
    FResult := DiscoverModels(FSpec, FBase, FKey);
  except
    on E: Exception do
    begin
      FResult.Ok     := False;
      FResult.ErrMsg := E.Message;
    end;
  end;
  FDone.SetEvent;
end;


{ Flatten CR/LF to spaces + clip so a tool call/result stays one line. Shared
  by both TUI surfaces' live tool-activity display. }
function FlattenClip(const S: string; Max: Integer): string;
begin
  Result := StringReplace(StringReplace(S, #13, ' ', [rfReplaceAll]),
                          #10, ' ', [rfReplaceAll]);
  if Length(Result) > Max then Result := Copy(Result, 1, Max) + '…';
end;

constructor TTUI.Create(Provider: ILLMProvider; Registry: TToolRegistry; const Model: string);
begin
  inherited Create;
  FProvider := Provider;
  FRegistry := Registry;
  FModel    := Model;
  PromptCacheEnabled := True;
  PromptCacheTTL     := '';
  RenderMarkdownEnabled := True;
  FRouteCfg := nil;
  FBgFlashLock := TCriticalSection.Create;
  FBgFlashPending := '';
  FSpawnOpen := 0;
  FBgAway := TStringList.Create;
  FBgCheckDue := False;
  FAskLock := TCriticalSection.Create;
  FAskEvent := TEvent.Create(nil, True, False, '');
  FAskPending := False;
  FAskLine := '';
  {$IFNDEF FPC}
  FToolActivityLock := TCriticalSection.Create;
  SetLength(FToolActivity, 0);
  {$ENDIF}
end;

procedure TTUI.BackgroundDone(const Key, Handle, Summary: string);
begin
  FBgFlashLock.Enter;
  try
    FBgFlashPending := 'background ' + Handle + ' finished -- ' + Summary +
                       ' (delivered on your next turn)';
    FBgCheckDue := True;
  finally
    FBgFlashLock.Leave;
  end;
end;

{ The lock FSpawnOpen is counted under. The loop thread counts, and the
  positioned TUI can abandon a slow one at shutdown and free FBgFlashLock
  while it still runs -- so there it is FToolActivityLock, which is never
  freed for that reason. The line REPL always waits for its loop thread. }
function SpawnLock(T: TTUI): TCriticalSection;
begin
  {$IFNDEF FPC}
  Result := TCriticalSection(T.FToolActivityLock);
  {$ELSE}
  Result := T.FBgFlashLock;
  {$ENDIF}
end;

procedure TTUI.NoteSpawn(const Name: string; IsCall: Boolean);
begin
  if Name <> 'spawn' then Exit;
  SpawnLock(Self).Enter;
  try
    if IsCall then Inc(FSpawnOpen)
    else if FSpawnOpen > 0 then Dec(FSpawnOpen);
  finally
    SpawnLock(Self).Leave;
  end;
end;

function TTUI.SpawnWaiting: Boolean;
begin
  SpawnLock(Self).Enter;
  try
    Result := FSpawnOpen > 0;
  finally
    SpawnLock(Self).Leave;
  end;
end;

function TTUI.SendSubagentAway(const Session: string): string;
var
  Handles: TBgHandles;
  i: Integer;
begin
  if not SendWaitingSubagentsAway(Handles, Result) then Exit;
  for i := 0 to High(Handles) do
    FBgAway.Values[Handles[i]] := Session;
end;

function TTUI.TakeBgCheckDue: Boolean;
begin
  FBgFlashLock.Enter;
  try
    Result := FBgCheckDue;
    FBgCheckDue := False;
  finally
    FBgFlashLock.Leave;
  end;
end;

function TTUI.BgCarryOn(const Session: string; out Text: string): Boolean;
var
  i: Integer;
  H: string;
  Info: TBgJobInfo;
  Agents, Ready: array of string;
begin
  Text := '';
  SetLength(Agents, 0);
  SetLength(Ready, 0);
  i := 0;
  while i < FBgAway.Count do
  begin
    H := FBgAway.Names[i];
    { another chat's: it carries on when that chat is the one open }
    if FBgAway.ValueFromIndex[i] <> Session then begin Inc(i); Continue; end;
    if GetBackgroundJob(H, Info) and (Info.FinishedAt = 0) then
    begin
      Inc(i);    { still at work }
      Continue;
    end;
    FBgAway.Delete(i);    { finished, or gone }
    { Already folded into a turn, or stopped: nothing to carry on with. }
    if (Info.Handle <> '') and not Info.Collected and (Info.State <> 'cancelled') then
    begin
      SetLength(Agents, Length(Agents) + 1);
      Agents[High(Agents)] := Info.AgentName;
      SetLength(Ready, Length(Ready) + 1);
      Ready[High(Ready)] := H;
    end;
  end;
  Result := Length(Ready) > 0;
  if Result then Text := BackgroundCarryOnLine(Agents, Ready);
end;

function TTUI.AskPending(out Line: string): Boolean;
begin
  FAskLock.Enter;
  try
    Result := FAskPending;
    Line := FAskLine;
  finally
    FAskLock.Leave;
  end;
end;

procedure TTUI.AnswerAsk(Answer: TAskAnswer);
begin
  FAskLock.Enter;
  try
    if not FAskPending then Exit;
    FAskAnswer := Answer;
    FAskPending := False;
    FAskEvent.SetEvent;
  finally
    FAskLock.Leave;
  end;
end;

function TTUI.AskPermission(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
var
  Res: string;
  {$IFDEF FPC}
  Line: string;
  {$ELSE}
  Waited, LimitMs: Integer;
  {$ENDIF}
begin
  Result := aaDeny;
  Res := Resource;
  if Length(Res) > 100 then Res := Copy(Res, 1, 97) + '...';
  (* One ask at a time. There is one footer and one keyboard, and the
     loop dispatches in parallel: two ask-gated calls in a batch used to
     overwrite each other's pending request and both take the single
     keypress as their answer, so a call the operator never saw was
     approved by the keystroke meant for the one they did. The FPC
     branch below has the same problem in sharper form -- two threads
     reading one stdin. (Codex P1 on #611.) *)
  BeginInteractiveAsk;
  try
  {$IFDEF FPC}
  { Line build: the UI thread is parked in DoneEvent.WaitFor, so the
    prompt is read here, on the loop thread, like the CLI's. }
  if Res <> '' then Res := '  ' + Ansi.Dim + Res + Ansi.Reset;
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
  {$ELSE}
  FAskLock.Enter;
  try
    FAskEvent.ResetEvent;
    FAskAnswer := aaDeny;
    FAskPending := True;
    FAskLine := ToolName;
    if Res <> '' then FAskLine := FAskLine + ' ' + Res;
  finally
    FAskLock.Leave;
  end;
  LimitMs := RouteConfig.PermissionsAskTimeoutSec * 1000;
  Waited := 0;
  { Poll in slices so a quitting TUI (FQuit) releases the loop thread
    instead of holding it for the full timeout. }
  while (Waited < LimitMs) and (not FQuit) do
  begin
    if FAskEvent.WaitFor(250) = wrSignaled then Break;
    Inc(Waited, 250);
  end;
  FAskLock.Enter;
  try
    if FAskPending then
    begin
      { timed out or quitting: withdraw the prompt, answer stays deny }
      FAskPending := False;
      FAskLine := '';
    end
    else
      Result := FAskAnswer;
  finally
    FAskLock.Leave;
  end;
  {$ENDIF}
  finally
    EndInteractiveAsk;
  end;
end;

procedure TTUI.DrainBackgroundFlash;
var
  S: string;
begin
  FBgFlashLock.Enter;
  try
    S := FBgFlashPending;
    FBgFlashPending := '';
  finally
    FBgFlashLock.Leave;
  end;
  if S = '' then Exit;
  {$IFNDEF FPC}
  Flash(S);
  {$ELSE}
  { The FPC build is a line REPL with no footer; a dim line will do.
    PrintLn, not WriteLn, like the rest of this surface -- it is the
    helper that gets UTF-8 onto a Windows console. }
  PrintLn(Ansi.Dim + '[' + S + ']' + Ansi.Reset);
  {$ENDIF}
end;

{ Lazily load + cache the config used by the per-turn auto-router. Shared by
  both TUI surfaces; loaded at most once per session. }
function TTUI.RouteConfig: TConfig;
begin
  if FRouteCfg = nil then
    FRouteCfg := LoadConfig;
  Result := FRouteCfg;
end;

function StatusLine(Provider: ILLMProvider; const Model: string;
                    Registry: TToolRegistry): string;
begin
  if Provider <> nil then
    Result := Provider.GetName + '/' + Model
  else
    Result := 'offline';
  if Registry <> nil then
    Result := Result + '  tools:' + IntToStr(Registry.Count);
end;

{ ============================== Delphi (rich) ============================== }
{$IFNDEF FPC}

destructor TTUI.Destroy;
const
  CleanupWaitMs = 250;
var
  Worker: TRunToolLoopThread;
  RefreshWorker: TModelRefreshThread;
begin
  if FLoopThread <> nil then
  begin
    Worker := TRunToolLoopThread(FLoopThread);
    Worker.Terminate;
    { Bounded wait -- RunToolLoop doesn't poll Terminated, so a slow
      provider HTTP call or hung shell-tool can block WaitFor
      indefinitely. Give it a quarter second to wrap up cleanly,
      otherwise hand ownership to the OS via FreeOnTerminate and
      let the process teardown reap it. Codex P2 on PR #122. }
    if Worker.DoneEvent.WaitFor(CleanupWaitMs) = wrSignaled then
    begin
      Worker.WaitFor;
      Worker.Free;
    end
    else
      Worker.FreeOnTerminate := True;
    FLoopThread := nil;
  end;
  { Same bounded-wait pattern for the /model refresh worker. The
    HTTP client there can also block past Terminate, so hand off to
    the OS on timeout. }
  if FModelRefreshThread <> nil then
  begin
    RefreshWorker := TModelRefreshThread(FModelRefreshThread);
    RefreshWorker.Terminate;
    if RefreshWorker.DoneEvent.WaitFor(CleanupWaitMs) = wrSignaled then
    begin
      RefreshWorker.WaitFor;
      RefreshWorker.Free;
    end
    else
      RefreshWorker.FreeOnTerminate := True;
    FModelRefreshThread := nil;
  end;
  FSession.Free;
  FRouteCfg.Free;
  { Safe to free, unlike FToolActivityLock below: the only thing that
    touches it from another thread is BackgroundDone, and Cmd_TUI_Run
    calls SetBackgroundDoneHook(nil) -- which blocks until any in-flight
    callback has returned -- before it frees this object. (The FPC build
    has no destructor at all and leaks this one; it is a single critical
    section in a one-TUI-per-process surface.) }
  FBgFlashLock.Free;
  FBgAway.Free;
  FBgFlashLock := nil;
  (* FAskLock / FAskEvent are deliberately NOT freed either, and for the
     same reason as FToolActivityLock below. A worker parked in
     AskPermission is woken by FQuit within a poll slice, but the bounded
     wait above gives up after the same 250 ms and hands the thread to
     FreeOnTerminate -- so Destroy cannot know the worker has left
     AskPermission, and freeing the event it is waiting on is exactly the
     use-after-free the hand-off is designed around. Two synchronisation
     objects at process exit cost nothing. *)
  { FToolActivityLock is deliberately NOT freed: on the bounded-wait timeout
    path above a worker is handed to FreeOnTerminate and may still fire
    OnToolCall/OnToolResult into LiveToolCall during teardown. Freeing the lock
    here would risk a use-after-free against that racing worker; leaking one
    critical section at process exit is harmless. }
  inherited Destroy;
end;

procedure TTUI.Flash(const Msg: string);
begin
  FStatusFlash := Msg;
  FStatusFlashUntil := IncSecond(Now, 3);
end;

{ The seven themes vendored DMVCFramework ships in
  src/pkg/vendor/dmvcframework/MVCFramework.Console.pas. Order here is
  the menu's display order; 'default' first since it's the default. }
const
  THEME_NAMES: array[0..6] of string = (
    'default', 'navy', 'matrix', 'sunset', 'ocean', 'midnight', 'classic'
  );

function ResolveTheme(const Name: string): TConsoleColorStyle;
begin
  if      SameText(Name, 'navy')     then Result := ConsoleThemeNavy
  else if SameText(Name, 'matrix')   then Result := ConsoleThemeMatrix
  else if SameText(Name, 'sunset')   then Result := ConsoleThemeSunset
  else if SameText(Name, 'ocean')    then Result := ConsoleThemeOcean
  else if SameText(Name, 'midnight') then Result := ConsoleThemeMidnight
  else if SameText(Name, 'classic')  then Result := ConsoleThemeClassic
  else                                    Result := ConsoleThemeDefault;
end;

function CanonicalThemeName(const Name: string): string;
var
  i: Integer;
begin
  for i := 0 to High(THEME_NAMES) do
    if SameText(Name, THEME_NAMES[i]) then Exit(THEME_NAMES[i]);
  Result := 'default';
end;

procedure TTUI.ApplyTheme(const Name: string; ForcePreview: Boolean);
begin
  SetConsoleTheme(ResolveTheme(Name));
  { Force a full repaint -- old theme's background fill might leave
    ink in cells the new theme doesn't overwrite. Same trick as the
    resize path. The ForcePreview flag is purely documentation --
    every call needs the repaint, but separating "commit" vs
    "preview" callers makes the intent clearer at the call site. }
  ClrScr;
  FLastResizeW := -1;
end;

procedure TTUI.OpenThemeMenu;
var
  i: Integer;
begin
  { Mutual exclusion: only one overlay at a time. }
  FModelMenuOpen := False;
  FMenuOrigTheme := FCurrentTheme;
  FMenuSelIdx := 0;
  for i := 0 to High(THEME_NAMES) do
    if SameText(THEME_NAMES[i], FCurrentTheme) then
    begin
      FMenuSelIdx := i;
      Break;
    end;
  FMenuOpen := True;
end;

function TTUI.ActiveProviderName: string;
{ Provider name used for /model cache lookup and post-refresh apply
  decisions: prefer the active session's recorded provider, else
  the global default from config.json. Empty string when nothing
  is configured anywhere -- callers flash an onboard hint in that
  case. Shared between OpenModelMenu (entry) and PollModelRefresh
  (completion) so they agree on "is this the same context the
  refresh started against". }
var
  Cfg: TConfig;
begin
  Result := '';
  if (FSession <> nil) and (FSession.Meta.Provider <> '') then
    Result := FSession.Meta.Provider
  else
  begin
    Cfg := LoadConfig;
    try
      Result := Cfg.DefaultProvider;
    finally
      Cfg.Free;
    end;
  end;
end;

procedure TTUI.OpenModelMenu;
{ Entry point for the /model slash command. Cache-first: if the
  on-disk roster has models, populate the overlay and open it
  immediately. Empty / missing cache → kick off an async refresh
  (TModelRefreshThread) so the operator no longer has to quit the
  TUI, run `pasclaw model refresh`, and restart. Completion is
  picked up by PollModelRefresh in the Run() loop. The cache file
  is keyed on the operator-facing Name (PR #171 Codex P2). }
var
  R: TModelDiscoveryResult;
  Provider: string;
begin
  if FModelRefreshThread <> nil then
  begin
    Flash('still fetching models for ' + FModelRefreshProvider + '...');
    Exit;
  end;

  Provider := ActiveProviderName;
  if Provider = '' then
  begin
    Flash('no provider configured -- run `pasclaw onboard` first');
    Exit;
  end;

  if LoadCachedModels(Provider, R) and (Length(R.Models) > 0) then
  begin
    OpenModelOverlay(Provider, R);
    Exit;
  end;

  { Empty / missing cache. Kick off a background fetch instead of
    making the operator bounce out to the CLI. }
  StartModelRefresh(Provider);
end;

procedure TTUI.OpenModelOverlay(const Provider: string;
                                const R: TModelDiscoveryResult);
{ Populate the overlay state from a discovery result (cache or
  freshly fetched) and raise it. Pulled out of OpenModelMenu so the
  async PollModelRefresh path can call the same body when the
  worker thread completes. }
var
  i: Integer;
begin
  FMenuOpen           := False;          { close any theme menu first }
  FModelMenuModels    := R.Models;
  FModelMenuProvider  := Provider;
  FModelMenuSource    := Format('cached %d models (refreshed %s)',
                                [Length(R.Models), HumanAge(R.FetchedAt)]);
  FModelMenuOrigModel := FModel;

  FModelMenuSelIdx := 0;
  for i := 0 to High(FModelMenuModels) do
    if SameText(FModelMenuModels[i].Id, FModel) then
    begin
      FModelMenuSelIdx := i;
      Break;
    end;

  FModelMenuOpen := True;
end;

procedure TTUI.StartModelRefresh(const Provider: string);
{ Resolve the provider's catalog spec + APIBase + APIKey from
  config.json (same path `pasclaw model refresh` walks) and spawn
  a background worker that hits /v1/models. The overlay does NOT
  open here -- PollModelRefresh raises it once the worker completes
  successfully. Failures flash an error and leave the operator in
  the existing TUI screen. }
var
  Cfg: TConfig;
  Spec: TProviderSpec;
  Base, Key, Err: string;
  Worker: TModelRefreshThread;
begin
  Cfg := LoadConfig;
  try
    if not ResolveProviderSpecForName(Cfg, Provider, Spec, Base, Key, Err) then
    begin
      Flash(Err);
      Exit;
    end;
  finally
    Cfg.Free;
  end;

  Worker := TModelRefreshThread.Create(Spec, Base, Key);
  Worker.Start;
  FModelRefreshThread    := Worker;
  FModelRefreshProvider  := Provider;
  FModelRefreshStartedAt := Now;
  Flash('fetching models from ' + Spec.DisplayName + '...');
end;

procedure TTUI.PollModelRefresh;
{ Called every Run() tick. Picks up the TModelRefreshThread result
  when it's ready, writes the cache file, and opens the overlay
  (same shape as if the cache had been warm to begin with). Also
  enforces an 15-second wall clock so a stuck HTTP doesn't pin the
  refresh slot forever. }
const
  REFRESH_TIMEOUT_SEC = 15;
var
  Worker: TModelRefreshThread;
  R: TModelDiscoveryResult;
  Provider: string;
begin
  if FModelRefreshThread = nil then Exit;
  Worker := TModelRefreshThread(FModelRefreshThread);

  if (SecondsBetween(Now, FModelRefreshStartedAt) >= REFRESH_TIMEOUT_SEC)
     and (Worker.DoneEvent.WaitFor(0) <> wrSignaled) then
  begin
    LogWarn('tui /model refresh timeout after %ds (provider=%s)',
            [REFRESH_TIMEOUT_SEC, FModelRefreshProvider]);
    Worker.Terminate;
    Worker.FreeOnTerminate := True;
    FModelRefreshThread   := nil;
    Flash('models refresh timed out -- check connectivity');
    FModelRefreshProvider := '';
    Exit;
  end;

  if Worker.DoneEvent.WaitFor(0) <> wrSignaled then Exit;
  Worker.WaitFor;

  R        := Worker.DiscoveryResult;
  Provider := FModelRefreshProvider;
  Worker.Free;
  FModelRefreshThread   := nil;
  FModelRefreshProvider := '';

  if (not R.Ok) or (Length(R.Models) = 0) then
  begin
    if R.ErrMsg <> '' then
      Flash('refresh failed: ' + R.ErrMsg)
    else
      Flash('refresh returned no models for ' + Provider);
    Exit;
  end;

  { Always save the cache -- the HTTP succeeded, the roster is now
    authoritative for this provider regardless of what the operator
    is currently looking at. }
  SaveCachedModels(Provider, R);

  { Only raise the picker overlay if the active session's provider
    still matches the one we refreshed. If the operator swapped
    sessions mid-fetch (A using openai → B using anthropic), the
    overlay would show openai's roster, ApplyModelSelection would
    write the pick into B's Meta.Model, and B silently ends up
    talking to its anthropic provider with an openai model id.
    Codex P2 on this PR -- same shape as the FLoopSessionId fix
    from PR #122. Cache is safe to keep; the open is what's not. }
  if SameText(ActiveProviderName, Provider) then
    OpenModelOverlay(Provider, R)
  else
    Flash(Format('%s models refreshed (%d) -- switch to a session using %s to pick',
                 [Provider, Length(R.Models), Provider]));
end;

procedure TTUI.ApplyModelSelection(const ModelId: string);
{ Switches the active model for the running TUI. Updates FModel (used
  by StartTurn) and FSession.Meta.Model (persisted on the next turn's
  PersistSession so a /quit-after-/model survives). Does NOT touch
  config.json -- that's `pasclaw model set` from the CLI. }
begin
  if ModelId = '' then Exit;
  FModel := ModelId;
  if FSession <> nil then
  begin
    FSession.Meta.Model := ModelId;
    PersistSession;
  end;
end;

procedure TTUI.RecordToolCall(const Name: string);
{ Bump the per-tool counter. Walks the (small) parallel arrays
  linearly -- a hash map would be overkill for the tool counts a
  TUI session accumulates (low double-digits at most). Caller
  must run on the main thread (AccumulateLoopStats does). }
var
  i: Integer;
begin
  for i := 0 to High(FStatsToolCallNames) do
    if FStatsToolCallNames[i] = Name then
    begin
      Inc(FStatsToolCallCount[i]);
      Exit;
    end;
  SetLength(FStatsToolCallNames, Length(FStatsToolCallNames) + 1);
  SetLength(FStatsToolCallCount, Length(FStatsToolCallCount) + 1);
  FStatsToolCallNames[High(FStatsToolCallNames)] := Name;
  FStatsToolCallCount[High(FStatsToolCallCount)] := 1;
end;

procedure TTUI.AccumulateLoopStats(const Loop: TToolLoopResult);
{ Run on the main thread by PollLoopWorker after each successful
  turn. Updates the IN-MEMORY counters that the TUI /stats overlay
  reads (FStatsUsage / FStatsTurns / FStatsTruncations /
  FStatsBytesSaved / FStatsToolCall*). Token + truncation totals
  come straight off the loop result; tool-call names come from
  walking Loop.FinalMessages for assistant turns that emitted
  tool_calls. We don't dedup against earlier turns -- calling the
  same tool twice across two turns shows up as 2 in /stats, which
  is what the operator wants to see.

  Persistent on-disk stats (Meta.Stats, gated by
  Cfg.StatsCollectionEnabled) are bumped INSIDE ApplyLoopResultTo
  so they land in the same Save call and on the originating
  session (the one identified by FLoopSessionId), not on whatever
  FSession happens to point at by the time the worker completes.
  See Codex P2 on PR #202. }
var
  i, k: Integer;
begin
  Inc(FStatsTurns);
  Inc(FStatsUsage.InputTokens,        Loop.TotalUsage.InputTokens);
  Inc(FStatsUsage.OutputTokens,       Loop.TotalUsage.OutputTokens);
  Inc(FStatsUsage.CacheReadTokens,    Loop.TotalUsage.CacheReadTokens);
  Inc(FStatsUsage.CacheCreatedTokens, Loop.TotalUsage.CacheCreatedTokens);
  Inc(FStatsTruncations, Loop.Truncations);
  Inc(FStatsBytesSaved,  Loop.TruncatedBytesSaved);

  { Tool calls live on assistant messages with non-empty ToolCalls.
    Walking FinalMessages catches every call from this loop's turns
    in order, including the ones the final assistant message
    emitted. }
  for i := 0 to High(Loop.FinalMessages) do
    if Loop.FinalMessages[i].Role = mrAssistant then
      for k := 0 to High(Loop.FinalMessages[i].ToolCalls) do
        RecordToolCall(Loop.FinalMessages[i].ToolCalls[k].Func.Name);
end;

procedure TTUI.OpenStatsOverlay;
{ Mutual exclusion with the theme/model overlays so we never paint
  two modal boxes on top of each other. The stats overlay is
  read-only -- any key dismisses it, no Up/Dn selection. }
begin
  FMenuOpen      := False;
  FModelMenuOpen := False;
  FStatsOpen     := True;
end;

procedure TTUI.DrawStatsOverlay;
{ Read-only info modal showing the per-session accumulators rolled
  up across every successful tool loop this TUI session has run.
  Modeled on DrawThemeMenu but no highlight cursor -- caller
  dismisses with any key (HandleKey checks FStatsOpen first). }
const
  BoxW = 56;
var
  Size: TMVCConsoleSize;
  W, H, BoxX, BoxY, BoxH, Row, ToolRows, i, EntryCount: Integer;
  TotalBytes: Int64;
  Label_, Top, Bottom, Side: string;
  ElapsedSec: Int64;
  Tokens, ToolLine: string;
begin
  Size := GetConsoleSize;
  W := Integer(Size.Columns);
  H := Integer(Size.Rows);

  ToolRows := Length(FStatsToolCallNames);
  if ToolRows > 8 then ToolRows := 8;       { cap rendered rows; full
                                              list still in memory }
  BoxH := 12 + ToolRows;                    { frame + 10 stat rows
                                              (session/tokens/truncated/
                                              shell/cache/promptware/
                                              ccr/tool-call hdr) +
                                              tool-call rows + footer }
  BoxX := (W - BoxW) div 2;
  BoxY := (H - BoxH) div 2;
  if BoxX < 0 then BoxX := 0;
  if BoxY < 0 then BoxY := 0;

  Top    := '+' + StringOfChar('-', BoxW - 2) + '+';
  Bottom := Top;
  Side   := '|';

  GotoXY(BoxX, BoxY);
  WriteAnsiText(ConsoleTheme.HighlightText, Top);

  GotoXY(BoxX, BoxY + 1);
  Label_ := ' stats -- press any key to dismiss ';
  while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
  if Length(Label_) > BoxW - 2 then Label_ := Copy(Label_, 1, BoxW - 2);
  WriteAnsiText(ConsoleTheme.HighlightText, Side + Label_ + Side);

  GotoXY(BoxX, BoxY + 2);
  WriteAnsiText(ConsoleTheme.HighlightText,
                Side + StringOfChar('-', BoxW - 2) + Side);

  Row := BoxY + 3;

  ElapsedSec := SecondsBetween(Now, FStatsStartedAt);

  GotoXY(BoxX, Row);
  Label_ := Format(' session    %d turn(s), %ds elapsed',
                   [FStatsTurns, ElapsedSec]);
  while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
  if Length(Label_) > BoxW - 2 then Label_ := Copy(Label_, 1, BoxW - 2);
  WriteAnsiText(ConsoleTheme.Text, Side + Label_ + Side);
  Inc(Row);

  Tokens := Format(' tokens     in=%d out=%d',
                   [FStatsUsage.InputTokens, FStatsUsage.OutputTokens]);
  if FStatsUsage.CacheReadTokens + FStatsUsage.CacheCreatedTokens > 0 then
    Tokens := Tokens +
              Format(' (cache r=%d w=%d)',
                     [FStatsUsage.CacheReadTokens,
                      FStatsUsage.CacheCreatedTokens]);
  GotoXY(BoxX, Row);
  while Length(Tokens) < BoxW - 2 do Tokens := Tokens + ' ';
  if Length(Tokens) > BoxW - 2 then Tokens := Copy(Tokens, 1, BoxW - 2);
  WriteAnsiText(ConsoleTheme.Text, Side + Tokens + Side);
  Inc(Row);

  GetOutputCacheStats(EntryCount, TotalBytes);
  GotoXY(BoxX, Row);
  if FStatsTruncations > 0 then
    Label_ := Format(' truncated  %d output(s), saved %d bytes',
                     [FStatsTruncations, FStatsBytesSaved])
  else
    Label_ := ' truncated  none (set tool_output_cap to enable)';
  while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
  if Length(Label_) > BoxW - 2 then Label_ := Copy(Label_, 1, BoxW - 2);
  WriteAnsiText(ConsoleTheme.Text, Side + Label_ + Side);
  Inc(Row);

  { Shell-filter savings: per-command condensers (git status/diff/log,
    test runners, grep, ls -R, etc.) report cumulative bytes saved
    on the success path. Zero-call line surfaces "none" so the
    operator knows the feature is present but hasn't fired yet. }
  GotoXY(BoxX, Row);
  if ShellFilterCalls > 0 then
    Label_ := Format(' shell     %d filtered call(s), saved %d bytes',
                     [ShellFilterCalls, ShellFilterBytesSaved])
  else
    Label_ := ' shell     no filtered calls yet';
  while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
  if Length(Label_) > BoxW - 2 then Label_ := Copy(Label_, 1, BoxW - 2);
  WriteAnsiText(ConsoleTheme.Text, Side + Label_ + Side);
  Inc(Row);

  GotoXY(BoxX, Row);
  Label_ := Format(' cache      %d handle(s) held, %d bytes',
                   [EntryCount, TotalBytes]);
  while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
  if Length(Label_) > BoxW - 2 then Label_ := Copy(Label_, 1, BoxW - 2);
  WriteAnsiText(ConsoleTheme.Text, Side + Label_ + Side);
  Inc(Row);

  { Promptware scan: how many tool-output / recalled-memory / skill
    scans ran and how many flagged. A non-zero hit count is the
    operator's cue to check the logs for the rule + source detail. }
  GotoXY(BoxX, Row);
  if PromptwareScanEnabled then
    Label_ := Format(' promptware %d scan(s), %d flagged',
                     [PromptwareScans, PromptwareHits])
  else
    Label_ := ' promptware disabled (promptware_enabled: false)';
  while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
  if Length(Label_) > BoxW - 2 then Label_ := Copy(Label_, 1, BoxW - 2);
  WriteAnsiText(ConsoleTheme.Text, Side + Label_ + Side);
  Inc(Row);

  { Reversible condensation: how many tool outputs the condenser
    shrunk and the cumulative bytes preserved under handles. Zero
    when CondenseReversible is off OR no tool output passed the
    condenser's saving floor this session. }
  GotoXY(BoxX, Row);
  if CondenseReversibleEnabled then
    Label_ := Format(' ccr        %d stash(es), %d bytes preserved',
                     [CondenseStashCount, CondenseStashBytesPreserved])
  else
    Label_ := ' ccr        disabled (condense_reversible: false)';
  while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
  if Length(Label_) > BoxW - 2 then Label_ := Copy(Label_, 1, BoxW - 2);
  WriteAnsiText(ConsoleTheme.Text, Side + Label_ + Side);
  Inc(Row);

  GotoXY(BoxX, Row);
  Label_ := ' tool calls';
  while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
  WriteAnsiText(ConsoleTheme.HighlightText, Side + Label_ + Side);
  Inc(Row);

  if ToolRows = 0 then
  begin
    GotoXY(BoxX, Row);
    Label_ := '   (none yet)';
    while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
    WriteAnsiText(ConsoleTheme.Text, Side + Label_ + Side);
    { Row no longer read after this -- bottom border is positioned
      via BoxY + BoxH - 1 below. Dropping the trailing Inc to
      silence dcc64 H2077. }
  end
  else
  begin
    for i := 0 to ToolRows - 1 do
    begin
      GotoXY(BoxX, Row);
      ToolLine := Format('   %-32s %d',
                         [FStatsToolCallNames[i], FStatsToolCallCount[i]]);
      while Length(ToolLine) < BoxW - 2 do ToolLine := ToolLine + ' ';
      if Length(ToolLine) > BoxW - 2 then ToolLine := Copy(ToolLine, 1, BoxW - 2);
      WriteAnsiText(ConsoleTheme.Text, Side + ToolLine + Side);
      Inc(Row);
    end;
    if Length(FStatsToolCallNames) > ToolRows then
    begin
      GotoXY(BoxX, Row);
      Label_ := Format('   ... and %d more',
                       [Length(FStatsToolCallNames) - ToolRows]);
      while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
      WriteAnsiText(ConsoleTheme.Text, Side + Label_ + Side);
      { Same reason: Row not read after -- see comment above. }
    end;
  end;

  GotoXY(BoxX, BoxY + BoxH - 1);
  WriteAnsiText(ConsoleTheme.HighlightText, Bottom);
end;

function TTUI.CurrentSpinnerChar: Char;
const
  Frames: array[0..3] of Char = ('|', '/', '-', '\');
begin
  if FLoopThread = nil then
    Result := ' '
  else
    Result := Frames[FSpinnerFrame mod 4];
end;

procedure TTUI.RefreshSessions;
var
  i: Integer;
begin
  FSessions := ListSessions;
  FLastSessRefresh := Now;
  { Keep selection on the same session id when possible. }
  if (FSession <> nil) and (Length(FSessions) > 0) then
  begin
    FSelSessIdx := -1;
    for i := 0 to High(FSessions) do
      if FSessions[i].Id = FSession.Meta.Id then
      begin
        FSelSessIdx := i;
        Break;
      end;
    if FSelSessIdx < 0 then FSelSessIdx := 0;
  end
  else if FSelSessIdx < 0 then
    FSelSessIdx := 0
  else if FSelSessIdx >= Length(FSessions) then
    FSelSessIdx := Length(FSessions) - 1;
end;

procedure TTUI.PersistSession;
begin
  if FSession = nil then Exit;
  FSession.Meta.Model := FModel;
  if FProvider <> nil then FSession.Meta.Provider := FProvider.GetName;
  FSession.AutoTitle;
  FSession.Touch;
  FSession.Save;
end;

procedure TTUI.SelectSession(Id: string);
{ Navigation only: free the in-memory session object and load a
  different one off disk. Used to PersistSession on the outgoing
  session here -- the rationale was "flush anything pending before
  the swap" -- but in practice every meaningful state change on
  the outgoing session has ALREADY been persisted by the time we
  get here: PollLoopWorker's ApplyLoopResultTo saves after each
  turn, ApplyModelSelection saves after /model, /clear saves on
  the truncate. Pure navigation has nothing to save, but the call
  unconditionally bumped Meta.UpdatedAt via Touch -- so leaving
  session A to peek at session B re-promoted A to the top of the
  newest-first list. User-reported sort drift after PR #182.

  Exception: when a tool loop is in flight against the outgoing
  session, StartTurn has appended the user's prompt to in-memory
  FSession.Messages but the loop hasn't returned yet so the
  prompt isn't on disk. PollLoopWorker's eventual
  ApplyLoopResultTo / AppendErrorTo reloads the session from disk
  by id -- so without a save here, a timeout / failure on a turn
  the user has already navigated away from would land only the
  error text in the saved transcript with no record of the
  prompt that triggered it. Persist that specific case (it bumps
  UpdatedAt, which is correct -- there IS new content). Codex P2
  on PR #184. }
begin
  if (FSession <> nil) and (FLoopThread <> nil) and
     (FLoopSessionId = FSession.Meta.Id) then
    PersistSession;
  FSession.Free;
  if Id = '' then Id := NewSessionId;
  FSession := TSession.Create(Id);
  FChatScroll := 0;
  FInputBuf := '';
  Flash('session: ' + FSession.Meta.Id);
  RefreshSessions;
  if FLoopThread = nil then
    RewireCheckpoints
  else
    { Loop still owns the checkpoints globals -- defer until it's
      done so its in-flight fs_write hooks stay scoped to its
      originating session. Codex P2 on PR #221. }
    FPendingCheckpointRewire := True;
end;

procedure TTUI.RewireCheckpoints;
{ Point the checkpoints module at the active session. No-op when
  the operator hasn't opted in (CheckpointsEnabled=False on the
  public TUI field, set by Cmd.TUI from Cfg.CheckpointsEnabled).
  Called whenever FSession changes (new / load / switch). The
  per-turn BeginTurn call inside StartTurn does the actual edge-
  triggering; this just sets the session subdir. }
var
  CC: TCheckpointConfig;
begin
  if FSession = nil then Exit;
  CC.Enabled   := CheckpointsEnabled;
  CC.SessionId := FSession.Meta.Id;
  CC.Root      := JoinPath(JoinPath(GetHome, ActiveWorkspaceName), 'checkpoints');
  CC.KeepLast  := CheckpointsKeepLast;
  InitCheckpoints(CC);
end;

procedure TTUI.HandleUndoCommand(const Args: string);
{ `/undo` -> rewind 1 turn; `/undo N` -> rewind N turns. Restores
  file contents that were captured at the start of each rewound turn.
  Files the model CREATED inside the rewound window are left in
  place (v1 conservative semantic; see PasClaw.Checkpoints). }
var
  N: Integer;
  Restored: TRestoredFileArray;
  Err: string;
  Trimmed: string;
begin
  Trimmed := Trim(Args);
  if Trimmed = '' then
    N := 1
  else
    N := StrToIntDef(Trimmed, -1);
  if N <= 0 then
  begin
    Flash('/undo: argument must be a positive turn count');
    Exit;
  end;
  if not UndoTurns(N, Restored, Err) then
  begin
    Flash('/undo: ' + Err);
    Exit;
  end;
  if Length(Restored) = 0 then
    Flash(Format('/undo %d: no files to restore', [N]))
  else
    Flash(Format('/undo %d: restored %d file(s)', [N, Length(Restored)]));
end;

procedure TTUI.HandleRedoCommand(const Args: string);
{ /redo and /redo N -- pop N redo bundles off the stack the most
  recent /undo created. Only meaningful under the zpaq backend;
  RedoTurns returns False with an explanatory message otherwise. }
var
  N: Integer;
  Restored: TRestoredFileArray;
  Err, Trimmed: string;
begin
  Trimmed := Trim(Args);
  if Trimmed = '' then
    N := 1
  else
    N := StrToIntDef(Trimmed, -1);
  if N <= 0 then
  begin
    Flash('/redo: argument must be a positive turn count');
    Exit;
  end;
  if not RedoTurns(N, Restored, Err) then
  begin
    Flash('/redo: ' + Err);
    Exit;
  end;
  if Length(Restored) = 0 then
    Flash(Format('/redo %d: no files to restore', [N]))
  else
    Flash(Format('/redo %d: restored %d file(s)', [N, Length(Restored)]));
end;

procedure TTUI.HandleInitCommand(const Args: string);
{ Positioned-TUI variant of /init. The framebuffer-aware UI can't let
  Cmd_Init_Run print provider status to stdout (would corrupt the
  rendered display), so route through the stdio-free RunInit worker
  and report via Flash. The Provider.Chat call inside RunInit is
  synchronous and blocks the UI thread for a few seconds -- acceptable
  for a one-shot setup action; threading is a follow-up. }
var
  Argv: array of string;
  Trimmed: string;
  i, Start, L: Integer;
  Outcome: TInitOutcome;
begin
  Trimmed := Trim(Args);
  SetLength(Argv, 0);
  Start := 1;
  L := Length(Trimmed);
  i := 1;
  while i <= L do
  begin
    if Trimmed[i] = ' ' then
    begin
      if i > Start then
      begin
        SetLength(Argv, Length(Argv) + 1);
        Argv[High(Argv)] := Copy(Trimmed, Start, i - Start);
      end;
      Start := i + 1;
    end;
    Inc(i);
  end;
  if Start <= L then
  begin
    SetLength(Argv, Length(Argv) + 1);
    Argv[High(Argv)] := Copy(Trimmed, Start, L - Start + 1);
  end;

  Flash('/init: scanning + asking model (this blocks the UI for a few seconds)...');
  RunInit(Argv, Outcome);
  if Outcome.Status = 0 then
    Flash(Format('/init: wrote %s (%d bytes via %s/%s)',
                 [Outcome.TargetFile, Outcome.BodyBytes,
                  Outcome.ProviderName, Outcome.ModelName]))
  else
    Flash('/init: ' + Outcome.ErrorMsg);
end;

procedure TTUI.StartNewSession;
begin
  SelectSession('');
end;

procedure TTUI.DeleteSelectedSession;
var
  Id: string;
begin
  if (FSelSessIdx < 0) or (FSelSessIdx >= Length(FSessions)) then Exit;
  Id := FSessions[FSelSessIdx].Id;
  if (FSession <> nil) and (FSession.Meta.Id = Id) then
  begin
    { Deleting the currently-loaded session: drop it, spawn a fresh
      one to fill the vacancy. Matches `pasclaw session delete` +
      `/new` semantics. }
    FSession.Free;
    FSession := nil;
  end;
  if DeleteSession(Id) then
  begin
    ClearSteering(Id);
    Flash('deleted ' + Id);
  end
  else
    Flash('delete failed: ' + Id);
  if FSession = nil then
  begin
    FSession := TSession.Create('');
    FInputBuf := '';
    FChatScroll := 0;
    if FLoopThread = nil then
      RewireCheckpoints
    else
      FPendingCheckpointRewire := True;
  end;
  RefreshSessions;
  FConfirmDelete := False;
end;

{ Off-thread tool hooks (fired by the background worker). They only append to
  FToolActivity under FToolActivityLock -- no drawing, no FSession access -- so
  they're safe to run on the worker thread. DrawChatPane renders the buffer on
  the UI thread while the turn is in flight. }
procedure TTUI.LiveToolCall(const Name, ArgsJSON: string);
begin
  NoteSpawn(Name, True);
  TCriticalSection(FToolActivityLock).Acquire;
  try
    SetLength(FToolActivity, Length(FToolActivity) + 2);
    FToolActivity[High(FToolActivity) - 1] := '__HDR__tool ' + Name;
    FToolActivity[High(FToolActivity)]     := '  -> ' + FlattenClip(ArgsJSON, 200);
  finally
    TCriticalSection(FToolActivityLock).Release;
  end;
end;

procedure TTUI.LiveToolResult(const Name, ResultText, Err: string);
var
  Line: string;
begin
  NoteSpawn(Name, False);
  if Err <> '' then
    Line := '  ✗ ' + FlattenClip(Err, 200)
  else
    Line := '  ✓ ' + FlattenClip(ResultText, 200);
  TCriticalSection(FToolActivityLock).Acquire;
  try
    SetLength(FToolActivity, Length(FToolActivity) + 1);
    FToolActivity[High(FToolActivity)] := Line;
  finally
    TCriticalSection(FToolActivityLock).Release;
  end;
end;

procedure TTUI.StartTurn(const UserText, TurnModel: string);
var
  WorkingState: string;
  Cfg: TToolLoopConfig;
  Worker: TRunToolLoopThread;
  RoutedNm: string;
begin
  if (FProvider = nil) or (Trim(UserText) = '') then Exit;
  if FLoopThread <> nil then Exit;   { already in flight }

  { Open a fresh checkpoints turn so any fs_write / fs_edit_hashline
    this loop fires lands in turn-NNNN/ under this session. No-op
    when checkpoints aren't enabled. The checkpoints module owns
    the turn counter internally (resumed from on-disk state at
    InitCheckpoints), so we don't pass a number here -- Codex P2
    on PR #221: the previous design pulled the turn number from
    TSession.Meta.Stats.Turns, which only increments when stats
    collection is enabled, so with stats off every turn called
    BeginTurn(1) and overwrote the same manifest. }
  BeginTurn;

  { Append the user's turn to history BEFORE kicking off the loop so
    it shows up in the chat pane immediately (next redraw). }
  SetLength(FSession.Messages, Length(FSession.Messages) + 1);
  FSession.Messages[High(FSession.Messages)] := MakeMessage(mrUser, UserText);

  { Default-init: locals are not zero-initialized in Pascal, so any field this block doesn't set (e.g. DisableProgressLedger) would read stack garbage. }
  Cfg := Default(TToolLoopConfig);
  Cfg.Provider      := FProvider;
  Cfg.Registry      := FRegistry;
  Cfg.Model         := FModel;
  if TurnModel <> '' then
  begin
    Cfg.Model := TurnModel;    { a slash skill's model:, this turn only }
    Cfg.ModelPinned := True;   { ...which ApplyAutoRoute below keeps }
  end;
  Cfg.CompactModel  := BackgroundModelOn(RouteConfig, ProviderName);
  Cfg.MaxIterations := ResolveMaxIterations(False, 0, RouteConfig.MaxIterations, TUIDefaultMaxIter);
  Cfg.Parallel      := True;
  Cfg.Mode          := FMode;  { PR #290: thread current Plan/Build into the dispatch gate }
  Cfg.OnAsk         := AskPermission;  { permissions "ask" rules prompt in the footer }
  Cfg.Guide         := RouteConfig.Guide;  { guided runs, when config turns them on }
  Cfg.Options       := DefaultChatOptions;
  ApplyThinkingConfig(Cfg.Options);    { config.json "thinking" }
  { #414 review: the cap default flipped on, but these builders never set
    ToolOutputCap, so TUI turns sent oversized tool output verbatim while
    Cmd.TUI dutifully registered tool_output_get. RouteConfig is the
    session-lifetime config snapshot the router already uses. }
  Cfg.ToolOutputCap := RouteConfig.ToolOutputCap;
  Cfg.ProviderRetryAttempts  := RouteConfig.ProviderRetryAttempts;
  Cfg.ProviderRetryBackoffMs := RouteConfig.ProviderRetryBackoffMs;
  Cfg.ProviderRetryMaxWaitMs := RouteConfig.ProviderRetryMaxWaitMs;
  Cfg.Options.CacheEnabled := PromptCacheEnabled;
  Cfg.Options.CacheTTL     := PromptCacheTTL;
  if FSession <> nil then
  begin
    Cfg.Options.CacheKey := FSession.Meta.Id;
    Cfg.SteeringKey      := FSession.Meta.Id;
    { Background subagents: rebind the coordinator to the ACTIVE
      session before each turn (cheap; SetKey moves a map entry)
      and point the loop's drain key at it so finished jobs fold
      into this turn's system prompt. Operator switching sessions
      mid-flight redirects future deliveries to the new session's
      turns -- the jobs themselves keep running. }
    if BgCoordinator <> nil then
    begin
      BgCoordinator.SetKey(FSession.Meta.Id);
      Cfg.BackgroundDrainKey := FSession.Meta.Id;
    end;
    (* The same system prompt the CLI and the gateway build: identity,
       workspace, the memory tier (MEMORY.md / USER.md / SOUL.md / daily
       notes), distilled facts, AGENTS.md, the active plan, the skills
       catalog, deferred tools, the mode block and the rules. The TUI used
       to send only the working-state snapshot plus a short mode blurb, so
       a TUI turn saw none of the operator's memory or project rules while
       `pasclaw agent` on the same workspace saw all of it. The working
       state still rides along, after the built prompt. *)
    Cfg.Options.SystemPrompt :=
      BuildSystemPrompt(RouteConfig, '', FRegistry <> nil, UserText, FMode);
    WorkingState := FormatWorkingStateBlock(FSession.Meta);
    if WorkingState <> '' then
      Cfg.Options.SystemPrompt := Cfg.Options.SystemPrompt + sLineBreak + sLineBreak + WorkingState;
  end;
  Cfg.OnText        := nil;
  Cfg.OnToolCall    := LiveToolCall;
  Cfg.OnToolResult  := LiveToolResult;

  { Task-difficulty auto-router (opt-in via Config.AutoRouter) -- same path the
    CLI/gateway/component use. No-op unless enabled. Uses the cached config
    snapshot so we don't re-read config.json every turn. }
  ApplyAutoRoute(Cfg, RouteConfig, FSession.Messages, RoutedNm);

  { Reset the live tool-activity buffer for this turn. Once the turn finishes
    the full transcript (with tool messages) renders instead -- DrawChatPane
    only shows this buffer while FLoopThread <> nil. }
  TCriticalSection(FToolActivityLock).Acquire;
  try SetLength(FToolActivity, 0); FSpawnOpen := 0; finally TCriticalSection(FToolActivityLock).Release; end;

  Worker := TRunToolLoopThread.Create(Cfg, FSession.Messages);
  Worker.Start;
  FLoopThread     := Worker;
  FLoopSessionId  := FSession.Meta.Id;
  FLoopStartedAt  := Now;
  FChatScroll     := 0;
end;

{ Apply a completed loop result back to its ORIGINATING session.
  When the originating session is still the currently-loaded one
  (FSession.Meta.Id matches), update FSession in place and persist.
  When the user has swapped sessions while the loop was in flight,
  open the originating session by id, append + persist, free --
  the currently-loaded FSession is never touched. Codex P1 on PR
  #122: without this gate a parallel turn would overwrite a fresh
  conversation with another session's history. }
procedure ApplyLoopResultTo(const SessionId: string; const Loop: TToolLoopResult;
                            CurrentSession: TSession);
var
  Target: TSession;
  i: Integer;
  OwnsTarget: Boolean;
  Cfg: TConfig;
  DisplayContent: string;
begin
  { Fold the max-iteration notice into the assistant turn so the operator
    sees the turn stopped mid-task (and can type "continue"). Kept in the
    content -- as the gateway does -- so the carried-over history records
    that this turn was cut off. }
  DisplayContent := Loop.Content;
  if Loop.HitMaxIterations then
  begin
    if Trim(DisplayContent) <> '' then
      DisplayContent := DisplayContent + sLineBreak + sLineBreak;
    DisplayContent := DisplayContent +
      FormatMaxIterNotice(Loop, Loop.Iterations, '`max_iterations` in config',
                          {Resumable=} True);   { session-backed -- history persists }
  end;
  if (CurrentSession <> nil) and (CurrentSession.Meta.Id = SessionId) then
  begin
    Target := CurrentSession;
    OwnsTarget := False;
  end
  else
  begin
    Target := TSession.Create(SessionId);
    OwnsTarget := True;
  end;
  try
    if Length(Loop.FinalMessages) > 0 then
    begin
      SetLength(Target.Messages, Length(Loop.FinalMessages) + 1);
      for i := 0 to High(Loop.FinalMessages) do
        Target.Messages[i] := Loop.FinalMessages[i];
      Target.Messages[High(Target.Messages)] :=
        MakeMessage(mrAssistant, DisplayContent);
    end
    else
    begin
      SetLength(Target.Messages, Length(Target.Messages) + 1);
      Target.Messages[High(Target.Messages)] :=
        MakeMessage(mrAssistant, DisplayContent);
    end;
    { Working-state snapshot: refresh from this loop's final message
      history (edits / shell commands / errors) so the next turn can
      pick up structured context after compaction or a /quit-then-
      resume. Helper lives in PasClaw.Session.Store. }
    if Length(Loop.FinalMessages) > 0 then
      UpdateWorkingStateAfterTurn(Target.Meta, Loop.FinalMessages);

    { The record. The TUI writes the loop's result back as the session,
      so a compaction costs it the same history it costs every other
      surface; this keeps what the live file is about to stop holding. }
    LogSessionTurn(Target.Meta, Target.Messages);

    { Stats accumulation: bump Target.Meta.Stats here, before the
      Save below, so the on-disk JSON picks up the counters in the
      same write. Doing this in AccumulateLoopStats after Save (the
      pre-fix path) was a write-then-discard -- /v1/stats stayed at
      zero for TUI sessions. Codex P2 on PR #202. Using Target (the
      originating session looked up by SessionId), not FSession (the
      currently-selected session) also fixes the cross-session race:
      if the operator switched sessions while the loop was running,
      pre-fix stats landed on the new session; now they land on the
      session that actually ran the turn. }
    Cfg := LoadConfig;
    try
      if Cfg.StatsCollectionEnabled then
        AccumulateTurnStats(Target.Meta,
                            Loop.TotalUsage.InputTokens,
                            Loop.TotalUsage.OutputTokens,
                            Loop.TotalUsage.CacheReadTokens,
                            Loop.TotalUsage.CacheCreatedTokens,
                            Loop.ToolCallsDispatched,
                            Loop.TruncatedBytesSaved);
    finally
      Cfg.Free;
    end;
    Target.AutoTitle;
    Target.Touch;
    Target.Save;
  finally
    if OwnsTarget then Target.Free;
  end;
end;

procedure AppendErrorTo(const SessionId: string; const ErrText: string;
                       CurrentSession: TSession);
var
  Target: TSession;
  OwnsTarget: Boolean;
begin
  if (CurrentSession <> nil) and (CurrentSession.Meta.Id = SessionId) then
  begin
    Target := CurrentSession;
    OwnsTarget := False;
  end
  else
  begin
    Target := TSession.Create(SessionId);
    OwnsTarget := True;
  end;
  try
    SetLength(Target.Messages, Length(Target.Messages) + 1);
    Target.Messages[High(Target.Messages)] := MakeMessage(mrAssistant, ErrText);
    Target.Touch;
    Target.Save;
  finally
    if OwnsTarget then Target.Free;
  end;
end;

procedure TTUI.PollLoopWorker;
var
  Worker: TRunToolLoopThread;
  Loop: TToolLoopResult;
  TimeoutSec: Integer;
  Elapsed: Integer;
begin
  if FLoopThread = nil then Exit;
  Worker := TRunToolLoopThread(FLoopThread);

  TimeoutSec := ResolveRequestTimeoutSeconds;
  Elapsed := SecondsBetween(Now, FLoopStartedAt);
  if (Elapsed >= TimeoutSec)
     and (Worker.DoneEvent.WaitFor(0) <> wrSignaled) then
  begin
    LogWarn('tui tool-loop timeout after %ds', [TimeoutSec]);
    Worker.Terminate;
    Worker.FreeOnTerminate := True;
    AppendErrorTo(FLoopSessionId,
      Format('(request timed out after %ds)', [TimeoutSec]),
      FSession);
    FLoopThread := nil;
    FLoopSessionId := '';
    Flash(Format('timed out after %ds', [TimeoutSec]));
    RefreshSessions;
    { Same deferred-rewire finalisation as the success / failure
      paths below -- a timeout still ends the loop, so any pending
      session switch is now safe to apply. }
    if FPendingCheckpointRewire then
    begin
      FPendingCheckpointRewire := False;
      RewireCheckpoints;
    end;
    Exit;
  end;

  if Worker.DoneEvent.WaitFor(0) <> wrSignaled then Exit;
  Worker.WaitFor;

  if Worker.Ok then
  begin
    Loop := Worker.LoopResult;
    ApplyLoopResultTo(FLoopSessionId, Loop, FSession);
    AccumulateLoopStats(Loop);
    { Opt-in distilled memory: background-distil the latest exchange into
      the fact store. Best-effort, non-blocking; scoped to the session the
      turn ran under. }
    if MemoryDistillEnabled then
      ScheduleDistill(FProvider, ModelOr(BackgroundModelOn(RouteConfig, ProviderName), FModel), GetHome, FLoopSessionId,
        BuildRecentTranscript(Loop.FinalMessages, Loop.Content, DefaultRecentMsgs));
    if FLoopSessionId <> FSession.Meta.Id then
      Flash('result -> ' + FLoopSessionId);
    RefreshSessions;
  end
  else
  begin
    LogWarn('tui tool-loop failed: %s', [Worker.Err]);
    AppendErrorTo(FLoopSessionId, '(tool loop failed)', FSession);
    RefreshSessions;
  end;

  Worker.Free;
  FLoopThread := nil;
  FLoopSessionId := '';
  { a subagent this turn sent away may be done already }
  FBgFlashLock.Enter;
  try
    FBgCheckDue := True;
  finally
    FBgFlashLock.Leave;
  end;
  { Codex P2 on PR #221: the operator may have switched sessions
    while this loop was running. The rewire was deferred so the
    loop's fs_write hooks stayed scoped to FLoopSessionId; now that
    the loop has finished, rebind checkpoints to whatever session
    the operator is actually looking at. No-op when no switch
    happened. }
  if FPendingCheckpointRewire then
  begin
    FPendingCheckpointRewire := False;
    RewireCheckpoints;
  end;
end;

procedure TTUI.SubmitInput;
var
  Text: string;
  ModeArg: TPasClawMode;
  SkSpec: TSkillSpec;
  SkArgs, SkModel: string;
  SkExpanded: Boolean;
begin
  Text := Trim(FInputBuf);
  if Text = '' then Exit;
  SkExpanded := False;
  SkModel := '';

  { Slash-command shortcuts -- without these the model gets "/quit"
    as a literal user message because StartTurn doesn't filter. The
    new TUI exposes most of these as dedicated keys (Q for quit,
    N for new session) but users coming from `pasclaw agent` reach
    for the slashes by reflex. Common ones; others flash a hint. }
  if (Length(Text) > 0) and (Text[1] = '/') then
  begin
    if (Text = '/quit') or (Text = '/exit') or (Text = '/q') then
      FQuit := True
    else if Text = '/new' then
      StartNewSession
    else if Text = '/clear' then
    begin
      if FSession <> nil then
      begin
        SetLength(FSession.Messages, 0);
        PersistSession;
        Flash('history cleared');
      end;
    end
    else if Text = '/help' then
      Flash('keys: Tab swap | Ctrl-B mode toggle | Ctrl-G subagent to background | N new | D del | Q quit | /theme /model /stats /tasks /undo [N] /redo [N] /mode [plan|build|improve] /advisor [off|on|model]')
    else if Text = '/mode' then
      Flash('mode: ' + ModeShown(FMode) + '  (Tab in chat to cycle; /mode plan|build|improve|space)')
    (* Through ParseMode, not a list of literals.

       Matching exact strings here meant this surface knew a different
       set of names from every other one: /mode i, /mode optimise and
       /mode IMPROVE are accepted by the CLI, the gateway body and the
       help text this very file prints, and were "unknown command"
       here. One parser, so a name works everywhere or nowhere. *)
    else if Copy(Text, 1, 6) = '/mode ' then
    begin
      if ParseMode(Trim(Copy(Text, 7, MaxInt)), ModeArg) then
      begin
        FMode := ModeArg;
        case FMode of
          pmPlan:    Flash('mode -> plan (read-only; mutating tools refuse)');
          pmImprove: Flash('mode -> improve (benchmark, profile, one ' +
                           'change, re-measure)');
          pmSpace:   Flash('mode -> SPACE (search, plan, assert, code, ' +
                           'evaluate; mutating tools unlock after plan_write)');
        else         Flash('mode -> build (full tool access)');
        end;
      end
      else
        Flash('unknown mode -- use plan|build|improve');
    end
    else if (Text = '/tools') and (FRegistry <> nil) then
      Flash(Format('registered tools: %d', [FRegistry.Count]))
    { The registry asks the advisor settings on every lookup, so the tool
      appears or goes with the next request. }
    else if (Text = '/advisor') or (Copy(Text, 1, 9) = '/advisor ') then
      Flash(AdvisorCommand(Copy(Text, 10, MaxInt)))
    else if Text = '/theme' then
      OpenThemeMenu
    else if Text = '/model' then
      OpenModelMenu
    else if Text = '/stats' then
      OpenStatsOverlay
    else if Text = '/tasks' then
      Flash(BackgroundJobsSummary)
    else if (Text = '/undo') or (Copy(Text, 1, 6) = '/undo ') then
      HandleUndoCommand(Copy(Text, 7, MaxInt))
    else if (Text = '/init') or (Copy(Text, 1, 6) = '/init ') then
      HandleInitCommand(Copy(Text, 7, MaxInt))
    else if (Text = '/redo') or (Copy(Text, 1, 6) = '/redo ') then
      HandleRedoCommand(Copy(Text, 7, MaxInt))
    { Not a built-in: an installed prompt skill? Expand it into this
      turn's message and fall through to the normal send path below.
      model: is honoured for the turn; agent: / subagent: become a hint
      in the message on this surface. }
    else if ResolveSlashSkill(Text, Skills, SkSpec, SkArgs) then
    begin
      SkModel := SkSpec.Model;
      Text := ExpandSlashSkill(SkSpec, SkArgs);
      if SkSpec.Agent <> '' then
        Text := 'Use the spawn tool with agent "' + SkSpec.Agent + '" for this task:' + sLineBreak + sLineBreak + Text
      else if SkSpec.Subagent then
        Text := 'Delegate this task to a background subagent if one is available, else do it yourself:' +
                sLineBreak + sLineBreak + Text;
      Flash('skill /' + SkSpec.Name);
      SkExpanded := True;
    end
    else
      Flash('unknown: ' + Text);
    if not SkExpanded then
    begin
      FInputBuf := '';
      Exit;
    end;
  end;

  { When a loop is already running, queue the input as steering so
    the running loop can pick it up at the top of its next iteration
    (PR #120 mechanism). Route to FLoopSessionId -- the originating
    session -- not FSession.Meta.Id, in case the user swapped panes
    while the loop was in flight. Same Codex P1 fix as PollLoopWorker. }
  (* A skill's model: belongs to a turn that STARTS here. Steering joins
     the turn already running, on that turn's model, so it is dropped
     (and said so) -- held in a field instead, it used to wait there and
     put the NEXT, unrelated turn on the skill's model. (Codex P2 on
     #614.) *)
  if FLoopThread <> nil then
  begin
    if not PushSteering(FLoopSessionId, Text) then
      Flash('steer push failed')
    else if SkModel <> '' then
      Flash('steering queued (the running turn keeps its model, not ' + SkModel + ')')
    else
      Flash('steering queued');
    FInputBuf := '';
    Exit;
  end;

  StartTurn(Text, SkModel);
  FInputBuf := '';
end;

procedure TTUI.HandleSessionKey(Key: Integer);
begin
  { Delete-confirm mode short-circuits -- Y deletes, anything else
    (including N from the [Y]es/[N]o footer hint) just dismisses
    the prompt. Without this gate, N would dismiss AND start a new
    session, which contradicts the advertised "N cancel" footer.
    Codex P2 on PR #122. }
  if FConfirmDelete then
  begin
    case Key of
      Ord('y'), Ord('Y'):
        DeleteSelectedSession;
    else
      FConfirmDelete := False;
    end;
    Exit;
  end;

  case Key of
    Ord('q'), Ord('Q'):
      { Q only quits from the session pane -- chat-pane input must
        be able to contain the letter (Codex P1 on PR #122). }
      FQuit := True;
    KEY_UP:
      if FSelSessIdx > 0 then Dec(FSelSessIdx);
    KEY_DOWN:
      if FSelSessIdx < High(FSessions) then Inc(FSelSessIdx);
    KEY_ENTER:
      if (FSelSessIdx >= 0) and (FSelSessIdx <= High(FSessions)) then
        SelectSession(FSessions[FSelSessIdx].Id);
    Ord('n'), Ord('N'):
      StartNewSession;
    Ord('r'), Ord('R'):
      begin
        RefreshSessions;
        Flash('refreshed');
      end;
    Ord('d'), Ord('D'):
      begin
        FConfirmDelete := True;
        Flash('delete? y/n');
      end;
  end;
end;

procedure TTUI.HandleChatKey(Key: Integer);
{$IFNDEF MSWINDOWS}
var
  CP, L: Integer;
{$ENDIF}

  { Append one Unicode scalar to the UTF-16 buffer. Supplementary
    characters (emoji) become a surrogate pair -- the buffer is a
    UnicodeString, so that IS the correct in-memory form. }
  procedure AppendCodePoint(ACP: Integer);
  begin
    if ACP < 32 then Exit;
    if ACP > $FFFF then
      FInputBuf := FInputBuf + Char($D800 + ((ACP - $10000) shr 10)) +
                               Char($DC00 + ((ACP - $10000) and $3FF))
    else
      FInputBuf := FInputBuf + Char(ACP);
  end;

  { Backspace removes one CHARACTER: a surrogate pair goes together, or a
    lone high surrogate would be left behind and corrupt the JSON the
    session writes. }
  procedure DeleteLastCodePoint;
  var
    N: Integer;
  begin
    N := Length(FInputBuf);
    if N = 0 then Exit;
    if (N >= 2) and (Ord(FInputBuf[N]) >= $DC00) and (Ord(FInputBuf[N]) <= $DFFF)
       and (Ord(FInputBuf[N - 1]) >= $D800) and (Ord(FInputBuf[N - 1]) <= $DBFF) then
      SetLength(FInputBuf, N - 2)
    else
      SetLength(FInputBuf, N - 1);
  end;

begin
  { Q with an empty input buffer quits -- discoverability path so
    users coming from the session pane don't have to learn that
    Escape is the universal quit. With any input typed, Q falls
    through to the default-char branch so words like "question"
    work. Codex P1 on PR #122. }
  if ((Key = Ord('q')) or (Key = Ord('Q'))) and (FInputBuf = '') then
  begin
    FQuit := True;
    Exit;
  end;

  case Key of
    KEY_ENTER:
      SubmitInput;
    KEY_UP:
      { Arrow keys aren't useful in a single-line input buffer, so
        repurpose them as chat-scrollback paging. PgUp/PgDn aren't
        wired because DMVCFramework returns 33/34 for them on
        Windows, colliding with the printable '!' and '"' input
        bytes returned on Linux -- no portable disambiguation. }
      Inc(FChatScroll, 5);
    KEY_DOWN:
      begin
        Dec(FChatScroll, 5);
        if FChatScroll < 0 then FChatScroll := 0;
      end;
    8, 127:   { Backspace -- code differs by terminal; accept both }
      DeleteLastCodePoint;
  else
    (* Printable input. This branch used to accept only 32..255 and
       append Chr(Key), which lost every non-Latin character two
       different ways: on Windows an IME character came through as
       its AsciiChar -- the low byte of the UTF-16 unit, or #0 and
       therefore a "special key" -- so Chinese either turned into
       ASCII punctuation or vanished; on POSIX GetKey yields one raw
       byte per call, so each byte of a 3-byte 你 became its own
       Latin-1 WideChar and the buffer held mojibake, which then went
       into the session file as-is. Bug report: CJK disappearing from
       the input line and not showing in the session log. *)
    if IsSpecialKey(Key) then Exit;   { arrows etc. this pane does not use }
    {$IFDEF MSWINDOWS}
    { GetKey now returns the KEY_EVENT's UnicodeChar (see the vendored
      console's PasClaw patch note): one UTF-16 unit per event, and a
      supplementary character as two events -- high then low surrogate
      -- which appending in order reconstitutes. }
    if (Key >= 32) and (Key <= $FFFF) then
      FInputBuf := FInputBuf + Char(Key);
    {$ELSE}
    { POSIX: one raw byte per GetKey. Reassemble UTF-8 across calls; the
      terminal delivers a character's bytes back to back, so the
      partial state only ever spans a few iterations of the key loop. }
    if FUtf8Need > 0 then
    begin
      if (Key and $C0) = $80 then
      begin
        FUtf8Pending := FUtf8Pending + Char(Key and $FF);
        Dec(FUtf8Need);
        if FUtf8Need = 0 then
        begin
          if Utf8DecodeCodePoint(FUtf8Pending, CP) then AppendCodePoint(CP);
          FUtf8Pending := '';
        end;
        Exit;
      end;
      { The sequence was cut short by a non-continuation byte: drop the
        partial character and let this byte start afresh below. }
      FUtf8Pending := '';
      FUtf8Need := 0;
    end;
    L := Utf8SeqLen(Key and $FF);
    if L = 1 then
    begin
      if Key >= 32 then FInputBuf := FInputBuf + Char(Key);
    end
    else if L > 1 then
    begin
      FUtf8Pending := Char(Key and $FF);
      FUtf8Need := L - 1;
    end;
    { L = 0: a stray continuation byte or an invalid lead -- dropped. }
    {$ENDIF}
  end;
end;

procedure TTUI.HandleMenuKey(Key: Integer);
begin
  case Key of
    KEY_UP:
      if FMenuSelIdx > 0 then
      begin
        Dec(FMenuSelIdx);
        { Live preview -- apply the highlighted theme as the user
          arrows through. Esc reverts to FMenuOrigTheme; Enter
          commits whatever's currently applied. }
        ApplyTheme(THEME_NAMES[FMenuSelIdx], True);
      end;
    KEY_DOWN:
      if FMenuSelIdx < High(THEME_NAMES) then
      begin
        Inc(FMenuSelIdx);
        ApplyTheme(THEME_NAMES[FMenuSelIdx], True);
      end;
    KEY_ENTER:
      begin
        FCurrentTheme := THEME_NAMES[FMenuSelIdx];
        FMenuOpen := False;
        Flash('theme: ' + FCurrentTheme);
      end;
    KEY_ESCAPE:
      begin
        ApplyTheme(FMenuOrigTheme, False);
        FCurrentTheme := FMenuOrigTheme;
        FMenuOpen := False;
      end;
  end;
end;

procedure TTUI.HandleModelMenuKey(Key: Integer);
{ Same shape as the theme menu but no "live preview" -- switching the
  model in-flight on each arrow press would re-bake the running
  session's provider state, which is the wrong moment for that. Apply
  on Enter only; Esc cancels and leaves FModel unchanged.

  Down-key bound is the FULL roster length, not the visible window --
  DrawModelMenu windows the printed rows around FModelMenuSelIdx, so
  the user can scroll into models past the first page. (Codex P2 on
  this PR. The earlier "visible cap" mirrored the onboard picker's PR
  #172 fix, but that picker is line-based and never scrolls; this one
  re-paints every frame and does.) }
begin
  case Key of
    KEY_UP:
      if FModelMenuSelIdx > 0 then
        Dec(FModelMenuSelIdx);
    KEY_DOWN:
      if FModelMenuSelIdx < Length(FModelMenuModels) - 1 then
        Inc(FModelMenuSelIdx);
    KEY_ENTER:
      begin
        if (FModelMenuSelIdx >= 0) and
           (FModelMenuSelIdx < Length(FModelMenuModels)) then
        begin
          ApplyModelSelection(FModelMenuModels[FModelMenuSelIdx].Id);
          Flash('model: ' + FModel);
        end;
        FModelMenuOpen := False;
      end;
    KEY_ESCAPE:
      begin
        { ApplyModelSelection wasn't called on the navigation path, so
          there's nothing to revert -- just close the overlay. }
        FModelMenuOpen := False;
      end;
  end;
end;

procedure TTUI.HandleKey(Key: Integer);
const
  KEY_TAB = 9;
var
  AskLine: string;
begin
  { Menu intercepts first -- Esc cancels the menu (reverts theme)
    instead of quitting the TUI, Up/Down navigates with live
    preview, Enter commits the selection. Model menu intercept piggybacks
    on the same gate; only one overlay can be open per the mutual-exclusion
    contract enforced in OpenThemeMenu / OpenModelMenu. }
  { A permissions ask outranks every other key: the loop thread is
    waiting on this answer. y/a = allow once, s = this session, anything
    else = deny. }
  if AskPending(AskLine) then
  begin
    case Key of
      Ord('y'), Ord('Y'), Ord('a'), Ord('A'): AnswerAsk(aaAllowOnce);
      Ord('s'), Ord('S'):                     AnswerAsk(aaAllowSession);
    else
      AnswerAsk(aaDeny);
    end;
    Exit;
  end;
  if FStatsOpen then
  begin
    { Any key dismisses the read-only stats overlay. No selection
      to commit; no preview to revert. }
    FStatsOpen := False;
    Exit;
  end;
  if FModelMenuOpen then
  begin
    HandleModelMenuKey(Key);
    Exit;
  end;
  if FMenuOpen then
  begin
    HandleMenuKey(Key);
    Exit;
  end;
  { Escape is the only global quit -- Q/q reach the focused pane so
    the chat input can include the letter (typing "question" used
    to immediately quit the TUI). Codex P1 on PR #122. }
  if Key = KEY_ESCAPE then
  begin
    FQuit := True;
    Exit;
  end;
  if Key = KEY_TAB then
  begin
    { Tab swaps focus between the session list and the chat pane --
      historical behaviour, restored after the PR-#290 follow-up:
      Tab was briefly repurposed as a mode cycler, which left
      chat-focused operators with no key path back to sessions
      (Codex P2 + operator feedback). Mode cycling lives on Ctrl-B
      below instead. }
    if FFocus = foSessions then FFocus := foChat else FFocus := foSessions;
    FConfirmDelete := False;
    Exit;
  end;
  (* Ctrl+B = "Build/plan toggle". Cycles Plan <-> Build regardless of
     which pane is focused; the mode is process-state, not pane-state.
     Ctrl+B (raw byte 2) sits below HandleChatKey's printable-ASCII
     accumulator on every platform, so it never lands in the chat
     input buffer. *)
  if Key = 2 then
  begin
    FMode := CycleMode(FMode);
    Flash('mode -> ' + ModeShown(FMode));
    Exit;
  end;
  (* Ctrl+G = send the subagent the running turn waits on to the
     background: the turn carries on, and when the subagent is done its
     result comes back to this chat. Ctrl+B, Claude Code's key for it, is
     the mode toggle here. Raw byte 7, below the chat input's printable
     range like Ctrl+B. *)
  if Key = 7 then
  begin
    if (FLoopThread <> nil) and SpawnWaiting then
      Flash(SendSubagentAway(FLoopSessionId))
    else
      Flash('nothing to send to the background right now');
    Exit;
  end;
  case FFocus of
    foSessions: HandleSessionKey(Key);
    foChat:     HandleChatKey(Key);
  end;
end;

procedure TTUI.DrawHeaderBar(W: Integer);
var
  Title, ModeTag, TimeStr, Line: string;
  TailLen: Integer;
begin
  TimeStr := FormatDateTime('hh:nn:ss', Now);
  (* PR #290: mode badge in the right-aligned tail next to the clock.
     Always rendered (including "build") so the operator can tell at
     a glance which mode they are in -- otherwise Plan mode is
     invisible until a tool refusal surfaces. *)
  ModeTag := '[' + ModeShown(FMode) + ']';
  Title   := ' PasClaw  ' + StatusLine(FProvider, FModel, FRegistry);
  Line    := Title;
  TailLen := Length(TimeStr) + 1 + Length(ModeTag) + 1;
  if Length(Line) > W - TailLen - 1 then
    Line := Copy(Line, 1, W - TailLen - 1);
  while Length(Line) < W - TailLen do
    Line := Line + ' ';
  Line := Line + ModeTag + ' ' + TimeStr + ' ';
  if Length(Line) > W then Line := Copy(Line, 1, W);
  GotoXY(0, 0);
  WriteAnsiText(ConsoleTheme.HighlightText, Line);
end;

procedure TTUI.DrawFooterBar(Y, W: Integer);
var
  Hint, Status, AskLine: string;
begin
  if AskPending(AskLine) then
    Hint := ' permission? [Y] allow once  [S] this session  [N] deny -- ' + AskLine
  else if FConfirmDelete then
    Hint := ' [Y]es delete  [N]o cancel  '
  else if (FLoopThread <> nil) and SpawnWaiting then
    Hint := ' a subagent is working -- [Ctrl-G] send it to the background, the chat carries on '
  else if FFocus = foSessions then
    Hint := ' [Tab] chat  [Up/Dn] nav  [Enter] open  [N]ew  [D]elete  [R]efresh  [Q]uit '
  else
    Hint := ' [Tab] sessions  [Enter] send  [Up/Dn] scroll  [Q]uit ';

  if Length(Hint) > W then Hint := Copy(Hint, 1, W);
  while Length(Hint) < W do Hint := Hint + ' ';
  GotoXY(0, Y);
  WriteAnsiText(ConsoleTheme.HighlightText, Hint);

  if (FStatusFlash <> '') and (CompareDateTime(Now, FStatusFlashUntil) <= 0) then
    Status := ' ' + FStatusFlash
  else
    Status := '';
  while Length(Status) < W do Status := Status + ' ';
  if Length(Status) > W then Status := Copy(Status, 1, W);
  GotoXY(0, Y + 1);
  WriteAnsiText(ConsoleTheme.Symbols, Status);
end;

procedure TTUI.DrawSessionPane(X, Y, W, H: Integer);
var
  i, Row, MaxRows: Integer;
  Header, Line, IdShort, Title: string;
  Sess: TSessionMeta;
  IsSelected: Boolean;
  Marker: string;
begin
  { Header row. }
  Header := ' Sessions';
  while Length(Header) < W do Header := Header + ' ';
  if Length(Header) > W then Header := Copy(Header, 1, W);
  GotoXY(X, Y);
  WriteAnsiText(ConsoleTheme.HighlightText, Header);

  { Reserve the last row for the count. Body rows = H - 2. }
  MaxRows := H - 2;
  if MaxRows < 1 then MaxRows := 1;

  { Auto-scroll so the selected item is visible. }
  if FSelSessIdx < FSessScroll then
    FSessScroll := FSelSessIdx
  else if FSelSessIdx >= FSessScroll + MaxRows then
    FSessScroll := FSelSessIdx - MaxRows + 1;
  if FSessScroll < 0 then FSessScroll := 0;

  for Row := 0 to MaxRows - 1 do
  begin
    i := FSessScroll + Row;
    GotoXY(X, Y + 1 + Row);
    if (i < 0) or (i > High(FSessions)) then
    begin
      WriteAnsiText(ConsoleTheme.Text, StringOfChar(' ', W));
      Continue;
    end;
    Sess := FSessions[i];
    IsSelected := (i = FSelSessIdx);

    { Compact id -- yyyymmddTHHMMSS is 14 chars; show the date portion
      mm-dd plus the random tail. }
    IdShort := Copy(Sess.Id, 5, 4);
    if Length(IdShort) = 4 then
      IdShort := Copy(IdShort, 1, 2) + '-' + Copy(IdShort, 3, 2)
    else
      IdShort := Copy(Sess.Id, 1, 5);

    Title := Sess.Title;
    if Title = '' then Title := '(untitled)';

    if IsSelected and (FFocus = foSessions) then
      Marker := '>'
    else if IsSelected then
      Marker := '*'
    else
      Marker := ' ';

    Line := Format(' %s %s %s', [Marker, IdShort, Title]);
    if Length(Line) > W then Line := Copy(Line, 1, W);
    while Length(Line) < W do Line := Line + ' ';
    if IsSelected then
      WriteAnsiText(ConsoleTheme.Highlight, Line)
    else
      WriteAnsiText(ConsoleTheme.Text, Line);
  end;

  { Footer of session pane: count + provider hint. }
  Line := Format(' %d sessions', [Length(FSessions)]);
  if Length(Line) > W then Line := Copy(Line, 1, W);
  while Length(Line) < W do Line := Line + ' ';
  GotoXY(X, Y + H - 1);
  WriteAnsiText(ConsoleTheme.Symbols, Line);
end;

procedure RenderMsgLines(const Msg: TMessage; W: Integer;
                         RenderMd: Boolean;
                         var Acc: TArray<string>);
{ Build the chat-pane representation of a single message. Lines are
  pushed into Acc; the caller windows that into the visible pane.
  When RenderMd is True AND the message is from the assistant, the
  body flows through PasClaw.Markdown.Render.RenderMarkdown first
  -- same pipeline the agent CLI uses on its terminal output, just
  routed into the positioned TUI's chat pane. User/system/tool
  messages stay verbatim: their content is either typed by the
  operator (markdown would surprise them) or a structured payload
  (rendering would mangle JSON / hashline / shell output). }
var
  Header, Body, Line: string;
  Lines: TArray<string>;
  i: Integer;
  WrapPart, WrapRest, NextRest: string;
begin
  case Msg.Role of
    mrUser:      Header := 'user';
    mrAssistant: Header := 'assistant';
    mrSystem:    Header := 'system';
    mrTool:      Header := 'tool';
  else
    Header := 'msg';
  end;
  if (Msg.Role = mrTool) and (Length(Msg.Name) > 0) then
    Header := Header + ' ' + Msg.Name;

  SetLength(Acc, Length(Acc) + 1);
  Acc[High(Acc)] := '__HDR__' + Header;

  Body := Msg.Content;
  if RenderMd and (Msg.Role = mrAssistant) and (Trim(Body) <> '') then
    Body := RenderMarkdown(Body);
  { Tabs cause the chat pane to overflow: VisibleLength counts a
    tab as one column, but the terminal expands it to the next
    8-column tab stop (1-7 extra columns depending on position).
    Long markdown code blocks routinely include tab-indented
    content from the model. Expanding to 4 spaces ahead of the
    wrap pass keeps the visible-width math honest at the cost of
    a slightly wider code block; for content that's already
    space-indented this is a no-op. User-reported "1-2 chars
    bleed onto the next line" on PR #184. }
  Body := StringReplace(Body, #9, '    ', [rfReplaceAll]);
  if Trim(Body) = '' then
  begin
    if Length(Msg.ToolCalls) > 0 then
    begin
      for i := 0 to High(Msg.ToolCalls) do
      begin
        SetLength(Acc, Length(Acc) + 1);
        Acc[High(Acc)] := '  -> ' + Msg.ToolCalls[i].Func.Name + '(' +
                          Copy(Msg.ToolCalls[i].Func.Arguments, 1, W - 12) + ')';
      end;
    end;
  end
  else
  begin
    Lines := Body.Split([sLineBreak, #10, #13], TStringSplitOptions.None);
    for Line in Lines do
    begin
      { Width check uses VisibleLength so ANSI escape sequences
        from RenderMarkdown don't inflate the byte count past the
        wrap threshold. When wrap IS needed, TruncateVisible
        carves the prefix without splitting a CSI sequence, then
        feeds the remainder back through itself. Codex P2 on
        PR #182. }
      if VisibleLength(Line) <= W - 2 then
      begin
        SetLength(Acc, Length(Acc) + 1);
        Acc[High(Acc)] := '  ' + Line;
      end
      else
      begin
        WrapRest := Line;
        while WrapRest <> '' do
        begin
          { Use a separate NextRest temporary -- aliasing the same
            string for both `const S` and `out Remainder` would let
            TruncateVisible zero S out via Remainder := '' before
            it read a single byte. }
          WrapPart := TruncateVisible(WrapRest, W - 2, NextRest);
          SetLength(Acc, Length(Acc) + 1);
          Acc[High(Acc)] := '  ' + WrapPart;
          WrapRest := NextRest;
        end;
      end;
    end;
  end;
  { Blank separator between messages. }
  SetLength(Acc, Length(Acc) + 1);
  Acc[High(Acc)] := '';
end;

procedure TTUI.DrawChatPane(X, Y, W, H: Integer);
const
  INPUT_ROWS = 2;   { divider + input }
var
  ChatTop, ChatH, ChatBottom: Integer;
  Lines: TArray<string>;
  i, Row, Pending: Integer;
  Line, RoleColor, InputLine, DividerLine, Discard: string;
  ShownFrom: Integer;
begin
  ChatTop := Y;
  ChatH := H - INPUT_ROWS;
  if ChatH < 1 then ChatH := 1;
  ChatBottom := ChatTop + ChatH - 1;

  { Render every message to a string list, then window into it. }
  SetLength(Lines, 0);
  if FSession <> nil then
    for i := 0 to High(FSession.Messages) do
      RenderMsgLines(FSession.Messages[i], W,
                     Self.RenderMarkdownEnabled, Lines);

  { While a turn is in flight, append live tool activity beneath the
    transcript. The worker appends to FToolActivity as tools fire; here we
    read it (UI thread) under the same lock. Once the turn completes
    FLoopThread goes nil and the finished transcript -- which now carries the
    tool messages -- renders instead, so there's no double display. }
  if FLoopThread <> nil then
  begin
    TCriticalSection(FToolActivityLock).Acquire;
    try
      for i := 0 to High(FToolActivity) do
      begin
        SetLength(Lines, Length(Lines) + 1);
        Lines[High(Lines)] := FToolActivity[i];
      end;
    finally
      TCriticalSection(FToolActivityLock).Release;
    end;
  end;

  { Clip scroll to valid range. }
  if FChatScroll < 0 then FChatScroll := 0;
  if FChatScroll > Length(Lines) - ChatH then
    FChatScroll := Length(Lines) - ChatH;
  if FChatScroll < 0 then FChatScroll := 0;

  if Length(Lines) > ChatH then
    ShownFrom := Length(Lines) - ChatH - FChatScroll
  else
    ShownFrom := 0;
  if ShownFrom < 0 then ShownFrom := 0;

  for Row := 0 to ChatH - 1 do
  begin
    i := ShownFrom + Row;
    GotoXY(X, ChatTop + Row);
    if (i < 0) or (i >= Length(Lines)) then
    begin
      WriteAnsiText(ConsoleTheme.Text, StringOfChar(' ', W));
      Continue;
    end;
    Line := Lines[i];
    if Pos('__HDR__', Line) = 1 then
    begin
      Line := Copy(Line, Length('__HDR__') + 1, MaxInt);
      if      Line = 'user'      then RoleColor := FORE_CYAN + STYLE_BRIGHT
      else if AnsiStartsStr('assistant', Line) then RoleColor := FORE_MAGENTA + STYLE_BRIGHT
      else if AnsiStartsStr('tool', Line)      then RoleColor := FORE_YELLOW
      else                                          RoleColor := FORE_GRAY;
      Line := ' ' + Line;
    end
    else
      RoleColor := ConsoleTheme.Text;
    { VisibleLength-aware truncation + pad so ANSI escape sequences
      from RenderMarkdown don't make the line under-pad (leaving
      stale chars on the right edge) or get sliced mid-CSI. The
      Discard local just captures TruncateVisible's mandatory
      Remainder out-param -- the pane row is single-line, anything
      past column W gets dropped. Codex P2 on PR #182. }
    if VisibleLength(Line) > W then
      Line := TruncateVisible(Line, W, Discard);
    Line := PadVisibleRight(Line, W);
    WriteAnsiText(RoleColor, Line);
  end;

  { Divider with steering counter + spinner + token meter. }
  if FSession <> nil then
    Pending := PendingSteeringCount(FSession.Meta.Id)
  else
    Pending := 0;
  DividerLine := Format(' steering: %d   %s ', [Pending, CurrentSpinnerChar]);
  while Length(DividerLine) < W do DividerLine := DividerLine + '-';
  if Length(DividerLine) > W then DividerLine := Copy(DividerLine, 1, W);
  GotoXY(X, ChatBottom + 1);
  WriteAnsiText(ConsoleTheme.Symbols, DividerLine);

  { Input line. Append a soft cursor when chat pane is focused. }
  if FFocus = foChat then
    InputLine := ' > ' + FInputBuf + '_'
  else
    InputLine := ' > ' + FInputBuf;
  { Measure in terminal cells, not Length(): a CJK character is one
    Char and two cells, so the Length-based version both overflowed
    the row (wrapping onto the next line and corrupting the frame)
    and under-padded it. Keep the TAIL -- the cursor end is what the
    operator is looking at -- and never cut a character in half. }
  if VisibleLength(InputLine) > W then
    InputLine := TruncateVisibleTail(InputLine, W);
  InputLine := PadVisibleRight(InputLine, W);
  GotoXY(X, ChatBottom + 2);
  WriteAnsiText(ConsoleTheme.Text, InputLine);
end;

procedure TTUI.DrawFrame;
var
  Size: TMVCConsoleSize;
  W, H, SessW, ChatX, ChatW, PaneH, ry: Integer;
  NarrowMsg: string;
begin
  Size := GetConsoleSize;
  W := Integer(Size.Columns);
  H := Integer(Size.Rows);

  { Detect resize → full ClrScr to drop any leftover characters. }
  if (W <> FLastResizeW) or (H <> FLastResizeH) then
  begin
    ClrScr;
    FLastResizeW := W;
    FLastResizeH := H;
  end;

  if (W < 60) or (H < 12) then
  begin
    GotoXY(0, 0);
    NarrowMsg := Format('(terminal too small: %dx%d; need 60x12+)', [W, H]);
    WriteAnsiText(ConsoleTheme.Symbols, NarrowMsg);
    Exit;
  end;

  SessW := 32;
  if W div 3 < SessW then SessW := W div 3;
  if SessW < 24 then SessW := 24;
  ChatX := SessW + 1;
  ChatW := W - ChatX;
  PaneH := H - 3;   { header row + 2 footer rows }
  if PaneH < 4 then PaneH := 4;

  { Static modal overlays: skip repainting the panes underneath.
    DrawFrame runs every ~50ms; pre-fix each tick painted the
    session/chat panes first and the opaque overlay box second, so
    every cell under the box alternated pane-content -> box-content
    within the frame -- visible as constant flicker over the left
    session list (operator report). While the stats or model
    overlay is up the panes are static anyway; freeze them at their
    last pre-overlay frame and repaint only the overlay (whose
    cells rewrite with identical glyphs -- no flicker). Panes
    resume normal painting on dismiss since these flags gate
    nothing else.

    The THEME menu is deliberately NOT in this gate: its live
    preview depends on the panes re-rendering in the candidate
    theme each frame (ApplyTheme + ClrScr + full repaint).

    Trade-off: a tool loop finishing while an overlay is up won't
    update the chat pane until dismissal. Modal semantics; the
    result is applied to the session regardless, only the paint is
    deferred. }
  if FStatsOpen or FModelMenuOpen then
  begin
    DrawHeaderBar(W);
    DrawFooterBar(H - 2, W);
    if FModelMenuOpen then DrawModelMenu;
    if FStatsOpen     then DrawStatsOverlay;
    Exit;
  end;

  DrawHeaderBar(W);
  DrawSessionPane(0, 1, SessW, PaneH);

  { Vertical divider between panes. }
  for ry := 1 to PaneH do
  begin
    GotoXY(SessW, ry);
    WriteAnsiText(ConsoleTheme.Symbols, '|');
  end;

  DrawChatPane(ChatX, 1, ChatW, PaneH);
  DrawFooterBar(H - 2, W);

  { Modal overlay drawn last so it sits on top of both panes. Only one
    can be open at a time (the Open* methods enforce mutual exclusion). }
  if FMenuOpen      then DrawThemeMenu;
  if FModelMenuOpen then DrawModelMenu;
  if FStatsOpen     then DrawStatsOverlay;
end;

procedure TTUI.DrawThemeMenu;
const
  BoxW = 32;
var
  Size: TMVCConsoleSize;
  W, H, BoxX, BoxY, i, Row, BoxH: Integer;
  Label_, Top, Bottom, Side, EmptyLine: string;
begin
  Size := GetConsoleSize;
  W := Integer(Size.Columns);
  H := Integer(Size.Rows);
  BoxH := Length(THEME_NAMES) + 4;   { title + sep + rows + footer }
  BoxX := (W - BoxW) div 2;
  BoxY := (H - BoxH) div 2;
  if BoxX < 0 then BoxX := 0;
  if BoxY < 0 then BoxY := 0;

  Top    := '+' + StringOfChar('-', BoxW - 2) + '+';
  Bottom := Top;
  Side   := '|';
  EmptyLine := '|' + StringOfChar(' ', BoxW - 2) + '|';

  GotoXY(BoxX, BoxY);
  WriteAnsiText(ConsoleTheme.HighlightText, Top);

  { Title row. }
  GotoXY(BoxX, BoxY + 1);
  Label_ := ' theme -- Up/Dn  Enter to apply  Esc to cancel ';
  if Length(Label_) > BoxW - 2 then Label_ := Copy(Label_, 1, BoxW - 2);
  while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
  WriteAnsiText(ConsoleTheme.HighlightText, Side + Label_ + Side);

  { Separator row. }
  GotoXY(BoxX, BoxY + 2);
  WriteAnsiText(ConsoleTheme.HighlightText,
                Side + StringOfChar('-', BoxW - 2) + Side);

  for i := 0 to High(THEME_NAMES) do
  begin
    Row := BoxY + 3 + i;
    if Row >= H - 1 then Break;
    GotoXY(BoxX, Row);
    Label_ := '   ' + THEME_NAMES[i];
    while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
    if i = FMenuSelIdx then
      WriteAnsiText(ConsoleTheme.Highlight, Side + Label_ + Side)
    else
      WriteAnsiText(ConsoleTheme.Text, Side + Label_ + Side);
  end;

  GotoXY(BoxX, BoxY + BoxH - 1);
  WriteAnsiText(ConsoleTheme.HighlightText, Bottom);
end;

procedure TTUI.DrawModelMenu;
{ Model picker overlay. Vertical list of cached model IDs centred on
  screen; subtitle line shows cache freshness so the operator knows
  whether to drop out and run `pasclaw model refresh`. The list is
  windowed when it's longer than the visible box -- Up/Dn step by one,
  so a simple "scroll when the cursor falls off the edge" suffices.
  HandleModelMenuKey's down-bound is the full roster length (not the
  visible window count) so the user can scroll into rows past the
  first page. }
const
  BoxW       = 64;
  MaxBoxRows = 20;
var
  Size: TMVCConsoleSize;
  W, H, BoxX, BoxY, BoxH, AvailRows, VisibleCount, Start, i, Row: Integer;
  Label_, Top, Bottom, Side, IdText, DispText, RowText: string;
begin
  Size := GetConsoleSize;
  W := Integer(Size.Columns);
  H := Integer(Size.Rows);

  { Frame is 5 rows (top border, title, subtitle, separator, bottom
    border) + VisibleCount data rows. Cap so BoxH fits in H. }
  AvailRows := H - 5 - 2;
  if AvailRows < 1 then AvailRows := 1;
  if AvailRows > MaxBoxRows then AvailRows := MaxBoxRows;
  VisibleCount := Length(FModelMenuModels);
  if VisibleCount > AvailRows then VisibleCount := AvailRows;
  { Window the list so the selected row stays in view. }
  Start := 0;
  if FModelMenuSelIdx >= VisibleCount then
    Start := FModelMenuSelIdx - VisibleCount + 1;
  if Start + VisibleCount > Length(FModelMenuModels) then
    Start := Length(FModelMenuModels) - VisibleCount;
  if Start < 0 then Start := 0;

  BoxH := VisibleCount + 5;
  BoxX := (W - BoxW) div 2;
  BoxY := (H - BoxH) div 2;
  if BoxX < 0 then BoxX := 0;
  if BoxY < 0 then BoxY := 0;

  Top    := '+' + StringOfChar('-', BoxW - 2) + '+';
  Bottom := Top;
  Side   := '|';

  GotoXY(BoxX, BoxY);
  WriteAnsiText(ConsoleTheme.HighlightText, Top);

  GotoXY(BoxX, BoxY + 1);
  Label_ := ' model -- Up/Dn  Enter to apply  Esc to cancel ';
  if Length(Label_) > BoxW - 2 then Label_ := Copy(Label_, 1, BoxW - 2);
  while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
  WriteAnsiText(ConsoleTheme.HighlightText, Side + Label_ + Side);

  GotoXY(BoxX, BoxY + 2);
  Label_ := ' ' + FModelMenuSource;
  if Length(Label_) > BoxW - 2 then Label_ := Copy(Label_, 1, BoxW - 2);
  while Length(Label_) < BoxW - 2 do Label_ := Label_ + ' ';
  WriteAnsiText(ConsoleTheme.HighlightText, Side + Label_ + Side);

  GotoXY(BoxX, BoxY + 3);
  WriteAnsiText(ConsoleTheme.HighlightText,
                Side + StringOfChar('-', BoxW - 2) + Side);

  for i := 0 to VisibleCount - 1 do
  begin
    Row := BoxY + 4 + i;
    if Row >= H - 1 then Break;
    GotoXY(BoxX, Row);

    IdText   := FModelMenuModels[Start + i].Id;
    DispText := FModelMenuModels[Start + i].Display;
    if (DispText = '') or SameText(DispText, IdText) then
      RowText := '   ' + IdText
    else
      RowText := '   ' + IdText + '   (' + DispText + ')';
    if Length(RowText) > BoxW - 2 then
      RowText := Copy(RowText, 1, BoxW - 2);
    while Length(RowText) < BoxW - 2 do RowText := RowText + ' ';

    if (Start + i) = FModelMenuSelIdx then
      WriteAnsiText(ConsoleTheme.Highlight, Side + RowText + Side)
    else
      WriteAnsiText(ConsoleTheme.Text, Side + RowText + Side);
  end;

  GotoXY(BoxX, BoxY + BoxH - 1);
  WriteAnsiText(ConsoleTheme.HighlightText, Bottom);
end;

procedure TTUI.Run;
var
  Key: Integer;
  CarryText: string;
begin
  EnableUTF8Console;
  EnableANSIColorConsole;
  FCurrentTheme := CanonicalThemeName(ThemeName);
  SetConsoleTheme(ResolveTheme(FCurrentTheme));
  HideCursor;
  ClrScr;

  FFocus := foChat;
  FQuit  := False;
  FInputBuf := '';
  FChatScroll := 0;
  FConfirmDelete := False;
  FStatusFlash := '';
  FMenuOpen := False;
  FMenuSelIdx := 0;
  FModelMenuOpen := False;
  FModelMenuSelIdx := 0;
  FModelRefreshThread   := nil;
  FModelRefreshProvider := '';
  FStatsStartedAt   := Now;
  FStatsUsage       := Default(TUsageInfo);
  FStatsTurns       := 0;
  FStatsTruncations := 0;
  FStatsBytesSaved  := 0;
  SetLength(FStatsToolCallNames, 0);
  SetLength(FStatsToolCallCount, 0);
  FStatsOpen        := False;
  FLastResizeW := -1; FLastResizeH := -1;

  { Always allocate a session (PR #117 default-persist semantics).
    SessionId resolution:
      - non-empty (from --session): honour as-is; missing on disk
        pre-seeds at that id, existing on disk resumes.
      - empty AND there's an existing session on disk: resume the
        newest by UpdatedAt -- so `pasclaw tui` with no args picks
        up where the operator left off and the left-pane highlight
        agrees with the loaded chat. Press N to start a fresh
        session instead.
      - empty AND no sessions on disk: allocate a fresh id (the
        original PR #117 behavior). }
  if SessionId = '' then
  begin
    FSessions := ListSessions;            { newest-first }
    if Length(FSessions) > 0 then
      SessionId := FSessions[0].Id;
  end;
  FSession := TSession.Create(SessionId);
  RefreshSessions;
  RewireCheckpoints;

  Flash('session: ' + FSession.Meta.Id);

  try
    while not FQuit do
    begin
      PollLoopWorker;
      PollModelRefresh;
      DrainBackgroundFlash;
      (* A subagent sent away is done and this chat is idle: it carries on
         with the result, as it would have had the turn waited. Looked at
         when a job finished or a turn ended, and every 2 s while any is
         out -- the chat it belongs to may only now be the one open. *)
      if (FLoopThread = nil) and (FBgAway.Count > 0) and (FSession <> nil) and
         (TakeBgCheckDue or (SecondsBetween(Now, FBgLastCheck) >= 2)) then
      begin
        FBgLastCheck := Now;
        if BgCarryOn(FSession.Meta.Id, CarryText) then StartTurn(CarryText, '');
      end;

      { Periodic ListSessions refresh so cron-side / parallel-CLI
        session changes show up without keystrokes. 3s cadence. }
      if SecondsBetween(Now, FLastSessRefresh) >= 3 then
        RefreshSessions;

      Inc(FSpinnerFrame);
      DrawFrame;

      if KeyPressed then
      begin
        Key := GetKey;
        HandleKey(Key);
      end
      else
        Sleep(50);
    end;
  finally
    ShowCursor;
    ClrScr;
    ResetConsole;
  end;
end;

{ Slash commands / help / tools are handled inline by SubmitInput
  in the Delphi positioned-TUI path above (see /help, /theme,
  /model, /stats dispatching there). The legacy REPL-style methods
  (DrawHeader / ShowHelp / ShowTools / HandleSlashCommand /
  HandleUserInput) live in the FPC branch below -- their
  declarations are also gated on FPC in the class section so dcc64
  doesn't emit H2219 for unused private symbols. }

{$ELSE}
{ ============================= FPC (line-based) ============================ }

{$IFDEF UNIX}
const
  { TIOCGWINSZ encoding differs per OS. Linux picked a low number
    in the legacy unencoded range; Darwin/BSD use the IOCTL macro
    encoding _IOR('t', 104, struct winsize) = 0x40087468. Passing
    the wrong magic to ioctl() returns -1 and we silently fall
    back to the default 80-column width -- which is what was
    happening on macOS before this gate landed. }
  {$IFDEF DARWIN}
  TIOCGWINSZ = $40087468;
  {$ELSE}
  TIOCGWINSZ = $5413;
  {$ENDIF}
type
  Twinsize = record
    ws_row, ws_col, ws_xpixel, ws_ypixel: Word;
  end;
function FpIoctl(fd: Integer; req: Cardinal; argp: Pointer): Integer; cdecl;
  external 'c' name 'ioctl';
{$ENDIF}

function TermWidth: Integer;
{$IFDEF UNIX}
var
  ws: Twinsize;
{$ENDIF}
begin
  Result := 80;
  {$IFDEF UNIX}
  FillChar(ws, SizeOf(ws), 0);
  if FpIoctl(1, TIOCGWINSZ, @ws) = 0 then
    if ws.ws_col > 0 then Result := ws.ws_col;
  {$ENDIF}
end;

procedure TTUI.DrawHeader;
var
  Left, Right: string;
  Pad, W: Integer;
begin
  Left  := Ansi.BoldBlue + 'PAS' + Ansi.BoldRed + 'CLAW' + Ansi.Reset;
  Right := Ansi.Dim + StatusLine(FProvider, FModel, FRegistry) + Ansi.Reset;
  W := TermWidth;
  Pad := W - 7 - Length(StatusLine(FProvider, FModel, FRegistry));
  if Pad < 2 then Pad := 2;
  PrintLn;
  PrintLn(Left + StringOfChar(' ', Pad) + Right);
  PrintLn(Ansi.Dim + StringOfChar('-', TermWidth) + Ansi.Reset);
end;

procedure TTUI.ShowHelp;
begin
  PrintLn(Ansi.Bold + 'TUI commands:' + Ansi.Reset);
  PrintLn('  /help          show this');
  PrintLn('  /tools         list registered tools');
  PrintLn('  /tasks         list background jobs, running first');
  PrintLn('  /bg            while a turn waits on a subagent: send it to the background');
  PrintLn('  /clear         clear the screen');
  PrintLn('  /model         list cached models for the default provider');
  PrintLn('  /model <id>    switch the active model for this session');
  PrintLn('  /undo [N]      rewind file-edits over the last N turns (default 1)');
  PrintLn('  /redo [N]      replay the last N undone snapshots (zpaq backend only)');
  PrintLn('  /init [flags]  generate a starter AGENTS.md for this project');
  PrintLn('  ' + AdvisorCommandHelp);
  PrintLn('  /quit          exit');
end;

procedure ShowCachedModelsFPC(var FModel: string; const Arg: string);
{ Line-based equivalent of the Delphi DrawModelMenu overlay. With no
  argument: print the cached roster + the currently-selected model so
  the operator can pick one. With an `<id>` argument: switch FModel
  immediately (no validation against the cache -- the user might know
  about a model the cache hasn't seen yet). Cache lookup keys on the
  operator-facing provider Name, same as the Delphi path.

  Cache miss → synchronous DiscoverModels right here. The FPC build
  is line-based (blocking ReadLn loop), so a few seconds of HTTP
  doesn't fight a render thread the way it would on the Delphi
  positioned UI; sync is the right shape for this surface. }
var
  Cfg: TConfig;
  R: TModelDiscoveryResult;
  Provider: string;
  Spec: TProviderSpec;
  Base, Key, Err: string;
  i: Integer;
  IdText, DispText: string;
begin
  if Arg <> '' then
  begin
    FModel := Arg;
    PrintLn(Ansi.Green + 'model: ' + Ansi.Reset + FModel);
    Exit;
  end;

  Cfg := LoadConfig;
  try
    Provider := Cfg.DefaultProvider;

    if Provider = '' then
    begin
      PrintLn(Ansi.Yellow + 'no provider configured -- run `pasclaw onboard` first' + Ansi.Reset);
      Exit;
    end;

    if not LoadCachedModels(Provider, R) or (Length(R.Models) = 0) then
    begin
      if not ResolveProviderSpecForName(Cfg, Provider, Spec, Base, Key, Err) then
      begin
        PrintLn(Ansi.Yellow + Err + Ansi.Reset);
        Exit;
      end;
      PrintLn(Ansi.Dim + 'fetching /models from ' + Spec.DisplayName + '...' + Ansi.Reset);
      R := DiscoverModels(Spec, Base, Key);
      if (not R.Ok) or (Length(R.Models) = 0) then
      begin
        if R.ErrMsg <> '' then
          PrintLn(Ansi.Yellow + 'refresh failed: ' + R.ErrMsg + Ansi.Reset)
        else
          PrintLn(Ansi.Yellow + 'refresh returned no models for ' + Provider + Ansi.Reset);
        Exit;
      end;
      SaveCachedModels(Provider, R);
    end;
  finally
    Cfg.Free;
  end;

  PrintLn(Ansi.Bold + Provider + Ansi.Reset + Ansi.Dim +
          ' (' + IntToStr(Length(R.Models)) + ' cached, refreshed ' +
          HumanAge(R.FetchedAt) + ')' + Ansi.Reset);
  for i := 0 to High(R.Models) do
  begin
    IdText   := R.Models[i].Id;
    DispText := R.Models[i].Display;
    if (DispText = '') or SameText(DispText, IdText) then
      PrintLn('  ' + IdText)
    else
      PrintLn('  ' + IdText + Ansi.Dim + '   (' + DispText + ')' + Ansi.Reset);
  end;
  PrintLn(Ansi.Dim + 'current: ' + FModel +
          ' -- type `/model <id>` to switch' + Ansi.Reset);
end;

procedure TTUI.ShowTools;
var
  i: Integer;
  Names: TStringArray;
begin
  if FRegistry = nil then
  begin
    PrintLn(Ansi.Dim + '(no registry)' + Ansi.Reset);
    Exit;
  end;
  Names := FRegistry.Names;
  PrintLn(Ansi.Bold + 'tools (' + IntToStr(Length(Names)) + '):' + Ansi.Reset);
  for i := 0 to High(Names) do PrintLn('  ' + Names[i]);
end;

procedure TTUI.HandleSlashCommand(const Cmd: string);
var
  Arg: string;
  SkSpec: TSkillSpec;
  SkArgs, Expanded: string;
begin
  if (Cmd = '/quit') or (Cmd = '/exit') or (Cmd = '/q') then begin FQuit := True; Exit; end;
  if Cmd = '/clear' then begin Print(#27'[2J' + #27'[H'); DrawHeader; Exit; end;
  if Cmd = '/tools' then begin ShowTools; Exit; end;
  if Cmd = '/tasks' then begin PrintLn(FormatBackgroundJobsText); Exit; end;
  { /bg does its work while a turn waits on a subagent (HandleUserInput);
    typed at the prompt there is nothing waiting. }
  if Cmd = '/bg' then
  begin
    PrintLn(Ansi.Dim + '[nothing to send -- /bg works while a turn waits on a subagent]' + Ansi.Reset);
    Exit;
  end;
  if Cmd = '/help'  then begin ShowHelp;  Exit; end;
  if (Cmd = '/undo') or (Copy(Cmd, 1, 6) = '/undo ') then
  begin
    HandleUndoCommand(Copy(Cmd, 7, MaxInt));
    Exit;
  end;
  if Cmd = '/model' then begin ShowCachedModelsFPC(FModel, ''); Exit; end;
  if (Length(Cmd) > 7) and (Copy(Cmd, 1, 7) = '/model ') then
  begin
    Arg := Trim(Copy(Cmd, 8, Length(Cmd) - 7));
    ShowCachedModelsFPC(FModel, Arg);
    Exit;
  end;
  if (Cmd = '/init') or (Copy(Cmd, 1, 6) = '/init ') then
  begin
    HandleInitCommand(Copy(Cmd, 7, MaxInt));
    Exit;
  end;
  if (Cmd = '/advisor') or (Copy(Cmd, 1, 9) = '/advisor ') then
  begin
    PrintLn(AdvisorCommand(Copy(Cmd, 10, MaxInt)));
    Exit;
  end;
  if (Cmd = '/redo') or (Copy(Cmd, 1, 6) = '/redo ') then
  begin
    HandleRedoCommand(Copy(Cmd, 7, MaxInt));
    Exit;
  end;
  { Not a built-in: an installed prompt skill? Expand and run it as this
    turn's message (model: honoured for the turn; agent: / subagent: as
    a hint in the message on this surface). }
  if ResolveSlashSkill(Cmd, Skills, SkSpec, SkArgs) then
  begin
    Expanded := ExpandSlashSkill(SkSpec, SkArgs);
    if SkSpec.Agent <> '' then
      Expanded := 'Use the spawn tool with agent "' + SkSpec.Agent + '" for this task:' + sLineBreak + sLineBreak + Expanded
    else if SkSpec.Subagent then
      Expanded := 'Delegate this task to a background subagent if one is available, else do it yourself:' +
                  sLineBreak + sLineBreak + Expanded;
    PrintLn(Ansi.Dim + '(skill /' + SkSpec.Name + ')' + Ansi.Reset);
    HandleUserInput(Expanded, SkSpec.Model);
    Exit;
  end;
  PrintLn(Ansi.Yellow + 'unknown command: ' + Cmd + Ansi.Reset);
end;

procedure TTUI.HandleInitCommand(const Args: string);
{ /init [--force] -- delegate straight to Cmd_Init_Run so the slash
  command is byte-for-byte equivalent to `pasclaw init` on the CLI.
  Args is whitespace-separated; we tokenise just enough to forward
  --force / --model X / --provider Y / a positional path. }
var
  Argv: array of string;
  i, Start, L: Integer;
  Trimmed: string;
  Rc: Integer;
begin
  Trimmed := Trim(Args);
  SetLength(Argv, 0);
  Start := 1;
  L := Length(Trimmed);
  i := 1;
  while i <= L do
  begin
    if Trimmed[i] = ' ' then
    begin
      if i > Start then
      begin
        SetLength(Argv, Length(Argv) + 1);
        Argv[High(Argv)] := Copy(Trimmed, Start, i - Start);
      end;
      Start := i + 1;
    end;
    Inc(i);
  end;
  if Start <= L then
  begin
    SetLength(Argv, Length(Argv) + 1);
    Argv[High(Argv)] := Copy(Trimmed, Start, L - Start + 1);
  end;
  Rc := Cmd_Init_Run(Argv);
  if Rc <> 0 then
    PrintLn(Ansi.Yellow + Format('/init exited %d', [Rc]) + Ansi.Reset);
end;

procedure TTUI.HandleUndoCommand(const Args: string);
{ FPC line-based variant. The Delphi positioned TUI's HandleUndoCommand
  routes operator-visible messages through Flash (a one-line transient
  status slot at the bottom of the screen). The FPC REPL has no such
  slot, so we PrintLn directly. Semantics match: parse N, call
  UndoTurns, report what got restored. }
var
  N: Integer;
  Restored: TRestoredFileArray;
  Err, Trimmed: string;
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
  if not UndoTurns(N, Restored, Err) then
  begin
    PrintLn(Ansi.Yellow + '/undo: ' + Err + Ansi.Reset);
    Exit;
  end;
  if Length(Restored) = 0 then
    PrintLn(Ansi.Dim + Format('/undo %d: no files to restore', [N]) + Ansi.Reset)
  else
    PrintLn(Ansi.Green + Format('/undo %d: restored %d file(s)', [N, Length(Restored)]) + Ansi.Reset);
end;

procedure TTUI.HandleRedoCommand(const Args: string);
{ FPC line-based variant of /redo. Mirrors HandleUndoCommand: parse
  N, call RedoTurns, PrintLn result. RedoTurns returns the
  "backend doesn't support redo" message when the session was
  initialised under the legacy blob store. }
var
  N: Integer;
  Restored: TRestoredFileArray;
  Err, Trimmed: string;
begin
  Trimmed := Trim(Args);
  if Trimmed = '' then
    N := 1
  else
    N := StrToIntDef(Trimmed, -1);
  if N <= 0 then
  begin
    PrintLn(Ansi.Yellow + '/redo: argument must be a positive turn count' + Ansi.Reset);
    Exit;
  end;
  if not RedoTurns(N, Restored, Err) then
  begin
    PrintLn(Ansi.Yellow + '/redo: ' + Err + Ansi.Reset);
    Exit;
  end;
  if Length(Restored) = 0 then
    PrintLn(Ansi.Dim + Format('/redo %d: no files to restore', [N]) + Ansi.Reset)
  else
    PrintLn(Ansi.Green + Format('/redo %d: restored %d file(s)', [N, Length(Restored)]) + Ansi.Reset);
end;

procedure TTUI.LiveToolCallLine(const Name, ArgsJSON: string);
begin
  NoteSpawn(Name, True);
  PrintLn(Ansi.Magenta + '  › tool ' + Name + Ansi.Reset + ' ' +
          FlattenClip(ArgsJSON, 200));
end;

procedure TTUI.LiveToolResultLine(const Name, ResultText, Err: string);
begin
  NoteSpawn(Name, False);
  if Err <> '' then
    PrintLn(Ansi.Red + '  ✗ ' + FlattenClip(Err, 200) + Ansi.Reset)
  else
    PrintLn(Ansi.Dim + '  ✓ ' + FlattenClip(ResultText, 200) + Ansi.Reset);
end;

{$IFDEF UNIX}
(* A whole line is waiting on stdin. The terminal is in line mode, so the
   descriptor reads ready only once Enter has been pressed -- the REPL can
   look while a turn runs, or while it waits, without taking keys from
   anything. *)
function StdinLineReady(TimeoutMs: Integer): Boolean;
var
  FDS: TFDSet;
  TV: TTimeVal;
begin
  fpFD_ZERO(FDS);
  fpFD_SET(0, FDS);
  TV.tv_sec := TimeoutMs div 1000;
  TV.tv_usec := (TimeoutMs mod 1000) * 1000;
  Result := fpSelect(1, @FDS, nil, nil, @TV) > 0;
end;
{$ENDIF}

procedure TTUI.HandleUserInput(const Text, TurnModel: string);
var
  Msgs: array of TMessage;
  Loop: TToolLoopResult;
  Cfg: TToolLoopConfig;
  W: TRunToolLoopThread;
  TimeoutSec: Integer;
  WaitRes: TWaitResult;
  RoutedNm: string;
  Deadline: TDateTime;
  {$IFDEF UNIX}
  Hinted: Boolean;
  Typed: string;
  {$ENDIF}
begin
  if FProvider = nil then
  begin
    PrintLn(Ansi.Yellow + 'pasclaw  > ' + Ansi.Reset +
            '(offline - no provider configured)');
    Exit;
  end;

  { FPC legacy REPL: same checkpoints turn boundary as the positioned
    TUI's StartTurn. The checkpoints module owns the counter
    (resumed from on-disk state); see the matching comment in
    StartTurn for the Codex P2 / stats-decoupling story. }
  BeginTurn;

  SetLength(Msgs, 1);
  Msgs[0] := MakeMessage(mrUser, Text);

  { Default-init: locals are not zero-initialized in Pascal, so any field this block doesn't set (e.g. DisableProgressLedger) would read stack garbage. }
  Cfg := Default(TToolLoopConfig);
  Cfg.Provider      := FProvider;
  Cfg.Registry      := FRegistry;
  Cfg.Model         := FModel;
  if TurnModel <> '' then
  begin
    Cfg.Model := TurnModel;    { a slash skill's model:, this turn only }
    Cfg.ModelPinned := True;   { ...which ApplyAutoRoute below keeps }
  end;
  Cfg.CompactModel  := BackgroundModelOn(RouteConfig, ProviderName);
  Cfg.MaxIterations := ResolveMaxIterations(False, 0, RouteConfig.MaxIterations, TUIDefaultMaxIter);
  Cfg.Parallel := True;
  Cfg.Guide         := RouteConfig.Guide;  { guided runs, when config turns them on }
  Cfg.Options       := DefaultChatOptions;
  ApplyThinkingConfig(Cfg.Options);    { config.json "thinking" }
  { #414 review: the cap default flipped on, but these builders never set
    ToolOutputCap, so TUI turns sent oversized tool output verbatim while
    Cmd.TUI dutifully registered tool_output_get. RouteConfig is the
    session-lifetime config snapshot the router already uses. }
  Cfg.ToolOutputCap := RouteConfig.ToolOutputCap;
  Cfg.ProviderRetryAttempts  := RouteConfig.ProviderRetryAttempts;
  Cfg.ProviderRetryBackoffMs := RouteConfig.ProviderRetryBackoffMs;
  Cfg.ProviderRetryMaxWaitMs := RouteConfig.ProviderRetryMaxWaitMs;
  Cfg.Options.CacheEnabled := PromptCacheEnabled;
  Cfg.Options.CacheTTL     := PromptCacheTTL;
  Cfg.OnText        := nil;
  Cfg.OnToolCall    := LiveToolCallLine;
  Cfg.OnToolResult  := LiveToolResultLine;
  Cfg.OnAsk         := AskPermission;  { permissions "ask" rules prompt on stdin }
  { MCP servers asking the user for input (forms, URLs) prompt there too.
    The rich Delphi TUI has no form surface in its footer, so it leaves
    this nil and such requests are declined with a note to the model. }
  Cfg.Elicitor      := ConsoleElicitationHandler;
  { Background subagents on the FPC line-based path. Codex on
    PR #212: Cmd.TUI registers spawn_background for FPC builds too,
    so without this binding a job would start but its result would
    never drain into a later turn. The FPC TUI is a single-session
    REPL with no FSession / per-conversation id, so we key the
    coordinator on a fixed string -- there's only ever one
    conversation per process here. SetKey is idempotent so
    re-binding every turn is harmless. }
  if BgCoordinator <> nil then
  begin
    BgCoordinator.SetKey('fpc-tui-session');
    Cfg.BackgroundDrainKey := 'fpc-tui-session';
  end;
  TimeoutSec        := ResolveRequestTimeoutSeconds;

  { Task-difficulty auto-router (opt-in via Config.AutoRouter) -- same shared
    path as the CLI/gateway/component. No-op unless enabled. Uses the cached
    config snapshot so we don't re-read config.json every turn. }
  ApplyAutoRoute(Cfg, RouteConfig, Msgs, RoutedNm);

  LogDebug('tool-loop start model=%s timeout=%ds', [FModel, TimeoutSec]);
  PrintLn(Ansi.Dim + '         [hint: press Ctrl+C to interrupt]' + Ansi.Reset);
  FBgFlashLock.Enter;
  try
    FSpawnOpen := 0;
  finally
    FBgFlashLock.Leave;
  end;
  W := TRunToolLoopThread.Create(Cfg, Msgs);
  W.Start;
  (* Waited for in steps, so a line typed meanwhile is read: /bg sends the
     subagent the turn is waiting on to the background, and the turn carries
     on without it. Off Unix the REPL just waits, as it did. *)
  Deadline := IncSecond(Now, TimeoutSec);
  {$IFDEF UNIX}
  Hinted := False;
  {$ENDIF}
  repeat
    WaitRes := W.DoneEvent.WaitFor(200);
    if WaitRes = wrSignaled then Break;
    {$IFDEF UNIX}
    if SpawnWaiting and not Hinted then
    begin
      PrintLn(Ansi.Dim + '         [a subagent is working -- /bg and Enter sends it ' +
              'to the background; the turn carries on]' + Ansi.Reset);
      Hinted := True;
    end;
    if StdinLineReady(0) and not EOF then
    begin
      ReadLn(Typed);
      Typed := Trim(Typed);
      if SameText(Typed, '/bg') then
      begin
        if SpawnWaiting then
          PrintLn(Ansi.Dim + '         [' + SendSubagentAway('fpc-tui-session') + ']' + Ansi.Reset)
        else
          PrintLn(Ansi.Dim + '         [nothing to send to the background right now]' + Ansi.Reset);
      end
      else if Typed <> '' then
        PrintLn(Ansi.Dim + '         [still working -- /bg sends a subagent it waits on ' +
                'to the background]' + Ansi.Reset);
    end;
    {$ENDIF}
  until Now >= Deadline;
  if WaitRes = wrTimeout then
  begin
    LogWarn('tool-loop timeout after %ds (possible slow model response or deadlocked tool call)', [TimeoutSec]);
    PrintLn(Ansi.Red + 'pasclaw  > ' + Ansi.Reset + Format('(request timed out after %ds)', [TimeoutSec]));
    W.Terminate;
    W.FreeOnTerminate := True;
    Exit;
  end;
  W.WaitFor;
  if not W.Ok then
  begin
    LogWarn('tool-loop failed: %s', [W.Err]);
    PrintLn(Ansi.Red + 'pasclaw  > ' + Ansi.Reset + '(tool loop failed)');
    W.Free;
    Exit;
  end;
  Loop := W.LoopResult;
  W.Free;
  LogDebug('tool-loop end ok iters=%d', [Loop.Iterations]);
  Print(Ansi.BoldBlue + 'pasclaw' + Ansi.Reset + '  > ');
  if Self.RenderMarkdownEnabled then
    PrintLn(RenderMarkdown(Loop.Content))
  else
    PrintLn(Loop.Content);
  if Loop.HitMaxIterations then
    { This line-based path rebuilds the history from the current input each
      turn -- nothing to "continue" into, so Resumable=False. }
    PrintLn(Ansi.Yellow + FormatMaxIterNotice(Loop, Loop.Iterations,
            '`max_iterations` in config', {Resumable=} False) + Ansi.Reset);
  if Loop.LastResp.Usage.InputTokens + Loop.LastResp.Usage.OutputTokens > 0 then
    PrintLn(Ansi.Dim + '         ' +
      Format('[tokens in=%d out=%d, iters=%d]',
        [Loop.LastResp.Usage.InputTokens, Loop.LastResp.Usage.OutputTokens, Loop.Iterations]) +
      Ansi.Reset);
  (* The grey guess at the next message, in the empty line the next prompt
     starts with (PasClaw.Agent.SuggestLocal): this REPL keeps no history
     between turns, so the guess sees this prompt and its reply. *)
  SetLength(Msgs, 2);
  Msgs[0] := MakeMessage(mrUser, Text);
  Msgs[1] := MakeMessage(mrAssistant, Loop.Content);
  SetNextLineSuggestion(TerminalSuggestion(RouteConfig.PromptSuggestions.Enabled,
    FProvider, FModel, Msgs, RouteConfig.PromptSuggestions.History));
end;

procedure TTUI.Run;
var
  Line, Prompt: string;
  LineTyped: Boolean;
  CC: TCheckpointConfig;
  {$IFDEF UNIX}
  Carried, PromptShown: Boolean;
  CarryText: string;
  {$ENDIF}
begin
  { Wire the checkpoints module before the REPL starts. The Delphi
    positioned TUI does this via RewireCheckpoints on every session
    switch; the FPC REPL is single-session with no FSession, so we
    initialize once here against the same fixed key HandleUserInput
    already uses for the background-subagent coordinator. Without
    this, BeginTurn snapshots nothing and /undo always reported
    "checkpoints not enabled". Codex P2 on PR #226. }
  CC.Enabled   := CheckpointsEnabled;
  CC.SessionId := 'fpc-tui-session';
  CC.Root      := JoinPath(JoinPath(GetHome, ActiveWorkspaceName), 'checkpoints');
  CC.KeepLast  := CheckpointsKeepLast;
  InitCheckpoints(CC);

  Print(#27'[2J' + #27'[H');
  DrawHeader;
  PrintLn(Ansi.Dim + '/help for commands, /quit to exit' + Ansi.Reset);
  PrintLn;
  FQuit := False;
  while not FQuit do
  begin
    (* Background completions, as a line. There is no footer to flash
       into here and no frame loop to flash from -- this REPL blocks in
       ReadLn -- so they print at the two moments the operator is looking
       at the prompt: before it (a job that finished during the last
       turn) and right after their Enter (one that finished while they
       were typing). Without this the parked line was never shown at all:
       DrainBackgroundFlash was only called from the Delphi frame loop, so
       the FPC branch of it was dead code. (Codex P2 on #610.) *)
    DrainBackgroundFlash;
    Prompt := Ansi.BoldBlue + 'you' + Ansi.Reset + '      > ';
    LineTyped := False;
    {$IFDEF UNIX}
    (* Waiting for a line, and -- while a subagent this REPL sent to the
       background is out -- for it to be done: then the chat carries on by
       itself, with its result, as it would have had the turn waited. *)
    Carried := False;
    PromptShown := FBgAway.Count > 0;
    if PromptShown then Print(Prompt);
    while (FBgAway.Count > 0) and not StdinLineReady(300) do
      if BgCarryOn('fpc-tui-session', CarryText) then
      begin
        PrintLn;
        PrintLn(Ansi.Dim + CarryText + Ansi.Reset);
        HandleUserInput(CarryText, '');
        Carried := True;
        Break;
      end;
    if Carried then Continue;
    (* A line typed while that wait had the terminal in line mode is
       already on screen and complete: read it as it is. *)
    LineTyped := PromptShown and (StdinLineReady(0) or not InputIsTerminal);
    {$ENDIF}
    if LineTyped then
    begin
      SetNextLineSuggestion('');   { no ghost on a line typed already }
      if EOF then Break;
      ReadLn(Line);
    end
    { Edited, with Up/Down history shared with `pasclaw agent`, at a
      terminal; a plain ReadLn when stdin is a pipe (PasClaw.LineEdit). }
    else if not ReadEditedLine(Prompt, JoinPath(GetHome, 'input_history'), Line) then Break;
    DrainBackgroundFlash;
    Line := Trim(Line);
    if Line = '' then Continue;
    if (Line[1] = '/') then
    begin
      HandleSlashCommand(Line);
      Continue;
    end;
    HandleUserInput(Line, '');
  end;
  FRouteCfg.Free;   { FPC has no TTUI destructor override; free the cache here }
  FRouteCfg := nil;
  FreeAndNil(FBgAway);
  PrintLn(Ansi.Dim + 'goodbye.' + Ansi.Reset);
end;

{$ENDIF}

end.
