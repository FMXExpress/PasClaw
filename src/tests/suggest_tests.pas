program suggest_tests;
(*
  PasClaw.Agent.Suggest: the next-prompt guess with no provider -- the
  "recent" and "session" requests, cleaning the answer, the "auto" choice,
  and the in-memory record (generations, feedback, the stats object). The
  route end to end is src/tests/suggest_e2e.py.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}
uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.JSON,
  PasClaw.Providers.Types,
  PasClaw.Agent.Suggest;

var
  Fails: Integer = 0;

procedure Chk(Cond: Boolean; const What: string);
begin
  if not Cond then begin WriteLn('FAIL: ', What); Inc(Fails); end;
end;

procedure ChkEq(const Got, Want, What: string);
begin
  if Got <> Want then
  begin
    WriteLn('FAIL: ', What, ' (got "', Got, '", want "', Want, '")');
    Inc(Fails);
  end;
end;

function Msg(Role: TMsgRole; const Text: string): TMessage;
begin
  Result := MakeMessage(Role, Text);
end;

function Chat: TMessageArray;
var
  i: Integer;
begin
  SetLength(Result, 0);
  { twelve user prompts and replies, then a tool round, then the answer }
  for i := 1 to 12 do
  begin
    SetLength(Result, Length(Result) + 2);
    Result[High(Result) - 1] := Msg(mrUser, 'prompt number ' + IntToStr(i));
    Result[High(Result)] := Msg(mrAssistant, 'EARLY-REPLY ' + IntToStr(i));
  end;
  SetLength(Result, Length(Result) + 3);
  Result[High(Result) - 2] := Msg(mrAssistant, '');
  SetLength(Result[High(Result) - 2].ToolCalls, 1);
  Result[High(Result) - 2].ToolCalls[0].Id := 'c1';
  Result[High(Result) - 2].ToolCalls[0].Func.Name := 'read_file';
  Result[High(Result) - 1] := Msg(mrTool, 'TOOL-OUTPUT the file says hello');
  Result[High(Result) - 1].ToolCallId := 'c1';
  Result[High(Result)] := Msg(mrAssistant,
    #$E2#$8F#$BA' read_file(notes.txt)'#10 +
    '  '#$E2#$8E#$BF' 3 lines'#10#10 +
    'The notes say hello. Want me to fix the typo?');
end;

procedure TestRecent;
var
  M, R: TMessageArray;
  P: TArray<string>;
  Long: string;
