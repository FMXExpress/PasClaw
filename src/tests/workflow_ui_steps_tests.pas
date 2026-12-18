program workflow_ui_steps_tests;
(*
  UI steps in workflows (PasClaw.Workflow's wait_for / expect sugar), with an
  INJECTED tool caller that plays the desktop: ui_tree answers with a screen
  held here, ui_type changes it. No gateway, no desktop, no network.

    - wait_for: the control appears after some looks; never appears and the
      step times out naming what it waited for; waits for one to be gone;
    - expect: a control is there / holds a value; a value equals; each failure
      is the run's error, with the author's message;
    - replay: one workflow whose ui_type / ui_click args are all
      {{inputs.x}}, run twice with different inputs;
    - the args a template leaves as text ("index":"2", "submit":"true")
      reach the desktop typed (PasClaw.Desktop.Screen.ScreenNormalizeArgs);
    - validation, the read-only classification's helper, the store's
      round trip.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  SysUtils, Classes,
  PasClaw.JSON,
  PasClaw.Desktop.Screen,   { ScreenNormalizeArgs }
  PasClaw.Workflow;

var
  Failures: Integer = 0;
  Checks: Integer = 0;

  { the fake desktop }
  GTreeCalls: Integer = 0;       { ui_tree calls in this run }
  GAppearAt: Integer = 0;        { the OK button is listed from this call on (0 = never) }
  GGoneAt: Integer = 0;          { the "Saving..." text is listed until this call (0 = always) }
  GLastTreeArgs: string = '';
  GTotal: string = '41';         { the "Total" edit's value }
  GCalls: TStringList = nil;     { "tool args" of every call, in order }
  GDesktopSaw: TStringList = nil; { ui_click / ui_type args as the desktop gets them }

procedure Check(Cond: Boolean; const Why: string);
begin
  Inc(Checks);
  if not Cond then begin WriteLn('FAIL: ', Why); Inc(Failures); end;
end;

procedure CheckHas(const Hay, Needle, Why: string);
begin
  Check(Pos(Needle, Hay) > 0, Why + ' -- wanted "' + Needle + '" in: ' + Hay);
end;

{ JSON text as this build's library writes it, so two can be compared. }
function Norm(const JSON: string): string;
var O: TJsonObject;
begin
  O := TJsonObject.Parse(JSON);
  try Result := O.ToJSON; finally O.Free; end;
end;

{ One member's JSON text: "x" for a string, 2, true. }
function Member(const JSON, Key: string): string;
var O: TJsonObject;
begin
  O := TJsonObject.Parse(JSON);
  try Result := Trim(O.GetRaw(Key, '<absent>')); finally O.Free; end;
end;

procedure ResetDesktop;
begin
  GTreeCalls := 0; GAppearAt := 0; GGoneAt := 0;
  GLastTreeArgs := ''; GTotal := '41';
  GCalls.Clear; GDesktopSaw.Clear;
end;

{ The screen as ui_tree writes it (PasClaw.Client.Screen's NodeLine). }
function TreeText: string;
begin
  Result :=
    'window "New Project" at 102,102 340x150 active' + #10 +
    '  titlebutton "Close" at 420,104 20x18' + #10 +
    '  button "Cancel" at 350,218 80x26' + #10;
  if (GAppearAt > 0) and (GTreeCalls >= GAppearAt) then
    Result := Result + '  button "OK" at 266,218 80x26' + #10;
  if (GGoneAt = 0) or (GTreeCalls < GGoneAt) then
    Result := Result + '  text "Saving..." at 114,170 316x26' + #10;
  Result := Result +
    '  text "She said \"hi\"" at 114,190 316x26' + #10 +
    '  edit "Total" at 114,140 316x22 value="' +
      StringReplace(GTotal, '"', '\"', [rfReplaceAll]) + '"' + #10 +
    'window "Projects" at 50,50 380x460' + #10 +
    '  button "OK then" at 60,60 80x26' + #10 +
    '  edit "Total" at 60,90 100x22 value="other window"';
end;

function DesktopCaller(const ToolName, ArgsJSON: string;
  out ResultText, ResultJSON, ErrMsg: string): Boolean;
var
  O: TJsonObject;
  Sent: string;
begin
  ResultText := ''; ResultJSON := ''; ErrMsg := '';
  Result := True;
  GCalls.Add(ToolName + ' ' + ArgsJSON);
  if ToolName = 'ui_tree' then
  begin
    Inc(GTreeCalls);
    GLastTreeArgs := ArgsJSON;
    ResultText := TreeText;
  end
  else if (ToolName = 'ui_type') or (ToolName = 'ui_click') then
  begin
    { what the real tool forwards to the desktop }
    Sent := ScreenNormalizeArgs(ArgsJSON);
    GDesktopSaw.Add(ToolName + ' ' + Sent);
    if ToolName = 'ui_type' then
    begin
      O := TJsonObject.Parse(Sent);
      try GTotal := O.GetStr('text', ''); finally O.Free; end;
    end;
    ResultText := 'done';
  end
  else if ToolName = 'no_desktop' then
  begin
    Result := False;
    ErrMsg := 'No PasClaw desktop is connected to show its screen.';
  end
  else
    ResultText := 'total=42';
  ResultJSON := '{"text":"' + JsonEscape(ResultText) + '"}';
end;

function Run(const SpecJSON, Inputs: string; out Res: TWorkflowNodeResultArray;
  out Err: string): Boolean;
var
  Spec: TWorkflowSpec;
  PErr: string;
begin
  Err := '';
  SetLength(Res, 0);
  if not ParseWorkflow(SpecJSON, Spec, PErr) then
  begin Err := 'parse: ' + PErr; Exit(False); end;
  Result := RunWorkflow(Spec, Inputs, DesktopCaller, Res, Err);
end;

function OneNode(const Node: string): string;
begin
  Result := '{"name":"t","nodes":[' + Node + '],"edges":[]}';
end;

{ ---------------------------------------------------------------- wait_for -- }

procedure TestWaitForAppears;
var Res: TWorkflowNodeResultArray; Err: string;
begin
  ResetDesktop;
  GAppearAt := 3;
  Check(Run(OneNode('{"id":"w","tool":"wait_for","args":{"name":"OK","role":"button",' +
    '"window":"New Project","exact":true,"interval_ms":1,"timeout_ms":50}}'), '{}', Res, Err),
    'wait_for appears: the run succeeds (' + Err + ')');
  Check(GTreeCalls = 3, Format('wait_for appears: 3 looks, got %d', [GTreeCalls]));
  Check(GCalls.Count = 3, 'wait_for appears: nothing but ui_tree is called');
  Check(GLastTreeArgs = Norm('{"window":"New Project"}'),
    'wait_for appears: ui_tree is asked for that window: ' + GLastTreeArgs);
  Check((Length(Res) = 1) and Res[0].Ok and (Res[0].Tool = 'wait_for'),
    'wait_for appears: one ok result, reported as wait_for');
  if Length(Res) = 1 then
  begin
    Check(Res[0].Text = 'button "OK" at 266,218 80x26',
      'wait_for appears: the step''s output is the control''s line: ' + Res[0].Text);
    Check(Member(Res[0].JSON, 'state') = '"present"', 'wait_for appears: state in the result: ' + Res[0].JSON);
  end;
end;

procedure TestWaitForTimesOut;
var Res: TWorkflowNodeResultArray; Err: string;
begin
  ResetDesktop;       { GAppearAt = 0: the OK button never comes }
  Check(not Run(OneNode('{"id":"w","tool":"wait_for","args":{"name":"OK","role":"button",' +
    '"window":"New Project","exact":true,"interval_ms":10,"timeout_ms":30}}'), '{}', Res, Err),
    'wait_for timeout: the run fails');
  CheckHas(Err, 'node "w" (wait_for) failed', 'wait_for timeout: the step is named');
  CheckHas(Err, 'timed out after 30 ms waiting for button "OK" in window "New Project" to appear',
    'wait_for timeout: the message names what it waited for');
  Check(GTreeCalls = 4, Format('wait_for timeout: 4 looks in 30 ms at 10 ms (0, 10, 20, 30), got %d', [GTreeCalls]));
  Check((Length(Res) = 1) and (not Res[0].Ok), 'wait_for timeout: a failed step result');
  { an interval as long as the timeout still waits it out: a control that
    appears meanwhile is seen at the last look }
  ResetDesktop;
  GAppearAt := 2;
  Check(Run(OneNode('{"id":"w","tool":"wait_for","args":{"name":"OK","role":"button",' +
    '"window":"New Project","exact":true,"interval_ms":40,"timeout_ms":40}}'), '{}', Res, Err),
    'wait_for: interval = timeout still looks again after waiting (' + Err + ')');
  Check(GTreeCalls = 2, Format('wait_for: interval = timeout is two looks, got %d', [GTreeCalls]));
  { "OK then" in the other window is a partial match: without exact it counts }
  ResetDesktop;
  Check(Run(OneNode('{"id":"w","tool":"wait_for","args":{"name":"OK","role":"button",' +
    '"interval_ms":1,"timeout_ms":5}}'), '{}', Res, Err),
    'wait_for: a part of the name finds, as ui_click does (' + Err + ')');
  { ...but not when the window is named }
  ResetDesktop;
  Check(not Run(OneNode('{"id":"w","tool":"wait_for","args":{"name":"OK","role":"button",' +
    '"window":"New Project","interval_ms":1,"timeout_ms":3}}'), '{}', Res, Err),
    'wait_for: a control in another window does not count');
end;

procedure TestWaitForGone;
var Res: TWorkflowNodeResultArray; Err: string;
begin
  ResetDesktop;
  GGoneAt := 4;
  Check(Run(OneNode('{"id":"w","tool":"wait_for","args":{"name":"Saving...","state":"gone",' +
    '"interval_ms":1,"timeout_ms":50}}'), '{}', Res, Err),
    'wait_for gone: the run succeeds (' + Err + ')');
  Check(GTreeCalls = 4, Format('wait_for gone: 4 looks, got %d', [GTreeCalls]));
  Check((Length(Res) = 1) and (Res[0].Text = 'gone'), 'wait_for gone: output "gone"');
  ResetDesktop;       { never goes }
  Check(not Run(OneNode('{"id":"w","tool":"wait_for","args":{"name":"Saving...","state":"gone",' +
    '"interval_ms":5,"timeout_ms":10}}'), '{}', Res, Err), 'wait_for gone: times out');
  CheckHas(Err, 'timed out after 10 ms waiting for control "Saving..." to be gone (still there: text "Saving..."',
    'wait_for gone: the message says it is still there');
end;

procedure TestWaitForValue;
var Res: TWorkflowNodeResultArray; Err: string;
begin
  ResetDesktop;
  Check(not Run(OneNode('{"id":"w","tool":"wait_for","args":{"name":"Total","role":"edit",' +
    '"window":"New Project","equals":"42","interval_ms":1,"timeout_ms":2}}'), '{}', Res, Err),
    'wait_for value: 41 is not 42');
  CheckHas(Err, 'waiting for edit "Total" in window "New Project" with value "42" to appear ' +
    '(it is there, with value "41")', 'wait_for value: the message says what it holds');
  ResetDesktop;
  Check(not Run(OneNode('{"id":"w","tool":"no_desktop","args":{}},' +
    '{"id":"x","tool":"wait_for","args":{"name":"{{nodes.w}}"}}'), '{}', Res, Err),
    'a failed step before a wait_for stops the run');
  Check(GTreeCalls = 0, 'the wait_for after a failed step never looks');
end;

{ ------------------------------------------------------------------ expect -- }

procedure TestExpectUi;
var Res: TWorkflowNodeResultArray; Err: string;
begin
  ResetDesktop;
  Check(Run(OneNode('{"id":"e","tool":"expect","args":{"name":"Cancel","role":"button"}}'),
    '{}', Res, Err), 'expect control: passes (' + Err + ')');
  Check(GTreeCalls = 1, Format('expect control: one look, got %d', [GTreeCalls]));
  ResetDesktop;
  Check(Run(OneNode('{"id":"e","tool":"expect","args":{"name":"Total","window":"New Project","equals":"41"}}'),
    '{}', Res, Err), 'expect value of a control: passes (' + Err + ')');
  Check((Length(Res) = 1) and (Member(Res[0].JSON, 'value') = '"41"'),
    'expect: the control''s value is in the result');
  Check(Run(OneNode('{"id":"e","tool":"expect","args":{"role":"text","contains":"said \"hi\""}}'),
    '{}', Res, Err), 'expect text: a label''s text is its name, quotes unescaped (' + Err + ')');
  Check(Run(OneNode('{"id":"e","tool":"expect","args":{"name":"OK","exact":"true","state":"gone"}}'),
    '{}', Res, Err), 'expect gone: passes while it is not there (' + Err + ')');

  ResetDesktop;
  Check(not Run(OneNode('{"id":"e","tool":"expect","args":{"name":"OK","role":"button",' +
    '"window":"New Project","message":"The dialog never offered OK"}}'), '{}', Res, Err),
    'expect control: fails when it is not there');
  Check(GTreeCalls = 1, 'expect control: a failing expect looks once, it does not wait');
  CheckHas(Err, 'node "e" (expect) failed: The dialog never offered OK: expected button "OK" ' +
    'in window "New Project" on the screen, but it is not there', 'expect control: the message');
  Check(not Run(OneNode('{"id":"e","tool":"expect","args":{"name":"Total","role":"edit",' +
    '"window":"New Project","equals":"42"}}'), '{}', Res, Err), 'expect value of a control: fails');
  CheckHas(Err, 'expected edit "Total" in window "New Project" with value "42", but its value is "41"',
    'expect value of a control: the message says what it holds');
  Check(not Run(OneNode('{"id":"e","tool":"expect","args":{"role":"edit","window":"New Project","equals":"42"}}'),
    '{}', Res, Err), 'expect by role alone: fails');
  CheckHas(Err, 'expected an edit in window "New Project" with value "42", but its value is "41"',
    'expect by role alone: the message');
  Check(not Run(OneNode('{"id":"e","tool":"expect","args":{"name":"Cancel","state":"gone"}}'),
    '{}', Res, Err), 'expect gone: fails while it is there');
  CheckHas(Err, 'expected control "Cancel" to be gone, but it is on the screen: button "Cancel"',
    'expect gone: the message');
  Check(not Run(OneNode('{"id":"e","tool":"expect","args":{"name":"Cancel","state":"sideways"}}'),
    '{}', Res, Err), 'expect: an unknown state fails the step');
  CheckHas(Err, '"state" is "sideways"', 'expect: the state error');
end;

procedure TestExpectValue;
var Res: TWorkflowNodeResultArray; Err: string;
const
  PRE = '{"id":"calc","tool":"calc","args":{}},';
begin
  ResetDesktop;
  Check(Run(OneNode(PRE + '{"id":"e","tool":"expect","args":{"actual":"{{nodes.calc}}","equals":"total=42"}}'),
    '{}', Res, Err), 'expect value: equals passes (' + Err + ')');
  Check(GCalls.Count = 1, Format('expect value: no tool is called for it (%d calls)', [GCalls.Count]));
  Check((Length(Res) = 2) and Res[1].Ok and (Res[1].Text = 'total=42'),
    'expect value: its output is the value');
  Check(Run(OneNode(PRE + '{"id":"e","tool":"expect","args":{"actual":"{{nodes.calc.text}}","contains":"=42"}}'),
    '{}', Res, Err), 'expect value: contains passes, through a selector (' + Err + ')');
  Check(Run(OneNode('{"id":"e","tool":"expect","args":{"actual":"{{inputs.n}}","equals":"7"}}'),
    '{"n":7}', Res, Err), 'expect value: an input, a number given as a number (' + Err + ')');

  Check(not Run(OneNode(PRE + '{"id":"e","tool":"expect","args":{"actual":"{{nodes.calc}}",' +
    '"equals":"total=43","message":"Wrong total"}},{"id":"after","tool":"calc","args":{"x":"{{nodes.e}}"}}'),
    '{}', Res, Err), 'expect value: equals fails');
  CheckHas(Err, 'node "e" (expect) failed: Wrong total: expected "total=42" to equal "total=43"',
    'expect value: the message');
  Check(Length(Res) = 2, 'expect value: the steps after a failed expect do not run');
  Check(not Run(OneNode(PRE + '{"id":"e","tool":"expect","args":{"actual":"{{nodes.calc}}","contains":"zebra"}}'),
    '{}', Res, Err), 'expect value: contains fails');
  CheckHas(Err, 'expected "total=42" to contain "zebra"', 'expect value: the contains message');
  Check(not Run(OneNode('{"id":"e","tool":"expect","args":{"actual":"{{inputs.n}}"}}'),
    '{"n":""}', Res, Err), 'expect value: with nothing to compare, empty fails');
  CheckHas(Err, 'expected a value, but it is empty', 'expect value: the empty message');
  Check(not Run(OneNode('{"id":"e","tool":"expect","args":{"message":"x"}}'), '{}', Res, Err),
    'expect: nothing to check fails the step');
  CheckHas(Err, 'needs "name" or "role"', 'expect: says what it needs');
end;

{ ------------------------------------------------------------------ replay -- }

const
  FILL_FORM =
    '{"id":"fill","name":"fill","inputs":[{"name":"field","type":"string","required":true},' +
    '{"name":"amount","type":"string","required":true},{"name":"which","type":"integer"},' +
    '{"name":"enter","type":"boolean"},{"name":"button","type":"string"}],' +
    '"nodes":[' +
    '{"id":"ready","tool":"wait_for","args":{"name":"{{inputs.field}}","role":"edit","window":"New Project","interval_ms":1,"timeout_ms":20}},' +
    '{"id":"type","tool":"ui_type","args":{"name":"{{inputs.field}}","window":"New Project","index":"{{inputs.which}}","text":"{{inputs.amount}}","submit":"{{inputs.enter}}"}},' +
    '{"id":"shown","tool":"wait_for","args":{"name":"{{inputs.field}}","window":"New Project","equals":"{{inputs.amount}}","interval_ms":1,"timeout_ms":20}},' +
    '{"id":"press","tool":"ui_click","args":{"name":"{{inputs.button}}","window":"New Project","double":"{{inputs.enter}}"}},' +
    '{"id":"check","tool":"expect","args":{"actual":"{{nodes.shown.value}}","equals":"{{inputs.amount}}","message":"The box does not hold what was typed"}}' +
    '],"edges":[{"from":"ready","to":"type"},{"from":"type","to":"shown"},{"from":"shown","to":"press"},{"from":"press","to":"check"}],' +
    '"outputs":[{"name":"typed","value":"{{nodes.shown.value}}","type":"string"}]}';

procedure TestReplay;
var
  Spec: TWorkflowSpec;
  Res: TWorkflowNodeResultArray;
  Err, Out1, Out2: string;
  O: TJsonObject;
begin
  Check(ParseWorkflow(FILL_FORM, Spec, Err), 'replay: parses (' + Err + ')');

  ResetDesktop;
  Check(RunWorkflowRepeated(Spec, '{"field":"Total","amount":"12.50","which":1,"enter":true,"button":"Cancel"}',
    DesktopCaller, Res, Err), 'replay: first run (' + Err + ')');
  Out1 := ResolveWorkflowOutputs(Spec, '{}', Res);
  Check(GDesktopSaw.Count = 2, Format('replay 1: a type and a click reached the desktop (%d)', [GDesktopSaw.Count]));
  if GDesktopSaw.Count = 2 then
  begin
    O := TJsonObject.Parse(Copy(GDesktopSaw[0], Length('ui_type ') + 1, MaxInt));
    try
      Check(O.GetStr('name', '') = 'Total', 'replay 1: the box named by the input');
      Check(O.GetStr('text', '') = '12.50', 'replay 1: the text from the input');
      Check(O.GetRaw('index', '') = '1', 'replay 1: index reaches the desktop a number: ' + O.GetRaw('index', ''));
      Check(O.GetRaw('submit', '') = 'true', 'replay 1: submit reaches the desktop a boolean: ' + O.GetRaw('submit', ''));
    finally
      O.Free;
    end;
    Check(Member(Copy(GDesktopSaw[1], 10, MaxInt), 'name') = '"Cancel"', 'replay 1: the button named by the input: ' + GDesktopSaw[1]);
    Check(Member(Copy(GDesktopSaw[1], 10, MaxInt), 'double') = 'true', 'replay 1: double reaches the desktop a boolean: ' + GDesktopSaw[1]);
  end;
  Check(Member(Out1, 'typed') = '"12.50"', 'replay 1: the output is what was typed: ' + Out1);

  { the same workflow again, other inputs -- as text this time, the way the
    command line and a form give them }
  ResetDesktop;
  Check(RunWorkflowRepeated(Spec, '{"field":"total","amount":"He said \"7\" {x}","which":"2","enter":"false","button":"Close"}',
    DesktopCaller, Res, Err), 'replay: second run (' + Err + ')');
  Out2 := ResolveWorkflowOutputs(Spec, '{}', Res);
  Check(GDesktopSaw.Count = 2, 'replay 2: a type and a click reached the desktop');
  if GDesktopSaw.Count = 2 then
  begin
    O := TJsonObject.Parse(Copy(GDesktopSaw[0], Length('ui_type ') + 1, MaxInt));
    try
      Check(O.GetStr('text', '') = 'He said "7" {x}', 'replay 2: the second text, quotes and braces whole: ' + O.GetStr('text', ''));
      Check(O.GetRaw('index', '') = '2', 'replay 2: index 2 a number: ' + O.GetRaw('index', ''));
      Check(O.GetRaw('submit', '') = 'false', 'replay 2: submit false a boolean: ' + O.GetRaw('submit', ''));
    finally
      O.Free;
    end;
    Check(Member(Copy(GDesktopSaw[1], 10, MaxInt), 'name') = '"Close"', 'replay 2: the second button: ' + GDesktopSaw[1]);
    Check(Member(Copy(GDesktopSaw[1], 10, MaxInt), 'double') = 'false', 'replay 2: double false a boolean: ' + GDesktopSaw[1]);
  end;
  O := TJsonObject.Parse(Out2);
  try
    Check(O.GetStr('typed', '') = 'He said "7" {x}', 'replay 2: the output is the second text');
  finally
    O.Free;
  end;
  Check(Out1 <> Out2, 'replay: the two runs differ');

  { a wrong screen fails the replay at the expect-like wait, by name }
  ResetDesktop;
  Check(not RunWorkflowRepeated(Spec, '{"field":"Nowhere","amount":"1","which":1,"enter":true,"button":"Cancel"}',
    DesktopCaller, Res, Err), 'replay: a field that is not on the screen fails');
  CheckHas(Err, 'node "ready" (wait_for) failed: timed out after 20 ms waiting for edit "Nowhere" in window "New Project" to appear',
    'replay: the failure names the control from the input');
  Check(GDesktopSaw.Count = 0, 'replay: nothing is typed when the box never showed');
end;

procedure TestNormalizeArgs;
begin
  Check(ScreenNormalizeArgs('{"name":"A","index":"3","double":"true","submit":"no"}') =
    Norm('{"name":"A","index":3,"double":true,"submit":false}'),
    'normalize: text becomes typed: ' + ScreenNormalizeArgs('{"name":"A","index":"3","double":"true","submit":"no"}'));
  Check(ScreenNormalizeArgs('{"name":"A","index":2,"double":false,"submit":true}') =
    Norm('{"name":"A","index":2,"double":false,"submit":true}'), 'normalize: typed values are left alone');
  Check(ScreenNormalizeArgs('{"name":"A","index":"","double":"maybe","submit":""}') = Norm('{"name":"A"}'),
    'normalize: text that is no number / yes-no is dropped (= not given): ' +
    ScreenNormalizeArgs('{"name":"A","index":"","double":"maybe","submit":""}'));
  Check(ScreenNormalizeArgs('{"name":"7","text":"true","window":"1"}') = Norm('{"name":"7","text":"true","window":"1"}'),
    'normalize: name, text and window stay text');
  Check(ScreenNormalizeArgs('not json') = '{}', 'normalize: not an object is an empty one');
  Check(ScreenNormalizeArgs('') = '{}', 'normalize: empty is an empty object');
end;

{ ------------------------------------------------- matcher, validate, store -- }

procedure TestMatcher;
var
  M: TWorkflowUiMatch;
  Seen, Val: string;
begin
  GTreeCalls := 0; GAppearAt := 0; GGoneAt := 0; GTotal := 'a "b" c';
  M := Default(TWorkflowUiMatch);
  M.Enabled := True;
  M.Name := 'total'; M.Role := 'edit';
  Check(UiTreeMatch(TreeText, M, Seen, Val) = WorkflowUiPresent, 'match: name ignores case');
  Check(Val = 'a "b" c', 'match: an escaped quote in a value is read back: ' + Val);
  { a value of several lines: the screen writes the break as \n }
  GTotal := 'one\ntwo';
  M.HasEquals := True; M.Equals := 'one' + #10 + 'two';
  Check(UiTreeMatch(TreeText, M, Seen, Val) = WorkflowUiPresent, 'match: equals with a line break in it');
  M.HasEquals := False; M.HasContains := True; M.Contains := 'e' + #13#10 + 't';
  Check(UiTreeMatch(TreeText, M, Seen, Val) = WorkflowUiPresent, 'match: contains across a line break');
  M.HasContains := False;
  M.Window := 'projects';
  Check((UiTreeMatch(TreeText, M, Seen, Val) = WorkflowUiPresent) and (Val = 'other window'),
    'match: the window narrows it: ' + Val);
  M.Window := 'no such window';
  Check(UiTreeMatch(TreeText, M, Seen, Val) = WorkflowUiGone, 'match: no such window, gone');
  M := Default(TWorkflowUiMatch);
  M.Enabled := True; M.Role := 'window'; M.Name := 'Projects';
  Check(UiTreeMatch(TreeText, M, Seen, Val) = WorkflowUiPresent, 'match: a window''s own line');
  M.Name := 'more lines';
  M.Role := '';
  Check(UiTreeMatch('... 12 more lines not shown: pass "window" to read one window in full.', M, Seen, Val) = WorkflowUiGone,
    'match: the truncation note is not a control');
  Check(UiTreeMatch('Nothing is on the screen.', M, Seen, Val) = WorkflowUiGone, 'match: an empty screen');
  GTotal := '41';
end;

function NoToolsExist(const ToolName, ArgsJSON: string;
  out ResultText, ResultJSON, ErrMsg: string): Boolean;
begin
  ResultText := ''; ResultJSON := ''; ErrMsg := '';
  Result := False;
end;

procedure TestValidateAndStore;
var
  Spec, Back: TWorkflowSpec;
  Err, Errs, Tool: string;
begin
  Check(ParseWorkflow(OneNode('{"id":"w","tool":"wait_for","args":{"name":"OK","state":"{{inputs.s}}"}},' +
    '{"id":"e","tool":"expect","args":{"actual":"{{nodes.w}}","contains":"OK"}}'), Spec, Err), 'validate: parses');
  Check(ValidateWorkflow(Spec, NoToolsExist, Errs),
    'validate: wait_for / expect are not looked up as registered tools: ' + Errs);
  Check(WorkflowUiStep(Spec.Nodes[0], Tool) and (Tool = 'ui_tree'), 'a wait_for reads with ui_tree');
  Check(WorkflowUiStep(Spec.Nodes[1], Tool) and (Tool = ''), 'an expect on a value calls nothing');
  Check(ParseWorkflow(WorkflowToJSON(Spec), Back, Err) and (Length(Back.Nodes) = 2) and
    (Back.Nodes[0].Tool = 'wait_for') and (Back.Nodes[0].ArgsJSON = Spec.Nodes[0].ArgsJSON) and
    (not Back.Nodes[0].Await.Enabled), 'store: the steps round-trip as written, no await stored');

  Check(ParseWorkflow(OneNode('{"id":"w","tool":"wait_for","args":{"window":"X"}},' +
    '{"id":"e","tool":"expect","args":{"name":"A","state":"upside"}},' +
    '{"id":"c","tool":"ui_click","args":{"name":"A"}}'), Spec, Err), 'validate: parses');
  Check(not ValidateWorkflow(Spec, nil, Errs), 'validate: bad steps are refused');
  CheckHas(Errs, 'node "w": wait_for needs "name" or "role"', 'validate: wait_for with nothing to look for');
  CheckHas(Errs, 'node "e": expect: "state" is "upside"', 'validate: a literal bad state');
  Check(not WorkflowUiStep(Spec.Nodes[2], Tool), 'ui_click is an ordinary tool step');
end;

begin
  GCalls := TStringList.Create;
  GDesktopSaw := TStringList.Create;
  TestWaitForAppears;
  TestWaitForTimesOut;
  TestWaitForGone;
  TestWaitForValue;
  TestExpectUi;
  TestExpectValue;
  TestReplay;
  TestNormalizeArgs;
  TestMatcher;
  TestValidateAndStore;
  if Failures > 0 then
  begin WriteLn('workflow_ui_steps_tests: ', Failures, ' failure(s) of ', Checks, ' checks'); Halt(1); end;
  WriteLn('workflow_ui_steps_tests: all ', Checks, ' checks passed');
end.
