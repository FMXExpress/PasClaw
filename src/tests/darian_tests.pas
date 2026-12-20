program darian_tests;
(*
  Pins PasClaw.TTS.Darian, the Pascal port of the Darian voice: the
  weights read into the shapes Darian's README counts (pico 93,087, nano
  161,543, clear 756,399 parameters, each with the letter model's 31,580),
  the dictionary's entries, the text made into words, the same speech for
  the same seed, a sane WAV, no NaN or clipping, and how fast it is.

  With an output folder as the first argument it also writes the samples
  there (pico and clear, two sentences each).

  Whether the speech can be understood is darian_wer_tests' job: local
  Whisper listens to it (make test-darian-wer).
*)
{$IFDEF FPC}{$MODE DELPHI}{$CODEPAGE UTF8}{$ENDIF}
{$H+}
(* the literals below are UTF-8 text, so UTF8Encode gives their bytes *)

uses
  SysUtils, Classes, DateUtils, Math, PasClaw.TTS.Darian;

var
  Failures: Integer = 0;

procedure ExpectTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then
  begin
    WriteLn('FAIL: ' + Msg);
    Inc(Failures);
  end;
end;

function Hex(const S: RawByteString): string;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to Length(S) do
  begin
    if I > 1 then Result := Result + ' ';
    Result := Result + IntToStr(Ord(S[I]));
  end;
end;

procedure TestModel(const Name: string; Want: Int64);
var
  M: TDarianModel;
  Err, P: string;
  Ph: RawByteString;
begin
  M := DarianVoice(Name, Err);
  ExpectTrue(M <> nil, Name + ' loads: ' + Err);
  if M = nil then Exit;
  ExpectTrue(M.ParamCount = Want, Format('%s has %d parameters, want %d', [Name, M.ParamCount, Want]));
  (* The dictionaries keep only the words the letter model gets wrong:
     "light" is the model's, "lightbulb" the dictionary's. *)
  ExpectTrue(not M.Lex('light', Ph), Name + ': "light" is left to the letter model');
  P := Hex(DarianPronounce(M, 'light'));
  (* L AY1 T: L=35, AY=60 with stress 1 (+80), T=19 *)
  ExpectTrue(P = '35 140 19', Name + ': light is L AY1 T, got ' + P);
  if Name <> DarianVoicePico then
  begin
    ExpectTrue(M.Lex('lightbulb', Ph), Name + ': "lightbulb" is in the dictionary');
    WriteLn(Name + ': lightbulb = ' + Hex(Ph) + ', light = ' + P + ', cat = ' + Hex(DarianPronounce(M, 'cat')));
  end;
  ExpectTrue(M.Lex('a', Ph), Name + ': the letter "a" is in the dictionary');
  ExpectTrue(not M.Lex('qzxqzx', Ph), Name + ': a made-up word is not');
  ExpectTrue(Pos('Carnegie Mellon', string(M.Notice)) > 0, Name + ': the CMUdict notice travels with it');
  WriteLn(Format('%s: %d parameters, C=%d V=%d G=%d, %d words', [Name, M.ParamCount, M.C, M.V, M.G, Length(M.LexWords)]));
end;

function Render(const Voice, Text: string; Seed: Cardinal; out S: TDarianSamples): Boolean;
var
  Err: string;
  M: TDarianModel;
begin
  M := DarianVoice(Voice, Err);
  Result := (M <> nil) and DarianRender(M, RawByteString(Text), 1.0, Seed, S, Err);
  ExpectTrue(Result, Voice + ' renders "' + Text + '": ' + Err);
end;

procedure TestSpeech(const Voice: string);
var
  A, B, C: TDarianSamples;
  I: Integer;
  Same, Finite_: Boolean;
  Peak, Sum: Double;
  Wav: TBytes;
