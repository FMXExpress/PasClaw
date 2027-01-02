(*
  PasClaw.Config.Guide -- the "guide" block of config.json: guided runs.

  A guided run keeps the model and the tools as they are and adds a thin
  layer the tool loop consults at three moments:

    tool_call    before a tool call runs (a rule may refuse it),
    tool_result  after it ran (a rule may add a short note to its result),
    finish       when the model answers without calling a tool (a rule, the
                 finish gate or the self-review may send it back to work,
                 a bounded number of times).

  Rules are declarative and name one of the built-in detectors
  (PasClaw.Agent.Guide); there are no user regexes and no user code. A rule
  costs nothing until its detector matches: no prompt text, no tokens.

    "guide": {
      "enabled": true | "auto",
      "rules": [
        {"id":"edit-mismatch", "on":"tool_result", "when":"edit_mismatch",
         "do":"tell", "max_fires":3}
      ],
      "models": ["qwen*", "llama3*"],
      "finish_gate": "off" | "evidence" | "requirements",
      "finish_gate_nudges": 1,
      "self_review": {"enabled": true, "max_repairs": 1}
    }

  Off by default. This unit holds the types, the defaults, the parser (with
  its warnings) and the writer; it knows nothing about the loop. The
  per-turn stats record lives here too so the tool loop's result can carry
  it without the loop's interface naming the agent unit.

  Merge rule (profile first, then config.json): scalar fields merge one by
  one; "rules", when present, replaces the whole list.
*)
unit PasClaw.Config.Guide;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.JSON;

