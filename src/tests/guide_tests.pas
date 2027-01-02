program guide_tests;
(*
  Guided runs: PasClaw.Config.Guide and PasClaw.Agent.Guide, and the tool
  loop with the guide on.

    - config: the guide block parses; every mistake is a warning (unknown
      keys, detector / event / action names, a detector on a moment it
      cannot see, refuse outside tool_call, duplicate ids, out-of-range
      numbers); written back only where it differs from the default;
      TConfig reads and writes it
    - each detector, matching and not matching: truncated_write,
      edit_mismatch (with the closest lines), shell_file_patch,
      tests_regressed, green_unread_diff, repeat_failure, and the three
      for small models: repeat_call, no_changes, tool_search_miss; the command
      classifier and the command key they share
    - the finish gate: evidence, its cap, requirements, no changes, off
    - the verdict parser and the diff the review is given
    - the loop: a fake model writes a file and says done with no check ->
      one gate nudge; it runs a check and says done -> the self-review
      runs as a new conversation (no tools, one user message with only
      the brief and the diff, the same model) and says fail -> one repair
      turn in the main conversation; stats say all of it, and the review's
      tokens are in the turn's usage. A refuse rule cancels a sed -i call
      (the tool never runs); repeat_failure adds a note to the third
      failing result. The guide off changes nothing.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Hashline,
  PasClaw.Config,
  PasClaw.Config.Guide,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.Sandbox,
  PasClaw.Tools.FS,
  PasClaw.Tools.ToolLoop,
  PasClaw.Providers.Catalog,
  PasClaw.Agent.Guide;

procedure Fail_(const Msg: string); begin WriteLn('FAIL: ' + Msg); Halt(1); end;
procedure AssertTrue(Cond: Boolean; const Msg: string); begin if not Cond then Fail_(Msg); end;
procedure AssertEqInt(Got, Want: Integer; const Msg: string);
begin if Got <> Want then Fail_(Format('%s (got %d, want %d)', [Msg, Got, Want])); end;
procedure AssertEqStr(const Got, Want, Msg: string);
begin if Got <> Want then Fail_(Msg + ' (got "' + Got + '", want "' + Want + '")'); end;
procedure AssertContains(const Hay, Needle, Msg: string);
begin if Pos(Needle, Hay) = 0 then Fail_(Msg + ' -- expected "' + Needle + '" in: ' + Copy(Hay, 1, 400)); end;
procedure AssertLacks(const Hay, Needle, Msg: string);
begin if Pos(Needle, Hay) > 0 then Fail_(Msg + ' -- did not expect "' + Needle + '" in: ' + Copy(Hay, 1, 400)); end;

var
  Root, Ws: string;

function NoSpace(const S: string): string;
begin
  Result := StringReplace(S, ' ', '', [rfReplaceAll]);
end;

function WarnText(W: TStrings): string;
begin
  Result := StringReplace(W.Text, #10, ' | ', [rfReplaceAll]);
end;

{ ---------------------------------------------------------------- config }

procedure TestConfig;
var
  G, G2: TGuideConfig;
  W: TStringList;
  J: string;
  C: TConfig;
begin
  W := TStringList.Create;
  try
    G := DefaultGuideConfig;
    AssertTrue(not G.Enabled, 'off by default');
    AssertEqStr(GuideConfigToJSON(G), '', 'the default writes nothing');
    AssertTrue(ApplyGuideText(G,
      '{"enabled":true,"finish_gate":"evidence","self_review":{"enabled":true,"max_repairs":1},' +
      '"rules":[{"id":"em","on":"tool_result","when":"edit_mismatch","do":"tell","max_fires":3},' +
      '{"when":"shell_file_patch","on":"tool_call","do":"refuse"}]}', W), 'parses');
    AssertEqInt(W.Count, 0, 'a clean block has no warnings: ' + WarnText(W));
    AssertTrue(G.Enabled and G.SelfReview, 'enabled, review on');
    AssertTrue(G.FinishGate = gfgEvidence, 'evidence gate');
    AssertEqInt(Length(G.Rules), 2, 'two rules');
    AssertEqStr(G.Rules[1].Id, 'shell_file_patch', 'a rule without an id is named after its detector');
    AssertEqInt(G.Rules[1].MaxFires, GuideDefaultMaxFires, 'default max_fires');
    AssertTrue(G.Rules[1].Action = gdRefuse, 'refuse on tool_call kept');

    { round trip }
    J := GuideConfigToJSON(G);
    AssertContains(NoSpace(J), '"finish_gate":"evidence"', 'gate written');
    G2 := DefaultGuideConfig;
    AssertTrue(ApplyGuideText(G2, J, W), 'written block parses');
    AssertEqInt(Length(G2.Rules), 2, 'rules round-trip');
    AssertEqStr(G2.Rules[0].Id, 'em', 'ids round-trip');
    AssertEqInt(G2.Rules[0].MaxFires, 3, 'max_fires round-trips');

    { every mistake is a warning; what cannot work is dropped }
    W.Clear;
    G := DefaultGuideConfig;
    ApplyGuideText(G,
      '{"enabled":true,"bogus":1,"finish_gate":"maybe","self_review":true,' +
      '"rules":[{"when":"nope"},{"when":"edit_mismatch","on":"tool_call"},' +
      '{"when":"repeat_failure","do":"refuse"},{"id":"x","when":"truncated_write","on":"whenever"},' +
      '{"id":"x","when":"truncated_write"},' +
      '{"id":"x","when":"shell_file_patch","on":"tool_call","do":"refuse","max_fires":99,"extra":1},' +
      '{"when":"green_unread_diff","do":"shout"},{}]}', W);
    AssertContains(W.Text, 'unknown key "bogus"', 'unknown top-level key');
    AssertContains(W.Text, 'unknown finish_gate "maybe"', 'unknown gate');
    AssertContains(W.Text, 'unknown detector "nope"', 'unknown detector');
    AssertContains(W.Text, 'truncated_write, edit_mismatch', 'lists the detectors');
    AssertContains(W.Text, 'edit_mismatch cannot fire on tool_call', 'detector on a moment it cannot see');
    AssertContains(W.Text, '"refuse" only works on tool_call', 'refuse on tool_result');
    AssertContains(W.Text, 'unknown "on" value "whenever"', 'unknown event');
    AssertContains(W.Text, 'renamed "x-2"', 'duplicate id');
    AssertContains(W.Text, 'max_fires 99 is out of range', 'max_fires range');
    AssertContains(W.Text, 'unknown key "extra"', 'unknown rule key');
    AssertContains(W.Text, 'unknown "do" value "shout"', 'unknown action');
    AssertContains(W.Text, '"when" is missing', 'rule without a detector');
    AssertEqInt(Length(G.Rules), 3, 'three rules survive: ' + WarnText(W));
    AssertTrue(G.Rules[0].Action = gdTell, 'refuse on tool_result became tell');
    AssertEqStr(G.Rules[2].Id, 'x-2', 'renamed');
    AssertEqInt(G.Rules[2].MaxFires, GuideMaxMaxFires, 'clamped');
    AssertTrue(G.SelfReview, 'self_review: true (the boolean form)');
    AssertTrue(G.FinishGate = gfgOff, 'an unknown gate keeps the old value');

    W.Clear;
    G := DefaultGuideConfig;
    ApplyGuideText(G, '{"finish_gate":"evidence"}', W);
    AssertContains(W.Text, '"enabled" is false', 'settings without enabled are pointed out');
  finally
    W.Free;
  end;

  C := TConfig.Create;
  try
    AssertLacks(C.ToJSON, '"guide"', 'a default config writes no guide block');
    C.FromJSON('{"guide":{"enabled":true,"finish_gate":"requirements",' +
               '"rules":[{"when":"repeat_failure"}]}}');
    AssertTrue(C.Guide.Enabled, 'TConfig reads the guide');
    AssertTrue(C.Guide.FinishGate = gfgRequirements, 'requirements gate');
    AssertEqInt(Length(C.Guide.Rules), 1, 'one rule');
    AssertContains(C.ToJSON, '"guide"', 'and writes it back');
    { config.json after a profile: rules replace, scalars merge }
    C.FromJSON('{"guide":{"finish_gate":"evidence"}}');
    AssertEqInt(Length(C.Guide.Rules), 1, 'rules kept when not given');
    AssertTrue(C.Guide.Enabled, 'enabled kept');
    AssertTrue(C.Guide.FinishGate = gfgEvidence, 'gate replaced');
  finally
    C.Free;
  end;
  WriteLn('  ok: config parse, warnings, round trip, TConfig');
end;

{ ------------------------------------------------------------- detectors }

function Ev(Phase: TGuidePhase; const Name, Args, ResultText, Err: string): TGuideToolEvent;
var
  P: TStringArray;
begin
  Result := Default(TGuideToolEvent);
  Result.Phase := Phase;
  Result.Name := Name;
  Result.Args := Args;
  Result.ResultText := ResultText;
  Result.Err := Err;
  Result.ExitCode := -1;
  if Name = 'shell_exec' then
  begin
    Result.Command := JsonArgStr(Args, 'command');
    Result.ExitCode := ShellExitCode(ResultText);
  end;
  P := ToolTargetPaths(Name, Args);
  if Length(P) > 0 then Result.Path := P[0];
end;

function ShellArgs(const Cmd: string): string;
var
  O: TJsonObject;
begin
  O := TJsonObject.Create;
  try
    O.PutStr('command', Cmd);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function WriteArgs(const Path, Content: string): string;
var
  O: TJsonObject;
begin
  O := TJsonObject.Create;
  try
    O.PutStr('path', Path);
    O.PutStr('content', Content);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function EditArgs(const Path, OldT, NewT: string): string;
var
  O: TJsonObject;
begin
  O := TJsonObject.Create;
  try
    O.PutStr('path', Path);
    O.PutStr('old_text', OldT);
    O.PutStr('new_text', NewT);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

procedure TestTruncatedWrite;
var
  M, R: string;
  E: TGuideToolEvent;
begin
  AssertTrue(DetectTruncatedWrite(Ev(gpCall, 'write_file',
    WriteArgs('a.py', 'def f(x):' + #10 + '    return g(x,' + #10), '', ''), M),
    'an open bracket at the end of a .py write');
  AssertContains(M, 'a.py', 'names the file');
  AssertContains(M, 'still open', 'says why');
  AssertTrue(not DetectTruncatedWrite(Ev(gpCall, 'write_file',
    WriteArgs('a.py', 'def f(x):' + #10 + '    return g(x, "(")  # ( in a comment' + #10), '', ''), M),
    'a complete .py write (brackets in strings and comments)');
  AssertTrue(DetectTruncatedWrite(Ev(gpCall, 'write_file',
    WriteArgs('a.py', 'def f():' + #10 + '    """doc' + #10 + '    pass' + #10), '', ''), M),
    'a triple-quoted string left open');
  AssertTrue(DetectTruncatedWrite(Ev(gpCall, 'write_file',
    WriteArgs('app.js', 'function a() { return 1; }' + #10 + '// ... rest of the code unchanged' + #10), '', ''), M),
    'a placeholder');
  AssertContains(M, 'placeholder', 'says it is a placeholder');
  AssertTrue(not DetectTruncatedWrite(Ev(gpCall, 'write_file',
    WriteArgs('app.js', 'const s = "}"; function a() { return `${s}`; }' + #10), '', ''), M),
    'a complete .js write');
  AssertTrue(not DetectTruncatedWrite(Ev(gpCall, 'write_file',
    WriteArgs('u.pas', 'procedure A; { a ( in a comment } begin X(1); end;' + #10), '', ''), M),
    'a complete .pas write');
  AssertTrue(not DetectTruncatedWrite(Ev(gpCall, 'write_file',
    WriteArgs('notes.txt', 'a list (with an open paren' + #10), '', ''), M),
    'prose is not checked for brackets');
  AssertTrue(not DetectTruncatedWrite(Ev(gpCall, 'append_file',
    WriteArgs('a.py', 'x = foo(' + #10), '', ''), M), 'append_file is a part by design');
  E := Ev(gpResult, 'write_file', WriteArgs('a.py', ''), '',
          'missing required argument: content (your response may have been truncated)');
  AssertTrue(DetectTruncatedWrite(E, M), 'a tool that says truncated');
  AssertTrue(not DetectTruncatedWrite(Ev(gpResult, 'read_file', '{"path":"a.py"}', 'x(', ''), M),
             'not a write');
  AssertTrue(ContentLooksTruncated('x = [1, 2,' + #10, 'a.py', R) and (Pos('1 bracket', R) > 0),
             'ContentLooksTruncated counts brackets');
  WriteLn('  ok: truncated_write');
end;

procedure TestEditMismatch;
var
  M, FileText: string;
  E: TGuideToolEvent;
begin
  FileText := 'import os' + #10 + '' + #10 + 'def total(items):' + #10 +
              '    s = 0' + #10 + '    for it in items:' + #10 +
              '        s += it.price' + #10 + '    return s' + #10;
  E := Ev(gpResult, 'edit_file', EditArgs('shop.py', '    for item in items:' + #10 +
          '        s += item.price', 'x'), '',
          'old_text not found in shop.py. The match must be exact');
  E.FileText := FileText;
  AssertTrue(DetectEditMismatch(E, M), 'old_text not found');
  AssertContains(M, '    5:     for it in items:', 'shows the closest line with its number');
  AssertContains(M, '    6:         s += it.price', 'and the lines after it');
  AssertContains(M, 'Copy old_text', 'says what to do');
  E.FileText := '';
  AssertTrue(DetectEditMismatch(E, M), 'still fires without the file');
  AssertContains(M, 'read_file the part', 'and says to read it');
  E := Ev(gpResult, 'edit_file', EditArgs('shop.py', 'a', 'b'), 'edited shop.py', '');
  AssertTrue(not DetectEditMismatch(E, M), 'a successful edit');
  E := Ev(gpResult, 'edit_file', EditArgs('shop.py', 'a', 'b'), '', 'old_text matches 3 times');
  AssertTrue(not DetectEditMismatch(E, M), 'another edit error');
  WriteLn('  ok: edit_mismatch');
end;

procedure TestShellFilePatch;
var
  M, K, T: string;

  function Fires(const Cmd: string): Boolean;
  begin
    Result := DetectShellFilePatch(Ev(gpCall, 'shell_exec', ShellArgs(Cmd), '', ''), M);
  end;

begin
  AssertTrue(Fires('sed -i ''s/a/b/'' src/app.py'), 'sed -i on a .py');
  AssertContains(M, 'sed -i', 'names the way');
  AssertContains(M, 'src/app.py', 'names the file');
  AssertTrue(Fires('sed -i.bak -e ''s/x/y/'' lib.js && echo ok'), 'sed -i.bak');
  AssertTrue(Fires('perl -pi -e ''s/x/y/'' a.rb'), 'perl -pi');
  AssertTrue(Fires('cat > calc.py <<''EOF''' + #10 + 'x = 1' + #10 + 'EOF'), 'cat > file heredoc');
  AssertTrue(Fires('echo "x = 1" >> calc.py'), 'echo >> a source file');
  AssertTrue(Fires('printf ''%s'' hi | tee util.ts'), 'tee into a source file');
  AssertTrue(not Fires('sed -n 1,20p app.py'), 'sed -n reads');
  AssertTrue(not Fires('echo hi > out.txt'), 'a text file');
  AssertTrue(not Fires('python3 app.py > log.txt 2>&1'), 'output into a log');
  AssertTrue(not Fires('echo "a > b.py"'), 'a > inside quotes');
  AssertTrue(not Fires('python3 -m pytest 2>errors.py'), 'stderr is not the file patch');
  AssertTrue(not DetectShellFilePatch(Ev(gpCall, 'read_file', '{"path":"a.py"}', '', ''), M), 'not the shell');
  AssertTrue(ShellPatchTarget('sed -i s/a/b/ x.go', K, T) and (T = 'x.go'), 'ShellPatchTarget');
  WriteLn('  ok: shell_file_patch');
end;

procedure TestClassifier;
begin
  AssertTrue(ClassifyCheckCommand('python3 -m pytest -q') = gckTest, 'pytest module');
  AssertTrue(ClassifyCheckCommand('cd /w && pytest tests/ 2>&1 | tail -20') = gckTest, 'cd && pytest | tail');
  AssertTrue(ClassifyCheckCommand('npm test') = gckTest, 'npm test');
  AssertTrue(ClassifyCheckCommand('node --test test/') = gckTest, 'node --test');
  AssertTrue(ClassifyCheckCommand('python3 test_calc.py') = gckTest, 'a test script');
  AssertTrue(ClassifyCheckCommand('python -m unittest discover -s tests') = gckTest, 'unittest');
  AssertTrue(ClassifyCheckCommand('go test ./...') = gckTest, 'go test');
  AssertTrue(ClassifyCheckCommand('make') = gckBuild, 'make');
  AssertTrue(ClassifyCheckCommand('make test') = gckTest, 'make test');
  AssertTrue(ClassifyCheckCommand('python3 -m py_compile a.py') = gckBuild, 'py_compile');
  AssertTrue(ClassifyCheckCommand('fpc -Mdelphi x.pas') = gckBuild, 'fpc');
  AssertTrue(ClassifyCheckCommand('cat tests/test_a.py') = gckNone, 'reading a test file');
  AssertTrue(ClassifyCheckCommand('python3 app.py') = gckNone, 'running the app');
  AssertTrue(ClassifyCheckCommand('ls | grep test') = gckNone, 'grep for the word');
  AssertTrue(ClassifyCheckCommand('timeout 60 python3 -m pytest') = gckTest, 'timeout wrapper');
  AssertEqStr(NormalizeCommandKey('cd /w && python3 -m pytest -q 2>&1 | tail -20'),
              'python3 -m pytest', 'command key');
  AssertEqInt(ShellExitCode('exit=2' + #10 + 'cwd=/w' + #10), 2, 'exit code');
  AssertEqInt(ShellExitCode('no header'), -1, 'no exit header');
  WriteLn('  ok: check classifier, command key, exit code');
end;

function FactsWith: TGuideFacts;
var
  K, D: TStringArray;
  E: TGuideToolEvent;
begin
  Result := Default(TGuideFacts);
  SetLength(K, 1); SetLength(D, 1);
  K[0] := '/w/a.py'; D[0] := 'a.py';
  { 1: read a.py; 2: pytest passes; 3: edit a.py (landed) }
  E := Ev(gpResult, 'read_file', '{"path":"a.py"}', 'x', ''); E.CallNo := 1;
  NoteGuideEvent(Result, E, K, D, True);
  E := Ev(gpResult, 'shell_exec', ShellArgs('python3 -m pytest -q'), 'exit=0' + #10, ''); E.CallNo := 2;
  NoteGuideEvent(Result, E, nil, nil, True);
  E := Ev(gpResult, 'edit_file', EditArgs('a.py', 'x', 'y'), 'edited a.py', ''); E.CallNo := 3;
  NoteGuideEvent(Result, E, K, D, True);
end;

procedure TestStateDetectors;
var
  F, F2: TGuideFacts;
  E: TGuideToolEvent;
  M: string;
  K, D: TStringArray;
begin
  F := FactsWith;
  AssertEqInt(F.EditCount, 1, 'one edit');
  AssertEqInt(F.LastEdit, 3, 'last edit at call 3');
  AssertEqInt(Length(F.Runs), 1, 'one run');

  { tests_regressed }
  E := Ev(gpResult, 'shell_exec', ShellArgs('cd /w && python3 -m pytest 2>&1 | tail -5'),
          'exit=1' + #10 + 'FAILED test_a' + #10, ''); E.CallNo := 4;
  AssertTrue(DetectTestsRegressed(E, F, M), 'a pass, an edit, the same tests fail');
  AssertContains(M, 'passed earlier', 'says it passed before');
  AssertContains(M, 'a.py', 'names the change since');
  F2 := Default(TGuideFacts);
  AssertTrue(not DetectTestsRegressed(E, F2, M), 'failing without an earlier pass');
  E := Ev(gpResult, 'shell_exec', ShellArgs('python3 app.py'), 'exit=1' + #10, '');
  AssertTrue(not DetectTestsRegressed(E, F, M), 'not a test command');
  { a non-test command that passed before and fails now is not a test regression }
  F2 := F;
  E := Ev(gpResult, 'shell_exec', ShellArgs('python3 app.py'), 'exit=0' + #10, ''); E.CallNo := 4;
  NoteGuideEvent(F2, E, nil, nil, True);
  E := Ev(gpResult, 'shell_exec', ShellArgs('python3 app.py'), 'exit=1' + #10, ''); E.CallNo := 5;
  AssertTrue(not DetectTestsRegressed(E, F2, M), 'a script that passed and fails is not tests');
  { at finish: the turn ends on a failing run of tests that passed before }
  F2 := F;
  E := Ev(gpResult, 'shell_exec', ShellArgs('python3 -m pytest'), 'exit=1' + #10, ''); E.CallNo := 4;
  NoteGuideEvent(F2, E, nil, nil, True);
  E := Default(TGuideToolEvent); E.Phase := gpFinish; E.ExitCode := -1;
  AssertTrue(DetectTestsRegressed(E, F2, M), 'at finish: the last test run fails, an earlier one passed');
  AssertTrue(not DetectTestsRegressed(E, F, M), 'at finish: the last test run passed');
  WriteLn('  ok: tests_regressed');

  { green_unread_diff }
  E := Ev(gpResult, 'shell_exec', ShellArgs('python3 -m pytest'), 'exit=0' + #10, ''); E.CallNo := 4;
  AssertTrue(DetectGreenUnreadDiff(E, F, M), 'green after an edit not read since');
  AssertContains(M, 'a.py', 'names the file');
  SetLength(K, 1); SetLength(D, 1); K[0] := '/w/a.py'; D[0] := 'a.py';
  F2 := F;
  E := Ev(gpResult, 'read_file', '{"path":"a.py"}', 'y', ''); E.CallNo := 4;
  NoteGuideEvent(F2, E, K, D, True);
  E := Ev(gpResult, 'shell_exec', ShellArgs('python3 -m pytest'), 'exit=0' + #10, ''); E.CallNo := 5;
  AssertTrue(not DetectGreenUnreadDiff(E, F2, M), 'read again since the edit');
  E := Ev(gpResult, 'shell_exec', ShellArgs('python3 -m pytest'), 'exit=1' + #10, '');
  AssertTrue(not DetectGreenUnreadDiff(E, F, M), 'not green');
  WriteLn('  ok: green_unread_diff');

  { repeat_failure }
  F2 := Default(TGuideFacts);
  E := Ev(gpResult, 'shell_exec', ShellArgs('npm test'), 'exit=1' + #10, '');
  E.CallNo := 1; AssertTrue(not DetectRepeatFailure(E, F2, M), 'first failure');
  NoteGuideEvent(F2, E, nil, nil, True);
  E.CallNo := 2; AssertTrue(not DetectRepeatFailure(E, F2, M), 'second failure');
  NoteGuideEvent(F2, E, nil, nil, True);
  E.CallNo := 3; AssertTrue(DetectRepeatFailure(E, F2, M), 'third failure');
  AssertContains(M, 'failed 3 times', 'counts');
  E := Ev(gpResult, 'edit_file', EditArgs('a.py', 'q', 'r'), '', 'old_text not found');
  NoteGuideEvent(F2, E, nil, nil, True);
  NoteGuideEvent(F2, E, nil, nil, True);
  AssertTrue(DetectRepeatFailure(E, F2, M), 'the same failing tool call three times');
  E := Ev(gpResult, 'shell_exec', ShellArgs('npm test'), 'exit=0' + #10, '');
  AssertTrue(not DetectRepeatFailure(E, F2, M), 'a pass');
  WriteLn('  ok: repeat_failure');

  { edits only count when they landed }
  F2 := Default(TGuideFacts);
  E := Ev(gpResult, 'write_file', WriteArgs('b.py', 'x'), 'refused: plan mode', '');
  NoteGuideEvent(F2, E, K, D, False);
  AssertEqInt(F2.EditCount, 0, 'a write that did not land is no change');
end;

{ --------------------------------------------------------------- the gate }

procedure TestSmallModelDetectors;
var
  F: TGuideFacts;
  E: TGuideToolEvent;
  M, Files: string;
  K, D: TStringArray;
  G: TGuideConfig;
  W: TStringList;
  T: TGuideTurn;
  C: TToolCall;
  Note, Nudge: string;
  i: Integer;
begin
  { repeat_call: the same call, whatever it returned, 3 times with no edit }
  F := Default(TGuideFacts);
  E := Ev(gpResult, 'tool_search', '{"query":"ascii"}', 'No deferred tools matched "ascii".', '');
  E.CallNo := 1; AssertTrue(not DetectRepeatCall(E, F, M), 'first call');
  NoteGuideEvent(F, E, nil, nil, True);
  E.CallNo := 2; AssertTrue(not DetectRepeatCall(E, F, M), 'second call');
  NoteGuideEvent(F, E, nil, nil, True);
  E.CallNo := 3; AssertTrue(DetectRepeatCall(E, F, M), 'third identical call');
  AssertContains(M, '3 times', 'counts');
  AssertContains(M, 'tool_search', 'names the call');
  E := Ev(gpResult, 'tool_search', '{"query":"other"}', 'No deferred tools matched.', '');
  E.CallNo := 4; AssertTrue(not DetectRepeatCall(E, F, M), 'other arguments');
  { a failing repeat is repeat_failure's, not this one's }
  E := Ev(gpResult, 'edit_file', EditArgs('a.py', 'q', 'r'), '', 'old_text not found');
  E.CallNo := 5; NoteGuideEvent(F, E, nil, nil, True);
  E.CallNo := 6; NoteGuideEvent(F, E, nil, nil, True);
  E.CallNo := 7; AssertTrue(not DetectRepeatCall(E, F, M), 'a failing call');
  { an edit in between starts the count again: tests after each change are fine }
  F := Default(TGuideFacts);
  E := Ev(gpResult, 'shell_exec', ShellArgs('python3 -m pytest -q'), 'exit=1' + #10, '');
  E.ExitCode := 0; E.ResultText := 'exit=0' + #10;
  E.CallNo := 1; NoteGuideEvent(F, E, nil, nil, True);
  E.CallNo := 2; NoteGuideEvent(F, E, nil, nil, True);
  SetLength(K, 1); SetLength(D, 1); K[0] := '/w/a.py'; D[0] := 'a.py';
  E := Ev(gpResult, 'write_file', WriteArgs('a.py', 'x = 1' + #10), 'ok', '');
  E.CallNo := 3; NoteGuideEvent(F, E, K, D, True);
  E := Ev(gpResult, 'shell_exec', ShellArgs('python3 -m pytest -q'), 'exit=0' + #10, '');
  E.CallNo := 4; AssertTrue(not DetectRepeatCall(E, F, M), 'an edit in between');
  NoteGuideEvent(F, E, nil, nil, True);
  E.CallNo := 5; NoteGuideEvent(F, E, nil, nil, True);
  E.CallNo := 6; AssertTrue(DetectRepeatCall(E, F, M), 'three runs since the edit');
  WriteLn('  ok: repeat_call');

  { no_changes }
  AssertTrue(BriefAsksForChange('Implement slugify(text) in `slug.py`.', Files), 'brief with a file');
  AssertEqStr(Files, 'slug.py', 'the file it names');
  AssertTrue(BriefAsksForChange('Please fix the off-by-one.', Files), 'brief with a verb');
  AssertEqStr(Files, '', 'no file named');
  AssertTrue(not BriefAsksForChange('What does this project do?', Files), 'a question');
  AssertTrue(not BriefAsksForChange('See https://example.com/a.py for it', Files), 'a URL is not a file');
  F := Default(TGuideFacts);
  F.Brief := 'Implement slugify(text) in slug.py so the tests pass.';
  E := Default(TGuideToolEvent); E.Phase := gpFinish; E.ExitCode := -1;
  AssertTrue(DetectNoChanges(E, F, M), 'finish with nothing changed');
  AssertContains(M, 'slug.py', 'names the file');
  AssertContains(M, 'write_file', 'names the tool');
  F.EditCount := 1;
  AssertTrue(not DetectNoChanges(E, F, M), 'something changed');
  F.EditCount := 0; F.Brief := 'Which tests are slow?';
  AssertTrue(not DetectNoChanges(E, F, M), 'the brief asks for no change');
  WriteLn('  ok: no_changes');

  { tool_search_miss }
  E := Ev(gpResult, 'tool_search', '{"query":"write"}', 'No deferred tools matched "write".', '');
  AssertTrue(DetectToolSearchMiss(E, M), 'a miss');
  AssertContains(M, 'write_file', 'names the loaded tools');
  E := Ev(gpResult, 'tool_search', '{"query":"pdf"}', 'Loaded: pdf_read', '');
  AssertTrue(not DetectToolSearchMiss(E, M), 'a hit');
  E := Ev(gpResult, 'read_file', '{"path":"x"}', 'No deferred tools matched', '');
  AssertTrue(not DetectToolSearchMiss(E, M), 'another tool');
  WriteLn('  ok: tool_search_miss');

  { the three through a turn, with their caps }
  G := DefaultGuideConfig;
  W := TStringList.Create;
  try
    AssertTrue(ApplyGuideText(G, '{"enabled":true,"rules":[' +
      '{"id":"repeat-call","when":"repeat_call","max_fires":3},' +
      '{"id":"no-changes","on":"finish","when":"no_changes","max_fires":2},' +
      '{"id":"tool-search-miss","when":"tool_search_miss","max_fires":1}]}', W), 'parses');
    AssertEqInt(W.Count, 0, 'no warnings: ' + W.Text);
  finally
    W.Free;
  end;
  T := TGuideTurn.Create(G, Ws, 'Implement slugify in slug.py.');
  try
    C := Default(TToolCall);
    C.Func.Name := 'tool_search';
    C.Func.Arguments := '{"query":"plain ASCII letter"}';
    for i := 1 to 9 do
    begin
      C.Id := 'c' + IntToStr(i);
      Note := T.AfterResult(C, 'No deferred tools matched "plain ASCII letter".', '', False, True);
      case i of
        1: begin
             AssertContains(Note, '[guide] tool_search only finds', 'first miss: the hint');
             AssertLacks(Note, 'same call', 'first miss: no repeat note');
           end;
        2: AssertEqStr(Note, '', 'second: nothing (the hint fired once)');
        3, 6, 9: AssertContains(Note, 'same call', 'repeat note at ' + IntToStr(i));
      else
        AssertEqStr(Note, '', 'nothing at ' + IntToStr(i));
      end;
    end;
    AssertTrue(T.OnFinish(Nudge), 'finish with no changes: nudged');
    AssertContains(Nudge, 'slug.py', 'nudge names the file');
    AssertTrue(T.OnFinish(Nudge), 'second finish: nudged again');
    AssertTrue(not T.OnFinish(Nudge), 'third finish: the cap');
    AssertEqInt(GuideFireCount(T.Stats, 'repeat-call'), 3, 'repeat-call fires');
    AssertEqInt(GuideFireCount(T.Stats, 'no-changes'), 2, 'no-changes fires');
    AssertEqInt(GuideFireCount(T.Stats, 'tool-search-miss'), 1, 'tool-search-miss fires');
  finally
    T.Free;
  end;
  WriteLn('  ok: small-model rules through a turn, with their caps');
end;

procedure TestSelection;
var
  G: TGuideConfig;
  W: TStringList;
  Why, Path, Line: string;
  U: TGuideModelUsageArray;
  i: Integer;
  S: TGuideTurnStats;
  Idle: Boolean;
begin
  W := TStringList.Create;
  try
    { "enabled": "auto" and "models" }
    G := DefaultGuideConfig;
    AssertTrue(ApplyGuideText(G, '{"enabled":"auto","models":["qwen*"," llama3* "]}', W), 'parses');
    AssertEqInt(W.Count, 0, 'no warnings: ' + W.Text);
    AssertTrue(G.Enabled and G.Auto, 'auto');
    AssertEqInt(Length(G.Models), 2, 'two models');
    AssertEqStr(G.Models[1], 'llama3*', 'trimmed');
    AssertContains(NoSpace(GuideConfigToJSON(G)), '"enabled":"auto"', 'written as "auto"');
    AssertContains(NoSpace(GuideConfigToJSON(G)), '"models":["qwen*","llama3*"]', 'models written');
    ApplyGuideText(G, '{"enabled":true}', W);
    AssertTrue(G.Enabled and not G.Auto, 'a later true clears auto');
    AssertEqInt(Length(G.Models), 2, 'models kept when not given');
    ApplyGuideText(G, '{"enabled":"sometimes","models":"qwen"}', W);
    AssertEqInt(W.Count, 2, 'two warnings: ' + W.Text);
    AssertContains(W.Text, '"auto"', 'says what enabled takes');
    AssertTrue(G.Enabled and not G.Auto, 'a bad value keeps the old one');
    W.Clear;
    ApplyGuideText(G, '{"models":["ok",3,{"a":1}]}', W);
    AssertEqInt(Length(G.Models), 1, 'only names are kept');
    AssertEqInt(W.Count, 2, 'two skipped: ' + W.Text);
  finally
    W.Free;
  end;

  { which turns }
  AssertTrue(IsLocalProviderKind('ollama') and IsLocalProviderKind('LMStudio') and
             IsLocalProviderKind('vllm'), 'local kinds');
  AssertTrue(not IsLocalProviderKind('anthropic') and not IsLocalProviderKind('openai') and
             not IsLocalProviderKind('relay') and not IsLocalProviderKind('nope'), 'hosted kinds');
  G := DefaultGuideConfig;
  AssertTrue(not GuideWantedFor(G, 'ollama', 'qwen', Why), 'off');
  G.Enabled := True;
  AssertTrue(GuideWantedFor(G, 'anthropic', 'claude-haiku-4-5', Why), 'on: every turn');
  G.Auto := True;
  AssertTrue(GuideWantedFor(G, 'ollama', 'qwen2.5:1.5b', Why), 'auto: local');
  AssertContains(Why, 'local', 'why');
  AssertTrue(not GuideWantedFor(G, 'anthropic', 'claude-haiku-4-5', Why), 'auto: hosted');
  AssertContains(Why, 'anthropic is not a local provider', 'why not');
  AssertTrue(not GuideWantedFor(G, 'relay', 'x', Why), 'auto: the relay is not local');
  SetLength(G.Models, 1);
  G.Models[0] := 'claude-haiku*';
  AssertTrue(GuideWantedFor(G, 'anthropic', 'Claude-Haiku-4-5', Why), 'models: glob, case ignored');
  G.Auto := False;
  AssertTrue(not GuideWantedFor(G, 'ollama', 'qwen', Why), 'models only: not listed');
  AssertContains(Why, 'matches no', 'why not');
  WriteLn('  ok: "enabled": "auto", "models", which turns are guided');

  { the turn log and what maintenance says }
  Path := GuideTurnLogPath(JoinPath(Root, 'logtest'));
  S := Default(TGuideTurnStats);
  S.Active := True;
  S.ReviewRuns := 1;
  S.ReviewVerdict := 'pass';
  S.ReviewInputTokens := 900;
  S.ReviewOutputTokens := 100;
  for i := 1 to 12 do GuideLogTurn(Path, 2000 + i, 'anthropic', 'haiku', S);
  GuideLogTurn(Path, 1000, 'anthropic', 'haiku', S);           { before the window }
  S.ReviewVerdict := 'fail';
  GuideBumpFire(S, 'repeat-call');
  for i := 1 to 3 do GuideLogTurn(Path, 3000 + i, 'ollama', 'qwen', S);
  S.Active := False;
  GuideLogTurn(Path, 4000, 'ollama', 'qwen', S);               { inactive: not logged }
  U := GuideUsageByModel(Path, 2000);
  AssertEqInt(Length(U), 2, 'two models');
  AssertEqStr(U[0].Model, 'haiku', 'most turns first');
  AssertEqInt(U[0].Turns, 12, 'the window');
  AssertEqInt(U[0].ActedTurns, 0, 'never acted');
  AssertEqInt(U[0].ReviewTokens, 12000, 'review tokens');
  Line := GuideUsageLine(U[0], Idle);
  AssertTrue(Idle, 'idle');
  AssertContains(Line, '"enabled": "auto"', 'says how to stop it');
  AssertEqInt(U[1].ActedTurns, 3, 'qwen: acted');
  AssertEqInt(U[1].ReviewFails, 3, 'qwen: failed reviews');
  Line := GuideUsageLine(U[1], Idle);
  AssertTrue(not Idle, 'not idle (and too few turns anyway)');
  AssertContains(Line, 'acted in 3', 'the count');
  U[0].Turns := GuideIdleMinTurns - 1;
  GuideUsageLine(U[0], Idle);
  AssertTrue(not Idle, 'too few turns to judge');
  AssertEqInt(GuideLogTrim(Path, 2000), 1, 'trim drops the old line');
  AssertEqInt(GuideLogTrim(Path, 2000), 0, 'then nothing');
  AssertEqInt(GuideUsageByModel(Path, 0)[0].Turns, 12, 'the rest is kept');
  DeleteFile(Path);
  RemoveDir(ExtractFileDir(Path));
  RemoveDir(JoinPath(Root, 'logtest'));
  WriteLn('  ok: the per-model turn log: usage, idle models, trim');
end;

procedure TestGate;
var
  G: TGuideConfig;
  F: TGuideFacts;
  S: TGuideGateState;
  M: string;
  E: TGuideToolEvent;
begin
  G := DefaultGuideConfig;
  G.Enabled := True;
  G.FinishGate := gfgEvidence;
  F := FactsWith;   { edit at 3 after the pass at 2 }
  S := Default(TGuideGateState);
  AssertTrue(not EvidenceAfterLastEdit(F), 'the pass came before the edit');
  AssertTrue(GateCheck(G, F, S, M), 'evidence missing -> nudge');
  AssertContains(M, 'no test or build command has passed', 'the nudge says why');
  AssertContains(M, 'a.py', 'and names the change');
  AssertEqInt(S.Nudges, 1, 'one nudge');
  AssertTrue(not GateCheck(G, F, S, M), 'the cap: one nudge, then the turn may end');
  G.GateMaxNudges := 2;
  AssertTrue(GateCheck(G, F, S, M), 'a cap of two allows a second');
  AssertTrue(not GateCheck(G, F, S, M), 'and no third');

  E := Ev(gpResult, 'shell_exec', ShellArgs('python3 -m py_compile a.py'), 'exit=0' + #10, '');
  E.CallNo := 4;
  NoteGuideEvent(F, E, nil, nil, True);
  AssertTrue(EvidenceAfterLastEdit(F), 'a green build after the edit is evidence');
  S := Default(TGuideGateState);
  AssertTrue(not GateCheck(G, F, S, M), 'evidence -> the turn may end');

  G.FinishGate := gfgRequirements;
  AssertTrue(GateCheck(G, F, S, M), 'requirements: asked once even with evidence');
  AssertContains(M, 'list every requirement', 'asks for the list');
  AssertLacks(M, 'no test or build', 'no evidence nudge when there is evidence');
  AssertTrue(not GateCheck(G, F, S, M), 'asked once');

  G.FinishGate := gfgOff;
  S := Default(TGuideGateState);
  AssertTrue(not GateCheck(G, FactsWith, S, M), 'off');
  G.FinishGate := gfgEvidence;
  F := Default(TGuideFacts);
  AssertTrue(not GateCheck(G, F, S, M), 'no changes -> nothing to prove');
  WriteLn('  ok: finish gate');
end;

{ ------------------------------------------------------------- the review }

(* Codex review on #828: a patch-only edit_file call names its files in
   the hashline section headers, and apply_patch can delete files; both
   must count as the turn's changes. *)
procedure TestTargetPaths;
var
  O: TJsonObject;
  P: TStringArray;
begin
  O := TJsonObject.Create;
  try
    O.PutStr('patch', HL_FILE_PREFIX + 'a.py' + HL_FILE_HASH_SEP + 'ab12' + #10 +
                      '1:x|y' + #10 +
                      HL_FILE_PREFIX + 'pkg/b.py' + HL_FILE_HASH_SEP + 'cd34' + #10 +
                      '2:p|q' + #10);
    P := ToolTargetPaths('edit_file', O.ToJSON);
  finally
    O.Free;
  end;
  AssertTrue(Length(P) = 2, 'patch-only edit_file: both files, got ' + IntToStr(Length(P)));
  if Length(P) = 2 then
  begin
    AssertEqStr(P[0], 'a.py', 'first section''s file');
    AssertEqStr(P[1], 'pkg/b.py', 'second section''s file');
  end;
  O := TJsonObject.Create;
  try
    O.PutStr('patch', '*** Begin Patch' + #10 + '*** Delete File: old.py' + #10 +
                      '*** Update File: keep.py' + #10 + '@@' + #10 + '-a' + #10 + '+b' + #10 +
                      '*** End Patch' + #10);
    P := ToolTargetPaths('apply_patch', O.ToJSON);
  finally
    O.Free;
  end;
  AssertTrue((Length(P) = 2) and (P[0] = 'old.py'), 'apply_patch counts the deleted file');
  WriteLn('  ok: target paths (hashline sections, deleted files)');
end;

(* From a benchmark run: two edits far apart in a 600-line file showed
   as one block repeating everything between them, so the review's diff
   hit its cap and was cut. Only the changed lines and their context. *)
procedure TestDiffFarApartEdits;
var
  Before, After, D: string;
  i, Minus, Plus: Integer;
  L: TStringList;
begin
  Before := '';
  After := '';
  for i := 1 to 600 do
  begin
    Before := Before + 'line ' + IntToStr(i) + #10;
    if i = 10 then After := After + 'line 10 changed' + #10
    else if i = 500 then After := After + 'line 500' + #10 + 'inserted' + #10
    else After := After + 'line ' + IntToStr(i) + #10;
  end;
  D := SimpleFileDiff('big.py', Before, After, True, True);
  L := TStringList.Create;
  try
    L.Text := D;
    Minus := 0;
    Plus := 0;
    for i := 0 to L.Count - 1 do
      if (Copy(L[i], 1, 1) = '-') and (Copy(L[i], 1, 3) <> '---') then Inc(Minus)
      else if (Copy(L[i], 1, 1) = '+') and (Copy(L[i], 1, 3) <> '+++') then Inc(Plus);
  finally
    L.Free;
  end;
  AssertTrue(Minus = 1, 'far-apart edits: one removed line, got ' + IntToStr(Minus));
  AssertTrue(Plus = 2, 'far-apart edits: two added lines, got ' + IntToStr(Plus));
  AssertContains(D, '@@ -7,7 +7,7 @@', 'first hunk where the first edit is');
  AssertContains(D, '@@ -498,6 +498,7 @@', 'second hunk where the second edit is');
  AssertTrue(Pos('line 250', D) = 0, 'the untouched middle is not in the diff');
  AssertTrue(Length(D) < 600, 'the diff stays small: ' + IntToStr(Length(D)) + ' chars');
end;

procedure TestReviewParts;
var
  Issues, D: string;
begin
  AssertTrue(ParseVerdict('VERDICT: pass', Issues) = gvPass, 'pass');
  AssertTrue(ParseVerdict('Some preamble' + #10 + '**VERDICT:** FAIL' + #10 +
                          '- calc.py: divide by zero' + #10 + '- calc.py: negative', Issues) = gvFail,
             'fail, in bold, after a preamble');
  AssertContains(Issues, '- calc.py: divide by zero', 'issues');
  AssertContains(Issues, '- calc.py: negative', 'all issues');
  AssertTrue(ParseVerdict('Looks fine to me.', Issues) = gvUnknown, 'no verdict line');
  AssertTrue(ParseVerdict('The VERDICT: pass is what I would say', Issues) = gvUnknown,
             'the word mid-line is not the verdict line');
  AssertContains(ReviewSystemPrompt, 'VERDICT: pass', 'the fixed format');
  AssertContains(ReviewUserMessage('the brief', 'the diff'), '## Brief', 'brief section');
  AssertContains(RepairMessage('- x'), 'A fresh review', 'repair message');

  D := SimpleFileDiff('a.py', 'a' + #10 + 'b' + #10 + 'c' + #10, 'a' + #10 + 'B' + #10 + 'c' + #10, True, True);
  AssertContains(D, '--- a/a.py', 'diff header');
  AssertContains(D, '-b' + #10 + '+B', 'the changed line');
  AssertContains(D, ' a' + #10, 'context');
  D := SimpleFileDiff('n.py', '', 'x = 1' + #10, False, True);
  AssertContains(D, '--- /dev/null', 'a new file');
  AssertContains(D, '+x = 1', 'its lines');
  AssertEqStr(SimpleFileDiff('a.py', 'same', 'same', True, True), '', 'no change, no diff');
  TestDiffFarApartEdits;
  WriteLn('  ok: verdict, review messages, diff');
end;

{ --------------------------------------------------------------- the loop }

var
  ShellRuns: Integer;

function FakeShell(const ArgsJSON: string; out ErrMsg: string): string;
var
  Cmd: string;
begin
  ErrMsg := '';
  Inc(ShellRuns);
  Cmd := JsonArgStr(ArgsJSON, 'command');
  if Pos('py_compile', Cmd) > 0 then Result := 'exit=0' + #10 + 'cwd=.' + #10
  else if Pos('pytest', Cmd) > 0 then Result := 'exit=1' + #10 + 'cwd=.' + #10 + 'E   AssertionError' + #10
  else Result := 'exit=0' + #10 + 'cwd=.' + #10;
end;

type
  TScripted = class(TInterfacedObject, ILLMProvider)
  public
    Mode: Integer;          { 0 = gate/review script, 1 = refuse + repeat script }
    MainCalls, ReviewCalls: Integer;
    SawGate, SawRepair, SawRepeatNote, SawRefusal: Boolean;
    ReviewMsgCount, ReviewToolCount: Integer;
    ReviewText, ReviewSystem, ReviewModel: string;
    function Chat(const Messages: array of TMessage; const Tools: array of TToolDefinition;
                  const Model: string; const Options: TChatOptions): TLLMResponse;
    function ChatStream(const Messages: array of TMessage; const Tools: array of TToolDefinition;
                        const Model: string; const Options: TChatOptions;
                        OnChunk: TStreamCallback): TLLMResponse;
    function GetDefaultModel: string;
    function GetName: string;
    function SupportsThinking: Boolean;
    function SupportsNativeSearch: Boolean;
    function SupportsStreaming: Boolean;
  end;

procedure Call(var R: TLLMResponse; const Name, Args: string);
begin
  SetLength(R.ToolCalls, 1);
  R.ToolCalls[0].Id := 'c' + IntToStr(Random(1000000));
  R.ToolCalls[0].Kind := 'function';
  R.ToolCalls[0].Func.Name := Name;
  R.ToolCalls[0].Func.Arguments := Args;
  R.FinishReason := 'tool_calls';
end;

function TScripted.Chat(const Messages: array of TMessage; const Tools: array of TToolDefinition;
                        const Model: string; const Options: TChatOptions): TLLMResponse;
var
  Last: TMessage;
  i: Integer;
begin
  Result := Default(TLLMResponse);
  Result.StatusCode := 200;
  Result.Usage.InputTokens := 10;
  Result.Usage.OutputTokens := 5;
  if (Length(Tools) = 0) and (Pos('VERDICT', Options.SystemPrompt) > 0) then
  begin
    Inc(ReviewCalls);
    ReviewMsgCount := Length(Messages);
    ReviewToolCount := Length(Tools);
    ReviewSystem := Options.SystemPrompt;
    ReviewModel := Model;
    ReviewText := '';
    for i := 0 to High(Messages) do ReviewText := ReviewText + Messages[i].Content;
    Result.Usage.InputTokens := 111;
    Result.Usage.OutputTokens := 22;
    Result.Content := 'VERDICT: fail' + #10 +
      '- calc.py: divide(1, 0) must raise ValueError (the brief asks: reject a zero divisor)';
    Result.FinishReason := 'stop';
    Exit;
  end;
  Inc(MainCalls);
  Last := Messages[High(Messages)];
  if Mode = 0 then
  begin
    if (Last.Role = mrUser) and (Pos('no test or build command has passed', Last.Content) > 0) then
    begin
      SawGate := True;
      Call(Result, 'shell_exec', '{"command":"python3 -m py_compile calc.py"}');
      Exit;
    end;
    if (Last.Role = mrUser) and (Pos('A fresh review', Last.Content) > 0) then
    begin
      SawRepair := True;
      AssertContains(Last.Content, 'must raise ValueError', 'the repair turn carries the issues');
      Call(Result, 'edit_file', EditArgs('calc.py', '    return a / b',
        '    if b == 0:' + #10 + '        raise ValueError("zero")' + #10 + '    return a / b'));
      Exit;
    end;
    if Last.Role = mrUser then
    begin
      Call(Result, 'write_file', WriteArgs('calc.py', 'def divide(a, b):' + #10 + '    return a / b' + #10));
      Exit;
    end;
    Result.Content := 'done';
    Result.FinishReason := 'stop';
    Exit;
  end;
  { Mode 1: a refused sed -i, then the same failing pytest three times }
  if Last.Role = mrUser then
  begin
    Call(Result, 'shell_exec', '{"command":"sed -i ''s/a/b/'' calc.py"}');
    Exit;
  end;
  if (Last.Role = mrTool) and (Pos('refused by guide rule', Last.Content) = 1) then
    SawRefusal := True;
  if (Last.Role = mrTool) and (Pos('failed 3 times', Last.Content) > 0) then
  begin
    SawRepeatNote := True;
    AssertContains(Last.Content, '[guide] ', 'the note is marked');
    AssertContains(Last.Content, 'AssertionError', 'the note rides on the real result');
    Result.Content := 'stuck';
    Result.FinishReason := 'stop';
    Exit;
  end;
  Call(Result, 'shell_exec', '{"command":"python3 -m pytest -q"}');
end;

function TScripted.ChatStream(const Messages: array of TMessage; const Tools: array of TToolDefinition;
                              const Model: string; const Options: TChatOptions;
                              OnChunk: TStreamCallback): TLLMResponse;
begin Result := Chat(Messages, Tools, Model, Options); end;
function TScripted.GetDefaultModel: string; begin Result := 'fake-model'; end;
function TScripted.GetName: string; begin Result := 'fake-scripted'; end;
function TScripted.SupportsThinking: Boolean; begin Result := False; end;
function TScripted.SupportsNativeSearch: Boolean; begin Result := False; end;
function TScripted.SupportsStreaming: Boolean; begin Result := False; end;

function GuidedConfig: TGuideConfig;
var
  W: TStringList;
begin
  Result := DefaultGuideConfig;
  W := TStringList.Create;
  try
    ApplyGuideText(Result,
      '{"enabled":true,"finish_gate":"evidence","self_review":{"enabled":true,"max_repairs":1},' +
      '"rules":[{"id":"shell-file-patch","on":"tool_call","when":"shell_file_patch","do":"refuse","max_fires":1},' +
      '{"id":"repeat-failure","when":"repeat_failure","max_fires":2}]}', W);
    AssertEqInt(W.Count, 0, 'test config is clean: ' + WarnText(W));
  finally
    W.Free;
  end;
end;

procedure TestLoop;
const
  Brief = 'Write calc.py with divide(a, b). It must reject a zero divisor with ValueError.';
var
  Reg: TToolRegistry;
  P: TScripted;
  PI: ILLMProvider;
  Cfg: TToolLoopConfig;
  Msgs: array of TMessage;
  Loop: TToolLoopResult;
  T: TTool;
  i, Repairs, Nudges: Integer;
  Stats: string;
  Use: TGuideModelUsageArray;
  Logged: Integer;
begin
  Reg := TToolRegistry.Create;
  P := TScripted.Create;
  PI := P;
  try
    RegisterFSTools(Reg, False);
    T := Default(TTool);
    T.Name := 'shell_exec';
    T.Description := 'fake shell';
    T.Schema := '{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}';
    T.Handler := FakeShell;
    T.Category := tcMutating;
    Reg.Register(T);
    Cfg := Default(TToolLoopConfig);
    Cfg.Provider := PI; Cfg.Registry := Reg; Cfg.Model := 'fake-model'; Cfg.MaxIterations := 20;
    Cfg.Options := DefaultChatOptions;
    Cfg.Options.SystemPrompt := 'MAIN SYSTEM PROMPT';
    Cfg.DisableAnnouncedStepNudge := True;
    Cfg.Guide := GuidedConfig;
    Cfg.GuideLog := GuideTurnLogPath(Root);
    DeleteFile(Cfg.GuideLog);
    GuideStatsReset;
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, Brief);
    AssertTrue(RunToolLoop(Cfg, Msgs, Loop), 'loop ran');
    Use := GuideUsageByModel(Cfg.GuideLog, 0);
    AssertEqInt(Length(Use), 1, 'the turn is in the log');
    AssertEqStr(Use[0].Model, 'fake-model', 'under its model');
    AssertEqStr(Use[0].Provider, 'fake-scripted', 'and its provider');
    AssertEqInt(Use[0].ActedTurns, 1, 'the guide acted in it');

    AssertTrue(P.SawGate, 'the gate sent the model back after a write with no check');
    AssertEqInt(P.ReviewCalls, 1, 'one self-review call');
    AssertEqInt(P.ReviewMsgCount, 1, 'the review is a new conversation: one message');
    AssertEqInt(P.ReviewToolCount, 0, 'with no tools');
    AssertEqStr(P.ReviewModel, 'fake-model', 'the same model');
    AssertContains(P.ReviewText, '## Brief', 'it gets the brief');
    AssertContains(P.ReviewText, 'reject a zero divisor', 'the brief itself');
    AssertContains(P.ReviewText, '+def divide(a, b):', 'and the diff');
    AssertLacks(P.ReviewText, 'MAIN SYSTEM PROMPT', 'not the main conversation''s prompt');
    AssertLacks(P.ReviewText, 'exit=0', 'not the tool results');
    AssertLacks(P.ReviewSystem, 'MAIN SYSTEM PROMPT', 'its own system prompt');
    AssertTrue(P.SawRepair, 'a fail verdict came back as a repair turn');
    AssertContains(ReadFileText(JoinPath(Ws, 'calc.py')), 'raise ValueError', 'the repair landed');

    AssertTrue(Loop.Guide.Active, 'stats: active');
    AssertEqInt(Loop.Guide.GateNudges, 1, 'stats: one gate nudge');
    AssertEqInt(Loop.Guide.ReviewRuns, 1, 'stats: one review');
    AssertEqStr(Loop.Guide.ReviewVerdict, 'fail', 'stats: verdict');
    AssertEqInt(Loop.Guide.RepairTurns, 1, 'stats: one repair');
    AssertEqInt(Integer(Loop.Guide.ReviewInputTokens), 111, 'stats: review input tokens');
    AssertEqInt(Integer(Loop.Guide.ReviewOutputTokens), 22, 'stats: review output tokens');
    AssertEqStr(Loop.Guide.GateOutcome, 'unmet', 'the repair edit came after the last check (cap spent)');
    AssertTrue(Loop.TotalUsage.InputTokens >= 111 + 10, 'the review''s tokens are in the turn''s usage');
    Repairs := 0; Nudges := 0;
    for i := 0 to High(Loop.FinalMessages) do
      if Loop.FinalMessages[i].Role = mrUser then
      begin
        if Pos('A fresh review', Loop.FinalMessages[i].Content) > 0 then Inc(Repairs);
        if Pos('no test or build command', Loop.FinalMessages[i].Content) > 0 then Inc(Nudges);
      end;
    AssertEqInt(Repairs, 1, 'one repair turn in the main history');
    AssertEqInt(Nudges, 1, 'one gate nudge in the main history');
    AssertContains(NoSpace(GuideTurnStatsJSON(Loop.Guide)), '"gate_fired":true', 'turn stats JSON');
    WriteLn('  ok: loop: gate nudge -> check -> fresh review (fail) -> one repair');

    { refuse + repeat_failure }
    P.Mode := 1;
    ShellRuns := 0;
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, 'Make the tests pass in this project, please.');
    AssertTrue(RunToolLoop(Cfg, Msgs, Loop), 'loop ran (mode 1)');
    AssertTrue(P.SawRefusal, 'the sed -i call was refused by the rule');
    AssertEqInt(ShellRuns, 3, 'the refused call never ran; the three pytest runs did');
    AssertTrue(P.SawRepeatNote, 'the third failing run got the repeat_failure note');
    AssertEqInt(GuideFireCount(Loop.Guide, 'shell-file-patch'), 1, 'fire count: refuse');
    AssertEqInt(GuideFireCount(Loop.Guide, 'repeat-failure'), 1, 'fire count: repeat');
    AssertEqStr(Loop.Guide.GateOutcome, 'no_changes', 'nothing changed, nothing to prove');
    AssertEqInt(Loop.Guide.ReviewRuns, 0, 'no review without changes');
    WriteLn('  ok: loop: refuse rule on tool_call; repeat_failure note on the result');

    Stats := NoSpace(GuideStatsJSON);
    AssertContains(Stats, '"turns":2', 'process totals: two guided turns');
    AssertContains(Stats, '"repeat-failure":1', 'process totals: fires by id');
    AssertContains(Stats, '"repair_turns":1', 'process totals: repairs');
    AssertContains(Stats, '"input_tokens":111', 'process totals: review tokens');

    { "auto": the fake provider is not a local one, so no guide }
    P.Mode := 0;
    P.ReviewCalls := 0;
    P.SawGate := False;
    DeleteFile(JoinPath(Ws, 'calc.py'));
    Cfg.Guide := GuidedConfig;
    Cfg.Guide.Auto := True;
    Logged := GuideUsageByModel(Cfg.GuideLog, 0)[0].Turns;
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, Brief);
    AssertTrue(RunToolLoop(Cfg, Msgs, Loop), 'loop ran (auto)');
    AssertTrue(not P.SawGate, 'auto, hosted: no gate');
    AssertEqInt(P.ReviewCalls, 0, 'auto, hosted: no review');
    AssertTrue(not Loop.Guide.Active, 'auto, hosted: stats inactive');
    AssertEqInt(GuideUsageByModel(Cfg.GuideLog, 0)[0].Turns, Logged, 'auto, hosted: not logged');
    { a "models" entry picks it back up }
    P.Mode := 0;
    P.ReviewCalls := 0;
    P.SawGate := False;
    DeleteFile(JoinPath(Ws, 'calc.py'));
    SetLength(Cfg.Guide.Models, 1);
    Cfg.Guide.Models[0] := 'FAKE-*';
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, Brief);
    AssertTrue(RunToolLoop(Cfg, Msgs, Loop), 'loop ran (models)');
    AssertTrue(Loop.Guide.Active, 'models: "FAKE-*" picks fake-model');
    AssertTrue(P.SawGate, 'models: the gate ran');
    WriteLn('  ok: loop: "auto" leaves a hosted model unguided, "models" picks one');
    DeleteFile(Cfg.GuideLog);
    RemoveDir(ExtractFileDir(Cfg.GuideLog));
    Cfg.GuideLog := '';

    { off: nothing of the above }
    P.Mode := 0;
    P.ReviewCalls := 0;
    P.SawGate := False;
    DeleteFile(JoinPath(Ws, 'calc.py'));
    Cfg.Guide := DefaultGuideConfig;
    Stats := GuideStatsJSON;
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, Brief);
    AssertTrue(RunToolLoop(Cfg, Msgs, Loop), 'loop ran (off)');
    AssertTrue(not P.SawGate, 'off: no gate');
    AssertEqInt(P.ReviewCalls, 0, 'off: no review');
    AssertTrue(not Loop.Guide.Active, 'off: stats inactive');
    AssertEqStr(GuideStatsJSON, Stats, 'off: the totals do not move');
  finally
    Reg.Free;
  end;
  WriteLn('  ok: loop: guide off changes nothing');
end;

begin
  Randomize;
  Root := JoinPath(GetTempDir, 'pasclaw-guide-' + IntToStr(GetProcessID));
  Ws := JoinPath(Root, 'ws');
  ForceDirectories(Ws);
  ConfigureSandbox(Default(TSandboxPolicy), Ws);
  TestConfig;
  TestTargetPaths;
  TestTruncatedWrite;
  TestEditMismatch;
  TestShellFilePatch;
  TestClassifier;
  TestStateDetectors;
  TestSmallModelDetectors;
  TestSelection;
  TestGate;
  TestReviewParts;
  TestLoop;
  DeleteFile(JoinPath(Ws, 'calc.py'));
  RemoveDir(Ws);
  RemoveDir(Root);
  WriteLn('PASS');
end.
