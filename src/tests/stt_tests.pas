program stt_tests;
(*
  Pins the parts of speech to text that need no model: reading WAV files
  (PasClaw.Whisper.LoadWav), the log-mel features (LogMel) against values
  worked out from Whisper's definition, and what PasClaw.STT's status says
  for each setting.

  With a model and a runtime to hand -- `stt_tests <model-dir> <wav>
  <expected words>` after putting onnxruntime next to the binary or on the
  loader path -- it also transcribes the clip and checks the words. The
  route is webui_dictate_e2e.js's.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes, Math, PasClaw.Config, PasClaw.Whisper, PasClaw.STT,
  LocalVector.OrtProvision;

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

procedure PutU32(S: TStream; V: Cardinal); begin S.WriteBuffer(V, 4); end;
procedure PutU16(S: TStream; V: Word); begin S.WriteBuffer(V, 2); end;
procedure PutTag(S: TStream; const T: AnsiString); begin S.WriteBuffer(T[1], 4); end;

(* A WAV of Seconds of a Hz sine, in the given shape. Extra adds a LIST
   chunk before the data, as recorders do. *)
function MakeWav(Rate, Channels, Bits: Integer; Float_: Boolean; Hz, Seconds: Double;
  Extra: Boolean): TMemoryStream;
var
  N, I, C: Integer;
  V: Double;
  S16: SmallInt;
  B8: Byte;
  I32: Integer;
  F32: Single;
  DataBytes: Cardinal;
begin
  Result := TMemoryStream.Create;
  N := Round(Rate * Seconds);
  DataBytes := N * Channels * (Bits div 8);
  PutTag(Result, 'RIFF'); PutU32(Result, 36 + DataBytes); PutTag(Result, 'WAVE');
  PutTag(Result, 'fmt '); PutU32(Result, 16);
  if Float_ then PutU16(Result, 3) else PutU16(Result, 1);
  PutU16(Result, Channels); PutU32(Result, Rate);
  PutU32(Result, Rate * Channels * (Bits div 8)); PutU16(Result, Channels * (Bits div 8)); PutU16(Result, Bits);
  if Extra then
  begin
    PutTag(Result, 'LIST'); PutU32(Result, 5); PutTag(Result, 'INFO'); B8 := 0; Result.WriteBuffer(B8, 1);
    Result.WriteBuffer(B8, 1);   { the pad byte of an odd-sized chunk }
  end;
  PutTag(Result, 'data'); PutU32(Result, DataBytes);
  for I := 0 to N - 1 do
  begin
    V := 0.5 * Sin(2 * Pi * Hz * I / Rate);
    for C := 0 to Channels - 1 do
      if Float_ then begin F32 := V; Result.WriteBuffer(F32, 4); end
      else case Bits of
        8:  begin B8 := Round(V * 127) + 128; Result.WriteBuffer(B8, 1); end;
        16: begin S16 := Round(V * 32767); Result.WriteBuffer(S16, 2); end;
        24: begin I32 := Round(V * 8388607); Result.WriteBuffer(I32, 3); end;
      else  begin I32 := Round(V * 2147483647); Result.WriteBuffer(I32, 4); end;
      end;
  end;
  Result.Position := 0;
end;

function Peak(const S: TSamples): Double;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(S) do if Abs(S[I]) > Result then Result := Abs(S[I]);
end;

procedure CheckWav(Rate, Channels, Bits: Integer; Float_, Extra: Boolean; const Name: string);
var
  W: TMemoryStream;
  S: TSamples;
  Err: string;
begin
  W := MakeWav(Rate, Channels, Bits, Float_, 440, 0.5, Extra);
  try
    ExpectTrue(LoadWav(W, S, Err), Name + ': reads (' + Err + ')');
    ExpectTrue(Abs(Length(S) - 8000) <= 2, Name + ': half a second is 8000 samples at 16 kHz, got ' + IntToStr(Length(S)));
    ExpectTrue((Peak(S) > 0.45) and (Peak(S) < 0.52), Name + ': the level survives, peak ' + FloatToStr(Peak(S)));
  finally
    W.Free;
  end;
end;

procedure TestWav;
var
  W: TMemoryStream;
  S: TSamples;
  Err: string;
  Junk: AnsiString;
begin
  CheckWav(16000, 1, 16, False, False, '16 kHz mono 16-bit');
  CheckWav(48000, 2, 16, False, False, '48 kHz stereo 16-bit');
  CheckWav(44100, 1, 16, False, True,  '44.1 kHz with a LIST chunk first');
  CheckWav(16000, 1, 8,  False, False, '8-bit');
  CheckWav(16000, 2, 24, False, False, '24-bit stereo');
  CheckWav(22050, 1, 32, False, False, '32-bit');
  CheckWav(48000, 1, 32, True,  False, '32-bit float');

  W := TMemoryStream.Create;
  try
    Junk := 'this is not audio at all, not even a little';
    W.WriteBuffer(Junk[1], Length(Junk));
    W.Position := 0;
    ExpectTrue((not LoadWav(W, S, Err)) and (Err <> ''), 'text is refused with a reason');
  finally
    W.Free;
  end;
  W := MakeWav(16000, 1, 16, False, 440, 0.5, False);
  try
    W.Size := 44;      { a header and no audio }
    W.Position := 0;
    ExpectTrue(not LoadWav(W, S, Err), 'a WAV with no audio is refused');
  finally
    W.Free;
  end;
end;

procedure TestMel;
var
  S: TSamples;
  M: TSamples;
  I, T, Best: Integer;
  V, BestV, MinV, MaxV: Double;
begin
  { silence: every value is the floor, (log10(1e-10) + 4) / 4 = -1.5 }
  SetLength(S, 16000);
  for I := 0 to High(S) do S[I] := 0;
  M := LogMel(S, 0, 80);
  ExpectTrue(Length(M) = 80 * WhisperFrames, 'the features are 80 x 3000');
  MinV := 1e9; MaxV := -1e9;
  for I := 0 to High(M) do begin if M[I] < MinV then MinV := M[I]; if M[I] > MaxV then MaxV := M[I]; end;
  ExpectTrue((Abs(MinV + 1.5) < 1e-5) and (Abs(MaxV + 1.5) < 1e-5), 'silence is -1.5 everywhere');

  { one second of a 1 kHz tone, then silence }
  for I := 0 to High(S) do S[I] := 0.5 * Sin(2 * Pi * 1000 * I / 16000);
  M := LogMel(S, 0, 80);
  T := 50;       { half a second in }
  Best := 0; BestV := -1e9;
  for I := 0 to 79 do
  begin
    V := M[I * WhisperFrames + T];
    if V > BestV then begin BestV := V; Best := I; end;
  end;
  { 1 kHz is 15 mel on the Slaney scale; with 80 bins to 8 kHz that is bin 26 or 27 }
  ExpectTrue((Best >= 25) and (Best <= 28), '1 kHz peaks near mel bin 26, got ' + IntToStr(Best));
  MaxV := -1e9;
  for I := 0 to High(M) do if M[I] > MaxV then MaxV := M[I];
  MinV := 1e9;
  for I := 0 to High(M) do if M[I] < MinV then MinV := M[I];
  ExpectTrue(Abs((MaxV - MinV) - 2.0) < 1e-4, 'the range is clamped to 8 below the peak (2.0 after scaling), got ' + FloatToStr(MaxV - MinV));
  ExpectTrue(M[Best * WhisperFrames + 2000] < BestV - 1.9, 'after the tone ends the bin is at the floor');
  ExpectTrue(Length(LogMel(S, 0, 128)) = 128 * WhisperFrames, '128 mel bins (large-v3) work too');
  { an offset window sees only what is after it }
  M := LogMel(S, 16000, 80);
  MinV := 1e9; MaxV := -1e9;
  for I := 0 to High(M) do begin if M[I] < MinV then MinV := M[I]; if M[I] > MaxV then MaxV := M[I]; end;
  ExpectTrue(Abs(MaxV - MinV) < 1e-5, 'a window past the audio is silence');
end;

procedure TestStatus;
var
  S: TSTTConfig;
  T: TTTSConfig;
  St: TSTTStatus;
  Home: string;
begin
  Home := IncludeTrailingPathDelimiter(GetTempDir) + 'pasclaw-stt-tests-none-' + IntToStr(Random(1000000));
  S := Default(TSTTConfig);
  T := Default(TTTSConfig);
  if GetEnvironmentVariable('REPLICATE_API_TOKEN') = '' then
  begin
    St := STTStatusOf(S, T, Home);
    ExpectTrue((not St.Available) and (St.Engine = 'off') and (Pos('Whisper model', St.Reason) > 0) and
               (Pos('Replicate API key', St.Reason) > 0), 'nothing set up: the reason names both ways');
    ExpectTrue(St.Model = 'base.en', 'the default model is base.en, got ' + St.Model);
    S.Engine := 'replicate';
    ExpectTrue(Pos('Replicate API key', STTStatusOf(S, T, Home).Reason) > 0, 'replicate with no key says so');
  end;
  S.Engine := '';
  T.ReplicateAPIKey := 'r8_x';
  St := STTStatusOf(S, T, Home);
  ExpectTrue(St.Available and (St.Engine = 'replicate'), 'automatic with a key and no model: replicate');
  S.Engine := 'whisper';
  St := STTStatusOf(S, T, Home);
  ExpectTrue((not St.Available) and (Pos('not downloaded', St.Reason) > 0), 'whisper chosen with no model does not fall back');
  S.Engine := 'off';
  ExpectTrue(Pos('turned off', STTStatusOf(S, T, Home).Reason) > 0, 'off');
  S.Engine := 'parakeet';
  ExpectTrue(Pos('parakeet', STTStatusOf(S, T, Home).Reason) > 0, 'an engine this build lacks says so');
  ExpectTrue(Pos('r8_x', STTStatusJSON(S, T, Home)) = 0, 'the status JSON never carries the key');
  ExpectTrue(STTKnownModel('small.en') and STTKnownModel('BASE') and not STTKnownModel('large-v9'), 'the catalog');
  ExpectTrue(Pos('..', STTModelDir(Home, '../../etc')) = 0, 'a model name cannot climb out of the models folder');
end;

procedure TestCuts;
var
  S: TSamples;
  C: TWhisperCuts;
  I, R: Integer;
  procedure Loud(FromSec, ToSec: Double);
  var
    K: Integer;
  begin
    for K := Round(FromSec * R) to Round(ToSec * R) - 1 do S[K] := 0.5;
  end;
begin
  R := WhisperSampleRate;
  SetLength(S, 20 * R);
  for I := 0 to High(S) do S[I] := 0.5;
  C := WhisperChunkStarts(S, WhisperChunkSamples);
  ExpectTrue((Length(C) = 1) and (C[0] = 0), 'a recording under 30 s is one stretch');
  { 80 s, loud but for pauses at 24-24.3 s and 49-49.3 s }
  SetLength(S, 80 * R);
  for I := 0 to High(S) do S[I] := 0;
  Loud(0, 24); Loud(24.3, 49); Loud(49.3, 80);
  C := WhisperChunkStarts(S, WhisperChunkSamples);
  ExpectTrue(Length(C) >= 3, 'a long recording is cut');
  if Length(C) >= 3 then
  begin
    ExpectTrue((C[1] >= 24 * R) and (C[1] <= Round(24.3 * R)),
      Format('the first cut is in the pause at 24 s: %.2f', [C[1] / R]));
    ExpectTrue((C[2] >= 49 * R) and (C[2] <= Round(49.3 * R)),
      Format('the second in the pause at 49 s: %.2f', [C[2] / R]));
  end;
  for I := 1 to High(C) do
    ExpectTrue((C[I] > C[I - 1]) and (C[I] - C[I - 1] <= WhisperChunkSamples), 'no stretch is over 30 s');
  ExpectTrue(Length(S) - C[High(C)] <= WhisperChunkSamples, 'nor the last');
  { no pause anywhere: still cut, as late as it can be }
  for I := 0 to High(S) do S[I] := 0.5;
  C := WhisperChunkStarts(S, WhisperChunkSamples);
  ExpectTrue((Length(C) = 3) and (C[1] > 29 * R), 'with no pause the stretches are as long as they may be');
end;

procedure TestReal(const Dir, Wav, Want: string);
var
  M: TWhisperModel;
  F: TFileStream;
  S, S2: TSamples;
  Err, Got: string;
  I, N: Integer;
begin
  EnsureOnnxRuntime(ExtractFilePath(ParamStr(0)), False, False);
  F := TFileStream.Create(Wav, fmOpenRead or fmShareDenyWrite);
  try
    ExpectTrue(LoadWav(F, S, Err), 'the clip reads: ' + Err);
  finally
    F.Free;
  end;
  M := TWhisperModel.Create(Dir);
  try
    Got := M.Transcribe(S, 'en');
    WriteLn('  heard: ', Got);
    if M.Cached then WriteLn('  (the merged decoder: decoding keeps what it worked out)')
    else WriteLn('  (the plain decoder: every word re-reads the ones before)');
    ExpectTrue(Pos(LowerCase(Want), LowerCase(Got)) > 0, 'the transcript has "' + Want + '"');
    { the same model again, on audio longer than one 30 s window: the
      clip, silence up to 31 s, the clip again -- heard twice }
    N := Length(S);
    SetLength(S2, 31 * WhisperSampleRate + N);
    for I := 0 to High(S2) do S2[I] := 0;
    Move(S[0], S2[0], N * SizeOf(Single));
    Move(S[0], S2[31 * WhisperSampleRate], N * SizeOf(Single));
    Got := LowerCase(M.Transcribe(S2, 'en'));
    I := Pos(LowerCase(Want), Got);
    ExpectTrue((I > 0) and (Pos(LowerCase(Want), Copy(Got, I + Length(Want), MaxInt)) > 0),
      'audio spanning two windows is heard in both: ' + Got);
  finally
    M.Free;
  end;
end;

begin
  Randomize;
  TestWav;
  TestMel;
  TestStatus;
  TestCuts;
  if ParamCount >= 3 then TestReal(ParamStr(1), ParamStr(2), ParamStr(3))
  else WriteLn('  skip: the real transcription (stt_tests <model-dir> <wav> <words>)');
  if Failures = 0 then
    WriteLn('stt_tests: OK')
  else
  begin
    WriteLn('stt_tests: ', Failures, ' failure(s)');
    Halt(1);
  end;
end.
