(*
  PasClaw.Agent.Mode - Plan / Build mode toggle.

  Two operator-facing modes, modelled on opencode's plan-vs-build agents:

    pmBuild  (default) -- full tool access; tcMutating tools dispatch as
                          usual. This is the historical behaviour.

    pmPlan              -- read-only. Tools categorised as tcMutating
                          (PasClaw.Tools.Types.TToolCategory: fs_write,
                          fs_edit_hashline, shell_exec, execute_code,
                          send_message, skills_manage, ...) are REFUSED
                          at dispatch time with a clear "switch to build
                          mode to run X" message. Read-only tools
                          (fs_read, fs_list, fs_grep, memory_search,
                          web_search, web_fetch, skills_list,
                          skills_view, ...) dispatch normally.

  The enum's first value is pmBuild on purpose: TToolLoopConfig is a
  zero-initialised record, so callers that don't bother setting Mode
  land on the historical full-access behaviour. Plan mode is strictly
  opt-in, and so is Improve -- appended to the enum rather than
  inserted, so no existing ordinal shifts.

    pmImprove           -- full tool access, same as Build. What
                           changes is the SYSTEM PROMPT: it asks for a
                           measure / profile / change-one-thing /
                           re-measure loop, and for the numbers to be
                           reported at both ends. See
                           PasClaw.Agent.Prompt.BuildImproveModeSection.

                           Nothing is refused here, so there is no
                           dispatch gate to write. The mode is a
                           discipline the prompt imposes, which is
                           exactly why it belongs beside plan and build
                           rather than in a skill: it has to survive
                           the whole session, not one turn.

  Mode plumbing per surface (PR #290):

    pasclaw agent --mode plan|build|improve|improve   process-global
    pasclaw tui                           Tab key cycles when chat
                                          focused; status bar shows
                                          [mode: plan|build|improve]
    /v1/chat/completions, /v1/chat,       per-request: optional `mode`
    /v1/responses                         field in the JSON body, default
                                          "build"

  Each request that enters RunToolLoop sets Cfg.Mode; the dispatch path
  consults it. There is NO process-global Mode getter for the gateway
  path on purpose -- two concurrent /v1/chat requests can run in
  different modes.

  System prompt: PasClaw.Agent.Prompt.BuildSystemPrompt adds a "PLAN
  MODE" block when Cfg.Mode = pmPlan, instructing the model not to
  attempt mutating tools (which would refuse anyway). This is belt and
  braces; the dispatch gate is the authority.

  Subagents: `spawn`, `spawn_background` and `spawn_send` take a `mode`
  and pass the plan and SPACE gates themselves (they are mutating by
  category), because they carry the gate down: under a turn that is
  refusing mutating tools -- plan mode, or SPACE before its plan -- the
  child runs in plan mode whatever was asked. A child never gets more
  than the turn that starts it (PasClaw.Agent.Subagent.ResolveChildMode).
*)
unit PasClaw.Agent.Mode;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils;

type
  (* pmImprove is BUILD with a method.

     Plan and Build differ in what the agent may DO -- the dispatch
     gate refuses mutating tools under pmPlan. Improve differs in how
     it goes about it: every tool works exactly as in Build, and what
     changes is the system prompt, which asks for the loop the mode is
     named after.

       benchmark   get a number before touching anything
       profile     find where the cost actually is
       improve     change ONE thing
       verify      re-run the same measurement
       research    when the profile does not suggest a fix

     That is a discipline, not a capability, which is why it needed a
     mode rather than a tool. The failure it exists to prevent is the
     one agents are best at: changing code that looks slow, declaring
     it faster, and never measuring either end.

     pmSpace is Search -> Plan -> Assert -> Code -> Evaluate
     (docs/space-mode-plan.md): the shared skeleton of the TDD-style
     skillsets, as a mode. Where Improve optimises existing behaviour
     against a measurement taken first, Space builds NEW behaviour
     against an assertion written before the code exists -- red ->
     green of a check that was not there before. Its one mechanical
     rule lives in the dispatch path: mutating tools are refused until
     plan_write has been called (or workspace/PLAN.md already exists,
     the resume case). Assert stays prompt-level because "test ran red
     first" is not robustly detectable across languages from inside
     the tool loop; the prompt demands quoted red output instead.
     Appended to the enum, never inserted -- same ordinal rule as
     Improve. *)
  TPasClawMode = (pmBuild, pmPlan, pmImprove, pmSpace);

const
  (* What SPACE stands for. The name is an acronym, so it is written in
     capitals wherever a person or the model reads it (ModeLabel), with
     this expansion beside it where the mode is explained. The value on
     the wire, in config and on the command line stays "space"
     (ModeName), and ParseMode takes either spelling. *)
  SpaceExpansion = 'Search, Plan, Assert, Code, Evaluate';

{ The wire / config / CLI value: build, plan, improve, space. }
function ModeName(M: TPasClawMode): string;
{ The name as shown: Build, Plan, Improve, SPACE. }
function ModeLabel(M: TPasClawMode): string;
{ For a line that shows the modes in lower case (the TUI's badge and
  flashes): build, plan, improve, SPACE. }
function ModeShown(M: TPasClawMode): string;
function ParseMode(const S: string; out M: TPasClawMode): Boolean;
function CycleMode(M: TPasClawMode): TPasClawMode;

(* Parse the "mode" field out of a chat-request JSON body. Default
   pmBuild when absent / blank / unparseable -- the gateway treats
   "no mode field" as the historical full-access behaviour so existing
   OpenAI-compatible clients that don't know about plan mode keep
   working unchanged. *)
function ParseModeFromBody(const Body: string): TPasClawMode;

(* Human-readable refusal a tool dispatcher returns when a mutating
   tool fires under pmPlan. Caller can prefix with whatever framing
   suits its surface; the message itself names the tool + how to
   switch. *)
function PlanModeRefusal(const ToolName: string): string;

(* Refusal for a mutating tool fired under pmSpace before the plan is
   written. Unlike the plan-mode refusal this one is an unlock recipe,
   not a mode switch: the same session may run the tool the moment
   plan_write has been called. *)
function SpaceModeRefusal(const ToolName: string): string;

implementation

uses
  PasClaw.JSON;

function ModeName(M: TPasClawMode): string;
begin
  case M of
    pmBuild:   Result := 'build';
    pmPlan:    Result := 'plan';
    pmImprove: Result := 'improve';
    pmSpace:   Result := 'space';
  else
    Result := 'build';
  end;
end;

function ModeLabel(M: TPasClawMode): string;
begin
  case M of
    pmPlan:    Result := 'Plan';
    pmImprove: Result := 'Improve';
    pmSpace:   Result := 'SPACE';
  else
    Result := 'Build';
  end;
end;

function ModeShown(M: TPasClawMode): string;
begin
  if M = pmSpace then Result := 'SPACE'
  else Result := ModeName(M);
end;

function ParseMode(const S: string; out M: TPasClawMode): Boolean;
var
  L: string;
begin
  L := LowerCase(Trim(S));
  if (L = '') or (L = 'build') or (L = 'b') then
  begin
    M := pmBuild; Result := True;
  end
  else if (L = 'plan') or (L = 'p') or (L = 'read-only') or (L = 'readonly') then
  begin
    M := pmPlan; Result := True;
  end
  { "research" and "auto" are accepted because they are what people
    reach for when describing this loop, and a mode you cannot name is
    a mode you will not use. "improve" is the canonical spelling:
    research is one step of the loop, and "auto" says nothing about
    what it does. }
  else if (L = 'improve') or (L = 'i') or (L = 'research')
          or (L = 'auto') or (L = 'optimize') or (L = 'optimise') then
  begin
    M := pmImprove; Result := True;
  end
  { "tdd" and "spec" are what people reach for when describing this
    loop -- same reasoning as improve's aliases. "space" is canonical:
    the acronym is the loop (Search, Plan, Assert, Code, Evaluate). }
  else if (L = 'space') or (L = 's') or (L = 'tdd') or (L = 'spec') then
  begin
    M := pmSpace; Result := True;
  end
  else
  begin
    M := pmBuild; Result := False;
  end;
end;

function CycleMode(M: TPasClawMode): TPasClawMode;
begin
  { build -> plan -> improve -> space -> build. Plan sits next to
    Build because swapping those two is the common move; a stray Tab
    from Build lands on the read-only mode rather than one that
    edits. }
  case M of
    pmBuild:   Result := pmPlan;
    pmPlan:    Result := pmImprove;
    pmImprove: Result := pmSpace;
    pmSpace:   Result := pmBuild;
  else
    Result := pmBuild;
  end;
end;

function ParseModeFromBody(const Body: string): TPasClawMode;
var
  O: TJsonObject;
  M: TPasClawMode;
begin
  Result := pmBuild;
  if Trim(Body) = '' then Exit;
  try
    O := TJsonObject.Parse(Body);
  except
    { Malformed JSON -- treat as absent mode and let the existing
      body-parse error path (in the gateway handler) surface the real
      problem. We don't want a bad-JSON exception leaking out of a
      best-effort field lookup. }
    Exit;
  end;
  if O = nil then Exit;
  try
    if ParseMode(O.GetStr('mode', ''), M) then Result := M;
  finally
    O.Free;
  end;
end;

function PlanModeRefusal(const ToolName: string): string;
begin
  Result := 'refused: tool "' + ToolName + '" needs build mode (this tool ' +
            'writes files or executes commands). Switch to build mode and ' +
            'retry: TUI Tab key | CLI --mode build | web UI mode toggle.';
end;

function SpaceModeRefusal(const ToolName: string): string;
begin
  Result := 'refused: SPACE mode -- write the plan first. Tool "' + ToolName +
            '" mutates state, and in SPACE mode mutating tools unlock only ' +
            'after the plan exists: finish Searching, then call plan_write ' +
            'with the plan (checkable steps, each with its assertion). ' +
            'After plan_write succeeds, retry this tool.';
end;

end.
