(*
  client_voice_tests -- what the FMX clients' voice controls rest on
  (PasClaw.Client.Voice): the voice conversation's ear (speech starts,
  a pause ends it, a click is not speech, the room's noise is followed),
  the WAV a recording is sent as and read back from, the file source a
  conversation is tested with, what a reply said last, the text read
  aloud on this device, the question cards in a chat stream, and when a
  reply sound that has arrived may still play, and how the composer
  bar's voice buttons and model box fit beside the others.

  The Windows microphone (waveIn) cannot run here; the file source that
  stands in for it can.
*)
program client_voice_tests;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes,
  PasClaw.Utils, PasClaw.Client.Voice;

var
  Failures: Integer = 0;

procedure Fail(const Msg: string);
begin
  Inc(Failures);
  WriteLn('  FAIL: ', Msg);
end;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail(Msg);
end;

procedure Same(const Got, Want, What: string);
begin
  if Got <> Want then
    Fail(What + ': got "' + Got + '", want "' + Want + '"');
end;

{ Ms of a tone (Amp of full scale) or of silence (Amp = 0), at Rate }
function Tone(Ms: Integer; Amp: Double; Rate: Integer): TVoiceSamples;
var
  I, N: Integer;
begin
  N := Rate * Ms div 1000;
  SetLength(Result, N);
  for I := 0 to N - 1 do
    Result[I] := SmallInt(Round(Amp * 32767 * Sin(2 * Pi * 440 * I / Rate)));
end;

function Join(const A, B: TVoiceSamples): TVoiceSamples;
begin
  SetLength(Result, Length(A) + Length(B));
  if Length(A) > 0 then Move(A[0], Result[0], Length(A) * 2);
  if Length(B) > 0 then Move(B[0], Result[Length(A)], Length(B) * 2);
end;

{ feed S in blocks of Step samples; the events seen, in order, as letters }
function Run(L: TVoiceListener; const S: TVoiceSamples; Step: Integer): string;
var
  I, N: Integer;
  Part: TVoiceSamples;
  E: TVoiceEvent;
begin
  Result := '';
  I := 0;
  while I < Length(S) do
  begin
    N := Step;
    if N > Length(S) - I then N := Length(S) - I;
    Part := Copy(S, I, N);
    E := L.Feed(Part, N);
    case E of
      veStarted: Result := Result + 'S';
      veEnded: Result := Result + 'E';
      veTooShort: Result := Result + 'x';
    end;
    Inc(I, N);
  end;
end;

procedure TestEar;
var
  L: TVoiceListener;
  S, Heard: TVoiceSamples;
  Ev: string;
begin
  L := TVoiceListener.Create(16000);
  try
    { silence, a second of speech, a long pause: started, then ended }
    S := Join(Join(Tone(500, 0, 16000), Tone(1000, 0.3, 16000)), Tone(1200, 0, 16000));
    Ev := Run(L, S, 1600);
    Same(Ev, 'SE', 'speech then a pause');
    Heard := L.TakeHeard;
    { what was said, plus the moment before it and the pause that ended it }
    Check(Length(Heard) >= 16000 * 19 div 10, 'the utterance is ' + IntToStr(Length(Heard)) + ' samples, too short');
    Check(Length(Heard) <= 16000 * 25 div 10, 'the utterance is ' + IntToStr(Length(Heard)) + ' samples, too long');
    Check(Length(L.TakeHeard) = 0, 'TakeHeard hands it over once');
    Check(not L.Speaking, 'not speaking after the end');

    { a pause shorter than the end: still one utterance }
    L.Reset;
    S := Join(Join(Join(Tone(600, 0.3, 16000), Tone(500, 0, 16000)), Tone(600, 0.3, 16000)), Tone(1000, 0, 16000));
    Same(Run(L, S, 1600), 'SE', 'a short pause does not end it');

    { a click (100 ms) is not speech }
    L.Reset;
    S := Join(Join(Tone(300, 0, 16000), Tone(100, 0.4, 16000)), Tone(1200, 0, 16000));
    Same(Run(L, S, 1600), 'Sx', 'a click');

    { odd-sized pieces judge the same as whole blocks }
    L.Reset;
    S := Join(Join(Tone(500, 0, 16000), Tone(1000, 0.3, 16000)), Tone(1200, 0, 16000));
    Same(Run(L, S, 777), 'SE', 'odd pieces');

    { many blocks at once: the end is still found }
    L.Reset;
    Same(Run(L, S, Length(S)), 'E', 'all at once');

    { a steady hum the floor follows does not count as speech }
    L.Reset;
    S := Tone(5000, 0.003, 16000);
    Same(Run(L, S, 1600), '', 'a quiet hum');
    Check(L.Floor > 0.001, 'the floor follows the room');

    { a minute at most }
    L.Reset;
    S := Tone(61000, 0.3, 16000);
    { ended at the minute; the talk going on is a new message }
    Same(Run(L, S, 1600), 'SES', 'a minute of talk ends itself');
  finally
    L.Free;
  end;
