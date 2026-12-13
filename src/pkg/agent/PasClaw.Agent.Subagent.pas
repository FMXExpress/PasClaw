(*
  PasClaw.Agent.Subagent -- `spawn` tool for fan-out to specialist
  subagents.

  When the model calls `spawn(agent="researcher", prompt="...")`,
  TSpawnTool runs a focused RunToolLoop against:

    * the parent's provider + fallback chain (no new HTTPS handshake
      to a different API)
    * a filtered registry holding only the tools the named subagent
      is allowed to use (per TSubagentSpec.Tools -- and never the
      `spawn` tool itself, so nested sub-subagents aren't a thing
      in v1)
    * the subagent's specialisation system prompt instead of the
      parent's
    * the subagent's model override or, when empty, the parent's
      default

  This is intentionally NOT a child TPasClawAgent instance -- the
  parent's "single live instance per process" constraint (rooted in
  PasClaw.MCP.Bridge / PasClaw.Skills.Loader holding their state
  in module-level arrays) would otherwise have to be lifted. By
  running a bare RunToolLoop call instead, the subagent pays no
  startup cost (no MCP reconnect, no skills reload) and shares the
  parent's already-built provider + registry foundations.

  Mirrors picoclaw's SubTurn coordination, nanobot's subagent
  module, and openclaw's multi-agent routing -- same "planner agent
  fans out to specialists" pattern, smaller surface.

  Configuration: TConfig.Subagents (config.json "subagents": [...]).
*)
unit PasClaw.Agent.Subagent;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils,
  PasClaw.Config,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Types,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.Obj,
  PasClaw.Agent.SpawnTypes;   { TSpawnType: what kind of subagent a call starts }

const
  { Default per-spawn tool-iteration cap used when a subagent spec leaves
    MaxIter unset (0). Matches picoclaw's `max_tool_iterations: 20` default
    -- subagents there inherit the same cap -- and openclaw's docs, which
    put the practical ceiling at 15-20 (most tasks finish under 10). The
    old default of 4 was far too tight: a general-purpose agent that reads
    a couple of files and runs a command would trip the cap before it ever
    produced an answer. }
  DefaultSubagentMaxIter = 20;

