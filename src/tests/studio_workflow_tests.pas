program studio_workflow_tests;
(*
  Studio's FMX-free Workflow, Sessions search and Updates logic
  (studio/PasclawWorkflowEdit.pas, studio/PasclawSearchUpdate.pas):

    - the web editor's own save (fixtures/studio_workflow/web_saved.json,
      written by studio_workflow_roundtrip_e2e.js from the web UI) as
      Studio's fields and back: the same JSON, with the input types, the
      input that is not required, the output type, the await block, the
      steps' places, the boxes' places and the loop;
    - a workflow without inputs keeps none; unmoved boxes add no ui block;
      a step without a place gets none; Studio's pan rides in ui;
    - no name, or a step whose arguments are no JSON object: refused;
    - the fields: inputs, outputs (with and without "="), setting an
      output's template (replace, add, case kept);
    - templates: the drag reference per tool, what reads inputs, which
      step a template names, the derived wires (no INPUT wire without a
      declared input; no OUTPUT wire to a step that is gone);
    - the loop as the web parses it (case, digits, the first arrow,
      ignored lines) and its problems;
    - the box rows;
    - Import's answers (staged, clash, refused), its query; Export's file
      names; why an export or app waits for a save; Make app's body and
      answers;
    - message search: the query, when it asks, its path, title matches,
      hits parsed, the ones to show, the snippet as text, the hit line,
      the count;
    - updates: the check in its states, the question, the install's
      answers, a restart's failure.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes, PasClaw.JSON, PasclawWorkflowEdit, PasclawSearchUpdate;

var
  Failures: Integer = 0;
  Checks: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  Inc(Checks);
  if not Cond then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Msg);
  end;
end;

procedure CheckEq(const Got, Want, Msg: string);
begin
  Inc(Checks);
  if Got <> Want then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Msg);
    WriteLn('  got:  ', Got);
    WriteLn('  want: ', Want);
  end;
end;

function ReadFile(const Path: string): string;
var
  L: TStringList;
begin
  L := TStringList.Create;
  try
    L.LoadFromFile(Path);
    Result := L.Text;
  finally
    L.Free;
  end;
end;

