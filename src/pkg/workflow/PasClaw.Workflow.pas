(*
  PasClaw.Workflow - the workflow engine: a DAG of tool calls with typed data
  flowing along edges. Built for chaining MCP tools (e.g. Replicate
  generate -> upscale), but tool-agnostic.

  A workflow is JSON:

    {
      "id": "gen_upscale",
      "name": "gen_upscale",              // -> registers workflow_gen_upscale
      "description": "generate then upscale",
      "inputs": [ {"name":"prompt","type":"string","required":true} ],
      "nodes": [
        {"id":"gen","tool":"replicate",
         "args":{"version":"<id>","input":{"prompt":"{{inputs.prompt}}"}}},
        {"id":"up","tool":"replicate",
         "args":{"version":"<id>","input":{"image":"{{nodes.gen}}"}}}
      ],
      "edges": [ {"from":"gen","to":"up"} ]
    }

  The "replicate" node is sugar: it creates the prediction, polls until done,
  and lifts the result URL into the node's output -- so a bare {{nodes.gen}}
  downstream is the image URL, with no create/get/await/selector wiring.

  Templates in a node's args:
    {{inputs.NAME}}            - a workflow input value
    {{nodes.ID}}               - an upstream node's output (its text/URL)
    {{nodes.ID.SELECTOR}}      - a value pulled from an upstream node's raw
                                 result JSON via a dotted/[i] selector, e.g.
                                 output[0] or content[0].text

  Two more sugar nodes work PasClaw's own desktop (the ui_tree / ui_click /
  ui_type tools), and both expand into the await machinery below:
    "wait_for"  polls ui_tree until a control (name / role / window) is
                present, or gone, with an interval and a timeout;
    "expect"    checks once: a control on the screen (the same matcher), or
                a value ("actual" against "equals" / "contains"), failing
                the run with a message when it does not hold.

  Execution is a topological walk. Dependencies come from BOTH explicit edges
  AND {{nodes.ID..}} references, so ordering is correct even if an edge was
  omitted. Each node calls an INJECTED TWorkflowToolCaller -- production wires
  it to the MCP bridge (MCPCallStructured); tests pass a stub, so the engine is
  exercised with zero live network.
*)
unit PasClaw.Workflow;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