begin
  M := Chat;
  Chk(SuggestEligible(M), 'a chat ending in a reply is eligible');
  ChkEq(SuggestLastReply(M), 'The notes say hello. Want me to fix the typo?',
        'the last reply without its tool lines');
  P := SuggestRecentPrompts(M, 10);
  Chk(Length(P) = 10, 'ten prompts');
  if Length(P) = 10 then
  begin
    ChkEq(P[0], 'prompt number 3', 'oldest first, the last ten');
    ChkEq(P[9], 'prompt number 12', 'newest last');
  end;
  R := BuildRecentSuggestMessages(M, 10);
  Chk(Length(R) = 1, 'recent context is one message');
  Chk(R[0].Role = mrUser, 'a user message');
  Chk(Pos(SuggestRequestMark, R[0].Content) = 1, 'marked as a suggestion request');
  Chk(Pos('prompt number 12', R[0].Content) > 0, 'carries the latest prompt');
  Chk(Pos('prompt number 2'#10, R[0].Content) = 0, 'not prompts beyond history');
  Chk(Pos('fix the typo', R[0].Content) > 0, 'carries the last reply');
  Chk(Pos('EARLY-REPLY', R[0].Content) = 0, 'not an earlier reply');
  Chk(Pos('TOOL-OUTPUT', R[0].Content) = 0, 'not tool output');
  Chk(Pos('read_file(notes.txt)', R[0].Content) = 0, 'not the tool lines');
  Chk(Length(BuildRecentSuggestMessages(M, 0)) = 1, 'history 0 still asks');
  Chk(Pos('(none)', BuildRecentSuggestMessages(M, 0)[0].Content) > 0,
      'history 0: no prompts');

  { caps: a long reply keeps its end; a long prompt its start, on one line }
  SetLength(M, 2);
  M[0] := Msg(mrUser, StringOfChar('p', 500) + #10'second line');
  M[1] := Msg(mrAssistant, 'START ' + StringOfChar('r', 5000) + ' THE END');
  Long := SuggestLastReply(M);
  Chk(Length(Long) <= SuggestReplyCap, 'the reply is capped');
  Chk(Pos('THE END', Long) > 0, 'the reply keeps its end');
  Chk(Pos('START', Long) = 0, 'the reply loses its start');
  P := SuggestRecentPrompts(M, 5);
  Chk((Length(P) = 1) and (Length(P[0]) <= SuggestPromptCap + 3) and
      (Pos(#10, P[0]) = 0), 'a prompt is capped to one line');

  { an earlier ask is never a prompt }
  SetLength(M, 3);
  M[2] := Msg(mrUser, SuggestRequestMark + ' whatever');
  Chk(Length(SuggestRecentPrompts(M, 5)) = 1, 'an earlier ask is not a prompt');
end;

procedure TestEligible;
var
  M: TMessageArray;
begin
  SetLength(M, 0);
  Chk(not SuggestEligible(M), 'nothing: not eligible');
  SetLength(M, 1);
  M[0] := Msg(mrUser, 'hello');
  Chk(not SuggestEligible(M), 'ends in a user message');
  M[0] := Msg(mrAssistant, '   ');
  Chk(not SuggestEligible(M), 'an empty reply');
  M[0] := Msg(mrAssistant, #$E2#$8F#$BA' shell(ls)');
  Chk(not SuggestEligible(M), 'a reply of tool lines only');
  M[0] := Msg(mrAssistant, 'calling');
  SetLength(M[0].ToolCalls, 1);
  Chk(not SuggestEligible(M), 'a reply that calls a tool');
  M[0] := Msg(mrAssistant, 'done');
  Chk(SuggestEligible(M), 'a plain reply');
end;

procedure TestSession;
var
  M, R: TMessageArray;
  i: Integer;
  Same: Boolean;
begin
  M := Chat;
  R := BuildSessionSuggestMessages(M);
  Chk(Length(R) = Length(M) + 1, 'session context: every message and the ask');
  Same := True;
  for i := 0 to High(M) do
    if (R[i].Role <> M[i].Role) or (R[i].Content <> M[i].Content) then Same := False;
  Chk(Same, 'the history goes as it is, so the cache matches');
  Chk(R[High(R)].Role = mrUser, 'the ask is a user message');
  Chk(Pos(SuggestRequestMark, R[High(R)].Content) = 1, 'the ask is marked');
  Chk(Pos('Predict the user''s next message', R[High(R)].Content) > 0,
      'the ask carries the instruction');
  Chk(Pos('destructive or irreversible', SuggestInstruction) > 0,
      'the instruction forbids approving destructive things');
  Chk(Length(M) = 27, 'the input is not changed');
end;

procedure TestClean;
begin
  ChkEq(CleanSuggestion('run the tests'), 'run the tests', 'plain');
  ChkEq(CleanSuggestion('  "run the tests"  '), 'run the tests', 'double quotes');
  ChkEq(CleanSuggestion('''ok, ship it'''), 'ok, ship it', 'single quotes');
  ChkEq(CleanSuggestion(#$E2#$80#$9C'yes please'#$E2#$80#$9D), 'yes please', 'curly quotes');
  ChkEq(CleanSuggestion('User: fix it'), 'fix it', 'a User: label');
  ChkEq(CleanSuggestion('you: "fix it"'), 'fix it', 'a You: label, then quotes');
  ChkEq(CleanSuggestion('"User: fix it"'), 'fix it', 'quotes, then a label');
  ChkEq(CleanSuggestion(#10#10'first line'#10'second line'), 'first line', 'first line only');
  ChkEq(CleanSuggestion('a'#13#10'b'), 'a', 'CRLF');
  ChkEq(CleanSuggestion('...'), '', 'punctuation only');
  ChkEq(CleanSuggestion('"?!"'), '', 'quoted punctuation');
  ChkEq(CleanSuggestion(''), '', 'nothing');
  Chk(Length(CleanSuggestion(StringOfChar('x', 400))) = SuggestResultCap, 'capped at 160');
  ChkEq(CleanSuggestion('"it''s fine"'), 'it''s fine', 'an apostrophe inside stays');
end;

procedure TestAuto;
var
  T: TSuggestTurn;
  N: TDateTime;
  Mode: string;
begin
  N := Now;
  T := Default(TSuggestTurn);
  Chk(ChooseSuggestContext('auto', T, N, 100, 50000, False) = scRecent,
      'auto with no turn seen: recent');
  T.Known := True; T.CacheRead := 0; T.EndedAt := N - 10 / 86400;
  T.PromptKnown := True; T.SystemPrompt := 'the turn''s prompt';
  Chk(ChooseSuggestContext('auto', T, N, 100, 50000, False) = scRecent,
      'auto with no cache reads: recent');
  T.CacheRead := 900;
  Chk(ChooseSuggestContext('auto', T, N, 100, 50000, False) = scSession,
      'auto, cache read 10 s ago, small: session');
  Chk(ChooseSuggestContext('auto', T, N, 100, 50000, True) = scRecent,
      'auto on the relay: recent');
  Chk(ChooseSuggestContext('auto', T, N, 50000, 50000, False) = scRecent,
      'auto at max_session_tokens: recent');
  T.EndedAt := N - 301 / 86400;
  Chk(ChooseSuggestContext('auto', T, N, 100, 50000, False) = scRecent,
      'auto, the turn ended over 5 minutes ago: recent');
  T.EndedAt := N - 299 / 86400;
  Chk(ChooseSuggestContext('auto', T, N, 100, 50000, False) = scSession,
      'auto, just under 5 minutes: session');
  (* Codex review on #826: without the turn's own system prompt the
     request cannot match its cache, so auto does not pick session. *)
  T.PromptKnown := False;
  Chk(ChooseSuggestContext('auto', T, N, 100, 50000, False) = scRecent,
      'auto without the turn''s own prompt: recent');
  T.PromptKnown := True;
  T := Default(TSuggestTurn);
  Chk(ChooseSuggestContext('session', T, N, 900000, 50000, False) = scSession,
      'session asked for: session');
  Chk(ChooseSuggestContext('session', T, N, 100, 50000, True) = scRecent,
      'session asked for on the relay: recent');
  T.Known := True; T.CacheRead := 5; T.EndedAt := N;
  Chk(ChooseSuggestContext('recent', T, N, 100, 50000, False) = scRecent,
      'recent asked for: recent');

  SuggestNoteTurnPrompt('prompt-test', 'exact prompt of the turn');
  SuggestNoteTurnEnded('prompt-test', 7);
  T := SuggestTurnInfo('prompt-test');
  Chk(T.PromptKnown and (T.SystemPrompt = 'exact prompt of the turn') and (T.CacheRead = 7),
      'the turn''s prompt is kept with its cache reads');

  Chk(ParseSuggestContextMode('', Mode) and (Mode = 'auto'), 'empty is auto');
  Chk(ParseSuggestContextMode(' Session ', Mode) and (Mode = 'session'), 'any case');
  Chk(not ParseSuggestContextMode('all', Mode), 'unknown is refused');
  ChkEq(SuggestContextName(scRecent), 'recent', 'name recent');
  ChkEq(SuggestContextName(scSession), 'session', 'name session');
end;

procedure TestRecord;
var
  G: Int64;
  T: TSuggestTurn;
  Root, By, One: TJsonObject;
begin
  SuggestResetState;
  Chk(not SuggestTurnInfo('s1').Known, 'no turn seen yet');
  SuggestNoteTurnEnded('s1', 42);
  T := SuggestTurnInfo('s1');
  Chk(T.Known and (T.CacheRead = 42) and (Now - T.EndedAt < 1 / 86400 * 5),
      'the turn is recorded with its cache reads');
  G := SuggestGeneration('s1');
  SuggestNoteTurnStarting('s1');
  Chk(SuggestGeneration('s1') = G + 1, 'a new turn supersedes');
  Chk(SuggestGeneration('s2') = 0, 'other sessions are untouched');

  SuggestCountRequested(scSession);
  SuggestCountMade('s1', scSession);
  Chk(SuggestFeedback('s1', True), 'feedback for a made guess counts');
  Chk(not SuggestFeedback('s1', True), 'a second feedback does not');
  Chk(not SuggestFeedback('s2', True), 'nor one for a session with no guess');
  SuggestCountRequested(scRecent);
  SuggestCountMade('s1', scRecent);
  SuggestNoteTurnStarting('s1');     { sent something else: ignored }
  SuggestCountRequested(scRecent);   { and one that gave nothing }

  Root := TJsonObject.Parse(SuggestStatsJSON);
  try
    Chk(Root.GetInt('requested', -1) = 3, 'requested 3');
    Chk(Root.GetInt('made', -1) = 2, 'made 2');
    Chk(Root.GetInt('accepted', -1) = 1, 'accepted 1');
    Chk(Root.GetInt('ignored', -1) = 1, 'ignored 1 (a turn started instead)');
    By := Root.ChildObject('by_context');
    try
      One := By.ChildObject('session');
      Chk((One <> nil) and (One.GetInt('accepted', -1) = 1), 'session accepted 1');
      One.Free;
      One := By.ChildObject('recent');
      Chk((One <> nil) and (One.GetInt('requested', -1) = 2) and
          (One.GetInt('made', -1) = 1) and (One.GetInt('ignored', -1) = 1),
          'recent: requested 2, made 1, ignored 1');
      One.Free;
    finally
      By.Free;
    end;
  finally
    Root.Free;
  end;
  SuggestStatsReset;
  Root := TJsonObject.Parse(SuggestStatsJSON);
  try
    Chk(Root.GetInt('requested', -1) = 0, 'reset clears the counts');
  finally
    Root.Free;
  end;
end;

begin
  TestRecent;
  TestEligible;
  TestSession;
  TestClean;
  TestAuto;
  TestRecord;
  if Fails > 0 then
  begin
    WriteLn(Fails, ' check(s) failed');
    Halt(1);
  end;
  WriteLn('suggest_tests: all checks passed');
end.