(* JSON with every object's keys sorted, so two bodies compare by meaning. *)
function Canon(const Raw: string): string; forward;

function CanonObj(O: TJsonObject): string;
var
  I: Integer;
  K: TStringList;
begin
  K := O.Keys;
  try
    K.Sort;
    Result := '{';
    for I := 0 to K.Count - 1 do
    begin
      if I > 0 then
        Result := Result + ',';
      Result := Result + '"' + K[I] + '":' + Canon(O.GetRaw(K[I], 'null'));
    end;
    Result := Result + '}';
  finally
    K.Free;
  end;
end;

function Canon(const Raw: string): string;
var
  A: TJsonArray;
  I: Integer;
  O: TJsonObject;
  T: string;
begin
  T := Trim(Raw);
  if (T <> '') and (T[1] = '{') then
  begin
    O := JsonTryParse(T);
    try
      Result := CanonObj(O);
    finally
      O.Free;
    end;
  end
  else if (T <> '') and (T[1] = '[') then
  begin
    A := JsonTryParseArray(T);
    try
      Result := '[';
      for I := 0 to A.Count - 1 do
      begin
        if I > 0 then
          Result := Result + ',';
        Result := Result + Canon(A.ItemRaw(I, 'null'));
      end;
      Result := Result + ']';
    finally
      A.Free;
    end;
  end
  else
    Result := T;
end;

var
  FixDir: string;

procedure TestWebRoundTrip;
var
  Doc: TWfDoc;
  Err: string;
  Json: string;
  M: TWfIoMeta;
  Web: string;
begin
  Web := ReadFile(FixDir + 'web_saved.json');
  Check(WfDocFromSpec(Web, Doc), 'web fixture parses');
  CheckEq(Doc.Name, 'rt', 'name');
  CheckEq(Doc.InputsText, 'prompt, tone', 'inputs as the field shows them');
  CheckEq(Doc.OutputsText, 'summary = {{nodes.draft}}' + #10 +
    'gen = {{nodes.gen.output[0]}}', 'outputs as the field shows them');
  CheckEq(Doc.LoopText, 'max = 3' + #10 + 'until = {{nodes.judge.done}}' +
    #10 + 'summary -> prompt', 'loop as the web writes it');
  Check(WfFindMeta(Doc.InMeta, 'tone', M) and M.HasRequired and not M.Required,
    'tone stays not required');
  Check(WfFindMeta(Doc.OutMeta, 'summary', M) and (M.IoType = 'text'),
    'summary keeps its type');
  Check(Length(Doc.Nodes) = 3, 'three steps');
  Check(Pos('replicate__get_predictions', Doc.Nodes[2].Await) > 0,
    'the await block is kept');
  Check(Doc.Nodes[0].HasPos and (Doc.Nodes[0].X = 216) and (Doc.Nodes[0].Y = 48),
    'a step''s place');
  Check(Doc.HasIn and (Doc.InX = 24) and Doc.HasOut and (Doc.OutX = 720),
    'the boxes'' places');
  Check(not Doc.HasPan, 'the web saves no pan');
  Check(WfSpecFromDoc(Doc, True, Json, Err), 'saves: ' + Err);
  CheckEq(Canon(Json), Canon(Web), 'Studio''s save is the web''s save');
  (* the gateway's GET of it opens the same *)
  Check(WfDocFromSpec(ReadFile(FixDir + 'gateway_get.json'), Doc), 'GET parses');
  Check(WfSpecFromDoc(Doc, True, Json, Err), 'GET saves');
  CheckEq(Canon(Json), Canon(Web), 'opened from the GET, the same save');
  Check(WfSpecFromDoc(Doc, False, Json, Err) and (Pos('"id":"rt"', Canon(Json)) = 0),
    'without KeepId no id is sent');
end;

procedure TestSpecEdges;
var
  Doc: TWfDoc;
  Err: string;
  Json: string;
begin
  (* no inputs stays none (Studio used to add "prompt") *)
  Check(WfDocFromSpec('{"workflow":{"name":"w","nodes":[{"id":"a","tool":"llm",' +
    '"args":{"prompt":"hi"}}],"edges":[]}}', Doc), 'wrapped spec parses');
  CheckEq(Doc.InputsText, '', 'no inputs: the field stays empty');
  Check(not Doc.Nodes[0].HasPos, 'a step without a place has none');
  Check(WfSpecFromDoc(Doc, False, Json, Err), 'saves');
  Json := Canon(Json);
  Check(Pos('"inputs":[]', Json) > 0, 'no inputs saved: ' + Json);
  Check(Pos('"ui"', Json) = 0, 'unmoved boxes: no ui block');
  Check(Pos('"x"', Json) = 0, 'no place invented for a step');
  Check(Pos('"loop"', Json) = 0, 'no loop when there is none');
  Check(Pos('"outputs":[]', Json) > 0, 'outputs always sent, as the web does');
  (* defaults for a new input / output *)
  Doc.InputsText := 'q';
  Doc.OutputsText := 'r = {{nodes.a}}';
  Doc.HasPan := True;
  Doc.PanX := -40;
  Doc.PanY := 12;
  Check(WfSpecFromDoc(Doc, False, Json, Err), 'saves 2');
  Json := Canon(Json);
  Check(Pos('{"name":"q","required":true,"type":"string"}', Json) > 0,
    'a new input: string, required: ' + Json);
  Check(Pos('"type":"string","value":"{{nodes.a}}"}', Json) > 0, 'a new output: string');
  Check(Pos('"pan_x":-40', Json) > 0, 'Studio''s pan rides in ui');
  Check(Pos('"in_x"', Json) = 0, 'pan alone moves no box');
  (* refusals *)
  Doc.Name := '  ';
  Check(not WfSpecFromDoc(Doc, False, Json, Err), 'no name: refused');
  CheckEq(Err, 'Give the workflow a name first.', 'no name: why');
  Doc.Name := 'w';
  Doc.Nodes[0].Args := '{"prompt": ';
  Check(not WfSpecFromDoc(Doc, False, Json, Err), 'bad args: refused');
  CheckEq(Err, 'The arguments of step a aren''t valid JSON.', 'bad args: why');
  Doc.Nodes[0].Args := '[1]';
  Check(not WfSpecFromDoc(Doc, False, Json, Err), 'args that are an array: refused');
  Check(not WfDocFromSpec('nope', Doc), 'not JSON: no doc');
  (* empty edge ends dropped, as the web filters them *)
  Check(WfDocFromSpec('{"name":"e","nodes":[],"edges":[{"from":"a","to":""},' +
    '{"from":"a","to":"b"}]}', Doc), 'edges spec');
  Check(WfSpecFromDoc(Doc, False, Json, Err), 'edges spec saves: ' + Err);
  Check(Pos('"edges":[{"from":"a","to":"b"}]', Canon(Json)) > 0,
    'half edges dropped: ' + Json);
end;

procedure TestFields;
var
  D: TWfOutputDefs;
  N: TWfTexts;
begin
  N := WfInputNames(' a , ,b,');
  Check((Length(N) = 2) and (N[0] = 'a') and (N[1] = 'b'), 'input names');
  D := WfOutputDefs('x = {{nodes.a}}' + #13#10 + '  ' + #10 + 'y' + #10 +
    '= z' + #10 + 'w = a = b');
  Check(Length(D) = 3, 'output defs: blank and nameless out');
  CheckEq(D[0].Value, '{{nodes.a}}', 'output value');
  CheckEq(D[1].Name + '|' + D[1].Value, 'y|', 'output without =');
  CheckEq(D[2].Value, 'a = b', 'split at the first =');
  CheckEq(WfSetOutputTemplate('a = 1' + #10 + 'b = 2', 'b', 'T'),
    'a = 1' + #10 + 'b = T', 'set: replaces');
  CheckEq(WfSetOutputTemplate('a = 1', 'c', 'T'), 'a = 1' + #10 + 'c = T',
    'set: adds');
  CheckEq(WfSetOutputTemplate('A = 1', 'a', 'T'), 'A = 1' + #10 + 'a = T',
    'set: names compare exactly, as the web');
  CheckEq(WfSetOutputTemplate('', 'n', 'T'), 'n = T', 'set: first output');
end;

procedure TestTemplates;
var
  R: TWfTexts;
  W: TWfIoWires;
begin
  CheckEq(WfDefaultRef('g', 'replicate'), '{{nodes.g.output[0]}}', 'ref: replicate');
  CheckEq(WfDefaultRef('g', ' Replicate__Create_Predictions '),
    '{{nodes.g.output[0]}}', 'ref: create_predictions, any case');
  CheckEq(WfDefaultRef('g', 'llm'), '{{nodes.g}}', 'ref: llm is bare');
  CheckEq(WfDefaultRef('g', 'replicate__get_predictions'), '{{nodes.g}}',
    'ref: other replicate tools are bare');
  CheckEq(WfInputRef('p'), '{{inputs.p}}', 'input ref');
  Check(WfReadsInputs('{"a":"{{ inputs.x}}"}'), 'reads inputs, spaced');
  Check(not WfReadsInputs('{"a":"{inputs.x}"}'), 'one brace is no template');
  Check(not WfReadsInputs('{"a":"inputs.x"}'), 'no braces');
  R := WfInputsRead('{{inputs.a}} {{inputs.b-c}} {{inputs.a}}');
  Check((Length(R) = 2) and (R[1] = 'b-c'), 'inputs read, once each');
  CheckEq(WfTemplateNode('x {{inputs.a}} {{ nodes.st_1.output[0]}}'), 'st_1',
    'template node after another template');
  CheckEq(WfTemplateNode('{{nodes.}}'), '', 'no id');
  W := WfDeriveIoWires('p, q', 'o = {{nodes.b}}' + #10 + 'z = {{nodes.gone}}',
    ['a', 'b', 'c'], ['{"x":"{{inputs.q}} {{inputs.p}}"}', '{}',
    '{"x":"{{inputs.undeclared}}"}']);
  Check(Length(W) = 3, 'wires: two in, one out');
  Check((W[0].Kind = wwInput) and (W[0].NodeId = 'a') and (W[0].Field = 'q'),
    'wire: first declared input read');
  Check((W[1].NodeId = 'c') and (W[1].Field = ''), 'wire: undeclared input still wires');
  Check((W[2].Kind = wwOutput) and (W[2].NodeId = 'b') and (W[2].Field = 'o'),
    'wire: output field from its template');
  W := WfDeriveIoWires('', '', ['a'], ['{"x":"{{inputs.p}}"}']);
  Check(Length(W) = 0, 'no INPUT wire without a declared input');
end;

procedure TestLoop;
var
  I: TWfTexts;
  L: TWfLoop;
begin
  L := WfParseLoop('MAX = 7x' + #10 + 'until={{nodes.j.done}}' + #10 +
    'a->b->c' + #10 + 'nonsense' + #10 + '->x' + #10 + 'until =');
  Check(L.Present, 'loop present');
  Check(L.Max = 7, 'max: leading digits, any case');
  CheckEq(L.UntilTpl, '{{nodes.j.done}}', 'until');
  Check(Length(L.Feedback) = 1, 'one feedback pair');
  CheckEq(L.Feedback[0].Output + '|' + L.Feedback[0].Input, 'a|b->c',
    'the first arrow splits');
  L := WfParseLoop('nonsense');
  Check(not L.Present, 'no loop line: no loop');
  L := WfParseLoop('');
  CheckEq(WfLoopText(L), '', 'no loop, no text');
  L := WfParseLoop('max = 0');
  CheckEq(WfLoopText(L), 'max = 1', 'max 0 writes as 1, as the web');
  I := WfLoopIssues('max = 5', 'p', 'o = x');
  Check(Length(I) = 0, 'a good loop');
  I := WfLoopIssues('max = 101', '', '');
  Check((Length(I) = 1) and (Pos('1 to 100', I[0]) > 0), 'max over the cap');
  I := WfLoopIssues('max = 0', '', '');
  Check(Length(I) = 1, 'max 0');
  I := WfLoopIssues('max = 5x', '', '');
  Check((Length(I) = 1) and (Pos('whole number', I[0]) > 0), 'max with junk');
  I := WfLoopIssues('max = x', '', '');
  Check(Length(I) = 1, 'max without digits');
  I := WfLoopIssues('until = done', '', '');
  Check((Length(I) = 1) and (Pos('template', I[0]) > 0), 'until without a template');
  I := WfLoopIssues('until =', '', '');
  Check(Length(I) = 1, 'until without a value');
  I := WfLoopIssues('o -> p', 'p', 'o = 1');
  Check(Length(I) = 0, 'feedback between declared names');
  I := WfLoopIssues('o -> p', '', '');
  Check(Length(I) = 2, 'feedback: no such output, no such input');
  I := WfLoopIssues('x' + #10 + 'max = 2', '', '');
  Check((Length(I) = 1) and (Pos('Loop line 1', I[0]) > 0), 'an unknown line, numbered');
end;

procedure TestBoxes;
begin
  Check(WfIoBoxHeight(0) = 46, 'box min height');
  Check(WfIoBoxHeight(3) = 71, 'box grows with fields');
  Check(WfIoFieldAt(10, 31, 2) = -1, 'head');
  Check(WfIoFieldAt(10, 32, 2) = 0, 'first row');
  Check(WfIoFieldAt(10, 47, 2) = 1, 'second row');
  Check(WfIoFieldAt(10, 62, 2) = -1, 'below the last row');
  Check(Abs(WfIoFieldTop(10, 1) - 47) < 0.01, 'row top');
end;

procedure TestShare;
var
  A: TWfAppOutcome;
  O: TWfImportOutcome;
begin
  CheckEq(WfImportQuery('', False), '', 'import: plain');
  CheckEq(WfImportQuery(' new id/2 ', True), '?as=new%20id%2F2', 'import: as wins, encoded');
  CheckEq(WfImportQuery('', True), '?replace=1', 'import: replace');
  O := WfImportOutcome(409, '{"error":"taken","clash":true,"id":"digest"}');
  Check(O.Kind = wiClash, 'clash');
  CheckEq(O.Suggested, 'digest-2', 'clash: the id offered');
  Check(Pos('digest', O.Text) > 0, 'clash: says which');
  O := WfImportOutcome(409, '{"error":"other"}');
  Check(O.Kind = wiFailed, '409 without clash is a failure');
  O := WfImportOutcome(200, '{"staged":true,"id":"d","replaces":true,"missing":["mcp a","tool b"]}');
  Check(O.Kind = wiStaged, 'staged');
  Check(Pos('replaces the one here', O.Text) > 0, 'staged: replaces');
  Check(Pos('Missing on this machine: mcp a; tool b.', O.Text) > 0, 'staged: missing');
  O := WfImportOutcome(200, '{"staged":true,"id":"d"}');
  Check((Pos('replaces', O.Text) = 0) and (Pos('Missing', O.Text) = 0), 'staged: plain');
  O := WfImportOutcome(400, '{"error":"not a workflow file"}');
  CheckEq(O.Text, 'Couldn''t import: not a workflow file', 'refused: why');
  O := WfImportOutcome(500, 'oops');
  CheckEq(O.Text, 'Couldn''t import: HTTP 500', 'refused: no JSON');

  Check(WfExportLangCount = 3, 'three export kinds');
  CheckEq(WfExportLang(1), 'python', 'export lang');
  CheckEq(WfExportFileName('my-flow', 'python'), 'wf_my_flow.py', 'export name: py');
  CheckEq(WfExportFileName('my-flow', 'pascal'), 'wf_my_flow.dpr', 'export name: dpr');
  CheckEq(WfExportFileName('my-flow', 'workflow'), 'my-flow.pasclaw-workflow.json',
    'export name: the file');
  Check(Pos('Save the workflow first', WfSavedFirstReason('', False, 'export')) = 1,
    'export: new');
  Check(Pos('Save your changes first', WfSavedFirstReason('a', True, 'export')) = 1,
    'export: edited');
  CheckEq(WfSavedFirstReason('a', False, 'export'), '', 'export: saved');
  Check(Pos('an app runs', WfSavedFirstReason('', False, 'app')) > 0, 'app: new');
  CheckEq(WfSavedFirstReason('a', False, 'app'), '', 'app: saved');

  Check(WfAppKindCount = 4, 'four app kinds');
  CheckEq(WfAppKind(2), 'fpc', 'app kind');
  Check(Pos('PASCLAW_SRC', WfAppHint('fpc')) > 0, 'app hint');
  CheckEq(WfAppHint('nope'), '', 'no hint for an unknown kind');
  CheckEq(Canon(WfAppBody('html', ' My App ')), '{"kind":"html","project":"My App"}',
    'app body');
  A := WfAppOutcome(200, '{"project":"p","kind":"html","open":"/desktop?open=p"}');
  Check(A.Ok and (A.Project = 'p'), 'app made');
  A := WfAppOutcome(400, '{"error":"unknown app kind"}');
  Check((not A.Ok) and (A.Text = 'Couldn''t make the app: unknown app kind'), 'app refused');
end;

procedure TestSearch;
var
  H: TSessionHits;
  S: TSessionHits;
begin
  CheckEq(SessionSearchQuery('  KV Cache '), 'kv cache', 'query');
  Check(not SessionSearchAsks('k'), 'one character: titles only');
  Check(SessionSearchAsks('kv'), 'two: ask the gateway');
  CheckEq(SessionSearchPath('a b&c'), '/v1/sessions/search?k=30&q=a%20b%26c', 'path');
  Check(SessionTitleMatches('Big KV Cache', 'kv'), 'title match');
  Check(SessionTitleMatches('', 'untitled'), 'untitled matches its words');
  Check(not SessionTitleMatches('Other', 'kv'), 'no title match');
  H := ParseSessionHits('{"q":"kv","hits":[{"id":"a","title":"A","snippet":"the [kv] cache",' +
    '"matches":3,"matches_more":true},{"id":"b","snippet":"x"},{"title":"no id"},' +
    '{"id":"a","snippet":"again"},{"id":"c","snippet":"c"}]}');
  Check(Length(H) = 4, 'hits: one without an id dropped');
  Check((H[0].Matches = 3) and H[0].More, 'hit counts');
  Check((H[1].Matches = 1) and not H[1].More, 'hit default count');
  S := SessionHitsToShow(H, ['a', 'b'], ['b']);
  Check((Length(S) = 1) and (S[0].Id = 'a'), 'shown by title, unknown and repeats out');
  CheckEq(SessionSnippetText('the [kv] cache [x [y] z]'), 'the "kv" cache [x "y" z]',
    'snippet marks');
  CheckEq(SessionSnippetText('a' + #10 + 'b'), 'a b', 'snippet on one line');
  CheckEq(SessionHitLine(H[0]), '3+x  the "kv" cache', 'hit line: more');
  H[0].More := False;
  CheckEq(SessionHitLine(H[0]), '3x  the "kv" cache', 'hit line');
  CheckEq(SessionHitLine(H[1]), 'x', 'hit line: one match has no count');
  CheckEq(SessionSearchCount(0, 5, 0), 'No matches', 'count: none');
  CheckEq(SessionSearchCount(2, 5, 1), '2 of 5 chats, 1 more in messages', 'count');
  CheckEq(SessionSearchCount(1, 1, 0), '1 of 1 chat', 'count: one chat');
  Check(Length(ParseSessionHits('nope')) = 0, 'not JSON: no hits');
end;

procedure TestUpdate;
var
  C: TUpdateCheck;
  R: TUpdateInstall;
begin
  C := ParseUpdateCheck(200, '{"current":"1.2","latest":"1.2","available":false}');
  Check(C.Ok and not C.Available, 'up to date');
  CheckEq(UpdateCheckText(C, False), '', 'up to date, on opening: nothing');
  CheckEq(UpdateCheckText(C, True), 'PasClaw 1.2 is up to date (the latest release is 1.2).',
    'up to date, asked');
  C := ParseUpdateCheck(200, '{"current":"1.2","latest":"1.3","available":true,' +
    '"can_install":false,"blocker":"a container","asset":"pasclaw-linux.tar.gz"}');
  Check(C.Available and not C.CanInstall, 'newer, not installable');
  CheckEq(UpdateCheckText(C, False), 'PasClaw 1.3 is out - this is 1.2. It is not ' +
    'installed from here: a container.', 'newer: says so either way');
  Check(Pos('It downloads pasclaw-linux.tar.gz and checks its sha256', UpdateInstallQuestion(C)) > 0,
    'the question names the asset');
  C.Asset := '';
  Check(Pos('downloads the release', UpdateInstallQuestion(C)) > 0, 'question without asset');
  C := ParseUpdateCheck(502, '{"error":"GitHub did not answer"}');
  Check(not C.Ok, 'error');
  CheckEq(UpdateCheckText(C, True), 'Couldn''t check for updates: GitHub did not answer',
    'error, asked');
  CheckEq(UpdateCheckText(C, False), '', 'error, on opening: nothing');
  C := ParseUpdateCheck(500, 'x');
  CheckEq(C.Error, 'HTTP 500', 'no JSON');
  R := ParseUpdateInstall(200, '{"ok":true,"version":"1.3","restart":true}');
  Check(R.Ok and R.Restart, 'installed, restart');
  Check(Pos('Restart PasClaw to run it', UpdateInstallText(R)) > 0, 'restart text');
  R := ParseUpdateInstall(200, '{"ok":true,"version":"1.3","installer":true}');
  Check(Pos('installer is open', UpdateInstallText(R)) > 0, 'installer text');
  R := ParseUpdateInstall(200, '{"ok":true,"version":"1.3"}');
  Check(Pos('the way you started it', UpdateInstallText(R)) > 0, 'neither');
  R := ParseUpdateInstall(200, '{"ok":false,"error":"sha256 mismatch"}');
  CheckEq(UpdateInstallText(R), 'The update was not installed: sha256 mismatch.', 'failed');
  R := ParseUpdateInstall(500, '{}');
  CheckEq(UpdateInstallText(R), 'The update was not installed: HTTP 500.', 'failed, no error');
  CheckEq(UpdateRestartFailText(409, '{"error":"a turn is running"}'),
    'PasClaw did not restart: a turn is running.', 'restart refused');
  CheckEq(UpdateRestartFailText(0, ''), 'PasClaw did not restart: no answer.', 'no answer');
end;

begin
  FixDir := IncludeTrailingPathDelimiter(GetCurrentDir) + 'src/tests/fixtures/studio_workflow/';
  TestWebRoundTrip;
  TestSpecEdges;
  TestFields;
  TestTemplates;
  TestLoop;
  TestBoxes;
  TestShare;
  TestSearch;
  TestUpdate;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' of ', Checks, ' checks failed');
    Halt(1);
  end;
  WriteLn('studio_workflow_tests: ', Checks, ' checks passed');
end.