type
  { TSubagentSpecArray now lives in PasClaw.Config alongside
    TSubagentSpec -- see comment there for the dcc64 named-type
    rationale. The use clause above pulls it in. }

  { Everything the spawn tool needs from its parent -- captured at
    registration time so the tool handler can run a child loop
    without reaching back into the parent's TPasClawAgent state. }
  TSubagentContext = record
    Provider:       ILLMProvider;
    Fallbacks:      TLLMProviderArray;
    FallbackModels: TStringArray;   { lockstep per-fallback model overrides }
    ParentRegistry: TToolRegistry;
    DefaultModel:   string;
    (* Operator's prompt-cache config propagated from the parent so
       `prompt_cache.enabled: false` reaches subagents too. Codex P2
       on PR #118 -- see PasClaw.Config.ApplyPromptCacheConfig. *)
    PromptCache:    TPromptCacheConfig;
    (* The parent's config -- so a subagent whose registry inherited deferred
       MCP tools (via '*') can get its OWN registry-bound tool_search +
       "## Deferred Tools" prompt section, i.e. the same progressive disclosure
       the parent has. nil-safe: when unset, subagents simply skip the MCP
       disclosure wiring. *)
    Cfg:            TConfig;
  end;

  { The spawn tool itself. Subclasses TPasClawTool so the OOP
    Install path (set up in PR #93) handles registration; the model
    sees one tool named `spawn` whose schema enumerates the
    available subagent names. }
  TSpawnTool = class(TPasClawTool)
  private
    FCtx:   TSubagentContext;
    FSpecs: TSubagentSpecArray;
    function BuildSchema: string;
    function BuildDescription: string;
    function FindSpec(const N: string; out S: TSubagentSpec): Boolean;
    function JoinSpecNames: string;
  public
    constructor Create(const ACtx: TSubagentContext;
                       const ASpecs: TSubagentSpecArray);
    function Name:        string; override;
    function Description: string; override;
    function Schema:      string; override;
    function Category:    TToolCategory; override;
    function Run(const ArgsJSON: string; out ErrMsg: string): string; override;
    { Refresh the captured TSubagentContext. Embedders that swap
      providers mid-session (TPasClawAgent.SetProvider after the
      first Chat) call this so the next spawn() dispatch picks up
      the new ILLMProvider / Fallbacks / DefaultModel -- without it
      the spawn tool would keep using the stale provider that was
      live when the registry was first installed. (Codex P2 on
      PR #107.) }
    procedure SetContext(const ACtx: TSubagentContext);
  end;

(* Who runs a `spawn` call, when not this unit. PasClaw.Agent.SubagentBg
   installs one: the background-job coordinator registered on the same
   tool registry runs the subagent as a job the turn WAITS on -- the same
   call, the same result -- so the operator can send it to the background
   while it works, and the turn carries on without it. Handled = False
   (no such coordinator: an embedder that registered `spawn` alone) runs
   the call here, inline, as before. Ctx and Spec are this tool's; Model
   is the one resolved for the call; Worktree is still to be created. *)
type
  (* One spawn call, parsed. Kind is its `type`; AgentName is the agent's
     name for a default spawn and the type's name otherwise. Model is the
     one resolved for the call. Dir (a typed spawn's folder, as given) and
     Worktree are still to be resolved and created. Resume: a claude
     session to continue. *)
  TSpawnRequest = record
    Kind:      TSpawnType;
    AgentName: string;
    Prompt:    string;
    Model:     string;
    Worktree:  string;
    Dir:       string;
    Resume:    string;
  end;

  TSpawnRunner = function(const Ctx: TSubagentContext; const Spec: TSubagentSpec;
    const Req: TSpawnRequest; out Handled: Boolean; out ErrMsg: string): string;

var
  GSpawnRunner: TSpawnRunner = nil;

(* The `type` argument of spawn / spawn_background (Tool names which, for
   the error) into Req.Kind: an unknown type, claude where it is not
   offered, and `resume` on anything but claude are refused. *)
function CheckSpawnType(Cfg: TConfig; const Tool, TypeArg: string;
  var Req: TSpawnRequest; out ErrMsg: string): Boolean;

(* worktree.enabled, as the spawn tools see it. A nil Cfg (tests, an
   embedder that never set one) reads as the documented default, on.

   With the feature off, the standalone worktree_* tools were the only
   thing that disappeared: spawn and spawn_background still advertised a
   `worktree` argument and still created a branch and a checkout when it
   was passed -- the opt-out held for one door out of three. Both
   handlers now refuse the argument and neither schema offers it.
   (Codex P2 on #612.) *)
function WorktreeArgEnabled(Cfg: TConfig): Boolean;
{ The refusal both handlers return for a worktree argument when the
  feature is off. Prefix is the tool name. }
function WorktreeDisabledRefusal(const Prefix: string): string;

(* Build a TToolRegistry holding a subset of the source registry,
   keyed by name. Tools not present in the source are silently
   skipped (logged as a warning so the operator notices a typo).
   The 'spawn' tool is always excluded so the subagent can't recurse
   into another spawn. Caller owns the returned registry and must
   free it. *)
function BuildFilteredRegistry(Source: TToolRegistry;
                               const Names: array of string): TToolRegistry;

(* Convenience for the standard registration flow: when Specs is
   non-empty, create a TSpawnTool against the given context+specs
   and Install it into Reg. The tool's lifetime is tied to Reg
   (the spawn tool holds a method-pointer handler into itself; the
   registry's RunTool dispatches through it). For callers that
   already manage their own OOP-tool ownership via FOwnedTools,
   pass the result up to register ownership; otherwise the leaked
   tool is reaped at process exit, which is fine for the CLI / one-
   shot path. Returns the created tool (or nil when Specs is empty)
   so the caller can take ownership. *)
function RegisterSpawnTool(Reg: TToolRegistry;
                            const Ctx: TSubagentContext;
                            const Specs: TSubagentSpecArray): TSpawnTool;

(* The built-in "general-purpose" subagent, available out of the box so `spawn`
   works with no `subagents` configured. Its Tools list is the single wildcard
   '*' -- BuildFilteredRegistry expands that to the parent's active toolset
   (every non-deferred tool except the spawn family and tool_search). *)
function DefaultSubagentSpec: TSubagentSpec;

(* The effective subagent specs for registration: empty when
   Cfg.SubagentsEnabled is False; otherwise the operator's configured
   subagents plus the built-in general-purpose default (unless they defined
   their own agent named "general-purpose"). One place so every surface --
   CLI, TUI, embedder -- resolves the same set. *)
function ResolveSubagentSpecs(const Cfg: TConfig): TSubagentSpecArray;

implementation

uses
  PasClaw.JSON,
  PasClaw.Logger,
  PasClaw.MCP.Disclosure,   { TMCPDisclosure / per-registry tool_search for subagents }
  PasClaw.Tools.ExecuteCode,{ RegisterExecuteCodeTool -- rebind per child registry }
  PasClaw.Tools.Worktree,   { EnsureWorktree -- spawn(worktree:"<branch>") }
  PasClaw.Tools.Sandbox,    { ThreadSandboxWorkspace -- the parent's, for the child }
  PasClaw.Shell.Backend,    { GetCurrentSessionId -- the parent's shell session }
  PasClaw.Tools.ToolLoop;

function CheckSpawnType(Cfg: TConfig; const Tool, TypeArg: string;
  var Req: TSpawnRequest; out ErrMsg: string): Boolean;
begin
  Result := False;
  ErrMsg := '';
  if not ParseSpawnType(TypeArg, Req.Kind) then
  begin
    ErrMsg := Format('%s: unknown type "%s" -- default, sweetconsole or claude',
                     [Tool, Trim(TypeArg)]);
    Exit;
  end;
  if (Req.Kind = stClaude) and (not ClaudeSpawnAvailable(Cfg)) then
  begin
    ErrMsg := Tool + ': type "claude" is not available here -- it needs docker on ' +
              'PATH, and spawn_types.claude.enabled on';
    Exit;
  end;
  if (Req.Resume <> '') and (Req.Kind <> stClaude) then
  begin
    ErrMsg := Tool + ': resume is for type "claude"';
    Exit;
  end;
  Result := True;
end;

function RegisterSpawnTool(Reg: TToolRegistry;
                            const Ctx: TSubagentContext;
                            const Specs: TSubagentSpecArray): TSpawnTool;
begin
  Result := nil;
  if (Reg = nil) or (Length(Specs) = 0) then Exit;
  Result := TSpawnTool.Create(Ctx, Specs);
  Result.Install(Reg);
end;

function IsSpawnFamily(const N: string): Boolean;
begin
  { spawn, spawn_background, spawn_status, spawn_wait, spawn_cancel -- a
    subagent never gets any of them (no nested sub-subagents in v1). }
  Result := (N = 'spawn') or (Copy(N, 1, 6) = 'spawn_');
end;

function NameInList(const N: string; const Arr: TStringArray): Boolean;
var
  i: Integer;
begin
  for i := 0 to High(Arr) do
    if Arr[i] = N then Exit(True);
  Result := False;
end;

procedure CopyPreservingMode(Dest: TToolRegistry; const T: TTool);
(* Re-register a copied tool through the entry point that matches the mode
   it was registered with in the parent.

   TToolRegistry.Register force-clears IsDeferred / Hidden / CodeMode on
   purpose -- legacy call sites build a TTool on the stack and never touch
   those fields, so trusting the incoming record would let stack garbage
   decide whether a core tool reaches the provider. That defensive clear is
   right for those callers and wrong for this one: here the record came out
   of Find, so every flag on it is real, and clearing CodeMode turned a
   code-mode MCP tool into an ordinary provider-visible one. The subagent
   then got the full MCP schema its parent had deliberately kept out of the
   tools array, and called it directly instead of through execute_code --
   the whole point of code mode lost at the spawn boundary. (Codex P1
   on #609.) *)
begin
  if T.CodeMode then
    Dest.RegisterCodeMode(T)
  else if T.AskOutsideAgents then
    { Same trap, other flag (Codex P1 on #624): cleared, a standing
      agent's board and agent tools became ordinary in the child, and an
      ordinary chat could spawn its way past the question it would have
      been asked itself. }
    Dest.RegisterAskOutsideAgents(T)
  else
    Dest.Register(T);
end;

procedure RebindExecuteCode(Child: TToolRegistry);
{ The copied execute_code record carries the PARENT's runner, whose RPC
  server dispatches into the parent's full registry -- which is exactly the
  allowlist bypass the per-registry runner was built to close. Re-register
  so the child's execute_code binds the child's registry. }
var
  T: TTool;
begin
  if (Child <> nil) and Child.Find('execute_code', T) then
    RegisterExecuteCodeTool(Child);
end;

function WorktreeArgEnabled(Cfg: TConfig): Boolean;
begin
  Result := (Cfg = nil) or Cfg.Worktree.Enabled;
end;

function WorktreeDisabledRefusal(const Prefix: string): string;
begin
  Result := Prefix + ': worktrees are turned off here (worktree.enabled is ' +
            'false in config) -- spawn without the worktree argument, and the ' +
            'subagent works in the current checkout';
end;

function BuildFilteredRegistry(Source: TToolRegistry;
                               const Names: array of string): TToolRegistry;
var
  i: Integer;
  T: TTool;
  AllNames, StillDeferred: TStringArray;
  Wildcard: Boolean;
begin
  Result := TToolRegistry.Create;
  if Source = nil then Exit;

  Wildcard := False;
  for i := 0 to High(Names) do
    if Names[i] = '*' then Wildcard := True;

  if Wildcard then
  begin
    { Inherit the parent's whole toolset except the spawn family and the
      parent's tool_search (the child gets its OWN registry-bound tool_search
      from the spawn handler). An MCP tool the parent has ALREADY revealed
      (active via the revealed set, even though IsDeferred stays True) is
      carried over ACTIVE so the subagent can use it immediately. A
      still-deferred tool is copied PRESERVING deferred status, so the subagent
      gets the same progressive disclosure as the parent -- lean prompt, load
      on demand via its own tool_search -- not a dump of every MCP schema. }
    AllNames := Source.Names;
    StillDeferred := Source.DeferredNames;   { deferred AND not yet revealed }
    for i := 0 to High(AllNames) do
    begin
      if IsSpawnFamily(AllNames[i]) then Continue;
      if AllNames[i] = 'tool_search' then Continue;
      if not Source.Find(AllNames[i], T) then Continue;
      { A code-mode tool is IsDeferred=True but never in DeferredNames, so
        it lands in the last branch -- which is where its mode is preserved. }
      if T.IsDeferred and NameInList(AllNames[i], StillDeferred) then
        Result.RegisterDeferred(T, True)   { genuinely still deferred }
      else
        CopyPreservingMode(Result, T);     { non-deferred OR revealed -> active; code mode kept }
    end;
    RebindExecuteCode(Result);
    Exit;
  end;

  for i := 0 to High(Names) do
  begin
    if IsSpawnFamily(Names[i]) then Continue;  { no nested sub-subagents }
    if not Source.Find(Names[i], T) then
    begin
      LogWarn('subagent: source registry has no tool named "%s" -- skipping', [Names[i]]);
      Continue;
    end;
    CopyPreservingMode(Result, T);
  end;
  RebindExecuteCode(Result);
end;

function DefaultSubagentSpec: TSubagentSpec;
begin
  Result.Name        := 'general-purpose';
  Result.Description := 'General-purpose subagent: completes one focused, '
    + 'self-contained sub-task using the same tools as the main agent. Use it '
    + 'to fan out independent work (research, multi-file search, drafting, '
    + 'analysis) without cluttering the main thread; it returns only its final '
    + 'answer.';
  Result.SystemPrompt := 'You are a focused sub-agent spawned to complete ONE '
    + 'self-contained task and report back. Work autonomously with the tools '
    + 'you have; do not ask the caller questions. Finish with a concise result '
    + 'the caller can use directly. Do not try to spawn further sub-agents.';
  SetLength(Result.Tools, 1);
  Result.Tools[0] := '*';   { expanded by BuildFilteredRegistry to the parent toolset }
  Result.Model    := '';    { inherit the parent's default model }
  Result.MaxIter  := 0;     { -> handler default }
end;

function ResolveSubagentSpecs(const Cfg: TConfig): TSubagentSpecArray;
var
  i: Integer;
  HasGeneral: Boolean;
begin
  SetLength(Result, 0);
  if not Cfg.SubagentsEnabled then Exit;
  SetLength(Result, Length(Cfg.Subagents));
  HasGeneral := False;
  for i := 0 to High(Cfg.Subagents) do
  begin
    Result[i] := Cfg.Subagents[i];
    if SameText(Cfg.Subagents[i].Name, 'general-purpose') then HasGeneral := True;
  end;
  if not HasGeneral then
  begin
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := DefaultSubagentSpec;
  end;
end;

constructor TSpawnTool.Create(const ACtx: TSubagentContext;
                              const ASpecs: TSubagentSpecArray);
var
  i: Integer;
begin
  inherited Create;
  FCtx := ACtx;
  SetLength(FSpecs, Length(ASpecs));
  for i := 0 to High(ASpecs) do FSpecs[i] := ASpecs[i];
end;

procedure TSpawnTool.SetContext(const ACtx: TSubagentContext);
begin
  FCtx := ACtx;
end;

function TSpawnTool.Name: string;
begin
  Result := 'spawn';
end;

function TSpawnTool.Description: string;
begin
  Result := BuildDescription;
end;

function TSpawnTool.Schema: string;
begin
  Result := BuildSchema;
end;

function TSpawnTool.Category: TToolCategory;
begin
  { Mutating in the parallel-batching sense -- a spawn call drives
    another LLM round trip + tool dispatch, has its own side
    effects, and shouldn't run in parallel with the parent's other
    tool calls. The agent loop treats it as a batch of one. }
  Result := tcMutating;
end;

function TSpawnTool.BuildDescription: string;
var
  i: Integer;
begin
  Result := 'Fan out to a focused specialist subagent. Pass the agent name '
          + 'and the prompt; the subagent runs its own short tool loop and '
          + 'returns its reply as the tool_result. Optionally pass "model" to '
          + 'run the subagent on a specific model from the same provider '
          + '(e.g. a faster/cheaper sibling for a simple sub-task).';
  if Length(FSpecs) > 0 then
  begin
    Result := Result + ' Available subagents:';
    for i := 0 to High(FSpecs) do
    begin
      Result := Result + ' "' + FSpecs[i].Name + '"';
      if FSpecs[i].Description <> '' then
        Result := Result + ' (' + FSpecs[i].Description + ')';
      if i < High(FSpecs) then Result := Result + ',';
    end;
    Result := Result + '.';
  end;
  Result := Result + ' Besides those (`type`): ' + SpawnTypesBlurb(FCtx.Cfg);
end;

function TSpawnTool.BuildSchema: string;
var
  Obj, Props, Agent, Prompt, ModelP: TJsonObject;
  Enum: TJsonArray;
  Req: TJsonArray;
  i: Integer;
begin
  Obj := TJsonObject.Create;
  try
    Obj.PutStr('type', 'object');

    Props := TJsonObject.Create;
    try
      Agent := TJsonObject.Create;
      try
        Agent.PutStr('type', 'string');
        Agent.PutStr('description', 'Name of the subagent to spawn (type "default").');
        if Length(FSpecs) > 0 then
        begin
          Enum := TJsonArray.Create;
          for i := 0 to High(FSpecs) do
            Enum.AddStr(FSpecs[i].Name);
          Agent.PutArray('enum', Enum);
        end;
      finally
        Props.PutObject('agent', Agent);
      end;

      Prompt := TJsonObject.Create;
      try
        Prompt.PutStr('type', 'string');
        Prompt.PutStr('description', 'The prompt to hand the subagent.');
      finally
        Props.PutObject('prompt', Prompt);
      end;

      ModelP := TJsonObject.Create;
      try
        ModelP.PutStr('type', 'string');
        ModelP.PutStr('description',
          'Optional: run this subagent on a specific model served by the ' +
          'active provider (e.g. a faster/cheaper sibling for a simple ' +
          'sub-task). Omit to use the subagent''s configured model, or the ' +
          'parent''s.');
      finally
        Props.PutObject('model', ModelP);
      end;

      Props.PutRaw('type', SpawnTypeParamJSON(FCtx.Cfg));
      Props.PutRaw('dir', SpawnDirParamJSON);
      if ClaudeSpawnAvailable(FCtx.Cfg) then
        Props.PutRaw('resume', SpawnResumeParamJSON);

      { Offered only when the feature is on; see WorktreeArgEnabled. }
      if WorktreeArgEnabled(FCtx.Cfg) then
      begin
        ModelP := TJsonObject.Create;
        try
          ModelP.PutStr('type', 'string');
          ModelP.PutStr('description',
            'Optional: a git branch name. The subagent runs inside a worktree ' +
            'for that branch (created if needed, beside the repository), so its ' +
            'edits never touch your checkout. Use one per parallel task.');
        finally
          Props.PutObject('worktree', ModelP);
        end;
      end;
    finally
      Obj.PutObject('properties', Props);
    end;

    { `agent` names a default subagent; a typed one has none. }
    Req := TJsonArray.Create;
    Req.AddStr('prompt');
    Obj.PutArray('required', Req);

    Result := Obj.ToJSON;
  finally
    Obj.Free;
  end;
end;

function TSpawnTool.FindSpec(const N: string; out S: TSubagentSpec): Boolean;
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

function TSpawnTool.Run(const ArgsJSON: string; out ErrMsg: string): string;
var
  Args: TJsonObject;
  AgentName, Prompt, TypeArg: string;
  Spec: TSubagentSpec;
  ChildCfg: TToolLoopConfig;
  ChildReg: TToolRegistry;
  ChildDisc: TMCPDisclosure;
  SysPrompt, DeferredSec: string;
  ChildHist: TMessageArray;
  Loop: TToolLoopResult;
  Model, ReqModel: string;
  Worktree, WorkDir, WtErr, ProjectDir, DirErr, Base, Sid: string;
  MaxIter: Integer;
  Handled, Failed: Boolean;
  Req: TSpawnRequest;
  Check: TBuildLoopCheck;
  CR: TClaudeRun;
begin
  Result := '';
  ErrMsg := '';
  Req := Default(TSpawnRequest);
  Args := TJsonObject.Parse(ArgsJSON);
  if Args = nil then
  begin
    ErrMsg := 'spawn: invalid arguments JSON';
    Exit;
  end;
  try
    AgentName := Trim(Args.GetStr('agent', ''));
    Prompt    := Args.GetStr('prompt', '');
    ReqModel  := Trim(Args.GetStr('model', ''));
    Worktree  := Trim(Args.GetStr('worktree', ''));
    TypeArg   := Args.GetStr('type', '');
    Req.Dir    := Trim(Args.GetStr('dir', ''));
    Req.Resume := Trim(Args.GetStr('resume', ''));
  finally
    Args.Free;
  end;
  if not CheckSpawnType(FCtx.Cfg, 'spawn', TypeArg, Req, ErrMsg) then Exit;
  if Req.Kind = stDefault then
  begin
    if AgentName = '' then
    begin
      ErrMsg := 'spawn: agent name required';
      Exit;
    end;
    if Prompt = '' then
    begin
      ErrMsg := 'spawn: prompt required';
      Exit;
    end;
    if not FindSpec(AgentName, Spec) then
    begin
      ErrMsg := Format('spawn: no subagent named "%s" -- available: %s',
                       [AgentName, JoinSpecNames]);
      Exit;
    end;
  end
  else
  begin
    if Prompt = '' then
    begin
      ErrMsg := 'spawn: prompt required';
      Exit;
    end;
    { A typed spawn is not a configured agent: its spec is made where its
      folder is known (BuildLoopSpec), or it has none (claude). }
    Spec := Default(TSubagentSpec);
    Spec.Name := SpawnTypeNames[Req.Kind];
    AgentName := Spec.Name;
  end;
  if (Worktree <> '') and (not WorktreeArgEnabled(FCtx.Cfg)) then
  begin
    ErrMsg := WorktreeDisabledRefusal('spawn');
    Exit;
  end;

  { Model precedence: an explicit per-call `model` arg wins, so the spawning
    model can pick a cheaper/faster sibling from the SAME active provider
    (e.g. a Haiku researcher spawned from an Opus parent); else the subagent
    spec's configured Model; else the parent's model. The string is handed to
    the parent's provider verbatim, so it must be one that provider serves.
    For claude it goes to Claude Code (--model); '' leaves the config's or
    Claude Code's own. }
  Model := ReqModel;
  if Req.Kind <> stClaude then
  begin
    if Model = '' then Model := Spec.Model;
    if Model = '' then Model := FCtx.DefaultModel;
  end;
  Req.AgentName := AgentName;
  Req.Prompt    := Prompt;
  Req.Model     := Model;
  Req.Worktree  := Worktree;

  { A background coordinator on this registry runs it as a job this call
    waits on, which the operator can send to the background. It makes the
    worktree itself, so this comes before ours. }
  if Assigned(GSpawnRunner) then
  begin
    Result := GSpawnRunner(FCtx, Spec, Req, Handled, ErrMsg);
    if Handled then Exit;
    Result := '';
    ErrMsg := '';
  end;

  { A worktree: the child's own checkout. Created (or found) before the
    loop starts so a failure is this call's error, not the child's -- and
    only AFTER every cheap check above, which it used to precede: a spawn
    with no prompt or a misspelt agent made a branch and a checkout on
    disk on its way to being refused. }
  WorkDir := '';
  if Worktree <> '' then
    if not EnsureWorktree(Worktree, WorkDir, WtErr) then
    begin
      ErrMsg := 'spawn: ' + WtErr;
      Exit;
    end;

  { A typed spawn's folder: inside the worktree, else the workspace. }
  ProjectDir := '';
  Base := '';
  if Req.Kind <> stDefault then
  begin
    if WorkDir <> '' then Base := WorkDir else Base := CurrentWorkspace;
    if not ResolveSpawnDir(Base, Req.Dir, True, ProjectDir, DirErr) then
    begin
      ErrMsg := 'spawn: ' + DirErr;
      Exit;
    end;
  end;

  if Req.Kind = stClaude then
  begin
    CR := Default(TClaudeRun);
    CR.Base   := Base;
    CR.Dir    := ProjectDir;
    CR.Prompt := Prompt;
    CR.Model  := Model;
    CR.Resume := Req.Resume;
    CR.ContainerName := ClaudeContainerName('');
    CR.HomeDir := ClaudeHomeDir;
    CR.Cfg    := ClaudeSpawnConfig(FCtx.Cfg);
    Result := RunClaudeBlocking(CR, ClaudeTimeoutMs(FCtx.Cfg), Failed, Sid);
    if Failed then
    begin
      ErrMsg := 'spawn: ' + Result;
      Result := '';
    end;
    Exit;
  end;
  if Req.Kind = stBuild then
    Spec := BuildLoopSpec(FCtx.Cfg, FCtx.ParentRegistry, ProjectDir);

  MaxIter := Spec.MaxIter;
  if MaxIter <= 0 then MaxIter := DefaultSubagentMaxIter;

  Check := nil;
  ChildReg := BuildFilteredRegistry(FCtx.ParentRegistry, Spec.Tools);
  ChildDisc := nil;
  try
    { If the child inherited deferred MCP tools (via '*'), give it its OWN
      registry-bound tool_search and append the "## Deferred Tools" section to
      its prompt, so the subagent has the same progressive disclosure the
      parent does. ChildDisc is freed below (it's bound to ChildReg, which we
      also free). }
    SysPrompt := Spec.SystemPrompt;
    if (FCtx.Cfg <> nil) and (Length(ChildReg.DeferredNames) > 0) then
    begin
      ChildDisc := RegisterMCPDisclosureTools(ChildReg, FCtx.Cfg, False);
      DeferredSec := BuildDeferredToolsSection(ChildReg);
      if DeferredSec <> '' then
        SysPrompt := SysPrompt + sLineBreak + sLineBreak + DeferredSec;
    end;

    { Default-init: locals are not zero-initialized in Pascal, so any field this block doesn't set (e.g. DisableProgressLedger) would read stack garbage. }
    ChildCfg := Default(TToolLoopConfig);
    ChildCfg.Provider      := FCtx.Provider;
    ChildCfg.Registry      := ChildReg;
    ChildCfg.Model         := Model;
    ChildCfg.MaxIterations := MaxIter;
    ChildCfg.Parallel      := True;
    ChildCfg.Fallbacks     := FCtx.Fallbacks;
    ChildCfg.FallbackModels := FCtx.FallbackModels;
    ChildCfg.Options       := DefaultChatOptions;
    ApplyPromptCacheConfig(ChildCfg.Options, FCtx.PromptCache);
    ChildCfg.Options.SystemPrompt := SysPrompt;
    ChildCfg.OnText        := nil;
    ChildCfg.OnToolCall    := nil;
    ChildCfg.OnToolResult  := nil;
    { The child runs on this thread, but its parallel read-only workers do
      not: give them what the parent's dispatch has -- the worktree, else
      the parent's thread workspace ('' when it has none = the
      process-wide one), and its shell session. }
    if WorkDir <> '' then ChildCfg.Workspace := WorkDir
    else ChildCfg.Workspace := ThreadSandboxWorkspace;
    ChildCfg.ShellSessionId := GetCurrentSessionId;
    if WorkDir <> '' then
      ChildCfg.Options.SystemPrompt := ChildCfg.Options.SystemPrompt + sLineBreak + sLineBreak +
        'You are working in the git worktree ' + WorkDir + ' (branch ' + Worktree + '). ' +
        'Relative paths and shell commands resolve there. Commit your work on that branch.';
    { The build loop works in its project folder, and PasClaw re-runs the
      build its answer names before that answer stands. }
    if Req.Kind = stBuild then
    begin
      ChildCfg.Workspace := ProjectDir;
      Check := TBuildLoopCheck.Create(ProjectDir, ChildCfg.ShellSessionId,
                                      BuildLoopVerifyRounds(FCtx.Cfg));
      ChildCfg.CheckAnswer := Check.Check;
    end;

    SetLength(ChildHist, 1);
    ChildHist[0] := MakeMessage(mrUser, Prompt);

    LogInfo('subagent spawn: name=%s model=%s tools=%d workspace=%s',
            [AgentName, Model, ChildReg.Count, ChildCfg.Workspace]);
    if RunToolLoop(ChildCfg, ChildHist, Loop) then
    begin
      Result := LoopResultText(Loop);   { never a bare '' for a successful run }
      if Check <> nil then Result := BuildLoopResult(Result, Check);
      if WorkDir <> '' then
        Result := '(worked in worktree ' + WorkDir + ', branch ' + Worktree + ')' + sLineBreak + Result;
    end
    else
      ErrMsg := Format('spawn: subagent "%s" failed', [AgentName]);
  finally
    ChildReg.Free;
    ChildDisc.Free;   { non-primary disclosure -- this handler owns it }
    Check.Free;
  end;
end;

function TSpawnTool.JoinSpecNames: string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(FSpecs) do
  begin
    if Result <> '' then Result := Result + ', ';
    Result := Result + FSpecs[i].Name;
  end;
  if Result = '' then Result := '(none configured)';
end;

end.