end;

procedure TestWav;
var
  S, Back: TVoiceSamples;
  B: TBytes;
  Rate, I: Integer;
  Err: string;
  Ok: Boolean;
begin
  S := Tone(250, 0.5, 16000);
  B := VoiceWav(S, Length(S), 16000);
  Check(Length(B) = 44 + Length(S) * 2, 'WAV size');
  Check((B[0] = Ord('R')) and (B[8] = Ord('W')) and (B[36] = Ord('d')), 'WAV tags');
  Ok := VoiceReadWav(B, Back, Rate, Err);
  Check(Ok, 'read back: ' + Err);
  Check(Rate = 16000, 'rate read back');
  Check(Length(Back) = Length(S), 'length read back');
  for I := 0 to High(S) do
    if Back[I] <> S[I] then
    begin
      Fail('sample ' + IntToStr(I) + ' differs');
      Break;
    end;
  SetLength(B, 10);
  Check(not VoiceReadWav(B, Back, Rate, Err) and (Err <> ''), 'not a WAV is refused');
end;

procedure TestFileMic;
var
  M: TVoiceMic;
  L: TVoiceListener;
  S: TVoiceSamples;
  Path, Err, Ev: string;
  B: TBytes;
  F: TFileStream;
  T, N: Integer;
begin
  { a WAV of speech then quiet, played as the microphone }
  S := Join(Join(Tone(300, 0, 16000), Tone(800, 0.3, 16000)), Tone(300, 0, 16000));
  B := VoiceWav(S, Length(S), 16000);
  Path := GetTempDir + 'client_voice_tests.wav';
  F := TFileStream.Create(Path, fmCreate);
  try
    F.WriteBuffer(B[0], Length(B));
  finally
    F.Free;
  end;
  M := TVoiceMic.Create;
  L := TVoiceListener.Create(16000);
  try
    Check(M.StartFile(Path, 1500, Err), 'file source: ' + Err);
    Check(M.Rate = 16000, 'file source rate');
    Ev := '';
    T := 0;
    { 3.5 seconds, a tenth at a time: the play (1.4 s), the gap after it
      (1.5 s), and the start of the next play }
    while T < 3500 do
    begin
      Inc(T, 100);
      N := M.ReadAt(T, S);
      Check(N = 1600, 'a tenth of a second is 1600 samples, got ' + IntToStr(N));
      case L.Feed(S, N) of
        veStarted: Ev := Ev + 'S';
        veEnded: Ev := Ev + 'E';
        veTooShort: Ev := Ev + 'x';
      end;
    end;
    Same(Ev, 'SES', 'the file plays, ends, and plays again');
    Check(M.ReadAt(T, S) = 0, 'nothing new at the same moment');
    M.Stop;
    Check(not M.Active, 'stopped');
    Check(not M.StartFile(Path + '.missing', 0, Err) and (Err <> ''), 'a missing file is refused');
  finally
    L.Free;
    M.Free;
    DeleteFile(Path);
  end;
end;

const
  CALL = #$E2#$8F#$BA;
  RES = #$E2#$8E#$BF;
  ERR_ = #$E2#$9C#$97;

