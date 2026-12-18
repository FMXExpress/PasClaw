program sherpa_tests;

(*
  PasClaw.Sherpa: the catalog, the helper programs' arguments, reading
  what they print, cutting long audio at pauses, and choosing among what
  is downloaded. The helpers themselves are stood in for by shell scripts
  (POSIX only), so no model and no network is needed.

  With SHERPA_E2E_HOME set to a PasClaw home, it also does the real thing
  there: downloads what is missing (the programs, Piper Amy, Moonshine
  tiny), speaks a sentence and checks that listening to it gives the
  sentence back.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  SysUtils, Classes,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Sherpa,
  PasClaw.Sherpa.Text;

procedure Fail_(const Msg: string); begin WriteLn('FAIL: ' + Msg); Halt(1); end;
procedure Check(Cond: Boolean; const Msg: string); begin if not Cond then Fail_(Msg); end;

function TempHome(const Tag: string): string;
begin
  Result := IncludeTrailingPathDelimiter(GetTempDir) + 'pasclaw-sherpa-' + Tag + '-' +
    IntToStr(GetProcessID) + '-' + IntToStr(Random(100000));
  ForceDirectories(Result);
end;

procedure Touch(const Path, Content: string);
var
  F: TFileStream;
begin
  ForceDirectories(ExtractFileDir(Path));
  F := TFileStream.Create(Path, fmCreate);
  try
    if Content <> '' then F.WriteBuffer(Content[1], Length(Content));
  finally
    F.Free;
  end;
end;

function ModelsOf(const Home: string): string;
begin
  Result := Home + '/cache/sherpa-onnx/models/';
end;

procedure TestCatalog;
var
  V: TStringArray;
  It: TSherpaItem;
  I, Kok, Pip: Integer;
begin
  Check(Length(SherpaCatalog(SherpaKindVoice)) = 4, 'four things to speak with');
  Check(Length(SherpaCatalog(SherpaKindListen)) = 3, 'three to listen with');
  Check(Length(SherpaCatalog('')) = 7, 'seven in all');
  Check(SherpaFindItem('Parakeet-V3', It) and (It.Family = 'parakeet'), 'found whatever the case');
  Check(not SherpaFindItem('whisper', It), 'an unknown name');
  V := SherpaVoices;
  Kok := 0; Pip := 0;
  for I := 0 to High(V) do
    if Copy(V[I], 1, 7) = 'kokoro:' then Inc(Kok) else if Copy(V[I], 1, 6) = 'piper:' then Inc(Pip);
  Check((Kok = 28) and (Pip = 3), 'the voices: 28 Kokoro, 3 Piper');
  Check(SherpaVoiceItem('kokoro:af_heart') = 'kokoro', 'a Kokoro voice is in the kokoro model');
  Check(SherpaVoiceItem('Piper:Amy') = 'piper-amy', 'a Piper voice is its own model');
  Check(SherpaVoiceItem('kokoro:nobody') = '', 'a voice Kokoro does not have');
  Check(SherpaVoiceItem('piper:../x') = '', 'not a path');
  Check(SherpaVoiceItem('Wise_Woman') = '', 'another engine''s voice');
  Check(SherpaVoiceItem(SherpaDefaultVoice) <> '', 'the default voice exists');
  WriteLn('  ok: catalog and voices');
end;

procedure TestArgs;
var
  A: TStringList;
begin
  A := TStringList.Create;
  try
    SherpaSpeakArgs('/m', 'kokoro:af_heart', '/t/o.wav', 3, A);
    Check(A.IndexOf('--kokoro-model=/m/kokoro/model.int8.onnx') >= 0, 'kokoro model: ' + A.CommaText);
    Check(A.IndexOf('--sid=3') >= 0, 'af_heart is speaker 3');
    Check(A.IndexOf('--kokoro-lexicon=/m/kokoro/lexicon-us-en.txt') >= 0, 'an American voice, the US lexicon');
    Check(A.IndexOf('--num-threads=3') >= 0, 'threads');
    Check(A.IndexOf('--output-filename=/t/o.wav') >= 0, 'output');
    A.Clear;
    SherpaSpeakArgs('/m', 'kokoro:bm_george', '/t/o.wav', 1, A);
    Check(A.IndexOf('--sid=26') >= 0, 'bm_george is speaker 26');
    Check(A.IndexOf('--kokoro-lexicon=/m/kokoro/lexicon-gb-en.txt') >= 0, 'a British voice, the British lexicon');
    A.Clear;
    SherpaSpeakArgs('/m', 'piper:ryan', '/t/o.wav', 1, A);
    Check(A.IndexOf('--vits-model=/m/piper-ryan/model.onnx') >= 0, 'piper model');
    Check(A.IndexOf('--vits-lexicon=/m/shared/lexicon-en-us.txt') >= 0, 'piper lexicon, shared');
    Check(Pos('sid', A.Text) = 0, 'no speaker for a one-voice model');
    A.Clear;
    SherpaListenArgs('/m', 'moonshine-base', 2, A);
    Check(A.IndexOf('--moonshine-cached-decoder=/m/moonshine-base/cached_decode.int8.onnx') >= 0, 'moonshine');
    Check(A.IndexOf('--tokens=/m/moonshine-base/tokens.txt') >= 0, 'tokens');
    Check(Pos('model-type', A.Text) = 0, 'no model type for moonshine');
    A.Clear;
    SherpaListenArgs('/m', 'parakeet-v3', 2, A);
    Check(A.IndexOf('--encoder=/m/parakeet-v3/encoder.int8.onnx') >= 0, 'parakeet');
    Check(A.IndexOf('--model-type=nemo_transducer') >= 0, 'parakeet is a NeMo transducer');
  finally
    A.Free;
  end;
  WriteLn('  ok: the helper programs'' arguments');
end;

procedure TestParse;
const
  Out1 = 'Started'#10 +
    '{"lang": "", "text": " And so, my fellow Americans.", "timestamps": [0.1], "tokens":[" And"]}'#10 +
    'Real time factor (RTF): 0.9 / 11.0 = 0.08'#10 +
    '{"lang": "", "text": "Ask not \"why\".", "tokens":[]}'#10 +
    '{"text": ""}'#10 + '{not json'#10;
begin
  Check(SherpaParseTranscript(Out1) = 'And so, my fellow Americans. Ask not "why".',
    'every result''s text, in order: ' + SherpaParseTranscript(Out1));
  Check(SherpaParseTranscript('nothing here') = '', 'no result, no text');
  WriteLn('  ok: reading what the listening program prints');
end;

procedure TestChunks;
var
  Pcm: TBytes;
  S: TSherpaIntArray;
  I, Rate: Integer;
  procedure Loud(FromS, ToS: Double);
  var
    K: Integer;
  begin
    for K := Round(FromS * Rate) to Round(ToS * Rate) - 1 do
    begin
      Pcm[K * 2] := $10; Pcm[K * 2 + 1] := $20;
    end;
  end;
begin
  Rate := 8000;
  { 20 s: one stretch }
  SetLength(Pcm, 20 * Rate * 2);
  FillChar(Pcm[0], Length(Pcm), 0);
  S := SherpaChunkStarts(Pcm, Rate, 25);
  Check((Length(S) = 1) and (S[0] = 0), 'short audio is one stretch');
  { 70 s, loud everywhere but for pauses at 20-20.3 s and 41-41.3 s }
  SetLength(Pcm, 70 * Rate * 2);
  FillChar(Pcm[0], Length(Pcm), 0);
  Loud(0, 20); Loud(20.3, 41); Loud(41.3, 70);
  S := SherpaChunkStarts(Pcm, Rate, 25);
  Check(Length(S) >= 3, 'long audio is cut');
  Check((S[1] >= 20 * Rate) and (S[1] <= Round(20.3 * Rate)),
    Format('the first cut is in the pause at 20 s: %.2f', [S[1] / Rate]));
  Check((S[2] >= 41 * Rate) and (S[2] <= Round(41.3 * Rate)),
    Format('the second in the pause at 41 s: %.2f', [S[2] / Rate]));
  for I := 1 to High(S) do
    Check((S[I] > S[I - 1]) and (S[I] - S[I - 1] <= 25 * Rate), 'no stretch is longer than asked');
  Check(Length(Pcm) div 2 - S[High(S)] <= 25 * Rate, 'nor the last');
  WriteLn('  ok: long audio is cut at pauses');
end;

{$IFDEF UNIX}
procedure Script(const Path, Body: string);
begin
  Touch(Path, '#!/bin/sh'#10 + Body + #10);
  FpChmod(Path, &755);
end;

procedure TestHelpers;
var
  Home, Rt, Err, Text, Wav: string;
  M: TMemoryStream;
  O: TJsonObject;
  S: AnsiString;
  Pcm: TBytes;
  F: TFileStream;
  I: Integer;
begin
  Home := TempHome('h');
  Rt := TempHome('rt');
  SherpaTestRuntimeDir := '';
  Check(SherpaPickVoice(Home, 'kokoro:af_heart') = '', 'nothing downloaded, no voice');
  Check(SherpaPickModel(Home, '') = '', 'nor a model');
  Check(not SherpaRuntimePresent(Home), 'nor the programs');

  { Piper Ryan and Moonshine tiny "downloaded" }
  Touch(ModelsOf(Home) + 'piper-ryan/model.onnx', 'x');
  Touch(ModelsOf(Home) + 'piper-ryan/tokens.txt', 'x');
  Check(not SherpaItemPresent(Home, 'piper-ryan'), 'not present without the shared lexicon');
  Touch(ModelsOf(Home) + 'shared/lexicon-en-us.txt', 'x');
  Check(SherpaItemPresent(Home, 'piper-ryan'), 'present with every file');
  Check(not SherpaItemPresent(Home, 'piper-amy'), 'another voice is not');
  Check(SherpaPickVoice(Home, 'kokoro:af_heart') = 'piper:ryan', 'a voice not downloaded falls back to one that is');
  Check(SherpaPickVoice(Home, 'PIPER:ryan') = 'piper:ryan', 'the wanted one when it is there');
  Touch(ModelsOf(Home) + 'moonshine-tiny/preprocess.onnx', 'x');
  Touch(ModelsOf(Home) + 'moonshine-tiny/encode.int8.onnx', 'x');
  Touch(ModelsOf(Home) + 'moonshine-tiny/uncached_decode.int8.onnx', 'x');
  Touch(ModelsOf(Home) + 'moonshine-tiny/cached_decode.int8.onnx', 'x');
  Touch(ModelsOf(Home) + 'moonshine-tiny/tokens.txt', 'x');
  Check(SherpaPickModel(Home, 'parakeet-v3') = 'moonshine-tiny', 'the model that is there');

  { stand-in programs: the voice one writes its arguments as the "audio",
    the listening one prints one result per file it was given }
  Script(Rt + '/sherpa-onnx-offline-tts',
    'for a in "$@"; do case "$a" in --output-filename=*) out="${a#--output-filename=}";; esac; last="$a"; done'#10 +
    'printf "RIFFxxxxWAVE%s|%s|pad-pad-pad-pad-pad-pad-pad-pad-pad" "$*" "$last" > "$out"');
  Script(Rt + '/sherpa-onnx-offline',
    'n=0; for a in "$@"; do case "$a" in --*) ;; *) n=$((n+1)); echo "{\"text\": \" part $n\"}";; esac; done; echo "RTF 0.1"');
  SherpaTestRuntimeDir := Rt;
  Check(SherpaRuntimePresent(Home), 'the programs, from PASCLAW_SHERPA_DIR');

  M := TMemoryStream.Create;
  try
    Check(SherpaSpeak(Home, 'piper:ryan', '-- a dash first, then 2', M, Err), 'speaking: ' + Err);
    SetString(S, PAnsiChar(M.Memory), M.Size);
    Check(Pos('--vits-model=' + ModelsOf(Home) + 'piper-ryan/model.onnx', string(S)) > 0, 'the model was passed: ' + string(S));
    Check(Pos('|a dash first, then two|', string(S)) > 0, 'the text is the last argument, made sayable, and cannot be read as an option: ' + string(S));
    M.Clear;
    Check(not SherpaSpeak(Home, 'kokoro:af_heart', 'hi', M, Err) and (Pos('not downloaded', Err) > 0),
      'a voice that is not downloaded: ' + Err);
  finally
    M.Free;
  end;

  { 60 s of sound: Moonshine gets it in stretches, in one run }
  SetLength(Pcm, 60 * 8000 * 2);
  for I := 0 to High(Pcm) do Pcm[I] := (I * 7) and $3F;
  Wav := Home + '/long.wav';
  F := TFileStream.Create(Wav, fmCreate);
  try
    S := 'RIFF'#0#0#0#0'WAVEfmt '#16#0#0#0#1#0#1#0#$40#$1F#0#0#$80#$3E#0#0#2#0#16#0'data';
    F.WriteBuffer(S[1], Length(S));
    I := Length(Pcm);
    F.WriteBuffer(I, 4);
    F.WriteBuffer(Pcm[0], Length(Pcm));
  finally
    F.Free;
  end;
  Check(SherpaTranscribe(Home, 'moonshine-tiny', Wav, Text, Err), 'listening: ' + Err);
  Check(Text = 'part 1 part 2 part 3', 'a minute goes to Moonshine as three stretches, joined in order: ' + Text);
  Check(not SherpaTranscribe(Home, 'parakeet-v3', Wav, Text, Err) and (Pos('not downloaded', Err) > 0),
    'a model that is not downloaded');

  { a helper that fails says why }
  Script(Rt + '/sherpa-onnx-offline', 'echo "model file is broken" >&2; exit 3');
  Check(not SherpaTranscribe(Home, 'moonshine-tiny', Wav, Text, Err) and (Pos('model file is broken', Err) > 0),
    'a failing program''s last words are the reason: ' + Err);

  O := TJsonObject.Create;
  try
    SherpaStatusInto(O, Home, SherpaKindVoice);
    Check(Pos('piper-ryan', O.ToJSON) > 0, 'status lists the voices');
    Check(Pos('parakeet', O.ToJSON) = 0, 'and only the voices');
    Check(O.GetBool('runtime', False), 'the programs are there');
  finally
    O.Free;
  end;
  SherpaTestRuntimeDir := '';
  WriteLn('  ok: speaking and listening through the helper programs; fallbacks; errors');
end;
{$ENDIF}

procedure TestSayable;
var
  Dir, P: string;
  Lex: TStringList;
  procedure Says(const Input, Want: string);
  var
    Got: string;
  begin
    Got := SherpaSayable(Input, Lex);
    if Got <> Want then Fail_(Format('"%s" should be said "%s", not "%s"', [Input, Want, Got]));
  end;
begin
  Check(NumberWords(0) = 'zero', 'zero');
  Check(NumberWords(37) = 'thirty seven', '37');
  Check(NumberWords(100) = 'one hundred', '100');
  Check(NumberWords(1234567) = 'one million two hundred thirty four thousand five hundred sixty seven', '1234567');
  Check(NumberWords(1000000000000) = 'one trillion', 'a trillion');
  Check(OrdinalWords(1) = 'first', '1st');
  Check(OrdinalWords(22) = 'twenty second', '22nd');
  Check(OrdinalWords(30) = 'thirtieth', '30th');
  Check(OrdinalWords(100) = 'one hundredth', '100th');
  Check(OrdinalWords(113) = 'one hundred thirteenth', '113th');

  Dir := TempHome('lex');
  P := Dir + '/lex.txt';
  Touch(P, '# a comment'#10 +
    'pas || p a s'#10'claw || k l o'#10'the || th e'#10'build || b i l d'#10'grid || g r i d'#10 +
    'rocket || r o k e t'#10'server || s e r v e r'#10'readme || r e a d m e'#10'example || e g'#10 +
    'john || j o n'#10'john''s || j o n z'#10'it || i t'#10'its || i t s'#10'is || i z'#10 +
    'see || s i'#10'on || o n'#10'snake || s n e k'#10'case || k e s'#10'in || i n'#10);
  Lex := SherpaLexiconWords(P);
  Check((Lex <> nil) and (Lex.Count = 19), 'the lexicon''s words are read');
  Check(SherpaLexiconWords(P) = Lex, 'and kept');
  Check(SherpaLexiconWords(Dir + '/none.txt') = nil, 'no file, no lexicon');

  { numbers }
  Says('the build is 37', 'the build is thirty seven');
  Says('2.5', 'two point five');
  Says('1,234,567', 'one million two hundred thirty four thousand five hundred sixty seven');
  Says('$15', 'fifteen dollars');
  Says('$1', 'one dollar');
  Says('$2.50', 'two point five zero dollars');
  Says('50%', 'fifty percent');
  Says('in 2026', 'in twenty twenty six');
  Says('in 1900', 'in nineteen hundred');
  Says('in 2005', 'in two thousand five');
  Says('in 1905', 'in nineteen oh five');
  Says('3rd', 'third');
  Says('the 21st', 'the twenty first');
  Says('3:45', 'three forty five');
  Says('9:00', 'nine o''clock');
  Says('9:05', 'nine oh five');
  Says('007', 'zero zero seven');
  Says('1.2.3', 'one dot two dot three');
  Says('it is 3.', 'it is three.');
  Says('#4', 'number four');
  Says('it is -5', 'it is minus five');
  Says('-2.5', 'minus two point five');
  Says('(-3)', 'minus three');
  Says('3-5', 'three five');
  Says('in-5', 'in five');
  { words the lexicon lacks }
  Says('PasClaw', 'Pas Claw');
  Says('gridrocket', 'grid rocket');
  Says('rockets', 'rocket');
  Says('builds in cases', 'build in case');
  Says('building', 'build');
  Says('snakes', 'snake');
  Says('HTTPServer', 'H T T P Server');
  Says('JSON', 'J S O N');
  Says('xqzv', 'X Q Z V');
  Says('John''s build', 'John''s build');
  Says('the build''s', 'the build');
  Says('the build', 'the build');
  { marks }
  Says('see README.md', 'see README dot M D');
  Says('snake_case', 'snake case');
  Says('on/in', 'on slash in');
  Says('it, e.g. the build.', 'it, for example the build.');
  Says('i.e. the build', 'that is the build');
  Says('CPUs', 'C P U');
  Says('  the   build !', 'the build!');
  { no lexicon: the numbers still }
  Lex := nil;
  Says('PasClaw has 2 builds', 'PasClaw has two builds');
  WriteLn('  ok: numbers written out; unknown words broken up or spelled; marks said or dropped');
end;

procedure TestCollect;
var
  Src, Dest: string;
begin
  Src := TempHome('whl');
  Dest := TempHome('rtd');
  Touch(Src + '/a/data/bin/sherpa-onnx-offline', 'p1');
  Touch(Src + '/a/data/bin/sherpa-onnx-offline-tts', 'p2');
  Touch(Src + '/a/data/bin/sherpa-onnx-vad', 'no');
  Touch(Src + '/lib/libonnxruntime.so', 'l1');
  Touch(Src + '/lib/libsherpa-onnx-c-api.so', 'no');
  Check(SherpaCollect(Src, Dest, True) = 2, 'the two programs are found at any depth');
  Check(FileExists(Dest + '/sherpa-onnx-offline-tts') and not FileExists(Dest + '/sherpa-onnx-vad'), 'and only those');
  { the library download failed last time; this attempt starts over }
  Check(SherpaCollect(Src, Dest, True) = 2, 'programs already in place still count: a second attempt is not refused');
  Check(SherpaCollect(Src, Dest, False) = 1, 'the library');
  Check(FileExists(Dest + '/libonnxruntime.so') and not FileExists(Dest + '/libsherpa-onnx-c-api.so'), 'only onnxruntime');
  Check(not FileExists(Dest + '/libonnxruntime.so.part'), 'no .part left');
  WriteLn('  ok: unpacking the programs: found at any depth, and an attempt after a failed one goes through');
end;

procedure TestMirror;
begin
  SherpaTestMirror := '';
  Check(SherpaMirrored('https://huggingface.co/a/b') = 'https://huggingface.co/a/b', 'no mirror, the URL itself');
  SherpaTestMirror := 'http://127.0.0.1:9/';
  Check(SherpaMirrored('https://huggingface.co/a/b') = 'http://127.0.0.1:9/huggingface.co/a/b', 'under the mirror');
  SherpaTestMirror := '';
  WriteLn('  ok: the download mirror');
end;

procedure WaitDownload(const Home, Name: string);
var
  O, D: TJsonObject;
  Err, Last, Step: string;
  T: Integer;
begin
  if SherpaItemPresent(Home, Name) and SherpaRuntimePresent(Home) then Exit;
  Check(SherpaDownloadStart(Home, Name, Err), 'starting the download of ' + Name + ': ' + Err);
  Last := '';
  for T := 0 to 3600 do
  begin
    Sleep(500);
    O := TJsonObject.Create;
    try
      SherpaStatusInto(O, Home, '');
      D := O.ChildObject('download');
      try
        Step := D.GetStr('step', '');
        if Step <> Last then begin WriteLn('    ', Name, ': ', Step); Last := Step; end;
        if D.GetStr('error', '') <> '' then Fail_('download of ' + Name + ': ' + D.GetStr('error', ''));
        if not D.GetBool('active', True) then Break;
      finally
        D.Free;
      end;
    finally
      O.Free;
    end;
  end;
  Check(SherpaItemPresent(Home, Name), Name + ' is there after its download');
end;

procedure TestReal(const Home: string);
const
  Said = 'The build passed on the first try.';
var
  M: TMemoryStream;
  Err, Text, Wav: string;
  T0: TDateTime;
begin
  WaitDownload(Home, 'piper-amy');
  WaitDownload(Home, 'moonshine-tiny');
  Check(SherpaRuntimePresent(Home), 'the programs are there');
  Wav := Home + '/said.wav';
  M := TMemoryStream.Create;
  try
    T0 := Now;
    Check(SherpaSpeak(Home, 'piper:amy', Said, M, Err), 'speaking for real: ' + Err);
    WriteLn(Format('    spoke %d bytes of audio in %.1f s', [M.Size, (Now - T0) * 86400]));
    M.SaveToFile(Wav);
  finally
    M.Free;
  end;
  T0 := Now;
  Check(SherpaTranscribe(Home, 'moonshine-tiny', Wav, Text, Err), 'listening for real: ' + Err);
  WriteLn(Format('    heard "%s" in %.1f s', [Text, (Now - T0) * 86400]));
  Check(Pos('build passed on the first try', LowerCase(Text)) > 0, 'what was said is what was heard: ' + Text);
  WriteLn('  ok: for real: downloaded, spoke with Piper, heard it back with Moonshine');
end;

begin
  Randomize;
  TestCatalog;
  TestArgs;
  TestParse;
  TestChunks;
  TestMirror;
  TestCollect;
  TestSayable;
  {$IFDEF UNIX}
  TestHelpers;
  {$ENDIF}
  if GetEnvironmentVariable('SHERPA_E2E_HOME') <> '' then
    TestReal(GetEnvironmentVariable('SHERPA_E2E_HOME'));
  WriteLn('PASS');
end.