type
  TWorkflowInput = record
    Name: string;
    InputType: string;   { "string" | "number" | ... (advisory in v1) }
    Required: Boolean;
  end;

  (* A declared workflow OUTPUT (the "Output box"): a named field whose value is
     a double-brace template into the run's inputs / node results, e.g.
     value = "{{nodes.animate.output[0]}}". Turns a workflow into a function with
     a typed return -- RunWorkflow's caller gets {name: value} instead of a blob
     of every node result. *)
  TWorkflowOutput = record
    Name: string;
    ValueTemplate: string;  (* nodes.ID.selector / inputs.NAME template, or literal *)
    OutputType: string;     (* "string" | "number" | ... (advisory) *)
  end;

  { Optional poll-until-done step for async tools. Many tools (e.g. Replicate's
    create_prediction) return a PENDING handle immediately, not the final
    output. When Enabled, after the node's tool call the engine repeatedly calls
    PollTool until the status field reaches a terminal state, and the node's
    result becomes the last poll response (so downstream selectors read the
    completed output). Fully tool-agnostic -- nothing here is Replicate-specific.
    In PollArgsJSON, the self.* template kind refers to the node's own initial
    (create) result. }
  (* What a "wait_for" / "expect" step looks for in ui_tree's text: a control
     line (role "name" at x,y wxh [value="..."] flags), by role and/or name,
     optionally only in windows whose title contains Window, optionally only
     when its value (a text box's value=, else its name) equals / contains a
     text. Synthesised by the engine from the step's args; never stored. *)
  TWorkflowUiMatch = record
    Enabled: Boolean;
    Role, Name, Window: string;
    Exact: Boolean;            { the whole name (ignoring case), not a part }
    HasEquals, HasContains: Boolean;
    Equals, Contains: string;
  end;

  TWorkflowAwait = record
    Enabled: Boolean;
    PollTool: string;          { tool to poll, e.g. replicate__get_predictions }
    PollArgsJSON: string;      { poll args template; self.* = the create result }
    StatusSelector: string;    { dotted/[i] path to the status field in a poll result }
    Success: array of string;  { statuses that mean done }
    Failure: array of string;  { statuses that mean failed }
    IntervalMs: Integer;       { delay between polls (0 = no sleep) }
    TimeoutMs: Integer;        { give up after this much accumulated interval }
    OutputSelector: string;    { after a successful poll, extract this dotted/[i]
                                 path from the final result into the node's Text
                                 so a bare node reference downstream yields the
                                 output (non-fatal: unresolved leaves Text as-is) }
    (* Set only by the wait_for / expect sugar: the poll's status is then
       "present" or "gone", read from the poll tool's TEXT with Match instead
       of from its JSON with StatusSelector. Once = look a single time (an
       expect) rather than until the timeout; FailNote is the author's own
       message for that failure. *)
    Match: TWorkflowUiMatch;
    Once: Boolean;
    FailNote: string;
  end;

  TWorkflowNode = record
    Id: string;
    Tool: string;
    ArgsJSON: string;    { args object as a JSON string, with double-brace templates }
    Await: TWorkflowAwait;
    X, Y: Integer;       { canvas position for the editor; -1 = unset (auto-layout) }
  end;

  TWorkflowEdge = record
    FromId: string;
    ToId: string;
  end;

  { One feedback mapping for a loop: after a pass, the named OUTPUT's value is
    written into the named INPUT for the next pass. }
  TWorkflowFeedback = record
    OutputName: string;
    InputName: string;
  end;

  (* Bounded looping (Phase 3). When Enabled, RunWorkflowRepeated re-runs the
     whole DAG up to MaxIterations times; after each pass it feeds declared
     outputs back into inputs via Feedback, and stops early when UntilTemplate
     resolves to a "done" value (true/yes/done/1/stop/complete). MaxIterations is
     a hard cap so the loop always terminates. Empty/Disabled = single pass. *)
  TWorkflowLoop = record
    Enabled: Boolean;
    MaxIterations: Integer;
    UntilTemplate: string;
    Feedback: array of TWorkflowFeedback;
  end;

  TWorkflowSpec = record
    Id: string;
    Name: string;
    Description: string;
    { Where a run's resolved outputs are written, relative to the workspace.
      Empty means the default workflows/<id>. The writer canonicalises and
      REFUSES anything that escapes the workspace -- the value arrives from
      clients. }
    OutputDir: string;
    { The editors' layout state (pan, IN/OUT box positions) as a raw JSON
      object -- carried opaquely so the store's parse -> serialize round trip
      (SaveWorkflow rebuilds the document from this record) cannot erase a
      layout the client saved. The engine never interprets it; new UI fields
      cost no engine change. Empty = absent. }
    UiJSON: string;
    Inputs: array of TWorkflowInput;
    Outputs: array of TWorkflowOutput;
    Nodes: array of TWorkflowNode;
    Edges: array of TWorkflowEdge;
    Loop: TWorkflowLoop;
  end;

  { Result of running one node. }
  TWorkflowNodeResult = record
    NodeId: string;
    Tool: string;
    Ok: Boolean;
    Text: string;        { flattened tool text }
    JSON: string;        { raw result object JSON (selector source) }
    Error: string;
  end;
  TWorkflowNodeResultArray = array of TWorkflowNodeResult;

  { Injected tool invoker. Production: MCPCallStructured. Tests: a stub. }
  TWorkflowToolCaller = function(const ToolName, ArgsJSON: string;
    out ResultText, ResultJSON, ErrMsg: string): Boolean of object;

  { Plain-procedure variant so a non-method function can be injected too. }
  TWorkflowToolCallerFn = function(const ToolName, ArgsJSON: string;
    out ResultText, ResultJSON, ErrMsg: string): Boolean;

const
  { The reserved step names of the UI sugar, and the tool they read with. }
  WorkflowStepWaitFor = 'wait_for';
  WorkflowStepExpect  = 'expect';
  WorkflowUiTreeTool  = 'ui_tree';
  WorkflowUiPresent   = 'present';
  WorkflowUiGone      = 'gone';

(* Is this node a wait_for / expect step? CallsTool is then the registered
   tool the engine calls for it: ui_tree, or '' for an expect that only
   compares a value ("actual") and calls nothing. For read-only
   classification, validation and the export's requirements. *)
function WorkflowUiStep(const Node: TWorkflowNode; out CallsTool: string): Boolean;

(* ui_tree's text against a match: WorkflowUiPresent when a control line
   fits, else WorkflowUiGone. Seen is the fitting line (trimmed); when the
   control is there but its value is not the one asked for, Seen is that
   control's line, so a message can say what it holds instead. *)
function UiTreeMatch(const TreeText: string; const M: TWorkflowUiMatch;
  out Seen, SeenValue: string): string;

{ Parse a workflow spec from JSON. Returns False (with Err) on malformed JSON
  or a missing required field (name/nodes). }
function ParseWorkflow(const JSON: string; out Spec: TWorkflowSpec; out Err: string): Boolean;

{ Serialize back to canonical JSON (for the store). }
function WorkflowToJSON(const Spec: TWorkflowSpec): string;

{ Validate structure. ToolExists may be nil (skips the tool-existence check --
  useful before the registry is built). Returns True + empty Errors when valid;
  otherwise False and Errors holds one line per problem. }
function ValidateWorkflow(const Spec: TWorkflowSpec;
  ToolExists: TWorkflowToolCallerFn; out Errors: string): Boolean;

{ Evaluate a dotted/[i] selector against a JSON value string. Supports
  key.key, key[i], and chains (structuredContent.output[0].url). Returns the
  leaf as an unquoted string (objects/arrays come back as their JSON). False
  when the path does not resolve. }
function EvalSelector(const JSON, Selector: string; out Value: string): Boolean;

{ Normalize an MCP tool result to its payload object for selector use. MCP
  servers return a tool's data three ways: as top-level JSON, under
  structuredContent, or (Replicate) as a JSON STRING inside a text content
  block. When the flattened Text is itself a JSON object, that IS the payload,
  so return it -- otherwise id/status/output live buried in content[].text and
  selectors like self.id never resolve. Falls back to RawJSON. }
function UnwrapResult(const RawJSON, Text: string): string;

{ Resolve inputs.* / nodes.* double-brace templates in ArgsTemplate against the
  provided input values and prior node results. Missing references become an
  error (Err set, Result=False) rather than a silent empty string. }
function ResolveArgs(const ArgsTemplate, InputsJSON: string;
  const Prior: TWorkflowNodeResultArray; out Resolved, Err: string): Boolean; overload;
{ Variant that also resolves the self.* template kind against SelfJSON (a node's
  own create result), used by the await poll loop. }
function ResolveArgs(const ArgsTemplate, InputsJSON, SelfJSON: string;
  const Prior: TWorkflowNodeResultArray; out Resolved, Err: string): Boolean; overload;

{ Topologically order the node ids using edges + node-reference templates.
  False (with Err) on a cycle or an edge to an unknown node. }
function TopoOrder(const Spec: TWorkflowSpec; out Order: TStringList; out Err: string): Boolean;

{ Resolve the workflow's declared Outputs[] against the run's inputs + node
  results into a JSON object of name -> value. Returns an empty object when none
  are declared. Best-effort: an output whose template doesn't resolve becomes an
  empty string rather than failing the whole run.

  The second overload also returns, via ResolveErrs, an sLineBreak-joined list of
  "<name>: <reason>" for each output that failed to resolve -- so a mistyped
  selector surfaces as a visible error instead of a silent empty value. }
function ResolveWorkflowOutputs(const Spec: TWorkflowSpec; const InputsJSON: string;
  const Results: TWorkflowNodeResultArray): string; overload;
function ResolveWorkflowOutputs(const Spec: TWorkflowSpec; const InputsJSON: string;
  const Results: TWorkflowNodeResultArray; out ResolveErrs: string): string; overload;

{ Run the whole workflow. InputsJSON is an object of input name -> value.
  Executes nodes in topo order, resolving each node's args from prior results,
  calling Caller per node. Stops at the first node error (fail-fast). Returns
  the per-node results (in execution order) regardless; Ok is False if any node
  failed or setup errored. }
function RunWorkflow(const Spec: TWorkflowSpec; const InputsJSON: string;
  Caller: TWorkflowToolCallerFn; out Results: TWorkflowNodeResultArray;
  out Err: string): Boolean;

{ Run a workflow honouring Spec.Loop: a single RunWorkflow pass when looping is
  off, otherwise re-run up to Loop.MaxIterations, feeding declared outputs back
  into inputs (Loop.Feedback) between passes and stopping early on the
  until-condition. Returns the LAST pass's Results. Callers that want looping
  use this instead of RunWorkflow directly. }
function RunWorkflowRepeated(const Spec: TWorkflowSpec; const InputsJSON: string;
  Caller: TWorkflowToolCallerFn; out Results: TWorkflowNodeResultArray;
  out Err: string): Boolean;

implementation

uses
  PasClaw.JSON;

{ ---------- parse / serialize ---------- }

procedure ParseAwait(AObj: TJsonObject; out A: TWorkflowAwait);
var SArr: TJsonArray; ArgsObj: TJsonObject; k: Integer;
begin
  A.Enabled := False;
  A.PollTool := '';
  A.PollArgsJSON := '{}';
  A.StatusSelector := 'status';
  A.IntervalMs := 2000;
  A.TimeoutMs := 300000;
  A.OutputSelector := '';
  A.Match := Default(TWorkflowUiMatch);
  A.Once := False;
  A.FailNote := '';
  SetLength(A.Success, 0);
  SetLength(A.Failure, 0);
  if AObj = nil then Exit;
  A.Enabled := True;
  A.PollTool := AObj.GetStr('tool', '');
  ArgsObj := AObj.ChildObject('args');
  if ArgsObj <> nil then A.PollArgsJSON := ArgsObj.ToJSON;
  A.StatusSelector := AObj.GetStr('status_selector', 'status');
  A.OutputSelector := AObj.GetStr('output_selector', '');
  A.IntervalMs := AObj.GetInt('interval_ms', 2000);
  A.TimeoutMs  := AObj.GetInt('timeout_ms', 300000);
  SArr := AObj.ChildArray('success');
  if SArr <> nil then
    for k := 0 to SArr.Count - 1 do
    begin SetLength(A.Success, Length(A.Success) + 1); A.Success[High(A.Success)] := SArr.ItemStr(k, ''); end;
  SArr := AObj.ChildArray('failure');
  if SArr <> nil then
    for k := 0 to SArr.Count - 1 do
    begin SetLength(A.Failure, Length(A.Failure) + 1); A.Failure[High(A.Failure)] := SArr.ItemStr(k, ''); end;
  if Length(A.Success) = 0 then begin SetLength(A.Success, 1); A.Success[0] := 'succeeded'; end;
  if Length(A.Failure) = 0 then begin SetLength(A.Failure, 2); A.Failure[0] := 'failed'; A.Failure[1] := 'canceled'; end;
end;

function ParseWorkflow(const JSON: string; out Spec: TWorkflowSpec; out Err: string): Boolean;
var
  Root, NObj: TJsonObject;
  NArr, EArr, IArr: TJsonArray;
  i: Integer;
  ArgsObj: TJsonObject;
begin
  Result := False;
  Err := '';
  FillChar(Spec, SizeOf(Spec), 0);
  SetLength(Spec.Inputs, 0); SetLength(Spec.Nodes, 0); SetLength(Spec.Edges, 0);
  try
    Root := TJsonObject.Parse(JSON);
  except
    on E: Exception do begin Err := 'invalid workflow JSON: ' + E.Message; Exit; end;
  end;
  if Root = nil then begin Err := 'invalid workflow JSON'; Exit; end;
  try
    Spec.Id          := Root.GetStr('id', '');
    Spec.Name        := Trim(Root.GetStr('name', ''));
    Spec.Description := Root.GetStr('description', '');
    Spec.OutputDir   := Trim(Root.GetStr('output_dir', ''));
    ArgsObj := Root.ChildObject('ui');
    if ArgsObj <> nil then Spec.UiJSON := ArgsObj.ToJSON;
    if Spec.Id = '' then Spec.Id := Spec.Name;
    if Spec.Name = '' then begin Err := 'workflow: "name" is required'; Exit; end;

    IArr := Root.ChildArray('inputs');
    if IArr <> nil then
      for i := 0 to IArr.Count - 1 do
      begin
        NObj := IArr.ItemObject(i);
        if NObj = nil then Continue;
        SetLength(Spec.Inputs, Length(Spec.Inputs) + 1);
        Spec.Inputs[High(Spec.Inputs)].Name      := NObj.GetStr('name', '');
        Spec.Inputs[High(Spec.Inputs)].InputType := NObj.GetStr('type', 'string');
        Spec.Inputs[High(Spec.Inputs)].Required  := NObj.GetBool('required', False);
      end;

    IArr := Root.ChildArray('outputs');
    if IArr <> nil then
      for i := 0 to IArr.Count - 1 do
      begin
        NObj := IArr.ItemObject(i);
        if NObj = nil then Continue;
        SetLength(Spec.Outputs, Length(Spec.Outputs) + 1);
        Spec.Outputs[High(Spec.Outputs)].Name          := NObj.GetStr('name', '');
        Spec.Outputs[High(Spec.Outputs)].ValueTemplate := NObj.GetStr('value', '');
        Spec.Outputs[High(Spec.Outputs)].OutputType    := NObj.GetStr('type', 'string');
      end;

    ArgsObj := Root.ChildObject('loop');
    if ArgsObj <> nil then
    begin
      Spec.Loop.Enabled       := True;
      Spec.Loop.MaxIterations := ArgsObj.GetInt('max', 1);
      Spec.Loop.UntilTemplate := ArgsObj.GetStr('until', '');
      IArr := ArgsObj.ChildArray('feedback');
      if IArr <> nil then
        for i := 0 to IArr.Count - 1 do
        begin
          NObj := IArr.ItemObject(i);
          if NObj = nil then Continue;
          SetLength(Spec.Loop.Feedback, Length(Spec.Loop.Feedback) + 1);
          Spec.Loop.Feedback[High(Spec.Loop.Feedback)].OutputName := NObj.GetStr('output', '');
          Spec.Loop.Feedback[High(Spec.Loop.Feedback)].InputName  := NObj.GetStr('input', '');
        end;
    end;

    NArr := Root.ChildArray('nodes');
    if NArr <> nil then
      for i := 0 to NArr.Count - 1 do
      begin
        NObj := NArr.ItemObject(i);
        if NObj = nil then Continue;
        SetLength(Spec.Nodes, Length(Spec.Nodes) + 1);
        Spec.Nodes[High(Spec.Nodes)].Id   := NObj.GetStr('id', '');
        Spec.Nodes[High(Spec.Nodes)].Tool := NObj.GetStr('tool', '');
        ArgsObj := NObj.ChildObject('args');
        if ArgsObj <> nil then
          Spec.Nodes[High(Spec.Nodes)].ArgsJSON := ArgsObj.ToJSON
        else
          Spec.Nodes[High(Spec.Nodes)].ArgsJSON := '{}';
        ParseAwait(NObj.ChildObject('await'), Spec.Nodes[High(Spec.Nodes)].Await);
        Spec.Nodes[High(Spec.Nodes)].X := NObj.GetInt('x', -1);
        Spec.Nodes[High(Spec.Nodes)].Y := NObj.GetInt('y', -1);
      end;

    EArr := Root.ChildArray('edges');
    if EArr <> nil then
      for i := 0 to EArr.Count - 1 do
      begin
        NObj := EArr.ItemObject(i);
        if NObj = nil then Continue;
        SetLength(Spec.Edges, Length(Spec.Edges) + 1);
        Spec.Edges[High(Spec.Edges)].FromId := NObj.GetStr('from', '');
        Spec.Edges[High(Spec.Edges)].ToId   := NObj.GetStr('to', '');
      end;

    if Length(Spec.Nodes) = 0 then begin Err := 'workflow: at least one node is required'; Exit; end;
    Result := True;
  finally
    Root.Free;
  end;
end;

function AwaitToJSON(const A: TWorkflowAwait): string;
var O: TJsonObject; SArr: TJsonArray; k: Integer;
begin
  O := TJsonObject.Create;
  try
    O.PutStr('tool', A.PollTool);
    O.PutRaw('args', A.PollArgsJSON);
    O.PutStr('status_selector', A.StatusSelector);
    if A.OutputSelector <> '' then O.PutStr('output_selector', A.OutputSelector);
    O.PutInt('interval_ms', A.IntervalMs);
    O.PutInt('timeout_ms', A.TimeoutMs);
    SArr := TJsonArray.Create;
    for k := 0 to High(A.Success) do SArr.AddStr(A.Success[k]);
    O.PutArray('success', SArr);
    SArr := TJsonArray.Create;
    for k := 0 to High(A.Failure) do SArr.AddStr(A.Failure[k]);
    O.PutArray('failure', SArr);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function WorkflowToJSON(const Spec: TWorkflowSpec): string;
var
  Root, O, O2: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('id', Spec.Id);
    Root.PutStr('name', Spec.Name);
    Root.PutStr('description', Spec.Description);
    if Spec.OutputDir <> '' then Root.PutStr('output_dir', Spec.OutputDir);
    { layout state, carried opaquely -- see the field's comment }
    if Spec.UiJSON <> '' then Root.PutRaw('ui', Spec.UiJSON);

    Arr := TJsonArray.Create;
    for i := 0 to High(Spec.Inputs) do
    begin
      O := TJsonObject.Create;
      O.PutStr('name', Spec.Inputs[i].Name);
      O.PutStr('type', Spec.Inputs[i].InputType);
      O.PutBool('required', Spec.Inputs[i].Required);
      Arr.AddObject(O);
    end;
    Root.PutArray('inputs', Arr);

    Arr := TJsonArray.Create;
    for i := 0 to High(Spec.Outputs) do
    begin
      O := TJsonObject.Create;
      O.PutStr('name', Spec.Outputs[i].Name);
      O.PutStr('value', Spec.Outputs[i].ValueTemplate);
      O.PutStr('type', Spec.Outputs[i].OutputType);
      Arr.AddObject(O);
    end;
    Root.PutArray('outputs', Arr);

    Arr := TJsonArray.Create;
    for i := 0 to High(Spec.Nodes) do
    begin
      O := TJsonObject.Create;
      O.PutStr('id', Spec.Nodes[i].Id);
      O.PutStr('tool', Spec.Nodes[i].Tool);
      O.PutRaw('args', Spec.Nodes[i].ArgsJSON);
      if Spec.Nodes[i].Await.Enabled then
        O.PutRaw('await', AwaitToJSON(Spec.Nodes[i].Await));
      if Spec.Nodes[i].X >= 0 then O.PutInt('x', Spec.Nodes[i].X);
      if Spec.Nodes[i].Y >= 0 then O.PutInt('y', Spec.Nodes[i].Y);
      Arr.AddObject(O);
    end;
    Root.PutArray('nodes', Arr);

    Arr := TJsonArray.Create;
    for i := 0 to High(Spec.Edges) do
    begin
      O := TJsonObject.Create;
      O.PutStr('from', Spec.Edges[i].FromId);
      O.PutStr('to', Spec.Edges[i].ToId);
      Arr.AddObject(O);
    end;
    Root.PutArray('edges', Arr);

    if Spec.Loop.Enabled then
    begin
      O := TJsonObject.Create;
      O.PutInt('max', Spec.Loop.MaxIterations);
      if Spec.Loop.UntilTemplate <> '' then O.PutStr('until', Spec.Loop.UntilTemplate);
      Arr := TJsonArray.Create;
      for i := 0 to High(Spec.Loop.Feedback) do
      begin
        O2 := TJsonObject.Create;
        O2.PutStr('output', Spec.Loop.Feedback[i].OutputName);
        O2.PutStr('input',  Spec.Loop.Feedback[i].InputName);
        Arr.AddObject(O2);
      end;
      O.PutArray('feedback', Arr);
      Root.PutRaw('loop', O.ToJSON);
      O.Free;
    end;

    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

{ ---------- template scanning ---------- }

{ Enumerate double-brace placeholders in S, returning the inner text of each. }
procedure ScanPlaceholders(const S: string; Out_: TStringList);
var
  i, n: Integer;
  Inner: string;
begin
  i := 1; n := Length(S);
  while i < n do
  begin
    if (S[i] = '{') and (S[i + 1] = '{') then
    begin
      Inner := '';
      Inc(i, 2);
      while (i < n) and not ((S[i] = '}') and (S[i + 1] = '}')) do
      begin
        Inner := Inner + S[i];
        Inc(i);
      end;
      if (i < n) and (S[i] = '}') and (S[i + 1] = '}') then
      begin
        Out_.Add(Trim(Inner));
        Inc(i, 2);
      end;
    end
    else
      Inc(i);
  end;
end;

{ ---------- selector eval ---------- }

{ Split a selector into accessors. "structuredContent.output[0].url" ->
  ["structuredContent","output","#0","url"] where "#N" marks an array index. }
procedure SplitSelector(const Selector: string; Out_: TStringList);
var
  i, n: Integer;
  Tok, Num: string;
begin
  i := 1; n := Length(Selector);
  Tok := '';
  while i <= n do
  begin
    case Selector[i] of
      '.':
        begin
          if Tok <> '' then begin Out_.Add(Tok); Tok := ''; end;
          Inc(i);
        end;
      '[':
        begin
          if Tok <> '' then begin Out_.Add(Tok); Tok := ''; end;
          Inc(i);
          Num := '';
          while (i <= n) and (Selector[i] <> ']') do begin Num := Num + Selector[i]; Inc(i); end;
          if (i <= n) and (Selector[i] = ']') then Inc(i);
          Out_.Add('#' + Trim(Num));
        end;
    else
      begin Tok := Tok + Selector[i]; Inc(i); end;
    end;
  end;
  if Tok <> '' then Out_.Add(Tok);
end;

function EvalSelector(const JSON, Selector: string; out Value: string): Boolean;
var
  Steps: TStringList;
  Cur: string;
  i, Idx: Integer;
  Obj: TJsonObject;
  Arr: TJsonArray;
  Child: TJsonObject;
  ChildArr: TJsonArray;
  Step, Leaf: string;
  Consumed: Boolean;
begin
  Result := False;
  Value := '';
  Steps := TStringList.Create;
  try
    SplitSelector(Selector, Steps);
    if Steps.Count = 0 then Exit;
    Cur := JSON;
    { Tolerance: agent-authored selectors (and stale examples) often lead with
      "structuredContent." even though the node output is already the unwrapped
      top-level payload -- Replicate returns id/status/output at the TOP level
      (see PlanNode + UnwrapResult), so the wrapper isn't there. If the object
      has no structuredContent key, drop that leading step and resolve the rest
      against the top level, so `structuredContent.output[0]` still finds
      `output[0]`. Only strips when absent, so builds that DO wrap are untouched. }
    if (Steps.Count >= 1) and (Steps[0] = 'structuredContent') then
    begin
      try Obj := TJsonObject.Parse(Cur); except Obj := nil; end;
      if Obj <> nil then
      try
        if not Obj.Has('structuredContent') then Steps.Delete(0);
      finally
        Obj.Free;
      end;
      if Steps.Count = 0 then Exit;
    end;
    for i := 0 to Steps.Count - 1 do
    begin
      Step := Steps[i];
      Consumed := False;
      if (Step <> '') and (Step[1] = '#') then
      begin
        { array index }
        Idx := StrToIntDef(Copy(Step, 2, MaxInt), -1);
        if Idx < 0 then Exit;
        try Arr := TJsonArray.Parse(Cur); except Arr := nil; end;
        if Arr = nil then Exit;
        try
          if Idx >= Arr.Count then Exit;
          Child := Arr.ItemObject(Idx);
          if Child <> nil then begin Cur := Child.ToJSON; Consumed := True; end
          else
          begin
            ChildArr := Arr.ItemArray(Idx);
            if ChildArr <> nil then begin Cur := ChildArr.ToJSON; Consumed := True; end
            else begin Leaf := Arr.ItemStr(Idx, #0); Cur := Leaf; Consumed := True; end;
          end;
        finally
          Arr.Free;
        end;
      end
      else
      begin
        { object key }
        try Obj := TJsonObject.Parse(Cur); except Obj := nil; end;
        if Obj = nil then Exit;
        try
          if not Obj.Has(Step) then Exit;
          Child := Obj.ChildObject(Step);
          if Child <> nil then begin Cur := Child.ToJSON; Consumed := True; end
          else
          begin
            ChildArr := Obj.ChildArray(Step);
            if ChildArr <> nil then begin Cur := ChildArr.ToJSON; Consumed := True; end
            else begin Leaf := Obj.GetStr(Step, #0); Cur := Leaf; Consumed := True; end;
          end;
        finally
          Obj.Free;
        end;
      end;
      if not Consumed then Exit;
    end;
    if Cur = #0 then Exit;   { GetStr/ItemStr sentinel for a wrong-typed scalar }
    Value := Cur;
    Result := True;
  finally
    Steps.Free;
  end;
end;

{ ---------- template resolution ---------- }

function FindNodeResult(const Prior: TWorkflowNodeResultArray; const Id: string;
  out R: TWorkflowNodeResult): Boolean;
var i: Integer;
begin
  Result := False;
  for i := 0 to High(Prior) do
    if Prior[i].NodeId = Id then
    begin R := Prior[i]; Exit(True); end;
end;

(* An input's value as the text a template puts in. A string is itself. A
   number or true / false is its JSON text ("2", "true"): the typed string
   getter answers its default for those, so an input a caller sent as a
   number -- which a wf_<id> tool's schema invites for an integer or boolean
   input -- used to arrive as nothing. null is empty. *)
function InputText(Inputs: TJsonObject; const Name: string): string;
var Raw: string;
begin
  Raw := Trim(Inputs.GetRaw(Name, ''));
  if (Raw <> '') and (Raw[1] = '"') then Result := Inputs.GetStr(Name, '')
  else if Raw = 'null' then Result := ''
  else Result := Raw;
end;

function ResolveArgs(const ArgsTemplate, InputsJSON: string;
  const Prior: TWorkflowNodeResultArray; out Resolved, Err: string): Boolean;
begin
  Result := ResolveArgs(ArgsTemplate, InputsJSON, '', Prior, Resolved, Err);
end;

function ResolveArgs(const ArgsTemplate, InputsJSON, SelfJSON: string;
  const Prior: TWorkflowNodeResultArray; out Resolved, Err: string): Boolean;
var
  Placeholders: TStringList;
  i, Dot: Integer;
  Inner, Kind, Rest, Val, NodeId, Selector: string;
  Inputs: TJsonObject;
  NR: TWorkflowNodeResult;
begin
  Result := False;
  Err := '';
  Resolved := ArgsTemplate;
  Placeholders := TStringList.Create;
  Inputs := nil;
  try
    ScanPlaceholders(ArgsTemplate, Placeholders);
    if Placeholders.Count = 0 then begin Result := True; Exit; end;

    if InputsJSON <> '' then
      try Inputs := TJsonObject.Parse(InputsJSON); except Inputs := nil; end;

    for i := 0 to Placeholders.Count - 1 do
    begin
      Inner := Placeholders[i];
      Dot := Pos('.', Inner);
      if Dot = 0 then begin Err := Format('bad template "{{%s}}"', [Inner]); Exit; end;
      Kind := Copy(Inner, 1, Dot - 1);
      Rest := Copy(Inner, Dot + 1, MaxInt);

      if Kind = 'inputs' then
      begin
        if (Inputs = nil) or (not Inputs.Has(Rest)) then
        begin Err := Format('missing input "%s" for {{%s}}', [Rest, Inner]); Exit; end;
        Val := InputText(Inputs, Rest);
      end
      else if Kind = 'self' then
      begin
        if not EvalSelector(SelfJSON, Rest, Val) then
        begin Err := Format('{{%s}}: selector "%s" did not resolve in this node''s result',
                            [Inner, Rest]); Exit; end;
      end
      else if Kind = 'nodes' then
      begin
        Selector := '';
        NodeId := Rest;
        Dot := Pos('.', Rest);
        if Dot > 0 then
        begin
          NodeId   := Copy(Rest, 1, Dot - 1);
          Selector := Copy(Rest, Dot + 1, MaxInt);
        end;
        if not FindNodeResult(Prior, NodeId, NR) then
        begin Err := Format('{{%s}} references node "%s" that has not run', [Inner, NodeId]); Exit; end;
        if Selector = '' then
          Val := NR.Text
        else if not EvalSelector(NR.JSON, Selector, Val) then
        begin Err := Format('{{%s}}: selector "%s" did not resolve in node "%s" output',
                            [Inner, Selector, NodeId]); Exit; end;
      end
      else
      begin Err := Format('unknown template kind "%s" in {{%s}}', [Kind, Inner]); Exit; end;

      { Replace the literal double-brace occurrence with the JSON-escaped
        value. Placeholders sit inside JSON string literals, so escaping keeps
        the args valid JSON. }
      Resolved := StringReplace(Resolved, '{{' + Inner + '}}', JsonEscape(Val),
                                [rfReplaceAll]);
    end;
    Result := True;
  finally
    Placeholders.Free;
    Inputs.Free;
  end;
end;

{ ---------- topo order ---------- }

function NodeExists(const Spec: TWorkflowSpec; const Id: string): Boolean;
var i: Integer;
begin
  Result := False;
  for i := 0 to High(Spec.Nodes) do
    if Spec.Nodes[i].Id = Id then Exit(True);
end;

function TopoOrder(const Spec: TWorkflowSpec; out Order: TStringList; out Err: string): Boolean;
var
  n, i, j, Progress: Integer;
  Indeg: array of Integer;
  Dep: array of array of Boolean;   { Dep[a][b] = a depends on b }
  Done: array of Boolean;
  Placeholders: TStringList;
  Inner, NodeId: string;
  Dot, DepIdx: Integer;

  function IndexOfNode(const Id: string): Integer;
  var k: Integer;
  begin
    Result := -1;
    for k := 0 to High(Spec.Nodes) do
      if Spec.Nodes[k].Id = Id then Exit(k);
  end;

begin
  Result := False;
  Err := '';
  Order := TStringList.Create;
  n := Length(Spec.Nodes);
  SetLength(Dep, n, n);
  SetLength(Indeg, n);
  SetLength(Done, n);

  { edges: from -> to  means `to` depends on `from` }
  for i := 0 to High(Spec.Edges) do
  begin
    if not NodeExists(Spec, Spec.Edges[i].FromId) then
    begin Err := Format('edge from unknown node "%s"', [Spec.Edges[i].FromId]); Order.Free; Order := nil; Exit; end;
    if not NodeExists(Spec, Spec.Edges[i].ToId) then
    begin Err := Format('edge to unknown node "%s"', [Spec.Edges[i].ToId]); Order.Free; Order := nil; Exit; end;
    Dep[IndexOfNode(Spec.Edges[i].ToId)][IndexOfNode(Spec.Edges[i].FromId)] := True;
  end;

  { implicit deps from node-reference templates in each node's args }
  Placeholders := TStringList.Create;
  try
    for i := 0 to n - 1 do
    begin
      Placeholders.Clear;
      ScanPlaceholders(Spec.Nodes[i].ArgsJSON, Placeholders);
      for j := 0 to Placeholders.Count - 1 do
      begin
        Inner := Placeholders[j];
        if Copy(Inner, 1, 6) = 'nodes.' then
        begin
          NodeId := Copy(Inner, 7, MaxInt);
          Dot := Pos('.', NodeId);
          if Dot > 0 then NodeId := Copy(NodeId, 1, Dot - 1);
          DepIdx := IndexOfNode(NodeId);
          if DepIdx < 0 then
          begin Err := Format('node "%s" references unknown node "%s"', [Spec.Nodes[i].Id, NodeId]);
                Order.Free; Order := nil; Exit; end;
          if DepIdx = i then
          begin Err := Format('node "%s" references itself', [Spec.Nodes[i].Id]);
                Order.Free; Order := nil; Exit; end;
          Dep[i][DepIdx] := True;
        end;
      end;
    end;
  finally
    Placeholders.Free;
  end;

  for i := 0 to n - 1 do
  begin
    Indeg[i] := 0;
    for j := 0 to n - 1 do
      if Dep[i][j] then Inc(Indeg[i]);
  end;

  { Kahn: repeatedly emit a node with no unmet deps. }
  Progress := 0;
  while Progress < n do
  begin
    j := -1;
    for i := 0 to n - 1 do
      if (not Done[i]) and (Indeg[i] = 0) then begin j := i; Break; end;
    if j < 0 then
    begin Err := 'workflow has a cycle'; Order.Free; Order := nil; Exit; end;
    Done[j] := True;
    Order.Add(Spec.Nodes[j].Id);
    Inc(Progress);
    for i := 0 to n - 1 do
      if (not Done[i]) and Dep[i][j] then Dec(Indeg[i]);
  end;
  Result := True;
end;

{ ---------- UI sugar: wait_for / expect ---------- }

function ArgsHasKey(const ArgsJSON, Key: string): Boolean;
var O: TJsonObject;
begin
  Result := False;
  try O := TJsonObject.Parse(ArgsJSON); except O := nil; end;
  if O = nil then Exit;
  try Result := O.Has(Key); finally O.Free; end;
end;

(* A member read as text whatever its JSON type: a template leaves "true"
   or "500" as a STRING, and the typed getters differ between the two JSON
   backends on a string (one converts or raises, the other defaults). *)
function ArgLoose(O: TJsonObject; const Key: string): string;
begin
  Result := Trim(O.GetRaw(Key, ''));
  if (Length(Result) >= 2) and (Result[1] = '"') then
    Result := Trim(O.GetStr(Key, ''));
end;

function ArgFlag(O: TJsonObject; const Key: string): Boolean;
var V: string;
begin
  V := LowerCase(ArgLoose(O, Key));
  Result := (V = 'true') or (V = '1') or (V = 'yes');
end;

function WorkflowUiStep(const Node: TWorkflowNode; out CallsTool: string): Boolean;
var T: string;
begin
  CallsTool := '';
  T := LowerCase(Trim(Node.Tool));
  Result := (T = WorkflowStepWaitFor) or (T = WorkflowStepExpect);
  if not Result then Exit;
  if (T = WorkflowStepExpect) and ArgsHasKey(Node.ArgsJSON, 'actual') then Exit;
  CallsTool := WorkflowUiTreeTool;
end;

(* A value as the screen writes it: the desktop puts a line break in a
   value as the two characters \n (ClipValue in PasClaw.Client.Screen), so
   text with real line breaks is compared in that form. *)
function UiScreenText(const S: string): string;
begin
  Result := StringReplace(S, #13#10, '\n', [rfReplaceAll]);
  Result := StringReplace(Result, #10, '\n', [rfReplaceAll]);
  Result := StringReplace(Result, #13, '\n', [rfReplaceAll]);
end;

{ Text from Line[P] on, which is an opening quote: up to the closing one,
  \" read as a quote (as the desktop writes a name). P ends past it. }
function ReadUiQuoted(const Line: string; var P: Integer): string;
begin
  Result := '';
  Inc(P);
  while P <= Length(Line) do
  begin
    if (Line[P] = '\') and (P < Length(Line)) and (Line[P + 1] = '"') then
    begin Result := Result + '"'; Inc(P, 2); Continue; end;
    if Line[P] = '"' then begin Inc(P); Exit; end;
    Result := Result + Line[P];
    Inc(P);
  end;
end;

(* One line of ui_tree: role "name" at x,y wxh [value="..."] flags. A
   window's line starts at the margin; its controls are indented under it.
   False for anything else (the "... N more lines" note, an empty screen). *)
function ParseUiLine(const Line: string; out Indented: Boolean;
  out Role, Name, Value: string; out HasValue: Boolean): Boolean;
var
  S: string;
  P, V: Integer;
begin
  Result := False;
  Role := ''; Name := ''; Value := ''; HasValue := False;
  Indented := (Line <> '') and ((Line[1] = ' ') or (Line[1] = #9));
  S := Trim(Line);
  P := Pos(' "', S);
  if P < 2 then Exit;
  Role := Copy(S, 1, P - 1);
  if Pos(' ', Role) > 0 then Exit;
  Inc(P);
  Name := ReadUiQuoted(S, P);
  S := Copy(S, P, MaxInt);
  V := Pos(' value="', S);
  if V > 0 then
  begin
    HasValue := True;
    V := V + Length(' value=');
    Value := ReadUiQuoted(S, V);
  end;
  Result := True;
end;

function UiContainsCI(const Hay, Needle: string): Boolean;
begin
  Result := (Needle = '') or (Pos(LowerCase(Needle), LowerCase(Hay)) > 0);
end;

function UiTreeMatch(const TreeText: string; const M: TWorkflowUiMatch;
  out Seen, SeenValue: string): string;
var
  SL: TStringList;
  i: Integer;
  Indented, HasValue: Boolean;
  Role, Name, Value, Win, Subject: string;
begin
  Result := WorkflowUiGone;
  Seen := ''; SeenValue := '';
  Win := '';
  SL := TStringList.Create;
  try
    SL.Text := TreeText;
    for i := 0 to SL.Count - 1 do
    begin
      if not ParseUiLine(SL[i], Indented, Role, Name, Value, HasValue) then Continue;
      if not Indented then Win := Name;
      if (M.Role <> '') and not SameText(Role, M.Role) then Continue;
      if not UiContainsCI(Win, M.Window) then Continue;
      if M.Name <> '' then
        if not (SameText(Name, M.Name) or
                ((not M.Exact) and UiContainsCI(Name, M.Name))) then Continue;
      { the control is there; does it hold what was asked for? A text box's
        value, else the name (a label's text is its name). }
      if HasValue then Subject := Value else Subject := Name;
      if (M.HasEquals and (Subject <> UiScreenText(M.Equals))) or
         (M.HasContains and (Pos(UiScreenText(M.Contains), Subject) = 0)) then
      begin
        if Seen = '' then begin Seen := Trim(SL[i]); SeenValue := Subject; end;
        Continue;
      end;
      Seen := Trim(SL[i]);
      SeenValue := Subject;
      Exit(WorkflowUiPresent);
    end;
  finally
    SL.Free;
  end;
end;

function UiClip(const S: string): string;
begin
  Result := S;
  if Length(Result) > 200 then Result := Copy(Result, 1, 197) + '...';
end;

{ The control a match names, for a message: button "OK" in window "Login". }
function UiWhat(const M: TWorkflowUiMatch): string;
begin
  if M.Role <> '' then Result := M.Role else Result := 'control';
  if M.Name <> '' then Result := Result + ' "' + M.Name + '"'
  else if Pos(Result[1], 'aeio') > 0 then Result := 'an ' + Result
  else Result := 'a ' + Result;
  if M.Window <> '' then Result := Result + ' in window "' + M.Window + '"';
  if M.HasEquals then Result := Result + ' with value "' + UiClip(M.Equals) + '"';
  if M.HasContains then Result := Result + ' with value containing "' + UiClip(M.Contains) + '"';
end;

(* Why a wait_for / expect did not hold: Want is the state asked for,
   Seen / SeenValue what UiTreeMatch found last. *)
function UiFailText(const A: TWorkflowAwait; const Want, Seen, SeenValue: string;
  Elapsed: Integer): string;
begin
  if A.Once then
  begin
    if Want = WorkflowUiGone then
      Result := Format('expected %s to be gone, but it is on the screen: %s',
                       [UiWhat(A.Match), Seen])
    else if Seen <> '' then
      Result := Format('expected %s, but its value is "%s"',
                       [UiWhat(A.Match), UiClip(SeenValue)])
    else
      Result := Format('expected %s on the screen, but it is not there', [UiWhat(A.Match)]);
    if Trim(A.FailNote) <> '' then Result := Trim(A.FailNote) + ': ' + Result;
    Exit;
  end;
  if Want = WorkflowUiGone then
    Result := Format('timed out after %d ms waiting for %s to be gone (still there: %s)',
                     [Elapsed, UiWhat(A.Match), Seen])
  else
  begin
    Result := Format('timed out after %d ms waiting for %s to appear',
                     [Elapsed, UiWhat(A.Match)]);
    if Seen <> '' then
      Result := Result + Format(' (it is there, with value "%s")', [UiClip(SeenValue)]);
  end;
end;

(* The await plan of a wait_for / expect step that reads the screen, from
   its RESOLVED args: poll ui_tree, status "present" / "gone" by Match.
   Lenient (validation, before templates resolve) lets a templated state
   pass. False with Err when the args do not say what to look for. *)
function PlanUiStep(const StepKind, ArgsJSON: string; Lenient: Boolean;
  out Aw: TWorkflowAwait; out Err: string): Boolean;
var
  O, W: TJsonObject;
  State: string;
begin
  Result := False;
  Err := '';
  ParseAwait(nil, Aw);
  try O := TJsonObject.Parse(ArgsJSON); except O := nil; end;
  if O = nil then begin Err := 'the args are not a JSON object'; Exit; end;
  try
    Aw.Match.Enabled := True;
    Aw.Match.Name   := Trim(O.GetStr('name', ''));
    Aw.Match.Role   := LowerCase(Trim(O.GetStr('role', '')));
    Aw.Match.Window := Trim(O.GetStr('window', ''));
    Aw.Match.Exact  := ArgFlag(O, 'exact');
    Aw.Match.HasEquals := O.Has('equals');
    if Aw.Match.HasEquals then Aw.Match.Equals := O.GetStr('equals', '');
    Aw.Match.HasContains := O.Has('contains');
    if Aw.Match.HasContains then Aw.Match.Contains := O.GetStr('contains', '');
    if (Aw.Match.Name = '') and (Aw.Match.Role = '') then
    begin
      Err := StepKind + ' needs "name" or "role": the control as ui_tree lists it' +
             ' (or, for expect, "actual": a value to compare)';
      Exit;
    end;
    State := LowerCase(Trim(O.GetStr('state', '')));
    if State = '' then State := WorkflowUiPresent;
    if Lenient and (Pos('{{', State) > 0) then State := WorkflowUiPresent;
    if (State <> WorkflowUiPresent) and (State <> WorkflowUiGone) then
    begin
      Err := Format('%s: "state" is "%s"; it must be "%s" or "%s"',
                    [StepKind, State, WorkflowUiPresent, WorkflowUiGone]);
      Exit;
    end;
    Aw.Enabled := True;
    Aw.PollTool := WorkflowUiTreeTool;
    W := TJsonObject.Create;
    try
      if Aw.Match.Window <> '' then W.PutStr('window', Aw.Match.Window);
      Aw.PollArgsJSON := W.ToJSON;
    finally
      W.Free;
    end;
    SetLength(Aw.Success, 1); Aw.Success[0] := State;
    SetLength(Aw.Failure, 0);
    if StepKind = WorkflowStepExpect then
    begin
      Aw.Once := True;
      Aw.FailNote := O.GetStr('message', '');
    end
    else
    begin
      Aw.IntervalMs := StrToIntDef(ArgLoose(O, 'interval_ms'), 500);
      Aw.TimeoutMs  := StrToIntDef(ArgLoose(O, 'timeout_ms'), 10000);
      { the timeout counts the waits between looks, so there must be one }
      if Aw.IntervalMs < 1 then Aw.IntervalMs := 500;
      if Aw.TimeoutMs < 1 then Aw.TimeoutMs := 10000;
    end;
    Result := True;
  finally
    O.Free;
  end;
end;

(* An expect that compares a value and calls no tool: "actual" against
   "equals" and/or "contains"; with neither, it must not be empty. *)
function CheckValueExpect(const ArgsJSON: string; out Actual, Err: string): Boolean;
var
  O: TJsonObject;
  Note: string;
begin
  Result := False;
  Actual := ''; Err := '';
  try O := TJsonObject.Parse(ArgsJSON); except O := nil; end;
  if O = nil then begin Err := 'the args are not a JSON object'; Exit; end;
  try
    Actual := O.GetStr('actual', '');
    Note := Trim(O.GetStr('message', ''));
    if O.Has('equals') and (Actual <> O.GetStr('equals', '')) then
      Err := Format('expected "%s" to equal "%s"',
                    [UiClip(Actual), UiClip(O.GetStr('equals', ''))])
    else if O.Has('contains') and (Pos(O.GetStr('contains', ''), Actual) = 0) then
      Err := Format('expected "%s" to contain "%s"',
                    [UiClip(Actual), UiClip(O.GetStr('contains', ''))])
    else if (not O.Has('equals')) and (not O.Has('contains')) and (Actual = '') then
      Err := 'expected a value, but it is empty';
    if (Err <> '') and (Note <> '') then Err := Note + ': ' + Err;
    Result := Err = '';
  finally
    O.Free;
  end;
end;

{ ---------- validate ---------- }

function ValidateWorkflow(const Spec: TWorkflowSpec;
  ToolExists: TWorkflowToolCallerFn; out Errors: string): Boolean;
var
  i, j: Integer;
  Order: TStringList;
  Err, DummyT, DummyJ, DummyE, T, UiTool: string;
  UiAw: TWorkflowAwait;
  Errs: TStringList;
begin
  Errs := TStringList.Create;
  try
    if Trim(Spec.Name) = '' then Errs.Add('name is required');

    { unique ids, non-empty tool }
    for i := 0 to High(Spec.Nodes) do
    begin
      if Trim(Spec.Nodes[i].Id) = '' then Errs.Add(Format('node %d has an empty id', [i]));
      if Trim(Spec.Nodes[i].Tool) = '' then
        Errs.Add(Format('node "%s" has no tool', [Spec.Nodes[i].Id]));
      for j := i + 1 to High(Spec.Nodes) do
        if Spec.Nodes[i].Id = Spec.Nodes[j].Id then
          Errs.Add(Format('duplicate node id "%s"', [Spec.Nodes[i].Id]));
      { "llm" and "replicate" are reserved synthetic node types (handled by the
        dispatcher / engine), not registered tools -- don't probe them. }
      T := LowerCase(Trim(Spec.Nodes[i].Tool));
      { "wait_for" and "expect" are the engine's own too. What they read with
        (ui_tree) is offered only while a desktop is connected, so it is not
        probed either; their args must say what to look for. }
      if WorkflowUiStep(Spec.Nodes[i], UiTool) then
      begin
        if (UiTool <> '') and
           not PlanUiStep(T, Spec.Nodes[i].ArgsJSON, True, UiAw, Err) then
          Errs.Add(Format('node "%s": %s', [Spec.Nodes[i].Id, Err]));
        Continue;
      end;
      if Assigned(ToolExists) and (T <> '') and (T <> 'llm') and (T <> 'replicate') then
        if not ToolExists(Spec.Nodes[i].Tool, '', DummyT, DummyJ, DummyE) then
          Errs.Add(Format('node "%s": tool "%s" is not registered',
                          [Spec.Nodes[i].Id, Spec.Nodes[i].Tool]));
    end;

    { DAG + reference resolution (TopoOrder validates edges + node refs) }
    if not TopoOrder(Spec, Order, Err) then
      Errs.Add(Err)
    else
      Order.Free;

    Errors := Errs.Text;
    Result := Errs.Count = 0;
  finally
    Errs.Free;
  end;
end;

{ ---------- run ---------- }

function UnwrapResult(const RawJSON, Text: string): string;
var T: string; Obj: TJsonObject;
begin
  Result := RawJSON;
  T := Trim(Text);
  { Replicate (and many MCP servers) return the payload as a JSON object string
    in a text content block, so the flattened Text IS the payload. Prefer it
    when it parses as an object -- otherwise the wrapper's top level has no
    id/status/output and selectors miss. }
  if (T <> '') and (T[1] = '{') then
  begin
    Obj := nil;
    try Obj := TJsonObject.Parse(T); except Obj := nil; end;
    if Obj <> nil then begin Obj.Free; Exit(T); end;
  end;
end;

function InStrArray(const S: string; const A: array of string): Boolean;
var k: Integer;
begin
  Result := False;
  for k := 0 to High(A) do if A[k] = S then Exit(True);
end;

{ Poll A.PollTool until StatusSelector reaches a terminal state. CreateJSON is
  the node's initial (create) result -- available in the poll args template as
  the self.* kind. On success, FinalText/FinalJSON hold the completed result so
  downstream selectors read the finished output. Elapsed time is approximated
  by accumulating IntervalMs (deterministic; no wall-clock dependency), with a
  hard poll ceiling as a backstop. }
function PollUntilDone(const A: TWorkflowAwait;
  const CreateJSON, InputsJSON: string; const Prior: TWorkflowNodeResultArray;
  Caller: TWorkflowToolCallerFn; out FinalText, FinalJSON, Err: string): Boolean;
const
  MAX_POLLS = 100000;
var
  PollArgs, PText, PJSON, CErr, Status, Seen, SeenValue, Want: string;
  Elapsed, Polls, Nap: Integer;
  Found: TJsonObject;
begin
  Result := False;
  FinalText := ''; FinalJSON := ''; Err := '';
  Elapsed := 0; Polls := 0;
  if Trim(A.PollTool) = '' then begin Err := 'await: no poll tool'; Exit; end;
  while True do
  begin
    if A.Match.Enabled then
    begin
      (* wait_for / expect: the status is read from the screen's TEXT. The
         poll args were built from the step's resolved args, so they are not
         resolved again -- a window title may itself hold braces. *)
      if Length(A.Success) > 0 then Want := A.Success[0] else Want := WorkflowUiPresent;
      if not Caller(A.PollTool, A.PollArgsJSON, PText, PJSON, CErr) then
      begin Err := 'could not read the screen with ' + A.PollTool + ': ' + CErr; Exit; end;
      Status := UiTreeMatch(PText, A.Match, Seen, SeenValue);
      if Status = Want then
      begin
        Found := TJsonObject.Create;
        try
          Found.PutStr('state', Status);
          if Status = WorkflowUiPresent then
          begin
            Found.PutStr('line', Seen);
            Found.PutStr('value', SeenValue);
            FinalText := Seen;
          end
          else
            FinalText := Status;
          FinalJSON := Found.ToJSON;
        finally
          Found.Free;
        end;
        Exit(True);
      end;
      FinalText := PText;   { the screen as last read, for whoever debugs it }
      { time counts once it has been waited: the last look comes when the
        whole timeout has passed, however long the interval }
      if A.Once or (Elapsed >= A.TimeoutMs) then
      begin Err := UiFailText(A, Want, Seen, SeenValue, Elapsed); Exit; end;
      Nap := A.IntervalMs;
      if Nap > A.TimeoutMs - Elapsed then Nap := A.TimeoutMs - Elapsed;
      if Nap < 1 then Nap := 1;
      Sleep(Nap);
      Inc(Elapsed, Nap);
      Continue;
    end;
    if not ResolveArgs(A.PollArgsJSON, InputsJSON, CreateJSON, Prior, PollArgs, Err) then Exit;
    if not Caller(A.PollTool, PollArgs, PText, PJSON, CErr) then
    begin Err := 'await: poll call failed: ' + CErr; Exit; end;
    PJSON := UnwrapResult(PJSON, PText);   { reach into a text-block payload }
    if not EvalSelector(PJSON, A.StatusSelector, Status) then
    begin Err := Format('await: status selector "%s" did not resolve in poll result', [A.StatusSelector]); Exit; end;
    if InStrArray(Status, A.Success) then
    begin FinalText := PText; FinalJSON := PJSON; Exit(True); end;
    if InStrArray(Status, A.Failure) then
    begin FinalText := PText; FinalJSON := PJSON;
          Err := Format('await: terminal failure status "%s"', [Status]); Exit; end;
    Inc(Polls);
    if A.IntervalMs > 0 then Inc(Elapsed, A.IntervalMs);
    if (A.TimeoutMs > 0) and (Elapsed >= A.TimeoutMs) then
    begin Err := Format('await: timed out after %d ms (last status "%s")', [Elapsed, Status]); Exit; end;
    if Polls >= MAX_POLLS then begin Err := 'await: exceeded max polls'; Exit; end;
    if A.IntervalMs > 0 then Sleep(A.IntervalMs);
  end;
end;

procedure PlanNode(const Node: TWorkflowNode; out EffTool: string; out Aw: TWorkflowAwait);
{ Resolve a node's effective execution tool + await plan. A node whose tool is
  the reserved word "replicate" is sugar for "run a Replicate model": it expands
  to create_predictions + an auto-poll of get_predictions until terminal + an
  output_selector, so the author writes one node carrying the create args
  (version/model + input) instead of hand-wiring create + get + await +
  selectors. An explicit await on the node overrides the synthesized one. All
  the Replicate names/paths are defaults here -- override per-node if a build
  differs. }
var
  T: string;
begin
  EffTool := Node.Tool;
  Aw := Node.Await;
  T := LowerCase(Trim(Node.Tool));
  if T = 'replicate' then EffTool := 'replicate__create_predictions';
  { Both the "replicate" sugar node AND a raw replicate__create_predictions node
    kick off an ASYNC prediction that returns immediately with status "starting"
    and output null. Chaining that pending handle is never what's wanted, so
    auto-poll to completion unless the author set an explicit await. }
  if ((T = 'replicate') or (T = 'replicate__create_predictions')) and (not Aw.Enabled) then
  begin
    Aw.Enabled        := True;
    Aw.PollTool       := 'replicate__get_predictions';
    { Confirmed against the live Replicate MCP: create/get return the prediction
      object with id / status / output at the TOP level of the result JSON (not
      wrapped in structuredContent). Select there. Override via an explicit
      await block if a different MCP build wraps the fields. }
    Aw.PollArgsJSON   := '{"prediction_id":"{{self.id}}"}';
    Aw.StatusSelector := 'status';
    Aw.OutputSelector := 'output[0]';   { image models return output: [url] }
    Aw.IntervalMs     := 2000;
    Aw.TimeoutMs      := 300000;
    SetLength(Aw.Success, 1); Aw.Success[0] := 'succeeded';
    { Replicate terminal-failure states: failed, canceled, and aborted (fail
      fast on any of them rather than polling to the timeout). }
    SetLength(Aw.Failure, 3);
    Aw.Failure[0] := 'failed'; Aw.Failure[1] := 'canceled'; Aw.Failure[2] := 'aborted';
  end;
end;

function ResolveWorkflowOutputs(const Spec: TWorkflowSpec; const InputsJSON: string;
  const Results: TWorkflowNodeResultArray): string;
var Dummy: string;
begin
  Result := ResolveWorkflowOutputs(Spec, InputsJSON, Results, Dummy);
end;

function ResolveWorkflowOutputs(const Spec: TWorkflowSpec; const InputsJSON: string;
  const Results: TWorkflowNodeResultArray; out ResolveErrs: string): string;
var
  Obj, Tmp: TJsonObject;
  i: Integer;
  Wrapped, Resolved, RErr, Val: string;
begin
  ResolveErrs := '';
  Obj := TJsonObject.Create;
  try
    for i := 0 to High(Spec.Outputs) do
    begin
      if Trim(Spec.Outputs[i].Name) = '' then Continue;
      Val := '';
      { Resolve the value template exactly like node args: wrap it as a JSON
        string so ResolveArgs substitutes the double-brace placeholders, then
        read the single value back out. A template that does not resolve leaves
        Val empty but records why in ResolveErrs, so a mistyped selector is
        visible instead of silently blank. }
      Wrapped := '{"v":"' + JsonEscape(Spec.Outputs[i].ValueTemplate) + '"}';
      if ResolveArgs(Wrapped, InputsJSON, Results, Resolved, RErr) then
      begin
        try Tmp := TJsonObject.Parse(Resolved); except Tmp := nil; end;
        if Tmp <> nil then
        try Val := Tmp.GetStr('v', ''); finally Tmp.Free; end;
      end
      else
      begin
        if ResolveErrs <> '' then ResolveErrs := ResolveErrs + sLineBreak;
        ResolveErrs := ResolveErrs + Spec.Outputs[i].Name + ': ' + RErr;
      end;
      Obj.PutStr(Spec.Outputs[i].Name, Val);
    end;
    Result := Obj.ToJSON;
  finally
    Obj.Free;
  end;
end;

{ Resolve a single double-brace template to its value (wrap + ResolveArgs + read
  back), used for the loop's until-condition. Empty on any failure. }
function ResolveOneTemplate(const Tpl, InputsJSON: string;
  const Results: TWorkflowNodeResultArray): string;
var
  Wrapped, Resolved, RErr: string;
  Tmp: TJsonObject;
begin
  Result := '';
  if Trim(Tpl) = '' then Exit;
  Wrapped := '{"v":"' + JsonEscape(Tpl) + '"}';
  if ResolveArgs(Wrapped, InputsJSON, Results, Resolved, RErr) then
  begin
    try Tmp := TJsonObject.Parse(Resolved); except Tmp := nil; end;
    if Tmp <> nil then try Result := Tmp.GetStr('v', ''); finally Tmp.Free; end;
  end;
end;

{ The loop's until-condition: a resolved value counts as "done" when it reads
  as an affirmative marker. }
function LoopIsDone(const S: string): Boolean;
var T: string;
begin
  T := LowerCase(Trim(S));
  Result := (T = 'true') or (T = 'yes') or (T = 'done') or (T = '1')
         or (T = 'stop') or (T = 'complete');
end;

{ Merge the pass's resolved outputs back into the inputs object per Loop.Feedback
  (output name -> input name), returning the next pass's inputs JSON. }
function ApplyLoopFeedback(const InputsJSON, OutputsJSON: string;
  const Loop: TWorkflowLoop): string;
var
  InObj, OutObj: TJsonObject;
  k: Integer;
begin
  Result := InputsJSON;
  try InObj := TJsonObject.Parse(InputsJSON); except InObj := nil; end;
  if InObj = nil then InObj := TJsonObject.Create;
  try
    try OutObj := TJsonObject.Parse(OutputsJSON); except OutObj := nil; end;
    try
      if OutObj <> nil then
        for k := 0 to High(Loop.Feedback) do
          if (Loop.Feedback[k].InputName <> '')
             and OutObj.Has(Loop.Feedback[k].OutputName) then
            InObj.PutStr(Loop.Feedback[k].InputName,
                         OutObj.GetStr(Loop.Feedback[k].OutputName, ''));
    finally
      OutObj.Free;
    end;
    Result := InObj.ToJSON;
  finally
    InObj.Free;
  end;
end;

function RunWorkflowRepeated(const Spec: TWorkflowSpec; const InputsJSON: string;
  Caller: TWorkflowToolCallerFn; out Results: TWorkflowNodeResultArray;
  out Err: string): Boolean;
var
  InputsCur, OutJSON: string;
  Iter, MaxIt: Integer;
begin
  if not Spec.Loop.Enabled then
  begin Result := RunWorkflow(Spec, InputsJSON, Caller, Results, Err); Exit; end;

  MaxIt := Spec.Loop.MaxIterations;
  if MaxIt < 1 then MaxIt := 1;
  if MaxIt > 100 then MaxIt := 100;   { hard termination cap }
  InputsCur := InputsJSON;
  Result := False;
  for Iter := 1 to MaxIt do
  begin
    Result := RunWorkflow(Spec, InputsCur, Caller, Results, Err);
    if not Result then Exit;         { fail-fast: return the failing pass }
    OutJSON := ResolveWorkflowOutputs(Spec, InputsCur, Results);
    if (Spec.Loop.UntilTemplate <> '')
       and LoopIsDone(ResolveOneTemplate(Spec.Loop.UntilTemplate, InputsCur, Results)) then
      Exit;                          { until-condition met -> stop early }
    if Iter = MaxIt then Exit;       { hit the iteration cap }
    InputsCur := ApplyLoopFeedback(InputsCur, OutJSON, Spec.Loop);
  end;
end;

function RunWorkflow(const Spec: TWorkflowSpec; const InputsJSON: string;
  Caller: TWorkflowToolCallerFn; out Results: TWorkflowNodeResultArray;
  out Err: string): Boolean;
var
  Order: TStringList;
  i, ni: Integer;
  NodeArgs, ResolvedArgs, Text, JSON, CallErr: string;
  CreateJSON, FinalText, FinalJSON, EffTool, OutVal, StepKind: string;
  Aw: TWorkflowAwait;
  NR: TWorkflowNodeResult;

  function NodeIndex(const Id: string): Integer;
  var k: Integer;
  begin
    Result := -1;
    for k := 0 to High(Spec.Nodes) do
      if Spec.Nodes[k].Id = Id then Exit(k);
  end;

begin
  Result := False;
  Err := '';
  SetLength(Results, 0);
  if not Assigned(Caller) then begin Err := 'no tool caller provided'; Exit; end;

  if not TopoOrder(Spec, Order, Err) then Exit;
  try
    for i := 0 to Order.Count - 1 do
    begin
      ni := NodeIndex(Order[i]);
      NodeArgs := Spec.Nodes[ni].ArgsJSON;

      if not ResolveArgs(NodeArgs, InputsJSON, Results, ResolvedArgs, CallErr) then
      begin
        Err := Format('node "%s": %s', [Spec.Nodes[ni].Id, CallErr]);
        Exit;
      end;

      PlanNode(Spec.Nodes[ni], EffTool, Aw);

      Text := ''; JSON := ''; CallErr := '';
      NR.NodeId := Spec.Nodes[ni].Id;
      NR.Tool   := Spec.Nodes[ni].Tool;   { report the authored tool (e.g. "replicate") }
      StepKind  := LowerCase(Trim(Spec.Nodes[ni].Tool));
      if (StepKind = WorkflowStepExpect) and ArgsHasKey(ResolvedArgs, 'actual') then
      begin
        { an expect on a value: compared here, no tool is called }
        Aw.Enabled := False;
        NR.Ok    := CheckValueExpect(ResolvedArgs, Text, CallErr);
        NR.Text  := Text;
        NR.JSON  := '{"text":"' + JsonEscape(Text) + '"}';
        NR.Error := CallErr;
      end
      else if (StepKind = WorkflowStepWaitFor) or (StepKind = WorkflowStepExpect) then
      begin
        (* wait_for / expect on the screen: no call of its own -- the step IS
           its poll of ui_tree, planned from the resolved args (so name, role
           and window can come from inputs), run by PollUntilDone below. *)
        NR.Ok    := PlanUiStep(StepKind, ResolvedArgs, False, Aw, CallErr);
        NR.Text  := '';
        NR.JSON  := '';
        NR.Error := CallErr;
      end
      else
      begin
        NR.Ok     := Caller(EffTool, ResolvedArgs, Text, JSON, CallErr);
        NR.Text   := Text;
        { Normalize a text-block payload so downstream node selectors and the
          poll's self.id select against the actual object, not the wrapper. }
        JSON      := UnwrapResult(JSON, Text);
        NR.JSON   := JSON;
        NR.Error  := CallErr;
      end;

      { Async tools return a pending handle; poll until terminal so the node's
        stored result is the COMPLETED output that downstream nodes select on. }
      if NR.Ok and Aw.Enabled then
      begin
        CreateJSON := JSON;   { unwrapped create result -- self.id resolves }
        if PollUntilDone(Aw, CreateJSON, InputsJSON, Results,
                         Caller, FinalText, FinalJSON, CallErr) then
        begin
          NR.Ok := True; NR.Text := FinalText; NR.JSON := FinalJSON; NR.Error := '';
          { Lift the completed output into Text so a bare node reference
            downstream works. Non-fatal: unresolved leaves the poll text. }
          if Aw.OutputSelector <> '' then
            if EvalSelector(FinalJSON, Aw.OutputSelector, OutVal) then NR.Text := OutVal;
        end
        else
        begin NR.Ok := False; NR.Error := CallErr; NR.Text := FinalText; NR.JSON := FinalJSON; end;
      end;

      SetLength(Results, Length(Results) + 1);
      Results[High(Results)] := NR;

      if not NR.Ok then
      begin
        Err := Format('node "%s" (%s) failed: %s',
                      [NR.NodeId, NR.Tool, NR.Error]);
        Exit;
      end;
    end;
    Result := True;
  finally
    Order.Free;
  end;
end;

end.