begin
  if not Render(Voice, 'The light is on.', DarianDefaultSeed, A) then Exit;
  if not Render(Voice, 'The light is on.', DarianDefaultSeed, B) then Exit;
  Same := Length(A) = Length(B);
  if Same then
    for I := 0 to High(A) do
      if A[I] <> B[I] then begin Same := False; Break; end;
  ExpectTrue(Same, Voice + ': the same seed says it the same');
  if Render(Voice, 'The light is on.', 99, C) then
  begin
    Same := Length(A) = Length(C);
    if Same then
      for I := 0 to High(A) do
        if A[I] <> C[I] then begin Same := False; Break; end;
    ExpectTrue(not Same, Voice + ': another seed says it a little differently');
  end;
  { about a second of speech for four words }
  ExpectTrue((Length(A) > 24000 div 2) and (Length(A) < 24000 * 3),
    Format('%s: "The light is on." is %.2f s', [Voice, Length(A) / 24000]));
  Peak := 0; Sum := 0; Finite_ := True;
  for I := 0 to High(A) do
  begin
    if IsNan(A[I]) or IsInfinite(A[I]) then Finite_ := False
    else
    begin
      Peak := Max(Peak, Abs(A[I]));
      Sum := Sum + Sqr(A[I]);
    end;
  end;
  ExpectTrue(Finite_, Voice + ': no NaN or infinity');
  ExpectTrue((Peak <= 0.851) and (Peak > 0.5), Format('%s: peak %.3f (scaled to 0.85, no clipping)', [Voice, Peak]));
  ExpectTrue(Sqrt(Sum / Max(1, Length(A))) > 0.02, Voice + ': not silence');
  Wav := DarianWav(A, DarianSampleRate);
  ExpectTrue(Length(Wav) = 44 + 2 * Length(A), Voice + ': WAV size');
  ExpectTrue((Wav[0] = Ord('R')) and (Wav[8] = Ord('W')) and (Wav[36] = Ord('d')), Voice + ': WAV header');
  ExpectTrue((Wav[24] or (Wav[25] shl 8) or (Wav[26] shl 16)) = 24000, Voice + ': 24 kHz');
end;

procedure TestText;
var
  S: TDarianSamples;
  Err: string;
  M: TDarianModel;
  Wav: TBytes;
begin
  M := DarianVoice(DarianVoicePico, Err);
  if M = nil then Exit;
  ExpectTrue(not DarianRender(M, '', 1, DarianDefaultSeed, S, Err), 'nothing to say');
  ExpectTrue(not DarianRender(M, '...  ,', 1, DarianDefaultSeed, S, Err), 'only punctuation');
  ExpectTrue(DarianRender(M, 'It costs $3.50 at 10:30 on the 2nd of May, 1984.', 1, DarianDefaultSeed, S, Err),
    'numbers, money, a time, an ordinal and a year: ' + Err);
  ExpectTrue(DarianRender(M, 'The NASA CPU and the USB drive, Dr. Smith.', 1, DarianDefaultSeed, S, Err),
    'initials and a title: ' + Err);
  ExpectTrue(DarianRender(M, 'Zorblaxian fnordwump quixotically.', 1, DarianDefaultSeed, S, Err),
    'words not in the dictionary: ' + Err);
  ExpectTrue(not DarianRender(M, 'Hi.', 3, DarianDefaultSeed, S, Err), 'speed out of range');
  ExpectTrue(DarianRender(M, 'Hello there.', 2, DarianDefaultSeed, S, Err), 'speed 2: ' + Err);
  ExpectTrue(DarianLooksNonEnglish(UTF8Encode('Привет, как дела? Это русский текст.')), 'Russian is not English');
  ExpectTrue(DarianLooksNonEnglish(UTF8Encode('今日はいい天気ですね。')), 'Japanese is not English');
  ExpectTrue(not DarianLooksNonEnglish(UTF8Encode('The café is naïve — and “quoted”.')), 'English with accents is English');
  ExpectTrue(not DarianSpeak('Привет, как дела?', 'pico', 1, DarianDefaultSeed, Wav, Err) and
    (Pos('English', Err) > 0), 'speaking Russian says why it does not');