procedure TestLastSaid;
begin
  Same(VoiceLastSaid('Just an answer.'), 'Just an answer.', 'no tools');
  Same(VoiceLastSaid('Let me look.' + #10 + CALL + ' read_file(path=a)' + #10 +
    '  ' + RES + ' 12 lines' + #10 + #10 + 'It has 12 lines.'), 'It has 12 lines.',
    'after the last result');
  Same(VoiceLastSaid('Trying.' + #13#10 + ERR_ + ' shell failed' + #13#10 + 'It failed: no disk.'),
    'It failed: no disk.', 'after a failure, CRLF');
  Same(VoiceLastSaid('Looking.' + #10 + CALL + ' ls()'), '', 'ends on a tool: nothing');
  Same(VoiceLastSaid(''), '', 'empty');
  Same(VoiceLastSaid(CALL + ' a()' + #10 + 'One.' + #10 + CALL + ' b()' + #10 + RES + ' ok' + #10 + 'Two.' + #10 + 'Three.'),
    'Two.' + #10 + 'Three.', 'the last of several');
end;

procedure TestSpeakable;
begin
  Same(VoiceSpeakable('# Done' + #10 + 'The **tests** pass, see [the log](http://x/y).', 0),
    'Done. The tests pass, see the log.', 'markdown off');
  Same(VoiceSpeakable('Here:' + #10 + '```' + #10 + 'code' + #10 + '```' + #10 + 'ok', 0),
    'Here: Code omitted. ok.', 'code left out');
  Same(VoiceSpeakable(CALL + ' x()' + #10 + 'Fine', 0), 'Fine.', 'tool lines left out');
  Same(VoiceSpeakable('One two. Three four five six.', 12), 'One two.', 'cut at a sentence');
end;

procedure TestAsks;
var
  Pending: string;
  Open, Came: Integer;
begin
  Pending := ''; Open := 0; Came := 0;
  VoiceScanAsks(Pending, 'data: {"x":1}' + #10#10 + ': pasclaw-tool {}' + #10, Open, Came);
  Check((Open = 0) and (Came = 0), 'no ask yet');
  VoiceScanAsks(Pending, ': pasclaw-a', Open, Came);
  Check(Came = 0, 'half a line is not a card');
  VoiceScanAsks(Pending, 'sk {"id":"a1"}' + #10#10, Open, Came);
  Check((Open = 1) and (Came = 1), 'a card across chunks');
  VoiceScanAsks(Pending, ': pasclaw-ask-resolved {"id":"a1"}' + #13#10, Open, Came);
  Check((Open = 0) and (Came = 1), 'answered');
  VoiceScanAsks(Pending, ': pasclaw-ask-resolved {"id":"zz"}' + #10, Open, Came);
  Check(Open = 0, 'never below none');
end;

procedure TestLocal;
var
  E: TLocalVoiceEngines;
  Names: TStringArray;
  Err: string;
  M: TMemoryStream;
begin
  E := LocalVoiceEngines;
  {$IFNDEF MSWINDOWS}
  Check(Length(E) = 0, 'no local engine off Windows');
  {$ENDIF}
  Names := LocalVoiceNames(LocalEngineWindows);
  Check((Length(Names) >= 1) and (Names[0] = ''), 'the default voice comes first');
  M := TMemoryStream.Create;
  try
    Check(not LocalSpeak('nosuch', 'hello', '', M, Err) and (Err <> ''), 'an unknown engine is refused');
    Check(not LocalSpeak(LocalEngineWindows, '  ', '', M, Err) and (Err <> ''), 'nothing to say is refused');
  finally
    M.Free;
  end;
end;

function BarUsed(const F: TVoiceBarFit): Integer;
{ counted here, not with the unit's VoiceBarUsed: the test must not trust
  the arithmetic it checks }
var
  I: TVoiceBarItem;
  N: Integer;
begin
  Result := F.Extra;
  N := 0;
  for I := Low(TVoiceBarItem) to High(TVoiceBarItem) do
    if F.Shown[I] then
    begin
      Inc(Result, F.Width[I]);
      Inc(N);
    end;
  if N > 1 then
    Inc(Result, (N - 1) * F.Gap);
end;

procedure TestBarFit;
const
  { Studio's bar at the 800 cap: 800 less the card's 18 }
  CapRoom = 800 - 18;
  Extras: array[0..1] of Integer = (0, 82);
  Labels: array[0..1] of Integer = (0, 72);
var
  F, Prev: TVoiceBarFit;
  Z: TVoiceBarSizes;
  Room, E, L, Least: Integer;
  Narrow: Boolean;
  Why: string;
begin
  Z := VoiceBarDefaultSizes(72);
  FillChar(Prev, SizeOf(Prev), 0);
  { the least the bar can be: Build, Dictate, Voice and Send, by their signs }
  Least := Z.BuildSlimW + 2 * Z.IconW + Z.SendSlimW + 3 * VoiceBarGapTight;
  F := VoiceBarFit(CapRoom, 0, 260, Z, False);
  Check(F.Shown[vbAttach] and F.Shown[vbReplyAudio] and F.Shown[vbComputer] and
    F.Shown[vbDictate] and F.Shown[vbVoice] and F.Shown[vbSend],
    'at the cap every button shows');
  Check(F.Shown[vbModel] and (F.Width[vbModel] = 260), 'at the cap the model box is as wide as wanted');
  Check((F.Gap = VoiceBarGap) and not F.Slim and F.RaLabel and F.RaCaret,
    'at the cap: full gaps, Send and Build in words, Reply audio named, with its caret');
  Check(F.Width[vbReplyAudio] = Z.IconW + Z.RaCaretW + Z.RaLabelW, 'Reply audio: icon, name and caret');
  Check(BarUsed(F) <= CapRoom, Format('at the cap it fits: %d in %d', [BarUsed(F), CapRoom]));
  F := VoiceBarFit(CapRoom, 0, 260, VoiceBarDefaultSizes(0), False);
  Check(not F.RaLabel and (F.Width[vbReplyAudio] = Z.IconW + Z.RaCaretW), 'Off has no name: icon and caret');
  F := VoiceBarFit(CapRoom, 0, 260, Z, True);
  Check(F.Gap = VoiceBarGapTight, 'a narrow window starts with tight gaps');
  F := VoiceBarFit(600, 0, 260, Z, False);
  Check(F.Shown[vbModel] and (F.Width[vbModel] < 260) and (F.Gap = VoiceBarGap) and F.RaLabel,
    Format('at 600 the model box narrows (%d) before anything else gives way', [F.Width[vbModel]]));
  F := VoiceBarFit(Least, 0, 260, Z, False);
  Check(F.Shown[vbBuild] and F.Shown[vbDictate] and F.Shown[vbVoice] and F.Shown[vbSend] and
    not F.Shown[vbModel] and not F.Shown[vbComputer] and not F.Shown[vbReplyAudio] and
    not F.Shown[vbAttach] and F.Slim, 'at the least: Build, Dictate, Voice and Send alone, by their signs');
  for L := 0 to High(Labels) do
    for E := 0 to High(Extras) do
      for Narrow := False to True do
        for Room := 0 to 1200 do
        begin
          Z := VoiceBarDefaultSizes(Labels[L]);
          F := VoiceBarFit(Room, Extras[E], 260, Z, Narrow);
          Why := '';
          if (Room >= Least + Extras[E]) and (BarUsed(F) > Room) then
            Why := Format('%d used: past Send', [BarUsed(F)])
          else if not (F.Shown[vbBuild] and F.Shown[vbDictate] and F.Shown[vbVoice] and F.Shown[vbSend]) then
            Why := 'Build, Dictate, Voice or Send left out'
          else if (F.Width[vbDictate] <> Z.IconW) or (F.Width[vbVoice] <> Z.IconW) or
             (F.Shown[vbAttach] and (F.Width[vbAttach] <> Z.IconW)) or
             (F.Shown[vbComputer] and (F.Width[vbComputer] <> Z.IconW)) then
            Why := 'an icon button resized'
          else if (F.Slim and ((F.Width[vbBuild] <> Z.BuildSlimW) or (F.Width[vbSend] <> Z.SendSlimW))) or
             (not F.Slim and ((F.Width[vbBuild] <> Z.BuildW) or (F.Width[vbSend] <> Z.SendW))) then
            Why := 'Build or Send at a width of their own'
          else if F.Shown[vbReplyAudio] and (F.Width[vbReplyAudio] <> Z.IconW +
             Ord(F.RaCaret) * Z.RaCaretW + Ord(F.RaLabel) * Z.RaLabelW) then
            Why := 'Reply audio''s width is not its parts'
          else if F.Shown[vbModel] and ((F.Width[vbModel] < VoiceBarModelMin) or (F.Width[vbModel] > 260)) then
            Why := Format('a %d model box', [F.Width[vbModel]])
          else if F.RaLabel and (F.Gap = VoiceBarGapTight) and not Narrow then
            Why := 'the gaps tightened before Reply audio''s name went'
          else if (not F.RaCaret) and (F.Gap <> VoiceBarGapTight) then
            Why := 'the caret went before the gaps tightened'
          else if F.Slim and F.RaCaret then
            Why := 'Send and Build went to signs before the caret went'
          else if not F.Shown[vbModel] and not F.Slim then
            Why := 'the model box left out before Send and Build went to signs'
          else if not F.Shown[vbComputer] and F.Shown[vbModel] then
            Why := 'Computer use left out before the model box'
          else if not F.Shown[vbReplyAudio] and F.Shown[vbComputer] then
            Why := 'Reply audio left out before Computer use'
          else if not F.Shown[vbAttach] and F.Shown[vbReplyAudio] then
            Why := 'Attach left out before Reply audio'
          else if (Room > 0) and not Narrow and
             (Ord(Prev.Shown[vbModel]) + Ord(Prev.RaLabel) + Ord(Prev.RaCaret) + Ord(not Prev.Slim) >
              Ord(F.Shown[vbModel]) + Ord(F.RaLabel) + Ord(F.RaCaret) + Ord(not F.Slim)) then
            Why := 'more room, less shown';
          if Why <> '' then
          begin
            Fail(Format('room %d, extra %d, name %d, narrow %s: %s',
              [Room, Extras[E], Labels[L], BoolToStr(Narrow, True), Why]));
            Exit;
          end;
          Prev := F;
        end;
  Check(True, 'every width 0..1200: nothing past Send, the order of giving way kept');
end;

procedure TestSoundMayPlay;
begin
  Check(VoiceSoundMayPlay('tones', False, 3, 3, 1, 1), 'a sound still wanted plays');
  Check(VoiceSoundMayPlay('droid', False, 3, 3, 1, 1), 'a Droid sound still wanted plays');
  Check(not VoiceSoundMayPlay('off', False, 3, 3, 1, 1), 'Sounds turned off while it came: silent');
  Check(not VoiceSoundMayPlay('', False, 3, 3, 1, 1), 'no setting: silent');
  Check(not VoiceSoundMayPlay('tones', True, 3, 3, 1, 1), 'a conversation began: silent');
  Check(not VoiceSoundMayPlay('tones', False, 3, 4, 1, 1), 'a newer sound is on its way: silent');
  Check(not VoiceSoundMayPlay('tones', False, 3, 3, 1, 2), 'cancelled (off and on again, chat changed): silent');
end;

(* Droid was called r2: an ini and an older gateway still say so. *)
procedure TestSoundsNames;
begin
  Check(VoiceSoundsMode('droid') = 'droid', 'droid is droid');
  Check(VoiceSoundsMode('r2') = 'droid', 'an ini that says r2 reads as droid');
  Check(VoiceSoundsMode(' R2 ') = 'droid', 'r2 in any case, with spaces');
  Check(VoiceSoundsMode('tones') = 'tones', 'tones is tones');
  Check(VoiceSoundsMode('off') = 'off', 'off is off');
  Check(VoiceSoundsMode('') = 'off', 'nothing stored is off');
  Check(VoiceSoundsMode('loud') = 'off', 'an unknown mode is off');
  Check(VoiceSoundsStyle('r2') = 'droid', 'an older gateway''s r2 setting is droid');
  Check(VoiceSoundsStyle('droid') = 'droid', 'the droid setting');
  Check(VoiceSoundsStyle('') = 'tones', 'no setting is tones');
  Check(VoiceSoundsStyle('off') = 'tones', 'a setting is never off');
  Check(VoiceSoundsStyleParam('droid', False) = 'droid', 'the wire says droid');
  Check(VoiceSoundsStyleParam('droid', True) = 'r2', 'to an older gateway, its name for it');
  Check(VoiceSoundsStyleParam('tones', True) = 'tones', 'tones is tones to any gateway');
  Check(VoiceSoundsStyleParam('r2', False) = 'droid', 'a mode still named r2 goes out as droid');
  Check(VoiceSoundsRetryOlder('droid', 400, False), 'droid refused with 400: ask by the older name');
  Check(not VoiceSoundsRetryOlder('droid', 400, True), 'already the older name: no second retry');
  Check(not VoiceSoundsRetryOlder('tones', 400, False), 'tones refused: not a naming matter');
  Check(not VoiceSoundsRetryOlder('droid', 404, False), 'another refusal: no retry');
  Check(not VoiceSoundsRetryOlder('droid', 200, False), 'played: no retry');
end;

begin
  WriteLn('client_voice_tests');
  TestEar;
  TestWav;
  TestFileMic;
  TestLastSaid;
  TestSpeakable;
  TestAsks;
  TestLocal;
  TestSoundMayPlay;
  TestSoundsNames;
  TestBarFit;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('  all passed');
end.
