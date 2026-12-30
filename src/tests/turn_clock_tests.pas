program turn_clock_tests;
(*
  The per-turn clock: a model with no stated time falls back to its
  training cutoff, which silently corrupts date arithmetic, "is this still
  current" judgements, relative-time reasoning and anything schedule
  shaped. PasClaw stated the date nowhere -- it leaked in only as a memory
  file heading, and only when that day's file happened to exist.

  What this pins is mostly WHERE the clock goes, because that is the part
  with a cost attached:

    - The system block carries the cache_control breakpoint, so a clock
      there would invalidate the provider prefix cache on every single
      call. The progress ledger's own header states the constraint as
      "NO counters, no timestamps". The clock therefore rides in the
      messages array, which sits after both the system and last-tool
      breakpoints.

    - It extends the LATEST user message rather than adding one, found by
      searching BACKWARD so a history ending in tool results still carries
      the clock. Adding a message instead would go wrong twice over: a
      trailing mrSystem message is hoisted into the system prompt by the
      Anthropic provider (it scans Messages for the first mrSystem when
      Options.SystemPrompt is empty), landing back in the cached prefix,
      and a fresh mrUser message appended after tool results would sit
      between a tool_use and its tool_result.

    - The caller's history text is never mutated, or every persisted
      transcript would show a stamp per turn. The clock a user message was
      first sent with is kept beside its text (TMessage.Clock), and that
      message goes out with it on every later request: the history a
      provider sees is append-only across turns.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  SysUtils,
  PasClaw.Utils,
  PasClaw.Providers.Types,
  PasClaw.Tools.ToolLoop;

const
  STAMP = 'Fri 2026-08-14 03:38:39 UTC+00:00 (2026-08-14T03:38:39Z)';

var
  Failures: Integer = 0;

procedure Check(const Name: string; Cond: Boolean);
begin
  if Cond then
    WriteLn('  ok    ', Name)
  else
  begin
    WriteLn('  FAIL  ', Name);
    Inc(Failures);
  end;
end;

procedure TestStampShape;
var
  S: string;
begin
  WriteLn('the stamp says what a model needs');
  S := NowStampWithZone;
  WriteLn('        ', S);
  { A bare local time is ambiguous and a bare UTC time makes the model do
    arithmetic to answer "what time is it here" -- so both, plus the
    offset that relates them. }
  Check('carries a UTC offset', Pos('UTC+', S) + Pos('UTC-', S) > 0);
  Check('carries the UTC equivalent', Pos('Z)', S) > 0);
  { "next Monday" is a question models actually get asked. }
  Check('names the weekday',
    (Pos('Mon', S) + Pos('Tue', S) + Pos('Wed', S) + Pos('Thu', S) +
     Pos('Fri', S) + Pos('Sat', S) + Pos('Sun', S)) > 0);
  Check('is a four-digit year', Pos('20', S) > 0);
end;

procedure TestInjectedIntoTheStream;
var
  Hist, Out_: TMessageArray;
begin
  WriteLn('the clock reaches the model');
  SetLength(Hist, 1);
  Hist[0].Role := mrUser;
  Hist[0].Content := 'what day is it?';

  Out_ := HistWithTurnClock(Hist, STAMP);
  Check('a stamp is appended', Pos('[current date/time:', Out_[0].Content) > 0);
  Check('the original text survives',
    Pos('what day is it?', Out_[0].Content) > 0);

  { The transcript is what gets persisted; it must not grow a stamp. }
  Check('the caller history is NOT mutated',
    Pos('[current date/time:', Hist[0].Content) = 0);
  Check('message count is unchanged', Length(Out_) = Length(Hist));
end;

procedure TestStaysOutOfTheCachedPrefix;
var
  Hist, Out_: TMessageArray;
begin
  WriteLn('the clock stays out of the cached prefix');

  { A trailing tool result must NOT be extended: the stamp would land
    between a tool_use and its tool_result. }
  SetLength(Hist, 2);
  Hist[0].Role := mrAssistant; Hist[0].Content := 'calling a tool';
  Hist[1].Role := mrTool;      Hist[1].Content := 'tool output';
  Out_ := HistWithTurnClock(Hist, STAMP);
  Check('a trailing tool result is left alone',
    Pos('[current date/time:', Out_[1].Content) = 0);

  { No mrSystem message is ever created -- the Anthropic provider would
    hoist it into the system prompt, i.e. into the cached prefix. }
  SetLength(Hist, 1);
  Hist[0].Role := mrSystem; Hist[0].Content := 'you are a helper';
  Out_ := HistWithTurnClock(Hist, STAMP);
  Check('a system message is never stamped',
    Pos('[current date/time:', Out_[0].Content) = 0);
  Check('no message is added to a system-only history',
    Length(Out_) = 1);
end;

{ The case the first version got wrong. Once a turn dispatches a tool the
  history ends in mrTool results, and a last-message-only test stamped
  nothing from iteration 2 onward. Since the stamp is never persisted, the
  requests that actually produce the FINAL answer -- most turns -- went out
  with no clock at all (Codex P1, PR #543). }
procedure TestSurvivesToolIterations;
var
  Hist, Out_: TMessageArray;
begin
  WriteLn('the clock survives a tool loop');
  SetLength(Hist, 4);
  Hist[0].Role := mrUser;      Hist[0].Content := 'what changed today?';
  Hist[1].Role := mrAssistant; Hist[1].Content := 'let me look';
  Hist[2].Role := mrTool;      Hist[2].Content := 'tool output A';
  Hist[3].Role := mrTool;      Hist[3].Content := 'tool output B';

  Out_ := HistWithTurnClock(Hist, STAMP);
  Check('the user turn is still stamped mid-tool-loop',
    Pos('[current date/time:', Out_[0].Content) > 0);
  Check('the original request survives',
    Pos('what changed today?', Out_[0].Content) > 0);
  { pairing must not be disturbed }
  Check('trailing tool results are untouched',
    (Pos('[current date/time:', Out_[2].Content) = 0) and
    (Pos('[current date/time:', Out_[3].Content) = 0));
  Check('the assistant turn is untouched',
    Pos('[current date/time:', Out_[1].Content) = 0);
  Check('no message is added', Length(Out_) = 4);
  Check('the caller history is still clean',
    Pos('[current date/time:', Hist[0].Content) = 0);
end;

{ Only the LATEST user message is given the current clock -- an older one
  would date the wrong turn. An older message that recorded its own clock
  when it was sent keeps that one (TestAppendOnlyAcrossTurns). }
procedure TestOnlyTheLatestUserTurn;
var
  Hist, Out_: TMessageArray;
begin
  WriteLn('multi-turn history');
  SetLength(Hist, 3);
  Hist[0].Role := mrUser;      Hist[0].Content := 'first question';
  Hist[1].Role := mrAssistant; Hist[1].Content := 'first answer';
  Hist[2].Role := mrUser;      Hist[2].Content := 'second question';

  Out_ := HistWithTurnClock(Hist, STAMP);
  Check('the newest user turn is stamped',
    Pos('[current date/time:', Out_[2].Content) > 0);
  Check('the older user turn is not',
    Pos('[current date/time:', Out_[0].Content) = 0);
end;

procedure TestDegenerateInputs;
var
  Hist, Out_: TMessageArray;
begin
  WriteLn('degenerate histories');
  SetLength(Hist, 0);
  Out_ := HistWithTurnClock(Hist, STAMP);
  Check('an empty history stays empty', Length(Out_) = 0);

  SetLength(Hist, 1);
  Hist[0].Role := mrUser;
  Hist[0].Content := '';
  Out_ := HistWithTurnClock(Hist, STAMP);
  Check('an empty user turn is not stamped',
    Pos('[current date/time:', Out_[0].Content) = 0);
end;

{ Append-only across turns. The stamp used to live only on the outbound
  copy of the LATEST user message, so on the next turn it moved to the new
  message and message 0 went out without it: every request differed from
  the one before at its first message, and no provider's prefix cache
  matched across turns. Now each user message records the clock it was
  first sent with (TMessage.Clock) and goes out with that one every time. }
procedure TestAppendOnlyAcrossTurns;
const
  STAMP2 = 'Sat 2026-08-15 09:00:00 UTC+00:00 (2026-08-15T09:00:00Z)';
var
  Hist, Out1, Out2: TMessageArray;
  First: string;
begin
  WriteLn('a sent message never changes');
  SetLength(Hist, 1);
  Hist[0].Role := mrUser; Hist[0].Content := 'first question';
  StampTurnClock(Hist, STAMP);
  Check('the latest user message records the turn clock', Hist[0].Clock = STAMP);
  Check('its text is untouched', Hist[0].Content = 'first question');
  Out1 := HistWithTurnClock(Hist, STAMP);
  First := Out1[0].Content;

  { the same turn's next iteration: nothing moves }
  StampTurnClock(Hist, STAMP2);
  Check('a recorded clock is never replaced', Hist[0].Clock = STAMP);

  { the next turn }
  SetLength(Hist, 3);
  Hist[1].Role := mrAssistant; Hist[1].Content := 'first answer';
  Hist[2].Role := mrUser;      Hist[2].Content := 'second question';
  StampTurnClock(Hist, STAMP2);
  Out2 := HistWithTurnClock(Hist, STAMP2);
  Check('turn 2 sends message 0 byte for byte as turn 1 did',
    Out2[0].Content = First);
  Check('the new message carries the new clock',
    Pos(STAMP2, Out2[2].Content) > 0);
  Check('the old message keeps its own clock, not the new one',
    (Pos(STAMP, Out2[0].Content) > 0) and (Pos(STAMP2, Out2[0].Content) = 0));
  Check('StripTurnClock still recovers the text',
    StripTurnClock(Out2[0].Content) = 'first question');
end;

begin
  WriteLn('per-turn clock');
  TestStampShape;
  TestInjectedIntoTheStream;
  TestStaysOutOfTheCachedPrefix;
  TestSurvivesToolIterations;
  TestOnlyTheLatestUserTurn;
  TestDegenerateInputs;
  TestAppendOnlyAcrossTurns;
  WriteLn;
  if Failures = 0 then
    WriteLn('all turn clock tests passed')
  else
  begin
    WriteLn(Failures, ' turn clock test(s) FAILED');
    Halt(1);
  end;
end.
