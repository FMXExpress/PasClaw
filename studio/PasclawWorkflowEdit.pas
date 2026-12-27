unit PasclawWorkflowEdit;
(*
  PasclawWorkflowEdit - the Workflow tab's logic that needs no FMX, kept
  out of MasterDetail.pas so FPC can compile and test it
  (make test-studio-workflow); Studio itself builds only with Delphi.

  It follows the web UI's workflow editor (webui.html, the Workflow tab:
  wfLoad, wfBuildSpec, wfBuildLoop, wfOutputDefs, wfSetOutputTemplate,
  wfDefaultRef, wfDrawEdges, wfImport, wfExport, wfMakeApp), so a workflow
  edited in one client opens the same in the other:

    - a saved workflow (GET /v1/workflows/<id>) as the editor's fields --
      inputs "a, b", outputs one "name = template" per line, the loop as
      "max = N", "until = template" and "output -> input" lines -- and
      back to the body POST /v1/workflows takes. What the editor has no
      control for rides through unchanged: an input's type and whether it
      is required, an output's type, a step's await block, and the
      INPUT/OUTPUT boxes' places (only once moved: unmoved boxes stay
      where each client puts them by default). A workflow without inputs
      keeps none;
    - the dashed wires of the INPUT and OUTPUT boxes, derived from the
      templates as the web draws them: a step whose arguments read
      {{inputs.X}} is fed by INPUT, a step an output's template names
      feeds OUTPUT;
    - the template a drag writes: a step's output dropped on an output
      field becomes {{nodes.ID}}, or {{nodes.ID.output[0]}} for the two
      tools the engine polls;
    - the loop's lines parsed exactly as the web parses them, and what is
      wrong with them (the engine's 1..100, an until that is no template,
      a feedback pair naming an output or input the workflow lacks);
    - the box geometry: heights, which field row a point is on;
    - Import (POST /v1/workflows/import[?as=|?replace=1]): what its answer
      means -- staged, a clash to rename or replace, refused;
    - Export (GET /v1/workflows/<id>/export?lang=): the three kinds and
      the file name the gateway gives each;
    - Make app (POST /v1/workflows/<id>/app): the kinds, what each makes,
      the body, what the answer means.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

const
  WF_IO_HEAD_H = 22;
  WF_IO_ROW_H = 15;
  WF_IO_MIN_H = 46;
  { The engine runs a loop at most this many times (RunWorkflowRepeated). }
  WF_LOOP_MAX_CAP = 100;

