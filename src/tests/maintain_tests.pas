program maintain_tests;
(*
  PasClaw.Maintain -- the nightly pass, against a temp PASCLAW_HOME.

    - LooksLikeFailure (PasClaw.Learn's, which the pass counts by): positives
      and the negatives that matter
      ("exit code 0", "0 failed").
    - SkillOverlapPairs: near-duplicate pair found, distinct pair not.
    - RunMaintenance end to end with Review off and DryRun off:
        * a fact store with one expired and one active fact: the expired
          one is swept, the active one is counted
        * MEMORY.md over the budget is flagged; USER.md under it is not
        * two sessions in the window: turns, tool calls, one failure with
          its sample line; a session outside the window is ignored for
          stats but its skill call still counts as usage
        * skills: the called one is used, the uncalled callable one is
          listed, the knowledge-only one is neither; the near-duplicate
          pair is reported
        * the report file lands under memory/maintenance/<date>.md and
          says all of the above; a backup zip exists when DoBackup
    - DryRun: nothing deleted, no report file, counts still reported.
    - RenderMaintenanceReport mentions the six-months test only when a
      core file is over budget.
    - The nightly rule: ParseMaintainAt, ShouldAutoMaintain (before the
      hour, after it, already ran, catch-up after a missed night, a cron
      entry owns the schedule, auto off).
    - The scheduler, on a test clock: RunOnce runs the pass after
      maintenance.at and not before, once a day even when its report is
      gone, catches up after a night it missed, skips when auto is off or
      an "@maintain" cron entry exists, and runs another workspace only
      after a day with sessions in it.

  The Makefile points PASCLAW_HOME at a fresh temp dir for this binary.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, DateUtils,
  PasClaw.Utils,
  PasClaw.Config,
  PasClaw.Providers.Types,
  PasClaw.Session.Store,
  PasClaw.Session.Subagents,
  PasClaw.Skills.Loader,
  PasClaw.Memory.Distill,
  PasClaw.Memory.Facts,
  PasClaw.Learn,
  PasClaw.Workspaces,
  PasClaw.Tools.Registry,
  PasClaw.Cron.Scheduler,
  PasClaw.Config.Guide,
  PasClaw.Agent.Guide,
  PasClaw.Maintain;

procedure Fail_(const Msg: string); begin WriteLn('FAIL: ' + Msg); Halt(1); end;
procedure AssertTrue(Cond: Boolean; const Msg: string); begin if not Cond then Fail_(Msg); end;
procedure AssertEqInt(Got, Want: Integer; const Msg: string);
begin if Got <> Want then Fail_(Format('%s (got %d, want %d)', [Msg, Got, Want])); end;
procedure AssertEqStr(const Got, Want, Msg: string);
begin if Got <> Want then Fail_(Format('%s (got "%s", want "%s")', [Msg, Got, Want])); end;
procedure AssertContains(const Hay, Needle, Msg: string);
begin if Pos(Needle, Hay) = 0 then Fail_(Msg + ' -- expected "' + Needle + '"'); end;
procedure AssertNotContains(const Hay, Needle, Msg: string);
begin if Pos(Needle, Hay) > 0 then Fail_(Msg + ' -- did not expect "' + Needle + '"'); end;

function InList(const L: array of string; const S: string): Boolean;
var i: Integer;
begin
  for i := 0 to High(L) do if L[i] = S then Exit(True);
  Result := False;
end;

function ValidUtf8(const S: string): Boolean;
var
  i, n, k: Integer;
begin
  Result := False;
  i := 1;
  while i <= Length(S) do
  begin
    n := Utf8SeqLen(Ord(S[i]));
    if (n = 0) or (i + n - 1 > Length(S)) then Exit;
    for k := 1 to n - 1 do
      if (Ord(S[i + k]) and $C0) <> $80 then Exit;
    Inc(i, n);
  end;
  Result := True;
end;

function JoinArr(const L: array of string): string;
var i: Integer;
begin
  Result := '';
  for i := 0 to High(L) do
  begin
    if Result <> '' then Result := Result + ' | ';
    Result := Result + L[i];
  end;
end;

procedure TestHeuristics;
var
  A, B: TSkillSpecArray;
  Pairs: TArray<string>;
begin
  AssertTrue(LooksLikeFailure('ERROR: npm test failed with exit code 1'), 'error line');
  AssertTrue(LooksLikeFailure('bash: pnpm: command not found'), 'command not found');
  AssertTrue(LooksLikeFailure('Traceback (most recent call last):'), 'traceback');
  AssertTrue(not LooksLikeFailure('exit code 0'), 'exit code 0 is not a failure');
  AssertTrue(not LooksLikeFailure('12 passed, 0 failed'), '0 failed is not a failure');
  AssertTrue(not LooksLikeFailure('wrote 3 files'), 'plain success line');
  AssertTrue(not LooksLikeFailure(''), 'empty line');

  SetLength(A, 3);
  A[0].Name := 'deploy_site';     A[0].Description := 'Deploy the static site to the production bucket';
  A[1].Name := 'deploy_website';  A[1].Description := 'Deploy the static site to the production bucket';
  A[2].Name := 'weather';         A[2].Description := 'Fetch the weather for a city';
  Pairs := SkillOverlapPairs(A, SkillOverlapThreshold);
  AssertEqInt(Length(Pairs), 1, 'one overlapping pair');
  AssertContains(Pairs[0], 'deploy_site <-> deploy_website', 'the pair is named');
  SetLength(B, 0);
  AssertEqInt(Length(SkillOverlapPairs(B, SkillOverlapThreshold)), 0, 'no skills, no pairs');
  WriteLn('  ok: failure heuristic and skill overlap');
end;

procedure WriteF(const Path, Text: string);
begin
  EnsureDir(ExtractFileDir(Path));
  WriteFileText(Path, Text);
end;

procedure WriteSkill(const Dir, Name, Desc, Kind: string);
var
  S: string;
begin
  S := '---' + #10 + 'name: ' + Name + #10 + 'description: ' + Desc + #10;
  if Kind <> '' then
    S := S + 'kind: ' + Kind + #10 + 'shell: echo hi' + #10;
  S := S + '---' + #10 + '# ' + Name + #10;
  WriteF(JoinPath(JoinPath(Dir, Name), 'SKILL.md'), S);
end;

function MkFact(const Txt, Expires: string): TFact;
begin
  Result := Default(TFact);
  Result.Text := Txt;
  Result.Kind := 'dynamic';
  Result.Scope := 'user';
  Result.Confidence := 0.9;
  Result.Expires := Expires;
  Result.SourceSession := 's';
end;

procedure SaveSession(const Id: string; UpdatedAt: Int64; const Msgs: array of TMessage;
                      InTok, OutTok: Int64);
var
  S: TSession;
  i: Integer;
begin
  S := TSession.Create(Id);
  try
    SetLength(S.Messages, Length(Msgs));
    for i := 0 to High(Msgs) do S.Messages[i] := Msgs[i];
    S.Meta.Id := Id;
    S.Meta.CreatedAt := UpdatedAt;
    S.Meta.UpdatedAt := UpdatedAt;
    S.Meta.Model := 'm';
    S.Meta.Provider := 'p';
    S.Meta.Stats.InputTokens := InTok;
    S.Meta.Stats.OutputTokens := OutTok;
    S.Meta.Stats.Turns := 1;
    S.Save;
  finally
    S.Free;
  end;
end;

procedure AgeFile(const Path: string; Days: Integer);
begin
  AssertTrue(FileSetDate(Path, DateTimeToFileDate(IncDay(Now, -Days))) = 0,
             'set the age of ' + Path);
end;

function ToolCallMsg(const ToolName, Id: string): TMessage;
begin
  Result := MakeMessage(mrAssistant, '');
  SetLength(Result.ToolCalls, 1);
  Result.ToolCalls[0].Id := Id;
  Result.ToolCalls[0].Func.Name := ToolName;
  Result.ToolCalls[0].Func.Arguments := '{}';
end;

function ToolResult(const Id, Content: string): TMessage;
begin
  Result := MakeMessage(mrTool, Content);
  Result.ToolCallId := Id;
end;

{ A saved subagent conversation whose last run was at When. }
procedure OldSubagent(const Root, Owner: string; When: Int64);
var
  Head: TSubagentConv;
  Run: TSubagentRun;
  SL: TStringList;
  S: string;
  P, Q: Integer;
begin
  Head := Default(TSubagentConv);
  Head.Root := Root;
  Head.Owner := Owner;
  Head.Agent := 'worker';
  Run := Default(TSubagentRun);
  Run.Handle := Root;
  Run.Run := 1;
  Run.State := 'done';
  Run.Brief := 'old work';
  AssertTrue(SaveSubagentRun(Head, Run), 'subagent saved');
  SL := TStringList.Create;
  try
    SL.LoadFromFile(SubagentMetaPath(Root));
    S := SL.Text;
    P := Pos('"updated_at" : ', S);
    AssertTrue(P > 0, 'the record has updated_at');
    P := P + Length('"updated_at" : ');
    Q := P;
    while (Q <= Length(S)) and CharInSet(S[Q], ['0'..'9']) do Inc(Q);
    S := Copy(S, 1, P - 1) + IntToStr(When) + Copy(S, Q, MaxInt);
    SL.Text := S;
    SL.SaveToFile(SubagentMetaPath(Root));
  finally
    SL.Free;
  end;
end;

procedure TestPass;
var
  Home, Ws, MemDir, Today, Big, Report, Rendered: string;
  O: TMaintainOptions;
  R: TMaintainReport;
  Err: string;
  Store: IFactStore;
  NowU: Int64;
  i: Integer;
  Conv: TSubagentConv;
  GS: TGuideTurnStats;
  GLog: string;
begin
  Home := GetHome;
  Ws := JoinPath(Home, 'workspace');
  MemDir := JoinPath(Ws, 'memory');
  EnsureDir(MemDir);
  NowU := DateTimeToUnix(Now, False);
  Today := FormatDateTime('yyyy-mm-dd', Now);

  { Facts: one expired, one active. }
  Store := NewFactStore;
  AssertTrue(Store.Open(JoinPath(MemDir, 'facts.db')), 'open facts');
  AssertTrue(Store.Add(MkFact('old sprint goal', '2020-01-01'), NowU - 100) > 0, 'add expired');
  AssertTrue(Store.Add(MkFact('prefers tabs', ''), NowU - 50) > 0, 'add active');
  Store.Close;
  Store := nil;

  { Core files: MEMORY.md over a 500-byte budget, USER.md under. }
  Big := '';
  for i := 1 to 40 do Big := Big + Format('- durable note %d that is long enough to matter', [i]) + #10;
  WriteF(JoinPath(MemDir, 'MEMORY.md'), Big);
  WriteF(JoinPath(MemDir, 'USER.md'), 'Name: Eli');

  { Skills: one called, one callable but never called, one knowledge-only,
    plus a near-duplicate of the called one. }
  WriteSkill(JoinPath(Ws, 'skills'), 'deploy_site',    'Deploy the static site to the production bucket', 'shell');
  WriteSkill(JoinPath(Ws, 'skills'), 'deploy_website', 'Deploy the static site to the production bucket', 'shell');
  WriteSkill(JoinPath(Ws, 'skills'), 'unused_thing',   'Rotate the logs on the NAS', 'shell');
  WriteSkill(JoinPath(Ws, 'skills'), 'notes_only',     'How the deploy pipeline is wired', '');

  { Sessions: two in the last day, one 10 days old. }
  SaveSession('20260101T000001-aaaaaaaa', NowU - 3600,
    [MakeMessage(mrUser, 'deploy it'),
     ToolCallMsg('skill_deploy_site', 'c1'),
     ToolResult('c1', 'ok' + #10 + 'done'),
     MakeMessage(mrAssistant, 'deployed')], 1000, 100);
  SaveSession('20260101T000002-bbbbbbbb', NowU - 7200,
    [MakeMessage(mrUser, 'run the tests'),
     ToolCallMsg('shell', 'c2'),
     ToolResult('c2', '$ npm test' + #10 + 'bash: npm: command not found' + #10 + 'exit code 127'),
     MakeMessage(mrAssistant, 'npm is missing'),
     MakeMessage(mrUser, 'ok use pnpm'),
     ToolCallMsg('shell', 'c3'),
     ToolResult('c3', '12 passed, 0 failed'),
     ToolCallMsg('grep_files', 'c8'),
     ToolResult('c8', '(no matches) -- note: grep_files matches a LITERAL substring, ' +
       'not a regex. Search one plain term (e.g. "to_csv"), or run it once per alternative.'),
     ToolCallMsg('memory_search', 'c12'),
     ToolResult('c12', 'notes.md'#10'  error: the build broke on Tuesday'),   { quoted }
     MakeMessage(mrAssistant, 'green')], 2000, 300);
  { cccc and eeee are outside the one-day stats window but inside the
    30-day learn window, and fail the way bbbb did: one recurring pattern.
    eeee (25 days) is past the 20-day skill window too, so its skill call
    does not count as a use. dddd fails the same way, but 40 days ago,
    past every window. ffff and jjjj have no timestamps, so they age by
    their files: ffff's is 5 days old (inside the learn window, outside
    the one-day stats window) and jjjj's 40 (outside every window -- an
    undated session no longer recurs forever). cccc and eeee also read
    SCARS.md back (memory_search) and cat it (shell): quoted, so not a
    second recurring pattern. }
  SaveSession('20260101T000003-cccccccc', NowU - 10 * 86400,
    [MakeMessage(mrUser, 'old'),
     ToolCallMsg('skill_deploy_website', 'c4'),
     ToolResult('c4', 'ok'),
     ToolCallMsg('shell', 'c5'),
     ToolResult('c5', 'bash: npm: command not found'),
     ToolCallMsg('shell', 'c7'),
     ToolResult('c7', 'error: disk quota exceeded'),   { once: not recurring }
     ToolCallMsg('memory_search', 'c10'),
     ToolResult('c10', 'SCARS.md'#10'  **Symptom:** ERROR: refused: eval'#10 +
       'notes.md'#10'  error: the build broke on Tuesday'),
     ToolCallMsg('shell', 'c11'),
     ToolResult('c11', '**Symptom:** ERROR: refused: eval'),
     MakeMessage(mrAssistant, 'ok')], 500, 50);
  SaveSession('20260101T000005-eeeeeeee', NowU - 25 * 86400,
    [MakeMessage(mrUser, 'a while back'),
     ToolCallMsg('skill_unused_thing', 'c1'),
     ToolResult('c1', 'rotated'),
     ToolCallMsg('shell', 'c2'),
     ToolResult('c2', 'bash: npm: command not found'),
     ToolCallMsg('memory_search', 'c10'),
     ToolResult('c10', 'SCARS.md'#10'  **Symptom:** ERROR: refused: eval'#10 +
       'notes.md'#10'  error: the build broke on Tuesday'),
     ToolCallMsg('shell', 'c11'),
     ToolResult('c11', '**Symptom:** ERROR: refused: eval'),
     MakeMessage(mrAssistant, 'ok')], 500, 50);
  SaveSession('20260101T000006-ffffffff', 0,
    [MakeMessage(mrUser, 'undated'),
     ToolCallMsg('shell', 'c1'),
     ToolResult('c1', 'bash: npm: command not found'),
     MakeMessage(mrAssistant, 'ok')], 500, 50);
  AgeFile(SessionPath('20260101T000006-ffffffff'), 5);
  SaveSession('20260101T000010-jjjjjjjj', 0,
    [MakeMessage(mrUser, 'undated and old'),
     ToolCallMsg('shell', 'c1'),
     ToolResult('c1', 'bash: npm: command not found'),
     MakeMessage(mrAssistant, 'ok')], 500, 50);
  AgeFile(SessionPath('20260101T000010-jjjjjjjj'), 40);
  { gggg: 33 days, inside a 35-day stats window and outside the learn and
    skill windows, so only a stats window that loads on its own reaches it. }
  SaveSession('20260101T000007-gggggggg', NowU - 33 * 86400,
    [MakeMessage(mrUser, 'a month ago'),
     MakeMessage(mrAssistant, 'ok')], 500, 50);
  SaveSession('20260101T000004-dddddddd', NowU - 40 * 86400,
    [MakeMessage(mrUser, 'ancient'),
     ToolCallMsg('shell', 'c6'),
     ToolResult('c6', 'bash: npm: command not found'),
     MakeMessage(mrAssistant, 'ok')], 500, 50);

  O := DefaultMaintainOptions(nil);
  O.Home := Home;
  O.Workspace := 'workspace';
  O.Today := Today;
  O.NowUnix := NowU;
  O.SinceDays := 1;
  O.UnusedSkillDays := 20;
  O.CoreBudget := 500;
  O.Review := False;
  O.DoBackup := True;
  O.BackupDir := JoinPath(Home, 'backups');
  O.Version := 'test 0.0.0';

  AssertTrue(RunMaintenance(O, R, Err), 'pass runs: ' + Err);
  AssertEqInt(Length(R.Warnings), 0, 'no warnings: ' + JoinArr(R.Warnings));

  AssertTrue(R.FactsAvailable, 'facts available');
  AssertEqInt(R.FactsTotalBefore, 2, 'two facts before');
  AssertEqInt(R.FactsRemoved, 1, 'expired fact swept');
  AssertEqInt(R.FactsActive, 1, 'active fact kept');

  AssertEqInt(Length(R.Core), 5, 'five core slots');
  AssertTrue(R.Core[2].Exists and (R.Core[2].Bytes > 500), 'MEMORY.md is over budget');
  AssertTrue(R.Core[1].Exists and (R.Core[1].Bytes < 500), 'USER.md is under budget');
  AssertTrue(not R.Core[0].Exists, 'SOUL.md absent');

  AssertEqInt(R.SessionsScanned, 2, 'two sessions in the window');
  AssertEqInt(R.Turns, 3, 'three user turns');
  AssertEqInt(R.ToolCalls, 5, 'five tool calls in the window');
  AssertEqInt(R.ToolFailures, 1, 'one failing tool result');
  AssertEqInt(R.ToolMisuses, 1, 'one misused tool: grep_files given a regex');
  AssertEqInt(Length(R.FailureSamples), 1, 'one sample');
  AssertContains(R.FailureSamples[0], 'command not found', 'the sample is the failing line');
  AssertEqInt(Integer(R.InputTokens), 3000, 'input tokens summed over the window');
  AssertEqInt(Integer(R.OutputTokens), 400, 'output tokens summed over the window');

  AssertEqInt(R.SkillsTotal, 4, 'four skills');
  AssertEqInt(R.SkillsCallable, 3, 'three callable');
  AssertTrue(InList(R.UnusedSkills, 'unused_thing'), 'uncalled callable skill listed');
  AssertTrue(not InList(R.UnusedSkills, 'deploy_site'), 'called skill not listed');
  AssertTrue(not InList(R.UnusedSkills, 'deploy_website'), 'skill called 10 days ago counts as used');
  AssertTrue(not InList(R.UnusedSkills, 'notes_only'), 'knowledge-only skill is not "unused"');

  { Recurring: npm missing in bbbb, cccc, eeee and the undated ffff (dddd is
    past the window); what cccc and eeee only quoted is not a pattern. }
  AssertEqInt(R.RecurringCount, 1, 'one pattern recurs across sessions');
  AssertContains(R.Recurring[0], '4x across 4 sessions', 'counted over the learn window only');
  AssertContains(R.Recurring[0], '`shell`', 'attributed to its tool');
  AssertContains(R.Recurring[0], 'npm: command not found', 'with its sample');
  AssertContains(R.Recurring[0], '` ' + SectionSign + 'BASH-NPM-COMMAND-NOT-FOUND', 'and its anchor');
  AssertTrue(R.ScarsPath <> '', 'SCARS.md refreshed');
  AssertEqInt(R.ScarsNew, 1, 'one new anchor');
  AssertTrue(FileExists(JoinPath(MemDir, 'SCARS.md')), 'SCARS.md written in the workspace memory');
  AssertContains(ReadFileText(JoinPath(MemDir, 'SCARS.md')), 'npm: command not found',
                 'SCARS.md holds the pattern');
  AssertEqInt(Length(R.OverlapPairs), 1, 'one overlapping pair');
  { Directory listing order decides which name comes first. }
  AssertContains(R.OverlapPairs[0], 'deploy_site', 'pair names deploy_site');
  AssertContains(R.OverlapPairs[0], 'deploy_website', 'pair names deploy_website');
  AssertContains(R.OverlapPairs[0], '<->', 'pair is a pair');

  AssertTrue(R.BackupPath <> '', 'backup ran');
  AssertTrue(FileExists(R.BackupPath), 'backup zip exists');
  AssertTrue(R.ReportPath <> '', 'report written');
  AssertTrue(FileExists(R.ReportPath), 'report file exists');
  AssertContains(R.ReportPath, 'maintenance' + PathDelim + Today + '.md', 'report path under memory/maintenance');
  Report := ReadFileText(R.ReportPath);
  AssertContains(Report, '# Maintenance ' + Today, 'report title');
  AssertContains(Report, '1 removed', 'report: facts removed');
  AssertContains(Report, 'MEMORY.md:', 'report: MEMORY.md sized');
  AssertContains(Report, 'over the 500-byte budget', 'report: over budget flagged');
  AssertContains(Report, 'six-months test', 'report: six-months test when over budget');
  AssertContains(Report, '2 sessions, 3 turns, 5 tool calls, 1 tool failure, 1 misuse', 'report: session line');
  AssertContains(Report, 'command not found', 'report: failure sample');
  AssertContains(Report, '## Recurring (last 30 days, 2+ sessions)', 'report: recurring section');
  AssertContains(Report, 'SCARS.md: 1 new anchor added, 0 already there', 'report: SCARS refresh');
  AssertContains(Report, '- unused_thing', 'report: unused skill');
  AssertContains(Report, 'overlapping (likely the same skill twice)', 'report: overlap');
  AssertContains(Report, '## Backup', 'report: backup section');
  AssertNotContains(Report, '## Review', 'report: no review section without a model');
  AssertNotContains(Report, '## Warnings', 'report: no warnings section');

  { Dry run on the now-swept store: counts, no deletes, no new report. }
  SysUtils.DeleteFile(R.ReportPath);
  Store := NewFactStore;
  AssertTrue(Store.Open(JoinPath(MemDir, 'facts.db')), 'reopen facts');
  AssertTrue(Store.Add(MkFact('another old one', '2019-01-01'), NowU - 10) > 0, 'add expired again');
  Store.Close;
  Store := nil;
  { a saved subagent conversation of a chat that is there, untouched for
    400 days (kept: it lives as long as its chat), and one of a chat that
    was never saved, untouched for longer than the grace (it goes) }
  OldSubagent('bg-00f4e5', '20260101T000001-aaaaaaaa', NowU - 400 * 86400);
  OldSubagent('bg-00a11d', 'never-saved-chat', NowU - Int64(SubagentUnsavedOwnerGraceDays + 1) * 86400);
  { guided runs: 12 turns where the guide did nothing on one model, 2
    where it acted on another, and one line past the 30-day window }
  GS := Default(TGuideTurnStats);
  GS.Active := True;
  GS.ReviewRuns := 1;
  GS.ReviewVerdict := 'pass';
  GLog := GuideTurnLogPath(JoinPath(O.Home, O.Workspace));
  for i := 1 to 12 do GuideLogTurn(GLog, NowU - 100 - i, 'anthropic', 'claude-haiku-4-5', GS);
  GuideLogTurn(GLog, NowU - 40 * 86400, 'anthropic', 'claude-haiku-4-5', GS);
  GS.ReviewVerdict := 'fail';
  for i := 1 to 2 do GuideLogTurn(GLog, NowU - 50, 'ollama', 'qwen2.5:1.5b', GS);
  O.DryRun := True;
  O.DoBackup := True;
  AssertTrue(RunMaintenance(O, R, Err), 'dry run runs: ' + Err);
  Rendered := RenderMaintenanceReport(O, R);
  AssertContains(Rendered, '## Guided runs (last 30 days)', 'a guided runs section');
  AssertContains(Rendered, 'claude-haiku-4-5 (anthropic): 12 guided turns and the guide did nothing', 'the idle model, in the window');
  AssertContains(Rendered, 'qwen2.5:1.5b (ollama): 2 guided turns, the guide acted in 2', 'the model it helps');
  AssertEqInt(R.GuideIdle, 1, 'one idle model');
  AssertEqInt(R.GuideTrimmed, 0, 'a dry run trims nothing');
  AssertEqInt(R.SubagentsRemoved, 1, 'dry run counts the subagent whose chat is not there');
  AssertTrue(FindSubagentConv('bg-00a11d', Conv), 'and leaves it');
  AssertEqInt(R.FactsRemoved, 0, 'dry run removes nothing');
  AssertEqInt(R.FactsTotalBefore, 2, 'dry run still counts');
  AssertTrue(R.ReportPath = '', 'dry run writes no report');
  AssertTrue(R.BackupPath = '', 'dry run makes no backup');
  AssertTrue(not FileExists(JoinPath(JoinPath(MemDir, 'maintenance'), Today + '.md')), 'no report file after dry run');
  Rendered := RenderMaintenanceReport(O, R);
  AssertContains(Rendered, 'Dry run', 'rendered report says dry run');
  AssertEqInt(R.RecurringCount, 1, 'dry run still finds the pattern');
  AssertTrue(R.ScarsPath = '', 'dry run leaves SCARS.md alone');
  AssertContains(Rendered, 'SCARS.md not refreshed (dry run): 0 new anchors would be added', 'and says so');
  AssertContains(R.Recurring[0], SectionSign + 'BASH-NPM-COMMAND-NOT-FOUND', 'citing the anchor SCARS.md has');

  { A second real run finds the anchor already there -- under the name the
    operator gave it, which is the one the report cites. }
  Big := ReadFileText(JoinPath(MemDir, 'SCARS.md'));
  Big := StringReplace(Big, '## ' + SectionSign + 'BASH-NPM-COMMAND-NOT-FOUND',
                       '## ' + SectionSign + 'NPM-MISSING', []);
  WriteF(JoinPath(MemDir, 'SCARS.md'), Big);
  O.DryRun := False;
  O.DoBackup := False;
  AssertTrue(RunMaintenance(O, R, Err), 'second run');
  AssertEqInt(R.GuideTrimmed, 1, 'the real run drops the guide log line past the window');
  AssertEqInt(R.SubagentsRemoved, 1, 'the pass removes the subagent whose chat is not there');
  AssertTrue(not FindSubagentConv('bg-00a11d', Conv), 'it is gone');
  AssertTrue(FindSubagentConv('bg-00f4e5', Conv), 'the one of a chat that is there is kept, however old');
  AssertContains(RenderMaintenanceReport(O, R), 'subagent conversations whose chat no longer exists: 1 removed', 'and the report says so');
  AssertNotContains(RenderMaintenanceReport(O, R), 'sessions.cleanup_days', 'no chat cleanup when it is off');
  AssertEqInt(R.ScarsNew, 0, 'nothing new for SCARS.md');
  AssertEqInt(R.ScarsKnown, 1, 'the anchor is already there');
  AssertContains(R.Recurring[0], '` ' + SectionSign + 'NPM-MISSING', 'cited by its new name');

  { A skill window longer than the learn window: dddd is read for its
    skill calls, but its failure is still too old to count. }
  O.UnusedSkillDays := 60;
  AssertTrue(RunMaintenance(O, R, Err), 'long skill window');
  AssertContains(R.Recurring[0], '4x across 4 sessions', 'the learn window still holds');
  O.UnusedSkillDays := 20;

  { A stats window longer than the skill window: every session in it counts. }
  O.SinceDays := 35;
  AssertTrue(RunMaintenance(O, R, Err), 'long stats window');
  AssertEqInt(R.SessionsScanned, 6, 'aaaa, bbbb, cccc, eeee, gggg and the undated ffff are within 35 days');
  O.SinceDays := 1;

  { Under budget: no six-months nag. }
  O.CoreBudget := 0;
  AssertTrue(RunMaintenance(O, R, Err), 'uncapped run');
  Rendered := RenderMaintenanceReport(O, R);
  AssertNotContains(Rendered, 'six-months test', 'no nag when nothing is over budget');

  { A long line with a two-byte character across the 160-column cut: the
    sample and the recurring line keep it whole. }
  Big := 'error: ' + StringOfChar('x', 152) + #$C3#$A9 + ' and the rest of the line';
  { Each starts with the shell's bare "exit=1", which says only that the
    command failed: the sample is the line that says how. }
  SaveSession('20260101T000008-hhhhhhhh', NowU - 60,
    [ToolCallMsg('shell', 'c1'), ToolResult('c1', 'exit=1'#10 + Big)], 0, 0);
  SaveSession('20260101T000009-iiiiiiii', NowU - 120,
    [ToolCallMsg('shell', 'c1'), ToolResult('c1', 'exit=1'#10 + Big)], 0, 0);
  AssertTrue(RunMaintenance(O, R, Err), 'utf-8 run');
  for i := 0 to High(R.FailureSamples) do
    AssertTrue(ValidUtf8(R.FailureSamples[i]), 'a failure sample is valid UTF-8: ' + R.FailureSamples[i]);
  for i := 0 to High(R.Recurring) do
    AssertTrue(ValidUtf8(R.Recurring[i]), 'a recurring line is valid UTF-8: ' + R.Recurring[i]);
  AssertContains(JoinArr(R.FailureSamples), #$C3#$A9, 'the character is kept, not cut');

  { sessions.cleanup_days: an ancient chat goes with its subagent; the
    others (newer than the window) and the setting off keep everything }
  SaveSession('20200101T000000-ancient0', NowU - 4000 * 86400,
    [MakeMessage(mrUser, 'long ago')], 0, 0);
  OldSubagent('bg-0a0c1e', '20200101T000000-ancient0', NowU - 4000 * 86400);
  O.CleanupDays := 0;
  AssertTrue(RunMaintenance(O, R, Err), 'cleanup off');
  AssertEqInt(Length(R.ChatsRemoved), 0, 'off removes no chat');
  AssertTrue(FileExists(SessionPath('20200101T000000-ancient0')), 'the ancient chat is there');
  O.CleanupDays := 3000;
  O.DryRun := True;
  AssertTrue(RunMaintenance(O, R, Err), 'cleanup dry run');
  AssertEqInt(Length(R.ChatsRemoved), 1, 'a dry run names the chat');
  AssertTrue(FileExists(SessionPath('20200101T000000-ancient0')), 'and removes nothing');
  O.DryRun := False;
  AssertTrue(RunMaintenance(O, R, Err), 'cleanup on');
  AssertEqInt(Length(R.ChatsRemoved), 1, 'one chat past 3000 days');
  AssertEqStr(R.ChatsRemoved[0], '20200101T000000-ancient0', 'the ancient one');
  AssertTrue(not FileExists(SessionPath('20200101T000000-ancient0')), 'its file is gone');
  AssertTrue(not FindSubagentConv('bg-0a0c1e', Conv), 'its subagent went with it');
  AssertTrue(FindSubagentConv('bg-00f4e5', Conv), 'another chat''s subagent stays');
  AssertContains(RenderMaintenanceReport(O, R), 'chats untouched for 3000 days (sessions.cleanup_days), with their subagents: 1 removed',
                 'the report says so');
  AssertContains(RenderMaintenanceReport(O, R), '20200101T000000-ancient0', 'and names it');
  O.CleanupDays := 0;

  WriteLn('  ok: sweep / core sizes / sessions / skills / backup / report / dry run / chat cleanup');
end;

procedure TestNightlyRule;
var
  M: Integer;
  D: TDateTime;
begin
  AssertTrue(ParseMaintainAt('03:00', M) and (M = 180), '03:00 is minute 180');
  AssertTrue(ParseMaintainAt('3:05', M) and (M = 185), 'one-digit hour');
  AssertTrue(ParseMaintainAt('23:59', M) and (M = 1439), '23:59');
  AssertTrue(not ParseMaintainAt('24:00', M), '24:00 refused');
  AssertTrue(not ParseMaintainAt('3:5', M), 'one-digit minute refused');
  AssertTrue(not ParseMaintainAt('nightly', M), 'words refused');
  AssertTrue(not ParseMaintainAt('', M), 'empty refused');
  AssertTrue(not ParseMaintainAt('-1:00', M), 'negative refused');

  D := EncodeDateTime(2031, 5, 10, 2, 59, 0, 0);
  AssertTrue(not ShouldAutoMaintain(D, 180, '', False, True), 'not before the hour');
  D := EncodeDateTime(2031, 5, 10, 3, 0, 0, 0);
  AssertTrue(ShouldAutoMaintain(D, 180, '', False, True), 'due at the hour, never run');
  AssertTrue(ShouldAutoMaintain(D, 180, '2031-05-09', False, True), 'due: last ran yesterday');
  AssertTrue(not ShouldAutoMaintain(D, 180, '2031-05-10', False, True), 'not twice in a day');
  AssertTrue(not ShouldAutoMaintain(D, 180, '2031-05-11', False, True), 'not after a stamp from a clock that ran ahead');
  D := EncodeDateTime(2031, 5, 12, 14, 0, 0, 0);
  AssertTrue(ShouldAutoMaintain(D, 180, '2031-05-10', False, True), 'catch-up: asleep on the 11th, runs on the 12th');
  AssertTrue(not ShouldAutoMaintain(D, 180, '', True, True), 'a cron entry owns the schedule');
  AssertTrue(not ShouldAutoMaintain(D, 180, '', False, False), 'auto off');
  WriteLn('  ok: the nightly rule');
end;

var
  GClock: TDateTime;

function TestClock: TDateTime;
begin
  Result := GClock;
end;

function ReportOf(const WsName: string; Y, Mo, D: Word): string;
begin
  Result := JoinPath(JoinPath(JoinPath(JoinPath(GetHome, WsName), 'memory'), 'maintenance'),
                     FormatDateTime('yyyy-mm-dd', EncodeDate(Y, Mo, D)) + '.md');
end;

{ One tick of a fresh scheduler on Cfg at the given time. }
procedure Tick(Cfg: TConfig; const At: TDateTime);
var
  Sch: TCronScheduler;
  Reg: TToolRegistry;
begin
  GClock := At;
  Reg := TToolRegistry.Create;
  Sch := TCronScheduler.Create(Cfg, Reg);
  try
    Sch.Clock := TestClock;
    Sch.NightlyMaintenance := True;
    Sch.RunOnce;
  finally
    Sch.Free;
    Reg.Free;
  end;
end;

procedure TestScheduler;
var
  Cfg: TConfig;
  Sch: TCronScheduler;
  Reg: TToolRegistry;
  Ws2, Sess: string;
begin
  AssertTrue(DirectoryExists(JoinPath(GetHome, 'workspace')), 'the pass test left a workspace');
  Cfg := TConfig.Create;
  try
    AssertTrue(Cfg.Maintenance.Auto, 'auto by default');

    { Before maintenance.at: nothing. }
    Tick(Cfg, EncodeDateTime(2031, 5, 10, 2, 0, 0, 0));
    AssertTrue(not FileExists(ReportOf('workspace', 2031, 5, 10)), 'no pass before 03:00');

    { After it, in one scheduler over two ticks: one pass. }
    Reg := TToolRegistry.Create;
    Sch := TCronScheduler.Create(Cfg, Reg);
    try
      Sch.Clock := TestClock;
      { A scheduler that is not the gateway's (serve's) leaves it alone. }
      GClock := EncodeDateTime(2031, 5, 10, 4, 0, 0, 0);
      Sch.RunOnce;
      AssertTrue(not FileExists(ReportOf('workspace', 2031, 5, 10)), 'not from a scheduler without NightlyMaintenance');
      Sch.NightlyMaintenance := True;
      Sch.RunOnce;
      AssertTrue(FileExists(ReportOf('workspace', 2031, 5, 10)), 'the pass ran after 03:00 with no cron entry');
      AssertEqStr(LastMaintenanceDate(JoinPath(GetHome, 'workspace'), '2031-05-10'), '2031-05-10',
                  'the day is stamped');
      { The report gone, the stamp still says today: a second tick, or a
        restarted gateway, does not run it again. }
      DeleteFile(ReportOf('workspace', 2031, 5, 10));
      GClock := EncodeDateTime(2031, 5, 10, 4, 1, 0, 0);
      Sch.RunOnce;
      AssertTrue(not FileExists(ReportOf('workspace', 2031, 5, 10)), 'not twice in one scheduler');
    finally
      Sch.Free;
      Reg.Free;
    end;
    Tick(Cfg, EncodeDateTime(2031, 5, 10, 23, 0, 0, 0));
    AssertTrue(not FileExists(ReportOf('workspace', 2031, 5, 10)), 'not twice after a restart');

    { Asleep through the 11th: the first tick on the 12th runs it. }
    Tick(Cfg, EncodeDateTime(2031, 5, 12, 9, 30, 0, 0));
    AssertTrue(FileExists(ReportOf('workspace', 2031, 5, 12)), 'catch-up the morning after');

    { maintenance.auto off. }
    Cfg.Maintenance.Auto := False;
    Tick(Cfg, EncodeDateTime(2031, 5, 13, 4, 0, 0, 0));
    AssertTrue(not FileExists(ReportOf('workspace', 2031, 5, 13)), 'auto off: no pass');
    Cfg.Maintenance.Auto := True;

    { An "@maintain" cron entry owns the schedule: no automatic pass (and
      the entry itself is not due at 04:00 for a 03:00 spec it never saw). }
    SetLength(Cfg.Crons, 1);
    Cfg.Crons[0].Id := 'nightly';
    Cfg.Crons[0].Spec := '0 3 * * *';
    Cfg.Crons[0].Skill := MaintenanceCronSkill;
    Cfg.Crons[0].Enabled := True;
    Tick(Cfg, EncodeDateTime(2031, 5, 14, 4, 0, 0, 0));
    AssertTrue(not FileExists(ReportOf('workspace', 2031, 5, 14)), 'a cron entry owns the schedule');
    SetLength(Cfg.Crons, 0);

    { maintenance.at moves it. }
    Cfg.Maintenance.At := '22:30';
    Tick(Cfg, EncodeDateTime(2031, 5, 15, 22, 0, 0, 0));
    AssertTrue(not FileExists(ReportOf('workspace', 2031, 5, 15)), 'not before 22:30');
    Tick(Cfg, EncodeDateTime(2031, 5, 15, 22, 31, 0, 0));
    AssertTrue(FileExists(ReportOf('workspace', 2031, 5, 15)), 'after 22:30');
    Cfg.Maintenance.At := '03:00';

    { Another workspace: only after a day with sessions in it. }
    Ws2 := JoinPath(GetHome, 'workspace2');
    EnsureDir(JoinPath(Ws2, 'sessions'));
    EnsureDir(JoinPath(Ws2, 'memory'));
    Tick(Cfg, EncodeDateTime(2031, 5, 16, 4, 0, 0, 0));
    AssertTrue(FileExists(ReportOf('workspace', 2031, 5, 16)), 'the active workspace runs');
    AssertTrue(not FileExists(ReportOf('workspace2', 2031, 5, 16)), 'an idle workspace does not');
    Sess := JoinPath(JoinPath(Ws2, 'sessions'), '20310516T030000-aaaaaaaa.json');
    WriteF(Sess, '{"id":"20310516T030000-aaaaaaaa","messages":[]}');
    AssertTrue(FileSetDate(Sess, DateTimeToFileDate(EncodeDateTime(2031, 5, 17, 1, 0, 0, 0))) = 0,
               'date the session');
    Tick(Cfg, EncodeDateTime(2031, 5, 17, 4, 0, 0, 0));
    AssertTrue(FileExists(ReportOf('workspace2', 2031, 5, 17)), 'a workspace used in the last day runs');
    AssertTrue(FileExists(ReportOf('workspace', 2031, 5, 17)), 'and the active one too');
  finally
    Cfg.Free;
  end;
  WriteLn('  ok: the scheduler runs the nightly pass on its own');
end;

{ The scheduler re-reads config.json under the profile its process booted
  with (`gateway --profile`): the pass's own settings, and the auto/at it
  reloads after a change. And a scheduler with no tool registry (a
  `--no-tools` gateway) still runs the pass. }
procedure TestSchedulerProfileAndNoTools;
var
  Cfg: TConfig;
  Sch: TCronScheduler;
  CfgPath, Rep: string;
begin
  CfgPath := JoinPath(GetHome, 'config.json');
  EnsureDir(JoinPath(GetHome, 'profiles'));
  WriteF(JoinPath(JoinPath(GetHome, 'profiles'), 'keep7.json'),
         '{"maintenance":{"keep_superseded_days":7}}');
  WriteF(JoinPath(JoinPath(GetHome, 'profiles'), 'off.json'),
         '{"maintenance":{"auto":false}}');
  WriteF(CfgPath, '{"maintenance":{"at":"03:00"}}');
  try
    { The pass's settings are the profile's: config.json leaves
      keep_superseded_days alone, so the profile's 7 holds. }
    Cfg := LoadConfig('keep7');
    try
      AssertEqInt(Cfg.Maintenance.KeepSupersededDays, 7, 'the profile sets 7 days');
      GClock := EncodeDateTime(2031, 5, 18, 4, 0, 0, 0);
      Sch := TCronScheduler.Create(Cfg, nil);
      try
        Sch.Clock := TestClock;
        Sch.NightlyMaintenance := True;
        Sch.Profile := 'keep7';
        Sch.RunOnce;
      finally
        Sch.Free;
      end;
    finally
      Cfg.Free;
    end;
    Rep := ReportOf('workspace', 2031, 5, 18);
    AssertTrue(FileExists(Rep), 'a scheduler with no tool registry (--no-tools) runs the pass');
    AssertContains(ReadFileText(Rep), 'superseded for more than 7 days',
                   'and the pass runs under the gateway''s profile');

    { A config change is re-read under the profile too: "off" turns auto
      off, and the bare config.json would have turned it back on. }
    Cfg := LoadConfig('off');
    try
      AssertTrue(not Cfg.Maintenance.Auto, 'the off profile turns auto off');
      Sch := TCronScheduler.Create(Cfg, nil);
      try
        Sch.Clock := TestClock;
        Sch.NightlyMaintenance := True;
        Sch.Profile := 'off';
        WriteF(CfgPath, '{"maintenance":{"at":"03:30"}}');
        AssertTrue(FileSetDate(CfgPath, DateTimeToFileDate(IncMinute(Now, 5))) = 0, 'touch config.json');
        GClock := EncodeDateTime(2031, 5, 19, 4, 0, 0, 0);
        Sch.RunOnce;
      finally
        Sch.Free;
      end;
    finally
      Cfg.Free;
    end;
    AssertTrue(not FileExists(ReportOf('workspace', 2031, 5, 19)),
               'a config change re-read under the profile keeps auto off');

    { A skill job with no registry is reported, not run. }
    Cfg := LoadConfig('');
    try
      SetLength(Cfg.Crons, 1);
      Cfg.Crons[0].Id := 'every-minute';
      Cfg.Crons[0].Spec := '* * * * *';
      Cfg.Crons[0].Skill := 'hello';
      Cfg.Crons[0].Enabled := True;
      Cfg.Maintenance.Auto := False;
      Sch := TCronScheduler.Create(Cfg, nil);
      try
        Sch.Clock := TestClock;
        GClock := EncodeDateTime(2031, 5, 20, 4, 0, 0, 0);
        Sch.RunOnce;   { must not crash; logs "not run: ... --no-tools" }
      finally
        Sch.Free;
      end;
    finally
      Cfg.Free;
    end;
  finally
    DeleteFile(CfgPath);
  end;
  WriteLn('  ok: the scheduler keeps the gateway''s profile, and runs with no tools');
end;

begin
  TestHeuristics;
  TestPass;
  TestNightlyRule;
  TestScheduler;
  TestSchedulerProfileAndNoTools;
  WriteLn('PASS');
end.
