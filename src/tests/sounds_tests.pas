program sounds_tests;
(*
  Pins PasClaw.Sounds: every kind renders a valid WAV of the right length,
  the same input gives the same bytes, the kinds sound different from one
  another, the chatter is capped, and what a reply is classified as -- the
  signals first, then the word scanner, over a table of realistic replies.

  The routes are sounds_e2e.py's; the web UI's switch is
  webui_sounds_e2e.js's.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes, PasClaw.Sounds;

var
  Failures: Integer = 0;

procedure Expect(Cond: Boolean; const Msg: string);
begin
  if not Cond then
  begin
    WriteLn('FAIL: ' + Msg);
    Inc(Failures);
  end;
end;

const
  CALL = #$E2#$8F#$BA;
  RES  = #$E2#$8E#$BF;
  ERR  = #$E2#$9C#$97;

function Render(K: TSoundKind; const Text: string; St: TSoundStyle): TBytes;
var
  M: TMemoryStream;
begin
  M := TMemoryStream.Create;
  try
    RenderSound(K, Text, St, M);
    SetLength(Result, M.Size);
    if M.Size > 0 then Move(M.Memory^, Result[0], M.Size);
  finally
    M.Free;
  end;
end;

function U32(const B: TBytes; At: Integer): Cardinal;
begin
  Result := Cardinal(B[At]) or (Cardinal(B[At+1]) shl 8) or (Cardinal(B[At+2]) shl 16) or (Cardinal(B[At+3]) shl 24);
end;

function U16(const B: TBytes; At: Integer): Integer;
begin
  Result := B[At] or (B[At+1] shl 8);
end;

function Tag(const B: TBytes; At: Integer): string;
begin
  Result := Chr(B[At]) + Chr(B[At+1]) + Chr(B[At+2]) + Chr(B[At+3]);
end;

function Ms(const B: TBytes): Integer;
begin
  Result := (Length(B) - 44) div (SoundRate div 1000);
end;

function Same(const A, B: TBytes): Boolean;
begin
  Result := (Length(A) = Length(B)) and ((Length(A) = 0) or CompareMem(@A[0], @B[0], Length(A)));
end;

{ how many times the wave crosses the middle, per second: a rough pitch }
function Crossings(const B: TBytes): Integer;
var
  I, N: Integer;
  Above, WasAbove: Boolean;
begin
  N := 0;
  WasAbove := B[44] > 128;
  for I := 45 to High(B) do
  begin
    if B[I] = 128 then Continue;
    Above := B[I] > 128;
    if Above <> WasAbove then Inc(N);
    WasAbove := Above;
  end;
  Result := Int64(N) * 1000 div (Ms(B) + 1);
end;

function Peak(const B: TBytes): Integer;
var
  I: Integer;
begin
  Result := 0;
  for I := 44 to High(B) do
    if Abs(Integer(B[I]) - 128) > Result then Result := Abs(Integer(B[I]) - 128);
end;

procedure TestRender;
var
  K, K2: TSoundKind;
  St: TSoundStyle;
  A, B, C: TBytes;
  Long_: string;
  I: Integer;
  Crs: array[TSoundKind] of Integer;
  Lens: array[TSoundKind] of Integer;
begin
  for K := Low(TSoundKind) to High(TSoundKind) do
  begin
    A := Render(K, '', ssTones);
    Expect(Length(A) > 44, SoundKindName(K) + ': has samples');
    Expect(Tag(A, 0) = 'RIFF', SoundKindName(K) + ': RIFF');
    Expect(U32(A, 4) = Cardinal(Length(A) - 8), SoundKindName(K) + ': RIFF size');
    Expect(Tag(A, 8) = 'WAVE', SoundKindName(K) + ': WAVE');
    Expect(Tag(A, 12) = 'fmt ', SoundKindName(K) + ': fmt');
    Expect(U16(A, 20) = 1, SoundKindName(K) + ': PCM');
    Expect(U16(A, 22) = 1, SoundKindName(K) + ': mono');
    Expect(U32(A, 24) = SoundRate, SoundKindName(K) + ': rate');
    Expect(U16(A, 34) = 8, SoundKindName(K) + ': 8-bit');
    Expect(Tag(A, 36) = 'data', SoundKindName(K) + ': data');
    Expect(U32(A, 40) = Cardinal(Length(A) - 44), SoundKindName(K) + ': data size');
    Expect((Ms(A) >= 150) and (Ms(A) <= 600), SoundKindName(K) + ': 150..600 ms, is ' + IntToStr(Ms(A)));
    Expect(Peak(A) >= 15, SoundKindName(K) + ': loud enough');
    B := Render(K, '', ssTones);
    Expect(Same(A, B), SoundKindName(K) + ': the same bytes twice');
    { droid with no text is the earcon alone }
    Expect(Same(A, Render(K, '', ssDroid)), SoundKindName(K) + ': droid with no text is the tones');
    { droid with text: the earcon, then chatter, under the cap }
    C := Render(K, 'Yes, it is done and all the tests passed.', ssDroid);
    Expect(Length(C) > Length(A) + SoundRate div 10, SoundKindName(K) + ': droid adds chatter');
    Expect(Ms(C) <= Ms(A) + 110 + SoundChatterMs + 60, SoundKindName(K) + ': droid under the cap, is ' + IntToStr(Ms(C)));
    Expect(CompareMem(@A[44], @C[44], Length(A) - 44), SoundKindName(K) + ': droid starts with the earcon');
    Expect(Same(C, Render(K, 'Yes, it is done and all the tests passed.', ssDroid)), SoundKindName(K) + ': droid the same twice');
    Crs[K] := Crossings(A);
    Lens[K] := Length(A);
  end;
  { every two kinds differ, in bytes and in length or pitch }
  for K := Low(TSoundKind) to High(TSoundKind) do
    for K2 := Succ(K) to High(TSoundKind) do
      if K2 > K then
        Expect((Lens[K] <> Lens[K2]) or (Abs(Crs[K] - Crs[K2]) > 100),
          SoundKindName(K) + ' and ' + SoundKindName(K2) + ' are told apart');
  { error is the lowest, question has the widest swing }
  for K := Low(TSoundKind) to High(TSoundKind) do
    if K <> skError then Expect(Crs[skError] < Crs[K], 'error is lower than ' + SoundKindName(K));
  Expect(Peak(Render(skBackground, '', ssTones)) < Peak(Render(skDone, '', ssTones)), 'background is softer than done');
  { a long text: the chatter stops at the cap }
  Long_ := '';
  for I := 1 to 200 do Long_ := Long_ + 'word ';
  A := Render(skDone, Long_, ssDroid);
  B := Render(skDone, '', ssTones);
  Expect(Ms(A) <= Ms(B) + 110 + SoundChatterMs + 60, 'a long text is capped: ' + IntToStr(Ms(A)));
  Expect(Ms(A) >= Ms(B) + 110 + SoundChatterMs div 2, 'a long text fills the cap: ' + IntToStr(Ms(A)));
  { different texts, different chatter }
  Expect(not Same(Render(skDone, 'Hello there', ssDroid), Render(skDone, 'Goodbye now', ssDroid)), 'the chatter follows the text');
  { non-ASCII is quiet, not an error }
  A := Render(skYes, 'caf' + #$C3#$A9 + ' ' + CALL, ssDroid);
  Expect(Length(A) > 44, 'non-ASCII text renders');
  for St := Low(TSoundStyle) to High(TSoundStyle) do
    Expect(SoundStyleName(St) <> '', 'a style has a name');
end;

procedure TestNames;
var
  K, Got: TSoundKind;
  S: TSoundStyle;
begin
  for K := Low(TSoundKind) to High(TSoundKind) do
  begin
    Expect(SoundKindOf(SoundKindName(K), Got) and (Got = K), 'kind name round trip: ' + SoundKindName(K));
    Expect(SoundKindOf(UpperCase(SoundKindName(K)), Got) and (Got = K), 'kind name, any case: ' + SoundKindName(K));
  end;
  Expect(not SoundKindOf('beep', Got), 'an unknown kind');
  Expect(not SoundKindOf('', Got), 'no kind');
  Expect(SoundStyleOf('droid', S) and (S = ssDroid), 'style droid');
  Expect(SoundStyleName(ssDroid) = 'droid', 'the chatter style is named droid');
  Expect(SoundStyleName(ssTones) = 'tones', 'the tone style is named tones');
  { droid was called r2: still read, any case, never the name given back }
  Expect(SoundStyleOf('r2', S) and (S = ssDroid), 'the older name r2 is droid');
  Expect(SoundStyleOf(' R2 ', S) and (S = ssDroid), 'the older name, any case, with spaces');
  Expect(SoundStyleCanonical('r2') = 'droid', 'a stored r2 is written droid');
  Expect(SoundStyleCanonical('Droid') = 'droid', 'a stored droid stays droid');
  Expect(SoundStyleCanonical('tones') = 'tones', 'a stored tones stays tones');
  Expect(SoundStyleCanonical('loud') = 'tones', 'an unknown stored style is tones');
  Expect(SoundStyleCanonical('') = 'tones', 'no stored style is tones');
  Expect(Same(Render(skYes, 'Yes, done.', S), Render(skYes, 'Yes, done.', ssDroid)), 'r2 renders what droid does');
  Expect(SoundStyleOf('tones', S) and (S = ssTones), 'style tones');
  Expect(not SoundStyleOf('loud', S), 'an unknown style');
end;

type
  TCase = record
    Text: string;
    Want: TSoundKind;
  end;

const
  Cases: array[0..37] of TCase = (
    (Text: 'Yes, it''s done.'; Want: skYes),
    (Text: 'Yep '#$E2#$80#$94' pushed to the branch.'; Want: skYes),
    (Text: 'Sure, here''s the function:'#10'```pascal'#10'raise Exception.Create(''error'');'#10'```'; Want: skYes),
    (Text: 'Okay, I''ve renamed the file.'; Want: skYes),
    (Text: 'No, that file doesn''t exist.'; Want: skNo),
    (Text: 'Nope.'; Want: skNo),
    (Text: 'That''s not possible with the current API.'; Want: skNo),
    (Text: 'I don'#$E2#$80#$99't have access to that repository.'; Want: skNo),
    (Text: 'The request was denied by the sandbox.'; Want: skNo),
    (Text: 'No errors found; all 42 tests passed.'; Want: skDone),
    (Text: 'No problem '#$E2#$80#$94' I''ve updated the README.'; Want: skDone),
    (Text: 'Done. The build is green.'; Want: skDone),
    (Text: 'All set: the config is saved.'; Want: skDone),
    (Text: 'The tests ran: 12 passed, 0 failed.'; Want: skDone),
    (Text: 'It completed without any errors.'; Want: skDone),
    (Text: 'Fixed. The null check was missing in Save.'; Want: skDone),
    (Text: 'The deployment succeeded.'; Want: skDone),
    (Text: 'I know the answer: it''s 42.'; Want: skDone),
    (Text: 'Here is a summary of the changes, which do not touch the tests.'#10#10'- Parser: faster'#10'- Lexer: cleaner'; Want: skDone),
    (Text: '## Summary'#10#10'I updated **three** files and ran the suite; everything is green.'; Want: skDone),
    (Text: ''; Want: skDone),
    (Text: 'The build failed with 3 errors in Parser.pas.'; Want: skError),
    (Text: 'I couldn''t reach the server, so nothing was changed.'; Want: skError),
    (Text: 'Error: permission denied when writing /etc/hosts.'; Want: skError),
    (Text: 'The app crashed on start-up.'; Want: skError),
    (Text: 'Unable to connect.'; Want: skError),
    (Text: 'I can''t find a file called notes.md. Did you mean NOTES.txt?'; Want: skError),
    (Text: 'Should I also update the changelog?'; Want: skQuestion),
    (Text: 'I made the change. Do you want me to push it?'; Want: skQuestion),
    (Text: 'Which one: the **first** or the second?'; Want: skQuestion),
    (Text: 'Warning: this will delete the old backups.'; Want: skWarning),
    (Text: 'Careful: the migration cannot be undone.'; Want: skWarning),
    (Text: 'I updated the script. Note that it now needs Python 3.10.'; Want: skWarning),
    (Text: 'The tests pass, however the linter reports 2 warnings.'; Want: skWarning),
    { tool lines: only the text after the last one is read }
    (Text: 'Let me check for errors.'#10#10 + CALL + ' fs_read(x)'#10'  ' + RES + ' 3 lines'#10'All good.'; Want: skYes),
    (Text: CALL + ' fs_read(a.txt)'#10'  ' + RES + ' 3 lines'#10'The file says hello.'; Want: skDone),
    { a tool that failed during the turn: a warning, whatever the words }
    (Text: CALL + ' shell_exec(make)'#10'  ' + RES + ' ' + ERR + ' exit 2'#10 + CALL + ' shell_exec(make)'#10'  ' + RES + ' ok'#10'Fixed it, the build passes now.'; Want: skWarning),
    (Text: CALL + ' fs_read(a)'#10'  ' + RES + ' ok'#10'Is this the file you meant?'; Want: skQuestion)
  );

procedure TestClassify;
var
  I: Integer;
  Got: TSoundKind;
  Sg: TSoundSignals;
  Tf: Boolean;
begin
  for I := 0 to High(Cases) do
  begin
    Got := ClassifyReply(Cases[I].Text);
    Expect(Got = Cases[I].Want, 'classify #' + IntToStr(I) + ' "' + Cases[I].Text + '": got ' +
      SoundKindName(Got) + ', want ' + SoundKindName(Cases[I].Want));
  end;
  { the signals outrank the words, in order }
  Sg := Default(TSoundSignals);
  Sg.Failed := True; Sg.Asking := True;
  Expect(ClassifyReply('Yes, done.', Sg) = skError, 'a failed turn is an error');
  Sg := Default(TSoundSignals);
  Sg.Asking := True; Sg.ToolFailed := True;
  Expect(ClassifyReply('Done.', Sg) = skQuestion, 'waiting on you is a question');
  Sg := Default(TSoundSignals);
  Sg.Background := True;
  Expect(ClassifyReply('The build failed.', Sg) = skBackground, 'a background job finishing');
  Sg := Default(TSoundSignals);
  Sg.ToolFailed := True;
  Expect(ClassifyReply('All done.', Sg) = skWarning, 'a tool failed: a warning');
  { the final answer }
  Expect(SoundFinalAnswer('a'#10 + CALL + ' x()'#10'  ' + RES + ' ok'#10'b'#10'c', Tf) = 'b'#10'c', 'the final answer');
  Expect(not Tf, 'no tool failed');
  SoundFinalAnswer(CALL + ' x()'#10'  ' + RES + ' ' + ERR + ' boom', Tf);
  Expect(Tf, 'a failed tool is seen');
  Expect(SoundFinalAnswer('just words', Tf) = 'just words', 'no tool lines: all of it');
  { what the chatter says }
  Expect(SoundSayText('## Done'#10#10'The **build** passed.'#10'```'#10'make x'#10'```', 0) = 'Done. The build passed.',
    'say text: ' + SoundSayText('## Done'#10#10'The **build** passed.'#10'```'#10'make x'#10'```', 0));
  Expect(Length(SoundSayText('aaaa bbbb cccc dddd', 9)) <= 9, 'say text is capped');
end;

begin
  TestRender;
  TestNames;
  TestClassify;
  if Failures = 0 then
    WriteLn('sounds tests: OK')
  else
  begin
    WriteLn(Format('sounds tests: %d failure(s)', [Failures]));
    Halt(1);
  end;
end.