type
  TWfTexts = array of string;

  TWfOutputDef = record
    Name: string;
    Value: string;
  end;
  TWfOutputDefs = array of TWfOutputDef;

  { What a declared input or output carries that the editor has no field
    for. HasRequired: the spec said, one way or the other. }
  TWfIoMeta = record
    Name: string;
    IoType: string;
    Required: Boolean;
    HasRequired: Boolean;
  end;
  TWfIoMetas = array of TWfIoMeta;

  TWfNode = record
    Id: string;
    Tool: string;
    Args: string;    { JSON text of the args object }
    Await: string;   { JSON text of the await block, '' when none }
    X: Integer;
    Y: Integer;
    HasPos: Boolean;
  end;
  TWfNodes = array of TWfNode;

  TWfEdge = record
    FromId: string;
    ToId: string;
  end;
  TWfEdges = array of TWfEdge;

  { The editor's state for one workflow, as text fields. }
  TWfDoc = record
    Id: string;
    Name: string;
    Description: string;
    OutputDir: string;
    InputsText: string;    { "prompt, style" }
    OutputsText: string;   (* "video = {{nodes.animate.output[0]}}" lines *)
    LoopText: string;      { "max = 5" / "until = ..." / "a -> b" lines }
    InMeta: TWfIoMetas;
    OutMeta: TWfIoMetas;
    Nodes: TWfNodes;
    Edges: TWfEdges;
    HasIn: Boolean;        { INPUT was moved: InX, InY }
    InX: Integer;
    InY: Integer;
    HasOut: Boolean;
    OutX: Integer;
    OutY: Integer;
    HasPan: Boolean;       { Studio's own: where its canvas was panned to }
    PanX: Integer;
    PanY: Integer;
  end;

  TWfFeedback = record
    Output: string;
    Input: string;
  end;
  TWfFeedbacks = array of TWfFeedback;

  TWfLoop = record
    Present: Boolean;   { at least one line was a loop line }
    Max: Integer;
    UntilTpl: string;
    Feedback: TWfFeedbacks;
  end;

  TWfWireKind = (wwInput, wwOutput);
  { One dashed wire: INPUT -> NodeId (Field: the first declared input its
    arguments read, '' for none), or NodeId -> OUTPUT (Field: the output
    it feeds). }
  TWfIoWire = record
    Kind: TWfWireKind;
    NodeId: string;
    Field: string;
  end;
  TWfIoWires = array of TWfIoWire;

  TWfImportKind = (wiStaged, wiClash, wiFailed);
  TWfImportOutcome = record
    Kind: TWfImportKind;
    Id: string;
    Text: string;      { what to tell the person }
    Suggested: string; { for a clash: the id to offer instead }
  end;

  TWfAppOutcome = record
    Ok: Boolean;
    Project: string;
    Kind: string;
    Text: string;
  end;

{ ---- the fields ---- }
function WfInputNames(const InputsText: string): TWfTexts;
function WfOutputDefs(const OutputsText: string): TWfOutputDefs;
function WfOutputsText(const Defs: TWfOutputDefs): string;
{ OutputsText with output Name set to Template, added at the end when the
  workflow has no output of that name (the web's wfSetOutputTemplate). }
function WfSetOutputTemplate(const OutputsText, Name,
  Template: string): string;

{ ---- templates ---- }
{ What a drag from NodeId's output writes (the web's wfDefaultRef). }
function WfDefaultRef(const NodeId, Tool: string): string;
function WfInputRef(const Name: string): string;
(* True when the text holds {{inputs.<something>, spaces allowed after the
  braces, as the web's /\{\{\s*inputs\./ tests it. *)
function WfReadsInputs(const Text: string): Boolean;
{ The inputs a text reads, in order, each once. }
function WfInputsRead(const Text: string): TWfTexts;
(* The step the first {{nodes.ID...}} in a template names, '' for none. *)
function WfTemplateNode(const Template: string): string;
{ The dashed wires, from the templates. NodeIds and NodeArgs run in step. }
function WfDeriveIoWires(const InputsText, OutputsText: string;
  const NodeIds, NodeArgs: array of string): TWfIoWires;

{ ---- the loop ---- }
function WfParseLoop(const LoopText: string): TWfLoop;
function WfLoopText(const Loop: TWfLoop): string;
{ What is wrong with the loop's lines, in words, one per problem; none for
  an empty loop or a good one. }
function WfLoopIssues(const LoopText, InputsText,
  OutputsText: string): TWfTexts;

{ ---- the workflow file ---- }
{ A spec (bare, or inside "workflow" / "data") as the editor's fields.
  False when the text is no JSON object. }
function WfDocFromSpec(const Json: string; out Doc: TWfDoc): Boolean;
{ The body POST /v1/workflows takes, the web's wfBuildSpec. KeepId: send
  Doc.Id (the workflow is saved under its own name). False with Err when
  the workflow has no name or a step's arguments are not a JSON object. }
function WfSpecFromDoc(const Doc: TWfDoc; KeepId: Boolean; out Json,
  Err: string): Boolean;
function WfFindMeta(const Metas: TWfIoMetas; const Name: string;
  out Meta: TWfIoMeta): Boolean;

{ ---- the canvas boxes ---- }
function WfIoBoxHeight(FieldCount: Integer): Integer;
{ The field row under Y in a box whose top is BoxTop; -1 for the head or
  below the last field. }
function WfIoFieldAt(BoxTop, Y: Double; FieldCount: Integer): Integer;
function WfIoFieldTop(BoxTop: Double; Index: Integer): Double;

{ ---- share: import, export, make app ---- }
function WfUrlEncode(const S: string): string;
{ '' / '?as=<id>' / '?replace=1' -- AsId wins over Replace. }
function WfImportQuery(const AsId: string; Replace: Boolean): string;
function WfImportOutcome(Status: Integer; const Body: string): TWfImportOutcome;
{ The export kinds, as the menu lists them: lang codes and captions. }
function WfExportLangCount: Integer;
function WfExportLang(Index: Integer): string;
function WfExportCaption(Index: Integer): string;
{ The file name the gateway gives an export (ExportWorkflowAs). }
function WfExportFileName(const Id, Lang: string): string;
{ Why an export or an app can't be made now ('' when it can): a new or an
  edited workflow says to save first. Action: 'export' or 'app'. }
function WfSavedFirstReason(const CurrentId: string; Dirty: Boolean;
  const Action: string): string;
function WfAppKindCount: Integer;
function WfAppKind(Index: Integer): string;
function WfAppCaption(Index: Integer): string;
function WfAppHint(const Kind: string): string;
function WfAppBody(const Kind, Project: string): string;
function WfAppOutcome(Status: Integer; const Body: string): TWfAppOutcome;

implementation

uses
  {$IFDEF FPC}SysUtils{$ELSE}System.SysUtils{$ENDIF}, PasClaw.JSON;

const
  LF = #10;
  EXPORT_LANGS: array[0..2] of string = ('workflow', 'python', 'pascal');
  EXPORT_CAPS: array[0..2] of string = ('Workflow file (.json), to share',
    'Python script (.py)', 'Object Pascal program (.dpr)');
  APP_KINDS: array[0..3] of string = ('html', 'python', 'fpc', 'delphi');
  APP_CAPS: array[0..3] of string = ('Web page', 'Python app',
    'Free Pascal program', 'Delphi program');

function IsSpace(C: Char): Boolean;
begin
  Result := CharInSet(C, [' ', #9, #10, #11, #12, #13]);
end;

function IsIdentChar(C: Char): Boolean;
begin
  Result := CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9', '_', '-']);
end;

function IsDigitChar(C: Char): Boolean;
begin
  Result := CharInSet(C, ['0'..'9']);
end;

procedure AddText(var A: TWfTexts; const S: string);
begin
  SetLength(A, Length(A) + 1);
  A[High(A)] := S;
end;

function HasText(const A: TWfTexts; const S: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 0 to High(A) do
    if A[I] = S then
      Exit(True);
end;

{ The text's lines, LF / CRLF / CR alike, each trimmed, empty ones out. }
function TrimmedLines(const Text: string): TWfTexts;
var
  I: Integer;
  Line: string;
  S: string;
  Start: Integer;
begin
  SetLength(Result, 0);
  S := StringReplace(Text, #13#10, LF, [rfReplaceAll]);
  S := StringReplace(S, #13, LF, [rfReplaceAll]);
  Start := 1;
  for I := 1 to Length(S) + 1 do
    if (I > Length(S)) or (S[I] = LF) then
    begin
      Line := Trim(Copy(S, Start, I - Start));
      if Line <> '' then
        AddText(Result, Line);
      Start := I + 1;
    end;
end;

function JoinLines(const A: TWfTexts): string;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to High(A) do
  begin
    if I > 0 then
      Result := Result + LF;
    Result := Result + A[I];
  end;
end;

{ ---- the fields ---- }

function WfInputNames(const InputsText: string): TWfTexts;
var
  I: Integer;
  Part: string;
  Start: Integer;
begin
  SetLength(Result, 0);
  Start := 1;
  for I := 1 to Length(InputsText) + 1 do
    if (I > Length(InputsText)) or (InputsText[I] = ',') then
    begin
      Part := Trim(Copy(InputsText, Start, I - Start));
      if Part <> '' then
        AddText(Result, Part);
      Start := I + 1;
    end;
end;

function WfOutputDefs(const OutputsText: string): TWfOutputDefs;
var
  D: TWfOutputDef;
  I: Integer;
  Lines: TWfTexts;
  P: Integer;
begin
  SetLength(Result, 0);
  Lines := TrimmedLines(OutputsText);
  for I := 0 to High(Lines) do
  begin
    P := Pos('=', Lines[I]);
    if P > 0 then
    begin
      D.Name := Trim(Copy(Lines[I], 1, P - 1));
      D.Value := Trim(Copy(Lines[I], P + 1, MaxInt));
    end
    else
    begin
      D.Name := Lines[I];
      D.Value := '';
    end;
    if D.Name = '' then
      Continue;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := D;
  end;
end;

function WfOutputsText(const Defs: TWfOutputDefs): string;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to High(Defs) do
  begin
    if I > 0 then
      Result := Result + LF;
    Result := Result + Defs[I].Name + ' = ' + Defs[I].Value;
  end;
end;

function WfSetOutputTemplate(const OutputsText, Name,
  Template: string): string;
var
  Defs: TWfOutputDefs;
  Found: Boolean;
  I: Integer;
begin
  Defs := WfOutputDefs(OutputsText);
  Found := False;
  for I := 0 to High(Defs) do
    if Defs[I].Name = Name then
    begin
      Defs[I].Value := Template;
      Found := True;
      Break;
    end;
  if (not Found) and (Trim(Name) <> '') then
  begin
    SetLength(Defs, Length(Defs) + 1);
    Defs[High(Defs)].Name := Trim(Name);
    Defs[High(Defs)].Value := Template;
  end;
  Result := WfOutputsText(Defs);
end;

{ ---- templates ---- }

function WfDefaultRef(const NodeId, Tool: string): string;
var
  T: string;
begin
  (* The engine lifts output[0] into the step's text for exactly these two
     tools; every other step's result IS its text, and a selector on it
     resolves to nothing. *)
  T := LowerCase(Trim(Tool));
  if (T = 'replicate') or (T = 'replicate__create_predictions') then
    Result := '{{nodes.' + NodeId + '.output[0]}}'
  else
    Result := '{{nodes.' + NodeId + '}}';
end;

function WfInputRef(const Name: string): string;
begin
  Result := '{{inputs.' + Name + '}}';
end;

{ After the two braces at P (1-based), spaces skipped: the index after
  Prefix when it follows there, else 0. }
function AfterBraces(const Text: string; P: Integer;
  const Prefix: string): Integer;
var
  I: Integer;
begin
  Result := 0;
  I := P + 2;
  while (I <= Length(Text)) and IsSpace(Text[I]) do
    Inc(I);
  if Copy(Text, I, Length(Prefix)) = Prefix then
    Result := I + Length(Prefix);
end;

{ Each name that follows two braces and Prefix in Text, in order. }
function RefsAfter(const Text, Prefix: string): TWfTexts;
var
  I: Integer;
  J: Integer;
  K: Integer;
begin
  SetLength(Result, 0);
  I := 1;
  while I < Length(Text) do
  begin
    if (Text[I] = '{') and (Text[I + 1] = '{') then
    begin
      J := AfterBraces(Text, I, Prefix);
      if J > 0 then
      begin
        K := J;
        while (K <= Length(Text)) and IsIdentChar(Text[K]) do
          Inc(K);
        if K > J then
          AddText(Result, Copy(Text, J, K - J));
      end;
      Inc(I, 2);
    end
    else
      Inc(I);
  end;
end;

function WfReadsInputs(const Text: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 1 to Length(Text) - 1 do
    if (Text[I] = '{') and (Text[I + 1] = '{') and
      (AfterBraces(Text, I, 'inputs.') > 0) then
      Exit(True);
end;

function WfInputsRead(const Text: string): TWfTexts;
var
  All: TWfTexts;
  I: Integer;
begin
  SetLength(Result, 0);
  All := RefsAfter(Text, 'inputs.');
  for I := 0 to High(All) do
    if not HasText(Result, All[I]) then
      AddText(Result, All[I]);
end;

function WfTemplateNode(const Template: string): string;
var
  All: TWfTexts;
begin
  All := RefsAfter(Template, 'nodes.');
  if Length(All) > 0 then
    Result := All[0]
  else
    Result := '';
end;

function WfDeriveIoWires(const InputsText, OutputsText: string;
  const NodeIds, NodeArgs: array of string): TWfIoWires;
var
  Defs: TWfOutputDefs;
  Field: string;
  Found: Boolean;
  I: Integer;
  J: Integer;
  K: Integer;
  Names: TWfTexts;
  NodeId: string;
  Read: TWfTexts;
begin
  SetLength(Result, 0);
  { INPUT feeds a step only once the workflow declares an input, as the
    web draws it. }
  Names := WfInputNames(InputsText);
  if Length(Names) > 0 then
    for I := 0 to High(NodeIds) do
    begin
      if I > High(NodeArgs) then
        Break;
      if not WfReadsInputs(NodeArgs[I]) then
        Continue;
      Field := '';
      Read := WfInputsRead(NodeArgs[I]);
      for J := 0 to High(Read) do
        if HasText(Names, Read[J]) then
        begin
          Field := Read[J];
          Break;
        end;
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)].Kind := wwInput;
      Result[High(Result)].NodeId := NodeIds[I];
      Result[High(Result)].Field := Field;
    end;
  Defs := WfOutputDefs(OutputsText);
  for I := 0 to High(Defs) do
  begin
    NodeId := WfTemplateNode(Defs[I].Value);
    if NodeId = '' then
      Continue;
    Found := False;
    for K := 0 to High(NodeIds) do
      if NodeIds[K] = NodeId then
      begin
        Found := True;
        Break;
      end;
    if not Found then
      Continue;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)].Kind := wwOutput;
    Result[High(Result)].NodeId := NodeId;
    Result[High(Result)].Field := Defs[I].Name;
  end;
end;

{ ---- the loop ---- }

{ Line starts with Key (any case), then spaces, "=", spaces: the index
  after them, else 0. }
function KeyValueStart(const Line, Key: string): Integer;
var
  I: Integer;
begin
  Result := 0;
  if LowerCase(Copy(Line, 1, Length(Key))) <> Key then
    Exit;
  I := Length(Key) + 1;
  while (I <= Length(Line)) and IsSpace(Line[I]) do
    Inc(I);
  if (I > Length(Line)) or (Line[I] <> '=') then
    Exit;
  Inc(I);
  while (I <= Length(Line)) and IsSpace(Line[I]) do
    Inc(I);
  Result := I;
end;

{ /^max\s*=\s*(\d+)/i: the digits, '' when the line is not one. }
function MaxDigits(const Line: string): string;
var
  I: Integer;
  J: Integer;
begin
  Result := '';
  I := KeyValueStart(Line, 'max');
  if I = 0 then
    Exit;
  J := I;
  while (J <= Length(Line)) and IsDigitChar(Line[J]) do
    Inc(J);
  Result := Copy(Line, I, J - I);
end;

{ /^until\s*=\s*(.+)$/i on a trimmed line. }
function UntilValue(const Line: string; out Value: string): Boolean;
var
  I: Integer;
begin
  Value := '';
  I := KeyValueStart(Line, 'until');
  Result := (I > 0) and (I <= Length(Line));
  if Result then
    Value := Trim(Copy(Line, I, MaxInt));
end;

{ /^(.+?)\s*->\s*(.+)$/: the first arrow with something before it and
  something after it. }
function FeedbackPair(const Line: string; out OutName,
  InName: string): Boolean;
var
  I: Integer;
  J: Integer;
begin
  Result := False;
  OutName := '';
  InName := '';
  I := 2;
  while I < Length(Line) do
  begin
    if (Line[I] = '-') and (Line[I + 1] = '>') then
    begin
      J := I + 2;
      while (J <= Length(Line)) and IsSpace(Line[J]) do
        Inc(J);
      if J <= Length(Line) then
      begin
        OutName := Trim(Copy(Line, 1, I - 1));
        InName := Trim(Copy(Line, J, MaxInt));
        Exit(True);
      end;
    end;
    Inc(I);
  end;
end;

function DigitsToInt(const S: string): Integer;
begin
  if Length(S) > 9 then
    Exit(MaxInt);
  Result := StrToIntDef(S, 1);
end;

function WfParseLoop(const LoopText: string): TWfLoop;
var
  D: string;
  I: Integer;
  InName: string;
  Lines: TWfTexts;
  OutName: string;
  U: string;
begin
  Result.Present := False;
  Result.Max := 1;
  Result.UntilTpl := '';
  SetLength(Result.Feedback, 0);
  Lines := TrimmedLines(LoopText);
  for I := 0 to High(Lines) do
  begin
    D := MaxDigits(Lines[I]);
    if D <> '' then
    begin
      Result.Max := DigitsToInt(D);
      Result.Present := True;
    end
    else if UntilValue(Lines[I], U) then
    begin
      Result.UntilTpl := U;
      Result.Present := True;
    end
    else if FeedbackPair(Lines[I], OutName, InName) then
    begin
      SetLength(Result.Feedback, Length(Result.Feedback) + 1);
      Result.Feedback[High(Result.Feedback)].Output := OutName;
      Result.Feedback[High(Result.Feedback)].Input := InName;
      Result.Present := True;
    end;
  end;
end;

function WfLoopText(const Loop: TWfLoop): string;
var
  I: Integer;
  Lines: TWfTexts;
  M: Integer;
begin
  Result := '';
  if not Loop.Present then
    Exit;
  SetLength(Lines, 0);
  { the web writes lp.max || 1 }
  M := Loop.Max;
  if M = 0 then
    M := 1;
  AddText(Lines, 'max = ' + IntToStr(M));
  if Loop.UntilTpl <> '' then
    AddText(Lines, 'until = ' + Loop.UntilTpl);
  for I := 0 to High(Loop.Feedback) do
    AddText(Lines, Loop.Feedback[I].Output + ' -> ' + Loop.Feedback[I].Input);
  Result := JoinLines(Lines);
end;

function WfLoopIssues(const LoopText, InputsText,
  OutputsText: string): TWfTexts;
var
  D: string;
  Defs: TWfOutputDefs;
  I: Integer;
  InName: string;
  Inputs: TWfTexts;
  Lines: TWfTexts;
  N: string;
  OutName: string;
  Outputs: TWfTexts;
  U: string;
  V: Integer;
begin
  SetLength(Result, 0);
  Lines := TrimmedLines(LoopText);
  if Length(Lines) = 0 then
    Exit;
  Inputs := WfInputNames(InputsText);
  Defs := WfOutputDefs(OutputsText);
  SetLength(Outputs, 0);
  for I := 0 to High(Defs) do
    AddText(Outputs, Defs[I].Name);
  for I := 0 to High(Lines) do
  begin
    N := 'Loop line ' + IntToStr(I + 1) + ': ';
    D := MaxDigits(Lines[I]);
    if D <> '' then
    begin
      if D <> Trim(Copy(Lines[I], KeyValueStart(Lines[I], 'max'), MaxInt)) then
        AddText(Result, N + 'max takes a whole number, e.g. max = 5.')
      else
      begin
        V := DigitsToInt(D);
        if (V < 1) or (V > WF_LOOP_MAX_CAP) then
          AddText(Result, N + 'max runs from 1 to ' +
            IntToStr(WF_LOOP_MAX_CAP) + '.');
      end;
    end
    else if KeyValueStart(Lines[I], 'max') > 0 then
      AddText(Result, N + 'max takes a whole number, e.g. max = 5.')
    else if UntilValue(Lines[I], U) then
    begin
      if (Pos('{{', U) = 0) or (Pos('}}', U) = 0) then
        AddText(Result, N + 'until is a template, e.g. {{nodes.judge.done}}.');
    end
    else if KeyValueStart(Lines[I], 'until') > 0 then
      AddText(Result, N + 'until needs a template after the =.')
    else if FeedbackPair(Lines[I], OutName, InName) then
    begin
      if not HasText(Outputs, OutName) then
        AddText(Result, N + 'there is no output ' + OutName + ' to feed back.');
      if not HasText(Inputs, InName) then
        AddText(Result, N + 'there is no input ' + InName + ' to feed it into.');
    end
    else
      AddText(Result, N + 'not max = N, until = template or output -> input.');
  end;
end;

{ ---- the workflow file ---- }

function NumberAt(Obj: TJsonObject; const Key: string;
  out Value: Integer): Boolean;
var
  Raw: string;
begin
  Value := 0;
  Raw := Trim(Obj.GetRaw(Key, ''));
  Result := (Raw <> '') and CharInSet(Raw[1], ['-', '0'..'9']);
  if Result then
    Value := Round(Obj.GetFloat(Key, 0));
end;

function WfDocFromSpec(const Json: string; out Doc: TWfDoc): Boolean;
var
  Arr: TJsonArray;
  Child: TJsonObject;
  Defs: TWfOutputDefs;
  I: Integer;
  Inner: TJsonObject;
  Item: TJsonObject;
  Loop: TWfLoop;
  M: TWfIoMeta;
  N: TWfNode;
  Names: TWfTexts;
  Root: TJsonObject;
  Spec: TJsonObject;
begin
  Result := False;
  Doc := Default(TWfDoc);
  Root := JsonTryParse(Json);
  if Root = nil then
    Exit;
  try
    Spec := Root;
    Inner := Spec.ChildObject('workflow');
    if Inner <> nil then
      Spec := Inner;
    Inner := Spec.ChildObject('data');
    if Inner <> nil then
      Spec := Inner;

    Doc.Id := Spec.GetStr('id', '');
    Doc.Name := Spec.GetStr('name', '');
    Doc.Description := Spec.GetStr('description', '');
    Doc.OutputDir := Spec.GetStr('output_dir', '');

    SetLength(Names, 0);
    Arr := Spec.ChildArray('inputs');
    if Arr <> nil then
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then
          Continue;
        M := Default(TWfIoMeta);
        M.Name := Item.GetStr('name', '');
        if M.Name = '' then
          Continue;
        M.IoType := Item.GetStr('type', '');
        M.HasRequired := Item.Has('required');
        M.Required := Item.GetBool('required', True);
        AddText(Names, M.Name);
        SetLength(Doc.InMeta, Length(Doc.InMeta) + 1);
        Doc.InMeta[High(Doc.InMeta)] := M;
      end;
    for I := 0 to High(Names) do
    begin
      if I > 0 then
        Doc.InputsText := Doc.InputsText + ', ';
      Doc.InputsText := Doc.InputsText + Names[I];
    end;

    SetLength(Defs, 0);
    Arr := Spec.ChildArray('outputs');
    if Arr <> nil then
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then
          Continue;
        M := Default(TWfIoMeta);
        M.Name := Item.GetStr('name', '');
        if M.Name = '' then
          Continue;
        M.IoType := Item.GetStr('type', '');
        SetLength(Doc.OutMeta, Length(Doc.OutMeta) + 1);
        Doc.OutMeta[High(Doc.OutMeta)] := M;
        SetLength(Defs, Length(Defs) + 1);
        Defs[High(Defs)].Name := M.Name;
        Defs[High(Defs)].Value := Item.GetStr('value', '');
      end;
    Doc.OutputsText := WfOutputsText(Defs);

    Child := Spec.ChildObject('loop');
    if Child <> nil then
    begin
      Loop.Present := True;
      Loop.Max := Integer(Child.GetInt('max', 1));
      Loop.UntilTpl := Child.GetStr('until', '');
      SetLength(Loop.Feedback, 0);
      Arr := Child.ChildArray('feedback');
      if Arr <> nil then
        for I := 0 to Arr.Count - 1 do
        begin
          Item := Arr.ItemObject(I);
          if Item = nil then
            Continue;
          SetLength(Loop.Feedback, Length(Loop.Feedback) + 1);
          Loop.Feedback[High(Loop.Feedback)].Output := Item.GetStr('output', '');
          Loop.Feedback[High(Loop.Feedback)].Input := Item.GetStr('input', '');
        end;
      Doc.LoopText := WfLoopText(Loop);
    end;

    Arr := Spec.ChildArray('nodes');
    if Arr <> nil then
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then
          Continue;
        N := Default(TWfNode);
        N.Id := Item.GetStr('id', '');
        N.Tool := Item.GetStr('tool', '');
        if Item.ChildObject('args') <> nil then
          N.Args := Item.GetRaw('args', '{}')
        else
          N.Args := '{}';
        if Item.ChildObject('await') <> nil then
          N.Await := Item.GetRaw('await', '');
        N.HasPos := NumberAt(Item, 'x', N.X) and NumberAt(Item, 'y', N.Y) and
          (N.X >= 0) and (N.Y >= 0);
        if not N.HasPos then
        begin
          N.X := -1;
          N.Y := -1;
        end;
        SetLength(Doc.Nodes, Length(Doc.Nodes) + 1);
        Doc.Nodes[High(Doc.Nodes)] := N;
      end;

    Arr := Spec.ChildArray('edges');
    if Arr <> nil then
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then
          Continue;
        SetLength(Doc.Edges, Length(Doc.Edges) + 1);
        Doc.Edges[High(Doc.Edges)].FromId := Item.GetStr('from', '');
        Doc.Edges[High(Doc.Edges)].ToId := Item.GetStr('to', '');
      end;

    Child := Spec.ChildObject('ui');
    if Child <> nil then
    begin
      Doc.HasIn := NumberAt(Child, 'in_x', Doc.InX) and
        NumberAt(Child, 'in_y', Doc.InY);
      Doc.HasOut := NumberAt(Child, 'out_x', Doc.OutX) and
        NumberAt(Child, 'out_y', Doc.OutY);
      Doc.HasPan := NumberAt(Child, 'pan_x', Doc.PanX) and
        NumberAt(Child, 'pan_y', Doc.PanY);
    end;
    Result := True;
  finally
    Root.Free;
  end;
end;

function WfFindMeta(const Metas: TWfIoMetas; const Name: string;
  out Meta: TWfIoMeta): Boolean;
var
  I: Integer;
begin
  Result := False;
  Meta := Default(TWfIoMeta);
  for I := 0 to High(Metas) do
    if Metas[I].Name = Name then
    begin
      Meta := Metas[I];
      Exit(True);
    end;
end;

function WfSpecFromDoc(const Doc: TWfDoc; KeepId: Boolean; out Json,
  Err: string): Boolean;
var
  Arr: TJsonArray;
  ArgsObj: TJsonObject;
  Defs: TWfOutputDefs;
  FbArr: TJsonArray;
  I: Integer;
  Item: TJsonObject;
  Loop: TWfLoop;
  LoopObj: TJsonObject;
  M: TWfIoMeta;
  Name: string;
  Names: TWfTexts;
  Spec: TJsonObject;
  Ui: TJsonObject;
begin
  Result := False;
  Json := '';
  Err := '';
  Name := Trim(Doc.Name);
  if Name = '' then
  begin
    Err := 'Give the workflow a name first.';
    Exit;
  end;
  { every step's arguments first: nothing is built for a workflow that
    cannot be sent }
  for I := 0 to High(Doc.Nodes) do
  begin
    ArgsObj := JsonTryParse(Doc.Nodes[I].Args);
    if ArgsObj = nil then
    begin
      Err := 'The arguments of step ' + Doc.Nodes[I].Id +
        ' aren''t valid JSON.';
      Exit;
    end;
    ArgsObj.Free;
  end;
  Spec := TJsonObject.Create;
  try
    Spec.PutStr('name', Name);
    Spec.PutStr('description', Doc.Description);

    Names := WfInputNames(Doc.InputsText);
    Arr := TJsonArray.Create;
    for I := 0 to High(Names) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('name', Names[I]);
      if WfFindMeta(Doc.InMeta, Names[I], M) and (M.IoType <> '') then
        Item.PutStr('type', M.IoType)
      else
        Item.PutStr('type', 'string');
      if WfFindMeta(Doc.InMeta, Names[I], M) and M.HasRequired then
        Item.PutBool('required', M.Required)
      else
        Item.PutBool('required', True);
      Arr.AddObject(Item);
    end;
    Spec.PutArray('inputs', Arr);

    Defs := WfOutputDefs(Doc.OutputsText);
    Arr := TJsonArray.Create;
    for I := 0 to High(Defs) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('name', Defs[I].Name);
      Item.PutStr('value', Defs[I].Value);
      if WfFindMeta(Doc.OutMeta, Defs[I].Name, M) and (M.IoType <> '') then
        Item.PutStr('type', M.IoType)
      else
        Item.PutStr('type', 'string');
      Arr.AddObject(Item);
    end;
    Spec.PutArray('outputs', Arr);

    Arr := TJsonArray.Create;
    for I := 0 to High(Doc.Nodes) do
    begin
      Item := TJsonObject.Create;
      Item.PutStr('id', Doc.Nodes[I].Id);
      Item.PutStr('tool', Doc.Nodes[I].Tool);
      ArgsObj := JsonTryParse(Doc.Nodes[I].Args);
      Item.PutObject('args', ArgsObj);
      if Trim(Doc.Nodes[I].Await) <> '' then
        Item.PutRaw('await', Doc.Nodes[I].Await);
      if Doc.Nodes[I].HasPos and (Doc.Nodes[I].X >= 0) and
        (Doc.Nodes[I].Y >= 0) then
      begin
        Item.PutInt('x', Doc.Nodes[I].X);
        Item.PutInt('y', Doc.Nodes[I].Y);
      end;
      Arr.AddObject(Item);
    end;
    Spec.PutArray('nodes', Arr);

    Arr := TJsonArray.Create;
    for I := 0 to High(Doc.Edges) do
    begin
      if (Doc.Edges[I].FromId = '') or (Doc.Edges[I].ToId = '') then
        Continue;
      Item := TJsonObject.Create;
      Item.PutStr('from', Doc.Edges[I].FromId);
      Item.PutStr('to', Doc.Edges[I].ToId);
      Arr.AddObject(Item);
    end;
    Spec.PutArray('edges', Arr);

    if KeepId and (Doc.Id <> '') then
      Spec.PutStr('id', Doc.Id);
    if Trim(Doc.OutputDir) <> '' then
      Spec.PutStr('output_dir', Trim(Doc.OutputDir));

    if Doc.HasIn or Doc.HasOut or Doc.HasPan then
    begin
      Ui := TJsonObject.Create;
      if Doc.HasIn then
      begin
        Ui.PutInt('in_x', Doc.InX);
        Ui.PutInt('in_y', Doc.InY);
      end;
      if Doc.HasOut then
      begin
        Ui.PutInt('out_x', Doc.OutX);
        Ui.PutInt('out_y', Doc.OutY);
      end;
      if Doc.HasPan then
      begin
        Ui.PutInt('pan_x', Doc.PanX);
        Ui.PutInt('pan_y', Doc.PanY);
      end;
      Spec.PutObject('ui', Ui);
    end;

    Loop := WfParseLoop(Doc.LoopText);
    if Loop.Present then
    begin
      LoopObj := TJsonObject.Create;
      LoopObj.PutInt('max', Loop.Max);
      FbArr := TJsonArray.Create;
      for I := 0 to High(Loop.Feedback) do
      begin
        Item := TJsonObject.Create;
        Item.PutStr('output', Loop.Feedback[I].Output);
        Item.PutStr('input', Loop.Feedback[I].Input);
        FbArr.AddObject(Item);
      end;
      LoopObj.PutArray('feedback', FbArr);
      if Loop.UntilTpl <> '' then
        LoopObj.PutStr('until', Loop.UntilTpl);
      Spec.PutObject('loop', LoopObj);
    end;

    Json := Spec.ToJSON;
    Result := True;
  finally
    Spec.Free;
  end;
end;

{ ---- the canvas boxes ---- }

function WfIoBoxHeight(FieldCount: Integer): Integer;
begin
  if FieldCount < 0 then
    FieldCount := 0;
  Result := 26 + FieldCount * WF_IO_ROW_H;
  if Result < WF_IO_MIN_H then
    Result := WF_IO_MIN_H;
end;

function WfIoFieldAt(BoxTop, Y: Double; FieldCount: Integer): Integer;
var
  Row: Integer;
begin
  Result := -1;
  if Y < BoxTop + WF_IO_HEAD_H then
    Exit;
  Row := Trunc((Y - BoxTop - WF_IO_HEAD_H) / WF_IO_ROW_H);
  if (Row >= 0) and (Row < FieldCount) then
    Result := Row;
end;

function WfIoFieldTop(BoxTop: Double; Index: Integer): Double;
begin
  Result := BoxTop + WF_IO_HEAD_H + Index * WF_IO_ROW_H;
end;

{ ---- share ---- }

function WfUrlEncode(const S: string): string;
var
  B: TBytes;
  I: Integer;
begin
  Result := '';
  B := TEncoding.UTF8.GetBytes(S);
  for I := 0 to High(B) do
    if CharInSet(Char(B[I]), ['A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '~']) then
      Result := Result + Char(B[I])
    else
      Result := Result + '%' + IntToHex(B[I], 2);
end;

function WfImportQuery(const AsId: string; Replace: Boolean): string;
begin
  if Trim(AsId) <> '' then
    Result := '?as=' + WfUrlEncode(Trim(AsId))
  else if Replace then
    Result := '?replace=1'
  else
    Result := '';
end;

function WfImportOutcome(Status: Integer; const Body: string): TWfImportOutcome;
var
  Arr: TJsonArray;
  I: Integer;
  Miss: string;
  Root: TJsonObject;
begin
  Result := Default(TWfImportOutcome);
  Result.Kind := wiFailed;
  Root := JsonTryParse(Body);
  try
    if (Status = 409) and (Root <> nil) and Root.GetBool('clash', False) then
    begin
      Result.Kind := wiClash;
      Result.Id := Root.GetStr('id', '');
      Result.Suggested := Result.Id + '-2';
      Result.Text := 'A workflow ' + Result.Id + ' is already here. Import ' +
        'this one under another id, or replace that one.';
      Exit;
    end;
    if (Status < 200) or (Status > 299) or (Root = nil) then
    begin
      if (Root <> nil) and (Root.GetStr('error', '') <> '') then
        Result.Text := 'Couldn''t import: ' + Root.GetStr('error', '')
      else
        Result.Text := 'Couldn''t import: HTTP ' + IntToStr(Status);
      Exit;
    end;
    Result.Kind := wiStaged;
    Result.Id := Root.GetStr('id', '');
    Miss := '';
    Arr := Root.ChildArray('missing');
    if Arr <> nil then
      for I := 0 to Arr.Count - 1 do
      begin
        if Miss <> '' then
          Miss := Miss + '; ';
        Miss := Miss + Arr.ItemStr(I, '');
      end;
    Result.Text := 'Imported ' + Result.Id;
    if Root.GetBool('replaces', False) then
      Result.Text := Result.Text + ' (it replaces the one here once approved)';
    Result.Text := Result.Text + '. It waits under Waiting for approval: ' +
      'read its steps, then Approve.';
    if Miss <> '' then
      Result.Text := Result.Text + ' Missing on this machine: ' + Miss + '.';
  finally
    Root.Free;
  end;
end;

function WfExportLangCount: Integer;
begin
  Result := Length(EXPORT_LANGS);
end;

function WfExportLang(Index: Integer): string;
begin
  Result := EXPORT_LANGS[Index];
end;

function WfExportCaption(Index: Integer): string;
begin
  Result := EXPORT_CAPS[Index];
end;

function WfExportFileName(const Id, Lang: string): string;
var
  Base: string;
  I: Integer;
begin
  { ExportBaseName in PasClaw.Workflow.Export }
  Base := 'wf_' + Id;
  for I := 1 to Length(Base) do
    if not CharInSet(Base[I], ['a'..'z', 'A'..'Z', '0'..'9', '_']) then
      Base[I] := '_';
  if Lang = 'python' then
    Result := Base + '.py'
  else if Lang = 'pascal' then
    Result := Base + '.dpr'
  else
    Result := Id + '.pasclaw-workflow.json';
end;

function WfSavedFirstReason(const CurrentId: string; Dirty: Boolean;
  const Action: string): string;
begin
  Result := '';
  if Action = 'app' then
  begin
    if CurrentId = '' then
      Result := 'Save the workflow first: an app runs the saved workflow.'
    else if Dirty then
      Result := 'Save your changes first: the app is made from the saved ' +
        'workflow.';
  end
  else
  begin
    if CurrentId = '' then
      Result := 'Save the workflow first: Export writes the saved workflow.'
    else if Dirty then
      Result := 'Save your changes first: Export writes the saved workflow, ' +
        'without them.';
  end;
end;

function WfAppKindCount: Integer;
begin
  Result := Length(APP_KINDS);
end;

function WfAppKind(Index: Integer): string;
begin
  Result := APP_KINDS[Index];
end;

function WfAppCaption(Index: Integer): string;
begin
  Result := APP_CAPS[Index];
end;

function WfAppHint(const Kind: string): string;
begin
  if Kind = 'html' then
    Result := 'A page with a form for the inputs. Run goes through PasClaw, ' +
      'so editing the workflow changes the app.'
  else if Kind = 'python' then
    Result := 'workflow.py (the Python export) and a main.py that serves the ' +
      'form on its own port. A copy: make it again after editing.'
  else if Kind = 'fpc' then
    Result := 'The Object Pascal export, built with fpc against PasClaw''s ' +
      'sources (PASCLAW_SRC). Inputs go in inputs.json.'
  else if Kind = 'delphi' then
    Result := 'The Object Pascal export, built with Delphi (dcc64, Windows) ' +
      'against PasClaw''s sources. Inputs go in inputs.json.'
  else
    Result := '';
end;

function WfAppBody(const Kind, Project: string): string;
var
  O: TJsonObject;
begin
  O := TJsonObject.Create;
  try
    O.PutStr('kind', Kind);
    O.PutStr('project', Trim(Project));
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function WfAppOutcome(Status: Integer; const Body: string): TWfAppOutcome;
var
  Root: TJsonObject;
begin
  Result := Default(TWfAppOutcome);
  Root := JsonTryParse(Body);
  try
    if (Status < 200) or (Status > 299) or (Root = nil) then
    begin
      if (Root <> nil) and (Root.GetStr('error', '') <> '') then
        Result.Text := 'Couldn''t make the app: ' + Root.GetStr('error', '')
      else
        Result.Text := 'Couldn''t make the app: HTTP ' + IntToStr(Status);
      Exit;
    end;
    Result.Ok := True;
    Result.Project := Root.GetStr('project', '');
    Result.Kind := Root.GetStr('kind', '');
    Result.Text := 'Made the ' + Result.Kind + ' app ' + Result.Project +
      '. Open it from the desktop''s Apps.';
  finally
    Root.Free;
  end;
end;

end.