type
  TGuideOn = (goToolResult, goToolCall, goFinish);
  TGuideDo = (gdTell, gdRefuse, gdReview);
  TGuideDetector = (gdtTruncatedWrite, gdtEditMismatch, gdtShellFilePatch,
                    gdtTestsRegressed, gdtGreenUnreadDiff, gdtRepeatFailure,
                    gdtRepeatCall, gdtNoChanges, gdtToolSearchMiss);

  TGuideRule = record
    Id:       string;
    OnEvent:  TGuideOn;
    When:     TGuideDetector;
    Action:   TGuideDo;
    MaxFires: Integer;   { per turn; 1..20 }
    Message:  string;    { '' = the detector's own nudge }
  end;
  TGuideRuleArray = array of TGuideRule;

  TGuideFinishGate = (gfgOff, gfgEvidence, gfgRequirements);

  (* Which turns the guide runs on. Enabled alone: every turn. With
     "enabled": "auto" (Auto) or a "models" list, only the turns one of
     them picks: Auto picks a local provider (ollama, lmstudio, vllm);
     Models are globs over the model name ("qwen*"), case ignored.
     Either one picking the turn is enough. *)
  TGuideConfig = record
    Enabled:       Boolean;
    Auto:          Boolean;
    Models:        array of string;
    Rules:         TGuideRuleArray;
    FinishGate:    TGuideFinishGate;
    GateMaxNudges: Integer;   { evidence nudges per turn, 1..2 }
    SelfReview:    Boolean;
    MaxRepairs:    Integer;   { repair turns after a failing review, 0..3 }
  end;

  TGuideRuleCount = record
    Id:    string;
    Count: Integer;
  end;
  TGuideRuleCountArray = array of TGuideRuleCount;

  (* What the guide did in one turn (TToolLoopResult.Guide). Active is
     False when the guide was off for the turn; everything else is then
     zero. GateOutcome: '' (the gate never ran: off, or the turn did not
     finish), 'no_changes' (nothing was edited), 'evidence' (a check ran
     green after the last edit), 'unmet' (the turn ended without one).
     ReviewVerdict: '' (no review), 'pass', 'fail', 'unknown' (no verdict
     line), 'error' (the review call failed). *)
  TGuideTurnStats = record
    Active:             Boolean;
    Fires:              TGuideRuleCountArray;
    GateNudges:         Integer;
    GateOutcome:        string;
    RequirementsAsked:  Boolean;
    ReviewRuns:         Integer;
    ReviewVerdict:      string;
    RepairTurns:        Integer;
    ReviewInputTokens:  Int64;
    ReviewOutputTokens: Int64;
    FilesChanged:       Integer;
  end;

const
  GuideDefaultMaxFires = 2;
  GuideMaxMaxFires     = 20;
  GuideMaxMessageLen   = 1000;

function DefaultGuideConfig: TGuideConfig;

function GuideOnName(V: TGuideOn): string;
function GuideDoName(V: TGuideDo): string;
function GuideDetectorName(V: TGuideDetector): string;
function GuideGateName(V: TGuideFinishGate): string;
function ParseGuideOn(const S: string; out V: TGuideOn): Boolean;
function ParseGuideDo(const S: string; out V: TGuideDo): Boolean;
function ParseGuideDetector(const S: string; out V: TGuideDetector): Boolean;
function ParseGuideGate(const S: string; out V: TGuideFinishGate): Boolean;
{ "truncated_write, edit_mismatch, ..." -- for warnings and docs. }
function GuideDetectorList: string;
{ Whether a detector can look at this moment at all (edit_mismatch only
  has something to see in a result, for instance). }
function GuideDetectorSupports(D: TGuideDetector; OnEvent: TGuideOn): Boolean;

(* Merge one "guide" object into G. Every problem is a line in Warnings
   (may be nil): unknown keys, unknown detector / event / action names,
   a detector on a moment it cannot see, duplicate ids, out-of-range
   numbers. A rule that cannot work is dropped; one that can be fixed
   (refuse outside tool_call, max_fires out of range) is fixed. *)
procedure ApplyGuideJSON(var G: TGuideConfig; Obj: TJsonObject; Warnings: TStrings);
{ The same from text; False when the text is not a JSON object. }
function ApplyGuideText(var G: TGuideConfig; const JSON: string; Warnings: TStrings): Boolean;
(* The block as config.json writes it: only what differs from the default,
   '' when nothing does. *)
function GuideConfigToJSON(const G: TGuideConfig): string;

{ 'true', 'false' or '"auto"', as config.json writes it. }
function GuideEnabledText(const G: TGuideConfig): string;

function GuideTurnStatsJSON(const S: TGuideTurnStats): string;
procedure GuideBumpFire(var S: TGuideTurnStats; const Id: string);
function GuideFireCount(const S: TGuideTurnStats; const Id: string): Integer;

implementation

const
  OnNames: array[TGuideOn] of string = ('tool_result', 'tool_call', 'finish');
  DoNames: array[TGuideDo] of string = ('tell', 'refuse', 'review');
  DetNames: array[TGuideDetector] of string = ('truncated_write', 'edit_mismatch',
    'shell_file_patch', 'tests_regressed', 'green_unread_diff', 'repeat_failure',
    'repeat_call', 'no_changes', 'tool_search_miss');
  GateNames: array[TGuideFinishGate] of string = ('off', 'evidence', 'requirements');

function GuideEnabledText(const G: TGuideConfig): string;
begin
  if not G.Enabled then Result := 'false'
  else if G.Auto then Result := '"auto"'
  else Result := 'true';
end;

function DefaultGuideConfig: TGuideConfig;
begin
  Result := Default(TGuideConfig);
  Result.Enabled := False;
  SetLength(Result.Rules, 0);
  Result.FinishGate := gfgOff;
  Result.GateMaxNudges := 1;
  Result.SelfReview := False;
  Result.MaxRepairs := 1;
end;

function GuideOnName(V: TGuideOn): string;
begin Result := OnNames[V]; end;

function GuideDoName(V: TGuideDo): string;
begin Result := DoNames[V]; end;

function GuideDetectorName(V: TGuideDetector): string;
begin Result := DetNames[V]; end;

function GuideGateName(V: TGuideFinishGate): string;
begin Result := GateNames[V]; end;

function ParseGuideOn(const S: string; out V: TGuideOn): Boolean;
var
  I: TGuideOn;
begin
  Result := False;
  V := goToolResult;
  for I := Low(TGuideOn) to High(TGuideOn) do
    if SameText(Trim(S), OnNames[I]) then begin V := I; Exit(True); end;
end;

function ParseGuideDo(const S: string; out V: TGuideDo): Boolean;
var
  I: TGuideDo;
begin
  Result := False;
  V := gdTell;
  for I := Low(TGuideDo) to High(TGuideDo) do
    if SameText(Trim(S), DoNames[I]) then begin V := I; Exit(True); end;
end;

function ParseGuideDetector(const S: string; out V: TGuideDetector): Boolean;
var
  I: TGuideDetector;
begin
  Result := False;
  V := gdtTruncatedWrite;
  for I := Low(TGuideDetector) to High(TGuideDetector) do
    if SameText(Trim(S), DetNames[I]) then begin V := I; Exit(True); end;
end;

function ParseGuideGate(const S: string; out V: TGuideFinishGate): Boolean;
var
  I: TGuideFinishGate;
begin
  Result := False;
  V := gfgOff;
  for I := Low(TGuideFinishGate) to High(TGuideFinishGate) do
    if SameText(Trim(S), GateNames[I]) then begin V := I; Exit(True); end;
end;

function GuideDetectorList: string;
var
  I: TGuideDetector;
begin
  Result := '';
  for I := Low(TGuideDetector) to High(TGuideDetector) do
  begin
    if Result <> '' then Result := Result + ', ';
    Result := Result + DetNames[I];
  end;
end;

function GuideDetectorSupports(D: TGuideDetector; OnEvent: TGuideOn): Boolean;
begin
  case D of
    gdtTruncatedWrite:  Result := OnEvent in [goToolCall, goToolResult];
    gdtEditMismatch:    Result := OnEvent = goToolResult;
    gdtShellFilePatch:  Result := OnEvent in [goToolCall, goToolResult];
    gdtTestsRegressed:  Result := OnEvent in [goToolResult, goFinish];
    gdtGreenUnreadDiff: Result := OnEvent in [goToolResult, goFinish];
    gdtRepeatFailure:   Result := OnEvent = goToolResult;
    gdtRepeatCall:      Result := OnEvent = goToolResult;
    gdtNoChanges:       Result := OnEvent = goFinish;
    gdtToolSearchMiss:  Result := OnEvent = goToolResult;
  else
    Result := False;
  end;
end;

procedure Warn(Warnings: TStrings; const S: string);
begin
  if Warnings <> nil then Warnings.Add('guide: ' + S);
end;

procedure WarnUnknownKeys(Obj: TJsonObject; const Known: array of string;
                          const Where: string; Warnings: TStrings);
var
  K: TStringList;
  i, j: Integer;
  Hit: Boolean;
  KnownList: string;
begin
  K := Obj.Keys;
  try
    KnownList := '';
    for j := 0 to High(Known) do
    begin
      if KnownList <> '' then KnownList := KnownList + ', ';
      KnownList := KnownList + Known[j];
    end;
    for i := 0 to K.Count - 1 do
    begin
      Hit := False;
      for j := 0 to High(Known) do
        if K[i] = Known[j] then begin Hit := True; Break; end;
      if not Hit then
        Warn(Warnings, Format('%sunknown key "%s" ignored (known: %s)',
                              [Where, K[i], KnownList]));
    end;
  finally
    K.Free;
  end;
end;

function ParseRule(R: TJsonObject; Index: Integer; out Rule: TGuideRule;
                   Warnings: TStrings): Boolean;
var
  Where, S: string;
  N: Int64;
begin
  Result := False;
  Rule := Default(TGuideRule);
  Where := Format('rules[%d]: ', [Index]);
  WarnUnknownKeys(R, ['id', 'on', 'when', 'do', 'max_fires', 'message'], Where, Warnings);
  S := Trim(R.GetStr('when', ''));
  if S = '' then
  begin
    Warn(Warnings, Where + '"when" is missing -- rule dropped (detectors: ' +
                   GuideDetectorList + ')');
    Exit;
  end;
  if not ParseGuideDetector(S, Rule.When) then
  begin
    Warn(Warnings, Format('%sunknown detector "%s" -- rule dropped (detectors: %s)',
                          [Where, S, GuideDetectorList]));
    Exit;
  end;
  S := Trim(R.GetStr('on', 'tool_result'));
  if not ParseGuideOn(S, Rule.OnEvent) then
  begin
    Warn(Warnings, Format('%sunknown "on" value "%s" -- rule dropped (tool_result, tool_call, finish)',
                          [Where, S]));
    Exit;
  end;
  if not GuideDetectorSupports(Rule.When, Rule.OnEvent) then
  begin
    Warn(Warnings, Format('%s%s cannot fire on %s -- rule dropped',
                          [Where, DetNames[Rule.When], OnNames[Rule.OnEvent]]));
    Exit;
  end;
  S := Trim(R.GetStr('do', 'tell'));
  if not ParseGuideDo(S, Rule.Action) then
  begin
    Warn(Warnings, Format('%sunknown "do" value "%s" -- rule dropped (tell, refuse, review)',
                          [Where, S]));
    Exit;
  end;
  if (Rule.Action = gdRefuse) and (Rule.OnEvent <> goToolCall) then
  begin
    Warn(Warnings, Format('%s"refuse" only works on tool_call -- using "tell" on %s',
                          [Where, OnNames[Rule.OnEvent]]));
    Rule.Action := gdTell;
  end;
  Rule.Id := Trim(R.GetStr('id', ''));
  if Rule.Id = '' then Rule.Id := DetNames[Rule.When];
  N := R.GetInt('max_fires', GuideDefaultMaxFires);
  if (N < 1) or (N > GuideMaxMaxFires) then
  begin
    Warn(Warnings, Format('%smax_fires %d is out of range 1..%d -- clamped',
                          [Where, Integer(N), GuideMaxMaxFires]));
    if N < 1 then N := 1 else N := GuideMaxMaxFires;
  end;
  Rule.MaxFires := Integer(N);
  Rule.Message := Trim(R.GetStr('message', ''));
  if Length(Rule.Message) > GuideMaxMessageLen then
  begin
    Warn(Warnings, Format('%smessage is longer than %d characters -- cut',
                          [Where, GuideMaxMessageLen]));
    Rule.Message := Copy(Rule.Message, 1, GuideMaxMessageLen);
  end;
  Result := True;
end;

procedure ApplyGuideJSON(var G: TGuideConfig; Obj: TJsonObject; Warnings: TStrings);
var
  Arr: TJsonArray;
  R, SR: TJsonObject;
  i, j, Dup: Integer;
  Rule: TGuideRule;
  S, Raw: string;
  N: Int64;
  Gate: TGuideFinishGate;
  Taken: Boolean;
begin
  if Obj = nil then Exit;
  WarnUnknownKeys(Obj, ['enabled', 'models', 'rules', 'finish_gate', 'finish_gate_nudges',
                        'self_review'], '', Warnings);
  if Obj.Has('enabled') then
  begin
    Raw := LowerCase(Trim(Obj.GetRaw('enabled', '')));
    if Raw = '"auto"' then
    begin
      G.Enabled := True;
      G.Auto := True;
    end
    else if (Raw = 'true') or (Raw = 'false') then
    begin
      G.Enabled := Raw = 'true';
      G.Auto := False;
    end
    else
      Warn(Warnings, Format('"enabled" is %s -- it takes true, false or "auto"; keeping %s',
                            [Obj.GetRaw('enabled', ''), GuideEnabledText(G)]));
  end;

  if Obj.Has('models') then
  begin
    Arr := Obj.ChildArray('models');
    if Arr = nil then
      Warn(Warnings, '"models" is not a list of model names -- ignored')
    else
      try
        SetLength(G.Models, 0);
        for i := 0 to Arr.Count - 1 do
        begin
          Raw := Trim(Arr.ItemRaw(i, ''));
          S := Trim(Arr.ItemStr(i, ''));
          if (Raw = '') or (Raw[1] <> '"') or (S = '') then
          begin
            Warn(Warnings, Format('models[%d] is not a model name -- skipped', [i]));
            Continue;
          end;
          SetLength(G.Models, Length(G.Models) + 1);
          G.Models[High(G.Models)] := S;
        end;
      finally
        Arr.Free;
      end;
  end;

  if Obj.Has('finish_gate') then
  begin
    S := Obj.GetStr('finish_gate', '');
    if ParseGuideGate(S, Gate) then G.FinishGate := Gate
    else Warn(Warnings, Format('unknown finish_gate "%s" -- keeping "%s" (off, evidence, requirements)',
                               [S, GateNames[G.FinishGate]]));
  end;
  if Obj.Has('finish_gate_nudges') then
  begin
    N := Obj.GetInt('finish_gate_nudges', G.GateMaxNudges);
    if (N < 1) or (N > 2) then
    begin
      Warn(Warnings, Format('finish_gate_nudges %d is out of range 1..2 -- clamped', [Integer(N)]));
      if N < 1 then N := 1 else N := 2;
    end;
    G.GateMaxNudges := Integer(N);
  end;

  if Obj.Has('self_review') then
  begin
    Raw := Trim(Obj.GetRaw('self_review', ''));
    if (Raw = 'true') or (Raw = 'false') then
      G.SelfReview := Raw = 'true'
    else
    begin
      SR := Obj.ChildObject('self_review');
      if SR = nil then
        Warn(Warnings, 'self_review must be an object {"enabled":..,"max_repairs":..} or a boolean -- ignored')
      else
      try
        WarnUnknownKeys(SR, ['enabled', 'max_repairs'], 'self_review: ', Warnings);
        G.SelfReview := SR.GetBool('enabled', G.SelfReview);
        if SR.Has('max_repairs') then
        begin
          N := SR.GetInt('max_repairs', G.MaxRepairs);
          if (N < 0) or (N > 3) then
          begin
            Warn(Warnings, Format('self_review.max_repairs %d is out of range 0..3 -- clamped',
                                  [Integer(N)]));
            if N < 0 then N := 0 else N := 3;
          end;
          G.MaxRepairs := Integer(N);
        end;
      finally
        SR.Free;
      end;
    end;
  end;

  if Obj.Has('rules') then
  begin
    Arr := Obj.ChildArray('rules');
    if Arr = nil then
      Warn(Warnings, '"rules" must be an array -- ignored')
    else
    try
      SetLength(G.Rules, 0);
      for i := 0 to Arr.Count - 1 do
      begin
        R := Arr.ItemObject(i);
        if R = nil then
        begin
          Warn(Warnings, Format('rules[%d] is not an object -- dropped', [i]));
          Continue;
        end;
        try
          if not ParseRule(R, i, Rule, Warnings) then Continue;
        finally
          R.Free;
        end;
        { ids name the rule in stats, so they stay unique }
        S := Rule.Id;
        Dup := 1;
        repeat
          Taken := False;
          for j := 0 to High(G.Rules) do
            if SameText(G.Rules[j].Id, Rule.Id) then begin Taken := True; Break; end;
          if Taken then
          begin
            Inc(Dup);
            Rule.Id := S + '-' + IntToStr(Dup);
          end;
        until not Taken;
        if Rule.Id <> S then
          Warn(Warnings, Format('rules[%d]: id "%s" is used twice -- renamed "%s"', [i, S, Rule.Id]));
        SetLength(G.Rules, Length(G.Rules) + 1);
        G.Rules[High(G.Rules)] := Rule;
      end;
    finally
      Arr.Free;
    end;
  end;

  if (not G.Enabled) and ((Length(G.Rules) > 0) or (G.FinishGate <> gfgOff) or G.SelfReview) then
    Warn(Warnings, 'rules, finish_gate or self_review are set but "enabled" is false -- the guide stays off');
end;

function ApplyGuideText(var G: TGuideConfig; const JSON: string; Warnings: TStrings): Boolean;
var
  O: TJsonObject;
begin
  Result := False;
  try
    O := TJsonObject.Parse(JSON);
  except
    O := nil;
  end;
  if O = nil then
  begin
    Warn(Warnings, 'not a JSON object -- ignored');
    Exit;
  end;
  try
    ApplyGuideJSON(G, O, Warnings);
    Result := True;
  finally
    O.Free;
  end;
end;

function GuideConfigToJSON(const G: TGuideConfig): string;
var
  O, SR, R: TJsonObject;
  Arr: TJsonArray;
  D: TGuideConfig;
  i: Integer;
begin
  Result := '';
  D := DefaultGuideConfig;
  O := TJsonObject.Create;
  try
    if G.Enabled and G.Auto then O.PutStr('enabled', 'auto')
    else if G.Enabled <> D.Enabled then O.PutBool('enabled', G.Enabled);
    if Length(G.Models) > 0 then
    begin
      Arr := TJsonArray.Create;
      for i := 0 to High(G.Models) do Arr.AddStr(G.Models[i]);
      O.PutArray('models', Arr);
    end;
    if G.FinishGate <> D.FinishGate then O.PutStr('finish_gate', GateNames[G.FinishGate]);
    if G.GateMaxNudges <> D.GateMaxNudges then O.PutInt('finish_gate_nudges', G.GateMaxNudges);
    if (G.SelfReview <> D.SelfReview) or (G.MaxRepairs <> D.MaxRepairs) then
    begin
      SR := TJsonObject.Create;
      if G.SelfReview <> D.SelfReview then SR.PutBool('enabled', G.SelfReview);
      if G.MaxRepairs <> D.MaxRepairs then SR.PutInt('max_repairs', G.MaxRepairs);
      O.PutObject('self_review', SR);
    end;
    if Length(G.Rules) > 0 then
    begin
      Arr := TJsonArray.Create;
      for i := 0 to High(G.Rules) do
      begin
        R := TJsonObject.Create;
        R.PutStr('id', G.Rules[i].Id);
        R.PutStr('on', OnNames[G.Rules[i].OnEvent]);
        R.PutStr('when', DetNames[G.Rules[i].When]);
        R.PutStr('do', DoNames[G.Rules[i].Action]);
        R.PutInt('max_fires', G.Rules[i].MaxFires);
        if G.Rules[i].Message <> '' then R.PutStr('message', G.Rules[i].Message);
        Arr.AddObject(R);
      end;
      O.PutArray('rules', Arr);
    end;
    if O.ToJSON <> '{}' then Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function GuideTurnStatsJSON(const S: TGuideTurnStats): string;
var
  O, F: TJsonObject;
  i: Integer;
begin
  O := TJsonObject.Create;
  try
    O.PutBool('active', S.Active);
    F := TJsonObject.Create;
    for i := 0 to High(S.Fires) do
      F.PutInt(S.Fires[i].Id, S.Fires[i].Count);
    O.PutObject('rule_fires', F);
    O.PutBool('gate_fired', S.GateNudges > 0);
    O.PutInt ('gate_nudges', S.GateNudges);
    O.PutStr ('gate_outcome', S.GateOutcome);
    O.PutBool('requirements_asked', S.RequirementsAsked);
    O.PutInt ('review_runs', S.ReviewRuns);
    O.PutStr ('review_verdict', S.ReviewVerdict);
    O.PutInt ('repair_turns', S.RepairTurns);
    O.PutInt ('review_input_tokens', S.ReviewInputTokens);
    O.PutInt ('review_output_tokens', S.ReviewOutputTokens);
    O.PutInt ('files_changed', S.FilesChanged);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

procedure GuideBumpFire(var S: TGuideTurnStats; const Id: string);
var
  i: Integer;
begin
  for i := 0 to High(S.Fires) do
    if S.Fires[i].Id = Id then
    begin
      Inc(S.Fires[i].Count);
      Exit;
    end;
  SetLength(S.Fires, Length(S.Fires) + 1);
  S.Fires[High(S.Fires)].Id := Id;
  S.Fires[High(S.Fires)].Count := 1;
end;

function GuideFireCount(const S: TGuideTurnStats; const Id: string): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(S.Fires) do
    if S.Fires[i].Id = Id then Exit(S.Fires[i].Count);
end;

end.
