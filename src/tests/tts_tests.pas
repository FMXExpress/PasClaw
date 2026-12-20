program tts_tests;
(*
  Pins PasClaw.TTS's pure parts: what a reply becomes before it is read
  aloud (SpeakableText), the Replicate request it is sent in, how a
  prediction answer is read, and what the status says for each setting.

  The route and the call to Replicate are tts_e2e.py's.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes, PasClaw.Config, PasClaw.JSON, PasClaw.TTS, PasClaw.TTS.Windows;

var
  Failures: Integer = 0;

procedure ExpectStr(const Got, Want, Msg: string);
begin
  if Got <> Want then
  begin
    WriteLn('FAIL: ' + Msg + ' -- got "' + Got + '", want "' + Want + '"');
    Inc(Failures);
  end;
end;

procedure ExpectTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then
  begin
    WriteLn('FAIL: ' + Msg);
    Inc(Failures);
  end;
end;

function Say(const Md: string): string;
var
  Cut: Boolean;
begin
  Result := SpeakableText(Md, TTSMaxChars, Cut);
end;

procedure TestText;
var
  Cut: Boolean;
  Long_, Got: string;
  I: Integer;
begin
  ExpectStr(Say('Hello there.'), 'Hello there.', 'plain text');
  ExpectStr(Say('## Result'#10#10'The build **passed**.'), 'Result. The build passed.', 'heading and bold');
  ExpectStr(Say('See [the log](https://example.com/a?b=1) now.'), 'See the log now.', 'a link keeps its words');
  ExpectStr(Say('![chart](https://example.com/c.png) Done.'), 'Done.', 'an image is left out');
  ExpectStr(Say('Open https://example.com/x/y?z=1 please'), 'Open link please.', 'a bare URL is said as "link"');
  ExpectStr(Say('Before'#10'```pascal'#10'WriteLn(1);'#10'```'#10'After'), 'Before. Code omitted. After.', 'a code block');
  ExpectStr(Say('~~~'#10'x'#10'~~~'), 'Code omitted.', 'a tilde fence');
  ExpectStr(Say('- one'#10'- two: `make test`'), 'one. two: make test.', 'list items and code ticks');
  ExpectStr(Say('> quoted *words*'), 'quoted words.', 'a quote');
  ExpectStr(Say('| a | b |'#10'|---|:--|'#10'| 1 | 2 |'), 'a   b. 1   2.', 'a table: the rule line goes');
  ExpectStr(Say('call my_function_name and _stress_ it'), 'call my_function_name and stress it.', 'underscores in a name stay');
  ExpectStr(Say('Line one'#13#10'Line two!'), 'Line one. Line two!', 'CRLF, and a line that ends itself');
  ExpectStr(Say('   '#10#10), '', 'nothing to say');
  ExpectStr(Say('```'#10'only code'#10'```'), 'Code omitted.', 'only code');
  (* the tool lines the chat shows as cards: never read out, name or args.
     UTF-8 bytes, as the gateway's text holds them under FPC. *)
  ExpectStr(Say('Let me look.'#10#10#$E2#$8F#$BA' shell_exec(ls -la /etc)'#10 +
                '  '#$E2#$8E#$BF' 42 lines'#10#10'There are 42 files.'),
            'Let me look. There are 42 files.', 'a tool call and its result are left out');
  ExpectStr(Say(#$E2#$8F#$BA' web_fetch({"url":"https://x"})'#10#$E2#$9C#$97' 404'#10'It is gone.'),
            'It is gone.', 'a failed tool call is left out');
  ExpectStr(Say(#$E2#$8F#$BA' fs_read(README.md)'#10#$E2#$8E#$BF' 10 lines'), '', 'a reply of only tool lines says nothing');

  Long_ := '';
  for I := 1 to 400 do Long_ := Long_ + 'This is sentence number ' + IntToStr(I) + '. ';
  Got := SpeakableText(Long_, 1000, Cut);
  ExpectTrue(Cut, 'a long reply is reported cut');
  ExpectTrue((Length(Got) <= 1000) and (Length(Got) > 600), 'cut near the cap: ' + IntToStr(Length(Got)));
  ExpectTrue(Got[Length(Got)] = '.', 'cut at the end of a sentence: "' + Copy(Got, Length(Got) - 20, 21) + '"');
  SpeakableText('short', 1000, Cut);
  ExpectTrue(not Cut, 'a short reply is not cut');
end;

procedure TestRequest;
var
  O, Inp: TJsonObject;
begin
  O := TJsonObject.Parse(ReplicateRequestJSON('He said "hi"' + #10 + 'ok', 'Calm_Woman'));
  try
    Inp := O.ChildObject('input');
    ExpectTrue(Inp <> nil, 'the request has an input');
    if Inp <> nil then
    try
      ExpectStr(Inp.GetStr('text'), 'He said "hi"' + #10 + 'ok', 'text survives JSON');
      ExpectStr(Inp.GetStr('voice_id'), 'Calm_Woman', 'voice_id');
      ExpectStr(Inp.GetStr('audio_format'), 'mp3', 'audio_format');
    finally
      Inp.Free;
    end;
  finally
    O.Free;
  end;
end;

procedure TestPrediction;
var
  St, OutURL, Poll, Err: string;
begin
  ExpectTrue(ParsePrediction('{"id":"a","status":"succeeded","output":"https://x/y.mp3","urls":{"get":"https://api/p/a"}}',
    St, OutURL, Poll, Err), 'a finished prediction parses');
  ExpectStr(St, 'succeeded', 'status');
  ExpectStr(OutURL, 'https://x/y.mp3', 'output as a string');
  ExpectStr(Poll, 'https://api/p/a', 'the poll URL');

  ExpectTrue(ParsePrediction('{"status":"succeeded","output":["https://x/1.mp3","https://x/2.mp3"]}',
    St, OutURL, Poll, Err), 'output as a list parses');
  ExpectStr(OutURL, 'https://x/1.mp3', 'output as a list: the first');

  ExpectTrue(ParsePrediction('{"status":"processing","output":null,"urls":{"get":"https://api/p/b"}}',
    St, OutURL, Poll, Err), 'an unfinished prediction parses');
  ExpectStr(St + '|' + OutURL + '|' + Poll, 'processing||https://api/p/b', 'unfinished: no output, a poll URL');

  ExpectTrue(ParsePrediction('{"status":"failed","error":"bad input"}', St, OutURL, Poll, Err), 'a failure parses');
  ExpectStr(St + '|' + Err, 'failed|bad input', 'a failure carries its error');

  ExpectTrue(ParsePrediction('{"title":"Unauthenticated","detail":"no token","status":401}', St, OutURL, Poll, Err)
             or (Err = 'no token'), 'an API refusal gives its detail');
  ExpectStr(Err, 'no token', 'the refusal''s detail');

  ExpectTrue(not ParsePrediction('<html>bad gateway</html>', St, OutURL, Poll, Err), 'not JSON is not a prediction');
  ExpectTrue(not ParsePrediction('{}', St, OutURL, Poll, Err), 'an empty object is not a prediction');
end;

procedure TestDarianSpeak;
var
  T: TTTSConfig;
  A, B: TMemoryStream;
  Mime, Err: string;
  Status: Integer;
begin
  T := Default(TTTSConfig);
  T.Engine := 'darian';
  T.DarianVoice := 'pico';
  A := TMemoryStream.Create;
  B := TMemoryStream.Create;
  try
    ExpectTrue(Speak(T, 'Hello there.', '', A, Mime, Err, Status), 'darian speaks: ' + Err);
    ExpectStr(Mime, 'audio/wav', 'darian answers a WAV');
    ExpectTrue((Status = 200) and (A.Size > 44 + 24000), 'darian: a second or so of audio');
    (* the tool lines a reply carries are never read: the same words with
       and without them are the same audio (the voice is deterministic) *)
    ExpectTrue(Speak(T, 'Hello there.'#10 + {$IFDEF FPC}#$E2#$8F#$BA{$ELSE}#$23FA{$ENDIF} +
      ' shell_exec(ls -la)'#10 + {$IFDEF FPC}#$E2#$8E#$BF{$ELSE}#$23BF{$ENDIF} + ' 12 files', '', B, Mime, Err, Status),
      'darian speaks a reply with tool lines: ' + Err);
    ExpectTrue((A.Size = B.Size) and CompareMem(A.Memory, B.Memory, A.Size), 'tool lines are not spoken');
    A.Clear;
    ExpectTrue(not Speak(T, 'Привет, как дела? Это не английский.', '', A, Mime, Err, Status) and
      (Status = 400) and (Pos('English', Err) > 0), 'darian refuses text that is not English, and says why');
    T.DarianVoice := '';
    A.Clear;
    ExpectTrue(Speak(T, 'Hello there.', 'pico', A, Mime, Err, Status) and (A.Size = B.Size),
      'a darian voice asked for in the request is used');
  finally
    A.Free;
    B.Free;
  end;
end;

procedure TestStatus;
var
  T: TTTSConfig;
  S: TTTSStatus;
  HadEnv: Boolean;
begin
  HadEnv := GetEnvironmentVariable('REPLICATE_API_TOKEN') <> '';
  T := Default(TTTSConfig);
  if not HadEnv then
  begin
    S := TTSStatusOf(T);
    (* nothing set up at all, and no Windows voices: the Darian voice built in *)
    ExpectTrue(S.Available and (S.Engine = 'darian') and (S.Reason = ''),
      'no key, nothing set up: the built-in darian voice');
    ExpectStr(S.Voice, 'clear', 'darian''s default voice');
    T.Engine := 'replicate';
    S := TTSStatusOf(T);
    ExpectTrue((not S.Available) and (S.Engine = 'off') and (Pos('Replicate API key', S.Reason) > 0),
      'replicate chosen with no key: unavailable, with the reason, and no fallback');
    ExpectStr(S.Voice, TTSDefaultVoice, 'the default voice');
    T.Engine := '';
    T.ReplicateAPIKey := '${NOT_SET_ANYWHERE}';
    ExpectTrue(not TTSStatusOf(T).HasKey, 'an unresolved ${VAR} marker is no key');
  end;
  T.ReplicateAPIKey := 'r8_x';
  T.Voice := 'Deep_Voice_Man';
  S := TTSStatusOf(T);
  ExpectTrue(S.Available and (S.Engine = 'replicate') and (S.KeySource = 'config.json') and (S.Reason = ''),
    'a key: replicate, from config.json');
  ExpectStr(S.Voice, 'Deep_Voice_Man', 'the configured voice');
  T.Engine := 'off';
  S := TTSStatusOf(T);
  ExpectTrue((not S.Available) and (Pos('turned off', S.Reason) > 0) and S.HasKey, 'off wins over a key');
  T.Engine := 'Replicate';
  ExpectTrue(TTSStatusOf(T).Available, 'the engine name is not case-sensitive');
  T.Engine := 'piper';
  S := TTSStatusOf(T);
  ExpectTrue((not S.Available) and (Pos('piper', S.Reason) > 0), 'an engine this build lacks says so');
  ExpectTrue(Pos('r8_x', TTSStatusJSON(T)) = 0, 'the status JSON never carries the key');

  { Windows voices, pretended: this test does not run on Windows }
  SetLength(TTSTestWindowsVoices, 2);
  TTSTestWindowsVoices[0] := 'Microsoft David Desktop - English (United States)';
  TTSTestWindowsVoices[1] := 'Microsoft Zira Desktop - English (United States)';
  TTSTestWindows := 1;
  T := Default(TTTSConfig);
  T.ReplicateAPIKey := 'r8_x';
  S := TTSStatusOf(T);
  ExpectTrue(S.Available and (S.Engine = 'replicate'), 'automatic with a key: replicate, even where Windows has voices');
  T.Engine := 'windows';
  S := TTSStatusOf(T);
  ExpectTrue(S.Available and (S.Engine = 'windows'), 'windows chosen: windows, key or not');
  ExpectStr(S.Voice, TTSTestWindowsVoices[0], 'no Windows voice named: the first installed');
  T.WindowsVoice := 'microsoft zira desktop - english (united states)';
  ExpectStr(TTSStatusOf(T).Voice, TTSTestWindowsVoices[1], 'a named Windows voice, whatever its case');
  T.WindowsVoice := 'Microsoft Nobody';
  ExpectStr(TTSStatusOf(T).Voice, TTSTestWindowsVoices[0], 'a Windows voice that is not installed: the first one');
  ExpectTrue((Pos('"windows_available" : true', TTSStatusJSON(T)) > 0) and (Pos('Zira', TTSStatusJSON(T)) > 0) and
             (Pos('"sends_to" : ""', TTSStatusJSON(T)) > 0), 'the status JSON lists the Windows voices and sends nothing anywhere');
  if not HadEnv then
  begin
    T := Default(TTTSConfig);
    S := TTSStatusOf(T);
    ExpectTrue(S.Available and (S.Engine = 'windows'), 'automatic with no key where Windows has voices: windows');
    T.Engine := 'replicate';
    S := TTSStatusOf(T);
    ExpectTrue((not S.Available) and (Pos('Replicate API key', S.Reason) > 0), 'replicate chosen with no key does not fall back to Windows');
  end;
  TTSTestWindows := 2;
  T := Default(TTTSConfig);
  T.Engine := 'windows';
  S := TTSStatusOf(T);
  ExpectTrue((not S.Available) and (Pos('runs on', S.Reason) > 0), 'windows chosen where there are none says so');
  T.ReplicateAPIKey := 'r8_x';
  ExpectTrue(not TTSStatusOf(T).Available, 'windows chosen where there are none does not fall back to replicate');
  TTSTestWindows := 0;

  { darian: built in, chosen or automatic }
  T := Default(TTTSConfig);
  T.Engine := 'darian';
  T.ReplicateAPIKey := 'r8_x';
  S := TTSStatusOf(T);
  ExpectTrue(S.Available and (S.Engine = 'darian') and (S.Voice = 'clear'), 'darian chosen: darian, key or not');
  T.DarianVoice := 'Pico';
  ExpectStr(TTSStatusOf(T).Voice, 'pico', 'a darian voice, whatever its case');
  T.DarianVoice := 'nobody';
  ExpectStr(TTSStatusOf(T).Voice, 'clear', 'a darian voice there is not: clear');
  ExpectTrue((Pos('"darian_available" : true', TTSStatusJSON(T)) > 0) and (Pos('"pico"', TTSStatusJSON(T)) > 0) and
             (Pos('"sends_to" : ""', TTSStatusJSON(T)) > 0) and (Pos('"darian"', TTSStatusJSON(T)) > 0),
    'the status JSON lists the darian voices and engine, and sends nothing anywhere');
  TestDarianSpeak;
end;

(* What is handed to Windows' synthesiser is UTF-16 made from the UTF-8
   PasClaw carries, not a code-page reading of its bytes. *)
procedure TestWide;
var
  W: WideString;
  S: string;
begin
  S := 'caf' + #$C3#$A9 + ' ' + #$E6#$97#$A5#$E6#$9C#$AC;     { "cafe" with e-acute, then two CJK characters }
  W := TTSToWide(S);
  ExpectTrue(Length(W) = 7, 'seven characters, not eleven bytes: ' + IntToStr(Length(W)));
  ExpectTrue((Length(W) = 7) and (Ord(W[4]) = $E9) and (Ord(W[6]) = $65E5) and (Ord(W[7]) = $672C),
    'e-acute is U+00E9 and the CJK characters are theirs');
  ExpectStr(TTSFromWide(W), S, 'and back to the same UTF-8');
  ExpectStr(TTSFromWide(TTSToWide('plain ASCII')), 'plain ASCII', 'ASCII is untouched');
end;

begin
  TestWide;
  TestText;
  TestRequest;
  TestPrediction;
  TestStatus;
  if Failures = 0 then
    WriteLn('tts_tests: OK')
  else
  begin
    WriteLn('tts_tests: ', Failures, ' failure(s)');
    Halt(1);
  end;
end.