end;

function SameSamples(const A, B: TDarianSamples): Boolean;
var
  I: Integer;
begin
  Result := Length(A) = Length(B);
  if Result then
    for I := 0 to High(A) do
      if A[I] <> B[I] then Exit(False);
end;

(* Emoji, symbols and punctuation are not letters of another script: an
   English reply with them is English, and they are left unsaid -- a gap
   between words at most, never glued onto one or spelt out. *)
procedure TestEmoji;
var
  S, S2: TDarianSamples;
  Err: string;
  M: TDarianModel;
  Wav: TBytes;
begin
  ExpectTrue(not DarianLooksNonEnglish(UTF8Encode('OK 👍👍')), '"OK" with two thumbs up is English');
  ExpectTrue(not DarianLooksNonEnglish(UTF8Encode('Great job 🎉')), '"Great job" with a party popper is English');
  ExpectTrue(not DarianLooksNonEnglish(UTF8Encode('Hi 👋🏽 ❤️ 👨‍👩‍👧')),
    'skin tones, variation selectors and joined emoji are not letters');
  ExpectTrue(not DarianLooksNonEnglish(UTF8Encode('Yes ✅✅✅ → done ★★★ ©®™ ½')), 'symbols are not letters');
  ExpectTrue(not DarianLooksNonEnglish(UTF8Encode('café au lait')), 'café au lait is English');
  ExpectTrue(not DarianLooksNonEnglish(UTF8Encode('Dvořák and Łódź')), 'Latin Extended letters are Latin');
  ExpectTrue(not DarianLooksNonEnglish(UTF8Encode('So — “yes” … ‘no’ – ok')), 'curly quotes and dashes are not letters');
  ExpectTrue(not DarianLooksNonEnglish(UTF8Encode('Go 「」、。！？')), 'CJK punctuation is not letters');
  ExpectTrue(DarianLooksNonEnglish(UTF8Encode('我今天很高兴。')), 'Chinese is not English');
  ExpectTrue(DarianLooksNonEnglish(UTF8Encode('我今天很高兴 👍👍👍👍 OK')), 'Chinese with emoji is not English');
  ExpectTrue(DarianLooksNonEnglish(UTF8Encode('Γειά σου κόσμε')), 'Greek is not English');
  M := DarianVoice(DarianVoicePico, Err);
  if M = nil then Exit;
  ExpectTrue(DarianSpeak('OK 👍👍', 'pico', 1, DarianDefaultSeed, Wav, Err), '"OK" with emoji is spoken: ' + Err);
  ExpectTrue(DarianSpeak('Great job 🎉', 'pico', 1, DarianDefaultSeed, Wav, Err), '"Great job" with emoji is spoken: ' + Err);
  ExpectTrue(DarianRender(M, 'Great job.', 1, DarianDefaultSeed, S, Err), 'plain: ' + Err);
  ExpectTrue(DarianRender(M, UTF8Encode('Great 🎉 job 👍🏽.'), 1, DarianDefaultSeed, S2, Err), 'with emoji: ' + Err);
  ExpectTrue(SameSamples(S, S2), 'emoji are not said');
  ExpectTrue(DarianRender(M, 'well done', 1, DarianDefaultSeed, S, Err), 'two words: ' + Err);
  ExpectTrue(DarianRender(M, UTF8Encode('well👍done'), 1, DarianDefaultSeed, S2, Err), 'emoji between: ' + Err);
  ExpectTrue(SameSamples(S, S2), 'an emoji keeps two words apart');
  ExpectTrue(DarianRender(M, 'naive', 1, DarianDefaultSeed, S, Err), 'naive: ' + Err);
  ExpectTrue(DarianRender(M, UTF8Encode('naïve'), 1, DarianDefaultSeed, S2, Err), 'combining: ' + Err);
  ExpectTrue(SameSamples(S, S2), 'a combining accent does not split a word');
  ExpectTrue(not DarianRender(M, UTF8Encode('👍👍 🎉'), 1, DarianDefaultSeed, S, Err), 'only emoji: nothing to say');
