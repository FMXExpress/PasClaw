program darian_wer_tests;
(*
  Can the Darian voice be understood? PasClaw's own Whisper listens.

  Ten Harvard sentences are said by the pico and clear voices, each WAV is
  transcribed by local Whisper (PasClaw.STT, the same code as POST
  /v1/stt), and the word error rate of each voice is printed and held to a
  ceiling: a port that went wrong somewhere makes speech no listener gets.

  Opt-in (make test-darian-wer): it needs a Whisper model and the ONNX
  Runtime under a PasClaw home's cache, and skips when there is none.

    darian_wer_tests [home] [model]

  home   PASCLAW_HOME by default; model tiny.en by default (DARIAN_WER_MODEL).
  DARIAN_WER_DOWNLOAD=1 downloads the model first (as setup › Voice does).
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, Math, PasClaw.Logger, PasClaw.JSON, PasClaw.Config, PasClaw.STT, PasClaw.Whisper, PasClaw.TTS.Darian;

const
  Sentences: array[0..9] of string = (
    'The birch canoe slid on the smooth planks.',
    'Glue the sheet to the dark blue background.',
    'It''s easy to tell the depth of a well.',
    'These days a chicken leg is a rare dish.',
    'Rice is often served in round bowls.',
    'The juice of lemons makes fine punch.',
    'The box was thrown beside the parked truck.',
    'The hogs were fed chopped corn and garbage.',
    'Four hours of steady work faced us.',
    'A large size in stockings is hard to sell.');
  { what a voice may get wrong, at most, before the port is called broken }
  Ceiling = 0.25;

function Words(const S: string): TStringList;
var
  I: Integer;
  W: string;
  C: Char;
begin
  Result := TStringList.Create;
  W := '';
  for I := 1 to Length(S) + 1 do
  begin
    if I <= Length(S) then C := S[I] else C := ' ';
    if CharInSet(C, ['a'..'z', 'A'..'Z', '0'..'9', '''']) then
      W := W + LowerCase(C)
    else if W <> '' then
    begin
      Result.Add(W);
      W := '';
    end;
  end;
end;

{ word-level edit distance }
function Errors(Ref, Hyp: TStringList): Integer;
var
  D: array of array of Integer;
  I, J, Cost: Integer;
begin
  SetLength(D, Ref.Count + 1, Hyp.Count + 1);
  for I := 0 to Ref.Count do D[I][0] := I;
  for J := 0 to Hyp.Count do D[0][J] := J;
  for I := 1 to Ref.Count do
    for J := 1 to Hyp.Count do
    begin
      if Ref[I - 1] = Hyp[J - 1] then Cost := 0 else Cost := 1;
      D[I][J] := Min(Min(D[I - 1][J] + 1, D[I][J - 1] + 1), D[I - 1][J - 1] + Cost);
    end;
  Result := D[Ref.Count][Hyp.Count];
end;

var
  Home, Model, Err, Text, Voice: string;
  S: TSTTConfig;
  T: TTTSConfig;
  V, I, Status, Tries, Wrong, Total: Integer;
  Wav: TBytes;
  Audio: TMemoryStream;
  Ref, Hyp: TStringList;
  Wer: Double;
  Failed: Boolean;
begin
  SetLogLevel(llWarn);
  Home := GetEnvironmentVariable('PASCLAW_HOME');
  if ParamCount >= 1 then Home := ParamStr(1);
  Model := GetEnvironmentVariable('DARIAN_WER_MODEL');
  if ParamCount >= 2 then Model := ParamStr(2);
  if Model = '' then Model := 'tiny.en';
  if Home = '' then Home := IncludeTrailingPathDelimiter(GetEnvironmentVariable('HOME')) + '.pasclaw';
  if not WhisperModelUsable(STTModelDir(Home, Model), Err) and (GetEnvironmentVariable('DARIAN_WER_DOWNLOAD') = '1') then
  begin
    WriteLn('darian_wer_tests: downloading Whisper ' + Model + ' into ' + Home);
    if not STTDownloadStart(Home, Model, Err) then
    begin
      WriteLn('darian_wer_tests: ' + Err);
      Halt(1);
    end;
    Tries := 0;
    repeat
      Sleep(1000);
      Inc(Tries);
      Status := Ord(JsonReadBool(STTStatusJSON(S, T, Home), 'downloading', False));
    until WhisperModelUsable(STTModelDir(Home, Model), Err) or ((Status = 0) and (Tries > 5)) or (Tries > 1800);
  end;
  if not WhisperModelUsable(STTModelDir(Home, Model), Err) then
  begin
    WriteLn('darian_wer_tests: skipped -- no Whisper ' + Model + ' under ' + Home +
      ' (download it in setup, or run with DARIAN_WER_DOWNLOAD=1)');
    Halt(0);
  end;
  S := Default(TSTTConfig);
  S.Engine := 'whisper';
  S.Model := Model;
  S.Language := 'en';
  T := Default(TTTSConfig);
  Failed := False;
  for V := 0 to 1 do
  begin
    if V = 0 then Voice := DarianVoicePico else Voice := DarianVoiceClear;
    Wrong := 0;
    Total := 0;
    for I := 0 to High(Sentences) do
    begin
      if not DarianSpeak(Sentences[I], Voice, 1, DarianDefaultSeed, Wav, Err) then
      begin
        WriteLn('FAIL: ' + Voice + ' could not say "' + Sentences[I] + '": ' + Err);
        Halt(1);
      end;
      Audio := TMemoryStream.Create;
      try
        Audio.WriteBuffer(Wav[0], Length(Wav));
        Audio.Position := 0;
        if not Transcribe(S, T, Home, Audio, 'audio/wav', 'en', Text, Err, Status) then
        begin
          WriteLn('darian_wer_tests: skipped -- Whisper could not run here: ' + Err);
          Halt(0);
        end;
      finally
        Audio.Free;
      end;
      Ref := Words(Sentences[I]);
      Hyp := Words(Text);
      try
        Inc(Wrong, Errors(Ref, Hyp));
        Inc(Total, Ref.Count);
      finally
        Ref.Free;
        Hyp.Free;
      end;
      WriteLn(Format('  %-5s %s', [Voice, Trim(Text)]));
    end;
    Wer := Wrong / Max(1, Total);
    WriteLn(Format('%s: word error rate %.1f%% (%d of %d words, Whisper %s)', [Voice, 100 * Wer, Wrong, Total, Model]));
    if Wer > Ceiling then
    begin
      WriteLn(Format('FAIL: %s is not understood well enough (over %.0f%%)', [Voice, 100 * Ceiling]));
      Failed := True;
    end;
  end;
  if Failed then Halt(1);
  WriteLn('darian_wer_tests: all passed');
end.