end;

procedure TestLong;
var
  S: TDarianSamples;
  Err, T: string;
  M: TDarianModel;
  I: Integer;
begin
  M := DarianVoice(DarianVoicePico, Err);
  if M = nil then Exit;
  T := '';
  for I := 1 to 40 do
    T := T + 'This is sentence number ' + IntToStr(I) + ', and it goes on for a while before it ends. ';
  ExpectTrue(DarianRender(M, RawByteString(T), 1, DarianDefaultSeed, S, Err), 'forty sentences: ' + Err);
  ExpectTrue(Length(S) > 24000 * 60, Format('forty sentences are over a minute (%.1f s)', [Length(S) / 24000]));
end;

procedure Bench(const Voice: string);
const
  Lines: array[0..4] of string = (
    'The birch canoe slid on the smooth planks.',
    'Glue the sheet to the dark blue background.',
    'It''s easy to tell the depth of a well.',
    'These days a chicken leg is a rare dish.',
    'Rice is often served in round bowls.');
var
  S: TDarianSamples;
  Err: string;
  M: TDarianModel;
  I: Integer;
  T0: TDateTime;
  Audio, Cpu: Double;
begin
  M := DarianVoice(Voice, Err);
  if M = nil then Exit;
  DarianRender(M, 'Warm up.', 1, DarianDefaultSeed, S, Err);
  Audio := 0;
  T0 := Now;
  for I := 0 to High(Lines) do
    if DarianRender(M, RawByteString(Lines[I]), 1, DarianDefaultSeed, S, Err) then
      Audio := Audio + Length(S) / DarianSampleRate;
  Cpu := MilliSecondsBetween(Now, T0) / 1000;
  WriteLn(Format('%s: %.2f s of speech in %.2f s: %.1fx real time', [Voice, Audio, Cpu, Audio / Max(Cpu, 0.001)]));
end;

procedure Samples(const Dir: string);
const
  Lines: array[0..1] of string = (
    'The light is on, and the kettle is starting to sing.',
    'PasClaw can read its replies aloud without a key, a download, or the internet.');
  Voices: array[0..1] of string = ('pico', 'clear');
var
  V, I: Integer;
  Wav: TBytes;
  Err, Path: string;
  F: TFileStream;
begin
  ForceDirectories(Dir);
  for V := 0 to High(Voices) do
    for I := 0 to High(Lines) do
      if DarianSpeak(Lines[I], Voices[V], 1, DarianDefaultSeed, Wav, Err) then
      begin
        Path := IncludeTrailingPathDelimiter(Dir) + Format('darian-%s-%d.wav', [Voices[V], I + 1]);
        F := TFileStream.Create(Path, fmCreate);
        try
          F.WriteBuffer(Wav[0], Length(Wav));
        finally
          F.Free;
        end;
        WriteLn('wrote ' + Path);
      end
      else
        ExpectTrue(False, 'sample: ' + Err);
end;

begin
  TestModel(DarianVoicePico, 93087);
  TestModel(DarianVoiceNano, 161543);
  TestModel(DarianVoiceClear, 756399);
  TestSpeech(DarianVoicePico);
  TestSpeech(DarianVoiceNano);
  TestSpeech(DarianVoiceClear);
  TestText;
  TestEmoji;
  TestLong;
  Bench(DarianVoicePico);
  Bench(DarianVoiceNano);
  Bench(DarianVoiceClear);
  if ParamCount >= 1 then Samples(ParamStr(1));
  if Failures > 0 then
  begin
    WriteLn(Format('darian_tests: %d failure(s)', [Failures]));
    Halt(1);
  end;
  WriteLn('darian_tests: all passed');
end.
