program client_voice_live_tests;
(*
  PasClaw.Client.VoiceLive and PasClaw.Client.VoiceLiveWire: Studio's live
  voice conversation (Gemini's Live API) without the UI.

    - SHA-1 and Sec-WebSocket-Accept on the published vectors;
    - WebSocket addresses, the opening request and the server's answer;
    - frames out (masked, three length forms) read back by this test's own
      code, and frames in (fragments, a ping between them, the long forms,
      a byte at a time, a close, a broken stream) through TLiveWsReader;
    - POST /v1/voice/live's answer, the address with its token, GET
      /v1/tts's live.available;
    - the messages: setup, microphone audio, and every serverContent part a
      conversation uses;
    - the audio: 48 kHz to 16 kHz as the web averages it, PCM bytes back
      to samples;
    - TLiveSession, the conversation: the button's phases, a turn heard and
      answered and kept, speaking over the answer, the button while it
      speaks, a close before and after it started, goAway, Stop;
    - TLiveLink against a stand-in Live API server in this process (its
      framing written here, not taken from the unit): the handshake with
      the token, setup first, microphone audio in, a scripted answer out
      (a transcription split over two frames with a ping between, 24 kHz
      audio, turnComplete), the pong, and the server's close; a refused
      handshake (the normal conversation is used); and Finish.

  Google is never called.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, SyncObjs,
  IdTCPServer, IdContext, IdIOHandler, IdGlobal,
  PasClaw.Crypto.HMAC,
  PasClaw.Client.Voice,
  PasClaw.Client.VoiceLive,
  PasClaw.Client.VoiceLiveWire;

var
  Failures: Integer = 0;
  Checks: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  Inc(Checks);
  if not Cond then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Msg);
  end;
end;

procedure CheckEq(const Got, Want, Msg: string);
begin
  Inc(Checks);
  if Got <> Want then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Msg, ': got "', Got, '", want "', Want, '"');
  end;
end;

procedure CheckInt(Got, Want: Int64; const Msg: string);
begin
  CheckEq(IntToStr(Got), IntToStr(Want), Msg);
end;

function Bytes(const S: string): TBytes;
begin
  Result := StringToBytes(S);
end;

function Hex(const B: TBytes): string;
begin
  Result := BytesToHexLower(B);
end;

{ ---- this test's own server-side framing ---- }

function ServerFrame(Fin: Boolean; Opcode: Integer; const Payload: TBytes): TBytes;
var
  N, H, I: Integer;
begin
  N := Length(Payload);
  if N < 126 then H := 2 else if N < 65536 then H := 4 else H := 10;
  SetLength(Result, H + N);
  Result[0] := Opcode and 15;
  if Fin then Result[0] := Result[0] or $80;
  if N < 126 then
    Result[1] := N
  else if N < 65536 then
  begin
    Result[1] := 126;
    Result[2] := N shr 8;
    Result[3] := N and 255;
  end
  else
  begin
    Result[1] := 127;
    for I := 0 to 7 do
      Result[2 + I] := Byte(Int64(N) shr (8 * (7 - I)));
  end;
  if N > 0 then
    Move(Payload[0], Result[H], N);
end;

(* A client frame read by hand: FIN, opcode, the mask bit, the payload
   unmasked. Used is how many bytes it took; False when B is short. *)
function ReadClientFrame(const B: TBytes; out Fin: Boolean; out Op: Integer;
  out Masked: Boolean; out Payload: TBytes; out Used: Integer): Boolean;
var
  N: Int64;
  H, I: Integer;
  M: array[0..3] of Byte;
begin
  Result := False;
  if Length(B) < 2 then Exit;
  Fin := (B[0] and $80) <> 0;
  Op := B[0] and 15;
  Masked := (B[1] and $80) <> 0;
  N := B[1] and $7F;
  H := 2;
  if N = 126 then
  begin
    if Length(B) < 4 then Exit;
    N := (B[2] shl 8) or B[3];
    H := 4;
  end
  else if N = 127 then
  begin
    if Length(B) < 10 then Exit;
    N := 0;
    for I := 0 to 7 do N := (N shl 8) or B[2 + I];
    H := 10;
  end;
  if Masked then
  begin
    if Length(B) < H + 4 then Exit;
    for I := 0 to 3 do M[I] := B[H + I];
    Inc(H, 4);
  end;
  if Length(B) < H + N then Exit;
  SetLength(Payload, N);
  for I := 0 to N - 1 do
    if Masked then Payload[I] := B[H + I] xor M[I and 3] else Payload[I] := B[H + I];
  Used := H + N;
  Result := True;
end;

{ ---- the pieces ---- }

procedure TestSha1;
begin
  CheckEq(Hex(LiveSha1(nil)), 'da39a3ee5e6b4b0d3255bfef95601890afd80709', 'sha1 of nothing');
  CheckEq(Hex(LiveSha1(Bytes('abc'))), 'a9993e364706816aba3e25717850c26c9cd0d89d', 'sha1 abc');
  CheckEq(Hex(LiveSha1(Bytes('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'))),
    '84983e441c3bd26ebaae4aa1f95129e5e54670f1', 'sha1 of two blocks');
  { RFC 6455 section 1.3 }
  CheckEq(LiveWsAccept('dGhlIHNhbXBsZSBub25jZQ=='), 's3pPLMBiTxaQ9kYGzzhZRbK+xOo=',
    'the RFC''s Sec-WebSocket-Accept');
end;

procedure TestUrls;
var
  Sec: Boolean;
  Host, Res: string;
  Port: Integer;
begin
  Check(LiveParseWsUrl('wss://generativelanguage.googleapis.com/ws/google.ai.x?access_token=a%2Fb',
    Sec, Host, Port, Res), 'Google''s address');
  Check(Sec, 'wss is secure');
  CheckEq(Host, 'generativelanguage.googleapis.com', 'host');
  CheckInt(Port, 443, 'wss port');
  CheckEq(Res, '/ws/google.ai.x?access_token=a%2Fb', 'resource keeps the query');
  Check(LiveParseWsUrl('ws://127.0.0.1:8123/live', Sec, Host, Port, Res), 'ws with a port');
  Check(not Sec, 'ws is not secure');
  CheckInt(Port, 8123, 'ws port');
  CheckEq(Res, '/live', 'ws resource');
  Check(LiveParseWsUrl('ws://host?x=1', Sec, Host, Port, Res), 'query with no path');
  CheckEq(Res, '/?x=1', 'query with no path: resource');
  CheckInt(Port, 80, 'ws default port');
  Check(LiveParseWsUrl('ws://[::1]:9/p', Sec, Host, Port, Res), 'IPv6');
  CheckEq(Host, '::1', 'IPv6 host');
  CheckInt(Port, 9, 'IPv6 port');
  Check(not LiveParseWsUrl('https://example.com/x', Sec, Host, Port, Res), 'https is not a WebSocket');
  Check(not LiveParseWsUrl('ws://:80/x', Sec, Host, Port, Res), 'no host');
  Check(not LiveParseWsUrl('ws://h:99999/x', Sec, Host, Port, Res), 'port out of range');
end;

procedure TestHandshake;
var
  Req, Err, Good: string;
begin
  Req := LiveWsRequest('127.0.0.1', 8123, False, '/ws?access_token=t', 'dGhlIHNhbXBsZSBub25jZQ==');
  Check(Pos('GET /ws?access_token=t HTTP/1.1'#13#10, Req) = 1, 'request line');
  Check(Pos('Host: 127.0.0.1:8123'#13#10, Req) > 0, 'Host with the port');
  Check(Pos('Upgrade: websocket'#13#10, Req) > 0, 'Upgrade');
  Check(Pos('Connection: Upgrade'#13#10, Req) > 0, 'Connection');
  Check(Pos('Sec-WebSocket-Version: 13'#13#10, Req) > 0, 'version');
  Check(Copy(Req, Length(Req) - 3, 4) = #13#10#13#10, 'ends with an empty line');
  Req := LiveWsRequest('example.com', 443, True, '/', 'k');
  Check(Pos('Host: example.com'#13#10, Req) > 0, 'Host without the default port');
  Good := 'HTTP/1.1 101 Switching Protocols'#13#10'Upgrade: websocket'#13#10 +
    'Connection: Upgrade'#13#10'Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo='#13#10#13#10;
  Check(LiveWsCheckAnswer(Good, 'dGhlIHNhbXBsZSBub25jZQ==', Err), 'a good answer: ' + Err);
  Check(not LiveWsCheckAnswer(Good, 'another key', Err), 'the wrong accept');
  Check(Pos('Sec-WebSocket-Accept', Err) > 0, 'the wrong accept says so');
  Check(not LiveWsCheckAnswer('HTTP/1.1 403 Forbidden'#13#10#13#10, 'k', Err), '403');
  Check(Pos('403', Err) > 0, '403 says the code: ' + Err);
  Check(not LiveWsCheckAnswer(StringReplace(Good, 'Upgrade: websocket', 'Upgrade: h2c', []),
    'dGhlIHNhbXBsZSBub25jZQ==', Err), 'no websocket upgrade');
  Check(not LiveWsCheckAnswer('garbage', 'k', Err), 'not HTTP');
  Check(Length(LiveWsNewKey) = 24, 'a key is 16 bytes in base64');
end;

procedure TestFramesOut;
var
  P, F, Got: TBytes;
  Fin, Masked: Boolean;
  Op, Used, I: Integer;
  Mask: TBytes;
  N: Integer;
const
  Sizes: array[0..3] of Integer = (5, 125, 200, 70000);
begin
  SetLength(Mask, 4);
  Mask[0] := $11; Mask[1] := $22; Mask[2] := $33; Mask[3] := $44;
  for N in Sizes do
  begin
    SetLength(P, N);
    for I := 0 to N - 1 do P[I] := Byte(I * 7);
    F := LiveWsFrame(WsText, P, Mask);
    Check(ReadClientFrame(F, Fin, Op, Masked, Got, Used), 'frame of ' + IntToStr(N) + ' reads');
    Check(Fin and Masked, 'FIN and masked, ' + IntToStr(N));
    CheckInt(Op, WsText, 'text opcode, ' + IntToStr(N));
    CheckInt(Used, Length(F), 'whole frame used, ' + IntToStr(N));
    Check((Length(Got) = N) and ((N = 0) or (CompareMem(@Got[0], @P[0], N))), 'payload back, ' + IntToStr(N));
    { masked on the wire: not the payload in the clear }
    if N >= 5 then
      Check(F[Length(F) - N] <> P[0], 'masked on the wire, ' + IntToStr(N));
  end;
  CheckInt(LiveWsFrame(WsText, nil, Mask)[1], $80, 'empty: mask bit, length 0');
  P := LiveWsClosePayload(1000, 'done');
  CheckEq(Hex(P), '03e8' + Hex(Bytes('done')), 'close payload');
end;

procedure TestFramesIn;
var
  R: TLiveWsReader;
  F: TLiveWsFrame;
  All, One: TBytes;
  I, Code: Integer;
  Big: TBytes;
  Reason: string;

  procedure Add(const B: TBytes);
  var
    N: Integer;
  begin
    N := Length(All);
    SetLength(All, N + Length(B));
    if Length(B) > 0 then Move(B[0], All[N], Length(B));
  end;

begin
  R := TLiveWsReader.Create;
  try
    R.Feed(ServerFrame(True, WsText, Bytes('{"setupComplete":{}}')),
      Length(ServerFrame(True, WsText, Bytes('{"setupComplete":{}}'))));
    Check(R.Next(F), 'one text frame');
    CheckInt(F.Opcode, WsText, 'text');
    CheckEq(LiveText(F.Data), '{"setupComplete":{}}', 'its text');
    Check(not R.Next(F), 'nothing more');
  finally
    R.Free;
  end;

  { a message in three fragments with a ping between, a long form each,
    fed a byte at a time }
  All := nil;
  SetLength(Big, 300);
  for I := 0 to High(Big) do Big[I] := Ord('a') + I mod 26;
  Add(ServerFrame(False, WsBinary, Bytes('{"x":"')));
  Add(ServerFrame(True, WsPing, Bytes('p1')));
  Add(ServerFrame(False, WsContinuation, Big));
  SetLength(One, 70000);
  for I := 0 to High(One) do One[I] := Ord('z');
  Add(ServerFrame(True, WsContinuation, One));
  Add(ServerFrame(True, WsClose, LiveWsClosePayload(1001, 'going away')));
  R := TLiveWsReader.Create;
  try
    I := 0;
    while (I < Length(All)) do
    begin
      SetLength(One, 1);
      One[0] := All[I];
      R.Feed(One, 1);
      Inc(I);
      if I = 12 then
      begin
        Check(R.Next(F), 'the ping comes out between the fragments');
        CheckInt(F.Opcode, WsPing, 'ping');
        CheckEq(LiveText(F.Data), 'p1', 'ping payload');
      end;
    end;
    Check(R.Next(F), 'the joined message');
    CheckInt(F.Opcode, WsBinary, 'the first fragment''s opcode');
    CheckInt(Length(F.Data), 6 + 300 + 70000, 'all three fragments');
    CheckEq(Copy(LiveText(F.Data), 1, 8), '{"x":"ab', 'fragments in order');
    Check(R.Next(F), 'the close');
    CheckInt(F.Opcode, WsClose, 'close');
    LiveWsCloseOf(F.Data, Code, Reason);
    CheckInt(Code, 1001, 'close code');
    CheckEq(Reason, 'going away', 'close reason');
    CheckEq(R.Error, '', 'no error');
  finally
    R.Free;
  end;

  R := TLiveWsReader.Create;
  try
    One := ServerFrame(True, WsContinuation, Bytes('x'));
    R.Feed(One, Length(One));
    Check(not R.Next(F), 'a continuation with nothing to continue');
    Check(R.Error <> '', 'is an error');
  finally
    R.Free;
  end;
end;

procedure TestOffer;
var
  O: TLiveOffer;
begin
  Check(LiveParseOffer(200, '{"token":"auth_tokens/abc","url":"wss://g.example/ws/x",' +
    '"model":"gemini-live-1","voice":"Kore","setup":{"model":"models/gemini-live-1"},' +
    '"input_rate":16000,"output_rate":24000}', O), 'a token');
  CheckEq(O.Token, 'auth_tokens/abc', 'token');
  CheckEq(O.Url, 'wss://g.example/ws/x', 'url');
  CheckEq(O.Voice, 'Kore', 'voice');
  Check(Pos('"model"', O.Setup) > 0, 'setup kept as JSON');
  CheckInt(O.OutputRate, 24000, 'output rate');
  CheckEq(LiveConnectUrl(O), 'wss://g.example/ws/x?access_token=auth_tokens%2Fabc', 'token in the query');
  O.Url := 'ws://h/x?a=1';
  O.Token := 'a b+c';
  CheckEq(LiveConnectUrl(O), 'ws://h/x?a=1&access_token=a%20b%2Bc', 'second parameter, escaped');
  Check(not LiveParseOffer(503, '{"error":"Live conversation is not turned on (tts.live)."}', O), '503');
  CheckEq(O.Error, 'Live conversation is not turned on (tts.live).', 'the gateway''s reason');
  Check(not LiveParseOffer(502, 'Bad gateway', O), '502 with no JSON');
  CheckEq(O.Error, 'the gateway answered 502', '502 reason');
  Check(not LiveParseOffer(0, 'connection refused', O), 'no answer');
  CheckEq(O.Error, 'the gateway did not answer', 'no answer reason');
  Check(not LiveParseOffer(200, '{"url":"wss://x"}', O), 'no token');
  CheckEq(O.Error, 'the gateway gave no token', 'no token reason');
  Check(LiveParseOffer(200, '{"token":"t","url":"ws://x"}', O), 'rates default');
  CheckInt(O.OutputRate, LiveOutputRate, 'default output rate');
  Check(LiveAvailable('{"available":true,"live":{"available":true,"model":"m"}}'), 'live available');
  Check(not LiveAvailable('{"available":true,"live":{"available":false}}'), 'live off');
  Check(not LiveAvailable('{"available":true}'), 'an older gateway');
  Check(not LiveAvailable('nope'), 'not JSON');
end;

procedure TestMessages;
var
  M: TLiveMessage;
  Pcm: TBytes;
  S: string;
begin
  CheckEq(LiveSetupMessage(''), '{"setup":{}}', 'empty setup');
  CheckEq(LiveSetupMessage('{"model":"m"}'), '{"setup":{"model":"m"}}', 'setup');
  SetLength(Pcm, 4);
  Pcm[0] := 1; Pcm[1] := 2; Pcm[2] := 3; Pcm[3] := 4;
  S := LiveAudioMessage(Pcm);
  CheckEq(S, '{"realtimeInput":{"audio":{"data":"AQIDBA==","mimeType":"audio/pcm;rate=16000"}}}', 'audio message');
  Check(LiveParseMessage('{"setupComplete":{}}', 24000, M), 'setupComplete parses');
  Check(M.SetupComplete and not M.Content, 'setupComplete');
  Check(LiveParseMessage('{"goAway":{"timeLeft":"10s"}}', 24000, M) and M.GoAway, 'goAway');
  Check(LiveParseMessage('{"serverContent":{"inputTranscription":{"text":"Hel"},' +
    '"outputTranscription":{"text":"Hi"},"modelTurn":{"parts":[{"inlineData":' +
    '{"data":"AQIDBA==","mimeType":"audio/pcm;rate=24000"}},{"text":"x"},' +
    '{"inlineData":{"data":"AQI="}}]},"interrupted":true,"generationComplete":true,' +
    '"turnComplete":true}}', 22050, M), 'serverContent parses');
  Check(M.Content, 'content');
  CheckEq(M.Heard, 'Hel', 'input transcription');
  CheckEq(M.Said, 'Hi', 'output transcription');
  Check(M.ModelTurn, 'modelTurn');
  CheckInt(Length(M.Audio), 2, 'two audio parts, the text part skipped');
  CheckInt(Length(M.Audio[0].Data), 4, 'first part bytes');
  CheckInt(M.Audio[0].Rate, 24000, 'rate from mimeType');
  CheckInt(M.Audio[1].Rate, 22050, 'default rate');
  Check(M.Interrupted and M.TurnComplete and M.GenerationComplete, 'flags');
  Check(not LiveParseMessage('not json', 24000, M), 'not JSON');
  CheckInt(LiveMimeRate('audio/pcm;rate=16000', 1), 16000, 'mime rate');
  CheckInt(LiveMimeRate('audio/pcm', 7), 7, 'mime with no rate');
  CheckInt(LiveMimeRate('audio/pcm;RATE=8000', 7), 8000, 'any case');
end;

procedure TestAudio;
var
  S, Back: TVoiceSamples;
  B: TBytes;
  I: Integer;
begin
  SetLength(S, 6);
  S[0] := 3; S[1] := 6; S[2] := 9; S[3] := -300; S[4] := -300; S[5] := -303;
  B := LivePcm16k(S, 6, 48000);
  CheckInt(Length(B), 4, '48 kHz to 16 kHz: a third as many samples');
  Back := LivePcmSamples(B);
  CheckInt(Back[0], 6, 'averaged');
  CheckInt(Back[1], -301, 'averaged, negative');
  B := LivePcm16k(S, 6, 16000);
  CheckEq(Hex(B), '0300' + '0600' + '0900' + 'd4fe' + 'd4fe' + 'd1fe', '16 kHz as it is, little-endian');
  Back := LivePcmSamples(B);
  for I := 0 to 5 do
    CheckInt(Back[I], S[I], 'round trip ' + IntToStr(I));
  CheckInt(Length(LivePcm16k(S, 0, 48000)), 0, 'nothing');
  CheckInt(Length(LivePcm16k(S, 2, 44100)), 0, 'shorter than one output sample');
  SetLength(B, 4800);
  CheckInt(LivePcmMs(B, 24000), 100, '2400 samples at 24 kHz');
end;

{ ---- the conversation ---- }

function Loud(N: Integer): TVoiceSamples;
var
  I: Integer;
begin
  SetLength(Result, N);
  for I := 0 to N - 1 do
    if I mod 2 = 0 then Result[I] := 9000 else Result[I] := -9000;
end;

function Soft(N: Integer): TVoiceSamples;
var
  I: Integer;
begin
  SetLength(Result, N);
  for I := 0 to N - 1 do
    if I mod 2 = 0 then Result[I] := 1500 else Result[I] := -1500;
end;

function Quiet(N: Integer): TVoiceSamples;
begin
  SetLength(Result, N);
  FillChar(Result[0], N * SizeOf(SmallInt), 0);
end;

function Msg(const Json: string): TLiveMessage;
begin
  if not LiveParseMessage(Json, 24000, Result) then
    raise Exception.Create('bad test JSON: ' + Json);
end;

function Kinds(const A: TLiveActions): string;
const
  Names: array[TLiveActionKind] of string = ('phase', 'turn', 'play', 'hush', 'commit',
    'notice', 'fallback', 'ended');
  PNames: array[TLivePhase] of string = ('off', 'connect', 'listen', 'hear', 'speak');
var
  I: Integer;
begin
  Result := '';
  for I := 0 to High(A) do
  begin
    if Result <> '' then Result := Result + ' ';
    Result := Result + Names[A[I].Kind];
    if A[I].Kind = laPhase then Result := Result + ':' + PNames[A[I].Phase];
  end;
end;

function Find(const A: TLiveActions; K: TLiveActionKind): Integer;
var
  I: Integer;
begin
  for I := 0 to High(A) do
    if A[I].Kind = K then Exit(I);
  Result := -1;
end;

const
  Audio100 = '{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"data":"AAAAAA==","mimeType":"audio/pcm;rate=24000"}}]}}}';

procedure TestSession;
var
  L: TLiveSession;
  A: TLiveActions;
  S: string;
  I: Integer;
begin
  L := TLiveSession.Create;
  try
    L.Start(24000);
    CheckEq(Kinds(L.Take), 'phase:connect', 'start: connecting');
    CheckEq(L.Opened('{"model":"m"}'), '{"setup":{"model":"m"}}', 'setup first');
    CheckEq(L.Mic(Loud(1600), 1600, 16000), '', 'nothing is sent before setupComplete');
    L.Take;
    L.Message(Msg('{"setupComplete":{}}'));
    Check(L.Ready, 'ready');
    CheckEq(Kinds(L.Take), 'phase:listen', 'listening');
    S := L.Mic(Loud(1600), 1600, 16000);
    Check(Pos('"realtimeInput"', S) = 2, 'audio sent once ready');
    CheckEq(Kinds(L.Take), 'phase:hear', 'speech heard');
    for I := 1 to 24 do
      L.Mic(Quiet(1600), 1600, 16000);
    CheckEq(Kinds(L.Take), '', 'still hearing at 2.4 s of quiet');
    L.Mic(Quiet(1600), 1600, 16000);
    CheckEq(Kinds(L.Take), 'phase:listen', 'listening again after 2.5 s of quiet');
    S := L.Mic(Loud(4800), 4800, 48000);
    Check(Pos(LiveAudioMessage(LivePcm16k(Loud(4800), 4800, 48000)), S) = 1, 'resampled before sending');
    L.Take;

    { a turn: heard, answered aloud, kept }
    L.Message(Msg('{"serverContent":{"inputTranscription":{"text":"What time"}}}'));
    L.Message(Msg('{"serverContent":{"inputTranscription":{"text":" is it?"}}}'));
    A := L.Take;
    CheckEq(Kinds(A), 'turn turn', 'two pieces heard');
    CheckEq(A[1].User, 'What time is it?', 'what was said so far');
    L.Message(Msg(Audio100));
    A := L.Take;
    CheckEq(Kinds(A), 'play phase:speak', 'the answer plays');
    { the speaker heard back by the microphone is not sent as speech;
      someone speaking up is }
    CheckEq(L.Mic(Soft(1600), 1600, 16000), LiveAudioMessage(LivePcm16k(Quiet(1600), 1600, 16000)),
      'a soft block while it speaks goes as silence');
    CheckEq(L.Mic(Loud(1600), 1600, 16000), LiveAudioMessage(LivePcm16k(Loud(1600), 1600, 16000)),
      'a loud block while it speaks goes as it is');
    L.Take;
    CheckInt(A[0].Rate, 24000, 'at 24 kHz');
    CheckInt(Length(A[0].Audio), 4, 'its bytes');
    L.Message(Msg('{"serverContent":{"outputTranscription":{"text":"It is noon."}}}'));
    A := L.Take;
    CheckEq(A[0].Reply, 'It is noon.', 'the answer''s words');
    CheckEq(A[0].User, 'What time is it?', 'with what was said');
    L.Message(Msg('{"serverContent":{"generationComplete":true}}'));
    CheckEq(Kinds(L.Take), '', 'generationComplete alone changes nothing');
    L.Message(Msg('{"serverContent":{"turnComplete":true}}'));
    A := L.Take;
    CheckEq(Kinds(A), 'commit', 'turnComplete keeps the turn; still speaking while it plays');
    CheckEq(A[0].User + '|' + A[0].Reply, 'What time is it?|It is noon.', 'the kept turn');
    L.Drained;
    CheckEq(Kinds(L.Take), 'phase:listen', 'played out: listening');
    L.Message(Msg('{"serverContent":{"turnComplete":true}}'));
    CheckEq(Kinds(L.Take), '', 'an empty turnComplete keeps nothing');

    { spoken over }
    L.Message(Msg('{"serverContent":{"inputTranscription":{"text":"Tell me a story"}}}'));
    L.Message(Msg(Audio100));
    L.Message(Msg('{"serverContent":{"outputTranscription":{"text":"Once upon"}}}'));
    L.Take;
    L.Message(Msg('{"serverContent":{"interrupted":true}}'));
    A := L.Take;
    CheckEq(Kinds(A), 'hush commit phase:listen', 'interrupted: stop, keep, listen');
    CheckEq(A[1].Reply, 'Once upon', 'kept with what was answered so far');
    L.Message(Msg('{"serverContent":{"turnComplete":true}}'));
    CheckEq(Kinds(L.Take), '', 'the turnComplete after an interruption closes nothing');
    L.Message(Msg('{"serverContent":{"inputTranscription":{"text":"Stop"}}}'));
    L.Message(Msg('{"serverContent":{"turnComplete":true}}'));
    A := L.Take;
    Check(Find(A, laCommit) >= 0, 'the next turn is kept again');
    { what is said over an answer starts the next turn: the interruption's
      turnComplete does not close it half heard }
    L.Message(Msg(Audio100));
    L.Take;
    L.Message(Msg('{"serverContent":{"interrupted":true}}'));
    L.Take;
    L.Message(Msg('{"serverContent":{"inputTranscription":{"text":"Wait, no"}}}'));
    L.Message(Msg('{"serverContent":{"turnComplete":true}}'));
    CheckEq(Kinds(L.Take), 'turn', 'heard, not kept yet');
    L.Message(Msg('{"serverContent":{"outputTranscription":{"text":"Sure."}}}'));
    L.Message(Msg('{"serverContent":{"turnComplete":true}}'));
    A := L.Take;
    I := Find(A, laCommit);
    Check(I >= 0, 'kept with its answer');
    if I >= 0 then
      CheckEq(A[I].User + '|' + A[I].Reply, 'Wait, no|Sure.', 'the whole turn');

    { the button while it speaks: the rest of that answer is not played }
    L.Message(Msg(Audio100));
    L.Take;
    Check(L.Press, 'Press while speaking is handled');
    CheckEq(Kinds(L.Take), 'hush phase:listen', 'stops and listens');
    L.Message(Msg(Audio100));
    CheckEq(Kinds(L.Take), '', 'the rest of the answer is dropped');
    L.Message(Msg('{"serverContent":{"turnComplete":true}}'));
    L.Take;
    L.Message(Msg(Audio100));
    CheckEq(Kinds(L.Take), 'play phase:speak', 'the next answer plays');
    { an answer already all sent: the next one is not silenced }
    L.Message(Msg('{"serverContent":{"turnComplete":true}}'));
    L.Take;
    Check(L.Press, 'Press after it was all sent');
    L.Take;
    L.Message(Msg(Audio100));
    CheckEq(Kinds(L.Take), 'play phase:speak', 'the following answer is heard');
    L.Drained;
    L.Take;
    Check(not L.Press, 'Press while listening: the caller ends it');

    L.Message(Msg('{"goAway":{}}'));
    A := L.Take;
    CheckEq(Kinds(A), 'notice', 'goAway');
    Check(Pos('Google', A[0].Text) > 0, 'goAway says so');

    { ended by the server with a turn half heard: kept }
    L.Message(Msg('{"serverContent":{"inputTranscription":{"text":"And"}}}'));
    L.Take;
    L.Closed('session expired');
    A := L.Take;
    CheckEq(Kinds(A), 'hush commit ended', 'closed after it started');
    CheckEq(A[1].User, 'And', 'the half-heard turn');
    CheckEq(A[2].Text, 'session expired', 'why');
    Check(L.Phase = lpOff, 'off');
    L.Closed('again');
    CheckEq(Kinds(L.Take), '', 'nothing after it is off');

    { closed before setupComplete: the normal conversation }
    L.Start(0);
    CheckInt(L.OutRate, LiveOutputRate, 'default output rate');
    L.Take;
    L.Closed('the server answered 403 instead of opening the WebSocket');
    A := L.Take;
    CheckEq(Kinds(A), 'fallback', 'fallback before it started');
    Check(Pos('403', A[0].Text) > 0, 'with the reason');

    { Stop keeps what was said }
    L.Start(24000);
    L.Message(Msg('{"setupComplete":{}}'));
    L.Message(Msg('{"serverContent":{"outputTranscription":{"text":"Half"}}}'));
    L.Take;
    L.Stop;
    A := L.Take;
    CheckEq(Kinds(A), 'hush commit phase:off', 'Stop: hush, keep, off');
    CheckEq(A[1].Reply, 'Half', 'kept');
    CheckEq(L.Mic(Loud(1600), 1600, 16000), '', 'off: nothing is sent');
  finally
    L.Free;
  end;
end;

{ ---- the stand-in Live API server ---- }

type
  TStandIn = class
  public
    Server: TIdTCPServer;
    Lock: TCriticalSection;
    Refuse: Boolean;
    Path, Setup, Log: string;
    AudioIn, Pongs: Integer;
    GotClose: Boolean;
    constructor Create;
    destructor Destroy; override;
    function Port: Integer;
    procedure Execute(AContext: TIdContext);
  end;

constructor TStandIn.Create;
begin
  inherited Create;
  Lock := TCriticalSection.Create;
  Server := TIdTCPServer.Create(nil);
  Server.DefaultPort := 0;
  with Server.Bindings.Add do
  begin
    IP := '127.0.0.1';
    Port := 0;
  end;
  Server.OnExecute := Execute;
  Server.Active := True;
end;

destructor TStandIn.Destroy;
begin
  Server.Active := False;
  Server.Free;
  Lock.Free;
  inherited;
end;

function TStandIn.Port: Integer;
begin
  Result := Server.Bindings[0].Port;
end;

function ToId(const B: TBytes): TIdBytes;
begin
  SetLength(Result, Length(B));
  if Length(B) > 0 then Move(B[0], Result[0], Length(B));
end;

procedure TStandIn.Execute(AContext: TIdContext);
var
  IO: TIdIOHandler;
  Line, Key, First: string;
  Buf: TBytes;
  Chunk: TIdBytes;
  Fin, Masked: Boolean;
  Op, Used, N, Ext: Integer;
  Need: Int64;
  Payload: TBytes;
  Answered: Boolean;

  procedure SendServer(Fin: Boolean; Op: Integer; const S: string);
  begin
    IO.Write(ToId(ServerFrame(Fin, Op, Bytes(S))));
  end;

begin
  IO := AContext.Connection.IOHandler;
  First := IO.ReadLn;
  Key := '';
  repeat
    Line := IO.ReadLn;
    if SameText(Copy(Line, 1, 18), 'Sec-WebSocket-Key:') then
      Key := Trim(Copy(Line, 19, MaxInt));
  until Line = '';
  Lock.Acquire;
  Path := Copy(First, 5, Pos(' HTTP/', First) - 5);
  Lock.Release;
  if Refuse then
  begin
    IO.Write('HTTP/1.1 403 Forbidden'#13#10'Content-Length: 0'#13#10#13#10);
    AContext.Connection.Disconnect;
    Exit;
  end;
  IO.Write('HTTP/1.1 101 Switching Protocols'#13#10'Upgrade: websocket'#13#10 +
    'Connection: Upgrade'#13#10'Sec-WebSocket-Accept: ' + LiveWsAccept(Key) + #13#10#13#10);
  Answered := False;
  while AContext.Connection.Connected do
  begin
    { one client frame, read here by hand: the head, then the rest }
    SetLength(Chunk, 0);
    IO.ReadBytes(Chunk, 2, False);
    Need := Chunk[1] and $7F;
    if Need = 126 then Ext := 2 else if Need = 127 then Ext := 8 else Ext := 0;
    if (Chunk[1] and $80) <> 0 then Inc(Ext, 4);
    if Ext > 0 then IO.ReadBytes(Chunk, Ext, True);
    if Need = 126 then
      Need := (Chunk[2] shl 8) or Chunk[3]
    else if Need = 127 then
    begin
      Need := 0;
      for N := 0 to 7 do Need := (Need shl 8) or Chunk[2 + N];
    end;
    if Need > 0 then IO.ReadBytes(Chunk, Need, True);
    SetLength(Buf, Length(Chunk));
    Move(Chunk[0], Buf[0], Length(Chunk));
    if not ReadClientFrame(Buf, Fin, Op, Masked, Payload, Used) then
      Exit;
    Lock.Acquire;
    try
      if not Masked then Log := Log + ' unmasked';
      case Op of
        WsText:
          if Setup = '' then
            Setup := LiveText(Payload)
          else if Pos('"realtimeInput"', LiveText(Payload)) > 0 then
            Inc(AudioIn);
        WsPong:
          Inc(Pongs);
        WsClose:
          GotClose := True;
      end;
    finally
      Lock.Release;
    end;
    if (Op = WsText) and (AudioIn = 0) and (Pos('"setup"', LiveText(Payload)) = 2) then
      { setupComplete in a binary frame: the page reads both }
      IO.Write(ToId(ServerFrame(True, WsBinary, Bytes('{"setupComplete":{}}'))));
    if (AudioIn >= 3) and not Answered then
    begin
      Answered := True;
      SendServer(True, WsText, '{"serverContent":{"inputTranscription":{"text":"Hello"}}}');
      { 2400 samples of 24 kHz PCM: 4800 bytes }
      SetLength(Payload, 4800);
      FillChar(Payload[0], 4800, 1);
      SendServer(True, WsText, '{"serverContent":{"modelTurn":{"parts":[{"inlineData":{"data":"' +
        BytesToBase64(Payload) + '","mimeType":"audio/pcm;rate=24000"}}]}}}');
      SendServer(False, WsText, '{"serverContent":{"outputTranscription":');
      SendServer(True, WsPing, 'are you there');
      SendServer(True, WsContinuation, '{"text":"Hi there"}}}');
      SendServer(True, WsText, '{"serverContent":{"turnComplete":true}}');
      IO.Write(ToId(ServerFrame(True, WsClose, LiveWsClosePayload(1000, 'bye'))));
    end;
    if Op = WsClose then
    begin
      AContext.Connection.Disconnect;
      Exit;
    end;
  end;
end;

procedure TestLink;
var
  G: TStandIn;
  Link: TLiveLink;
  L: TLiveSession;
  Ev: TLiveLinkEvents;
  A: TLiveActions;
  M: TLiveMessage;
  I, J, Sent, Played, Commits: Integer;
  T0: QWord;
  Ended, Fell, Opened: Boolean;
  User, Reply, Why, Out: string;
begin
  G := TStandIn.Create;
  L := TLiveSession.Create;
  try
    L.Start(24000);
    Link := TLiveLink.Create('ws://127.0.0.1:' + IntToStr(G.Port) +
      '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained' +
      '?access_token=tok%2F1', L.Opened('{"model":"models/gemini-live-1"}'));
    Sent := 0;
    Played := 0;
    Commits := 0;
    Ended := False;
    Opened := False;
    T0 := GetTickCount64;
    while (GetTickCount64 - T0 < 10000) and not Ended do
    begin
      Ev := Link.Poll;
      for I := 0 to High(Ev) do
        case Ev[I].Kind of
          lkOpen: Opened := True;
          lkMessage:
            if LiveParseMessage(Ev[I].Text, L.OutRate, M) then
              L.Message(M);
          lkClosed:
            L.Closed(Ev[I].Text);
        end;
      { the microphone, a block a tick }
      if L.Ready and (Sent < 5) then
      begin
        Out := L.Mic(Loud(1600), 1600, 16000);
        if (Out <> '') and Link.Send(Out) then
          Inc(Sent);
      end;
      A := L.Take;
      for J := 0 to High(A) do
        case A[J].Kind of
          laPlay: Inc(Played, Length(A[J].Audio));
          laCommit:
            begin
              Inc(Commits);
              User := A[J].User;
              Reply := A[J].Reply;
            end;
          laEnded:
            begin
              Ended := True;
              Why := A[J].Text;
            end;
        end;
      Sleep(20);
    end;
    Check(Opened, 'the link opened');
    Check(Ended, 'the conversation ended when the server closed');
    CheckEq(Why, 'bye', 'the server''s reason');
    G.Lock.Acquire;
    try
      CheckEq(G.Path, '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained' +
        '?access_token=tok%2F1', 'the stand-in saw the path and the token');
      CheckEq(G.Setup, '{"setup":{"model":"models/gemini-live-1"}}', 'setup came first');
      Check(G.AudioIn >= 3, 'microphone audio reached it: ' + IntToStr(G.AudioIn));
      CheckInt(G.Pongs, 1, 'the ping was answered');
      CheckEq(G.Log, '', 'every client frame was masked');
    finally
      G.Lock.Release;
    end;
    CheckInt(Played, 4800, 'the answer''s audio');
    CheckInt(Commits, 1, 'one turn kept');
    CheckEq(User, 'Hello', 'what was heard');
    CheckEq(Reply, 'Hi there', 'what was answered, across two frames');
    LiveRetire(Link);
    Check(Link = nil, 'retired');

    { refused: the normal conversation is used }
    G.Refuse := True;
    L.Start(24000);
    Link := TLiveLink.Create('ws://127.0.0.1:' + IntToStr(G.Port) + '/ws', L.Opened(''));
    Fell := False;
    Why := '';
    T0 := GetTickCount64;
    while (GetTickCount64 - T0 < 10000) and not Fell do
    begin
      Ev := Link.Poll;
      for I := 0 to High(Ev) do
        if Ev[I].Kind = lkClosed then
          L.Closed(Ev[I].Text);
      A := L.Take;
      J := Find(A, laFallback);
      if J >= 0 then
      begin
        Fell := True;
        Why := A[J].Text;
      end;
      Sleep(20);
    end;
    Check(Fell, 'a refused handshake falls back');
    Check(Pos('403', Why) > 0, 'and says why: ' + Why);
    LiveRetire(Link);

    { nothing listening there }
    L.Start(24000);
    Link := TLiveLink.Create('ws://127.0.0.1:1/ws', '');
    Fell := False;
    T0 := GetTickCount64;
    while (GetTickCount64 - T0 < 10000) and not Fell do
    begin
      Ev := Link.Poll;
      for I := 0 to High(Ev) do
        if Ev[I].Kind = lkClosed then
        begin
          Fell := True;
          Why := Ev[I].Text;
        end;
      Sleep(20);
    end;
    Check(Fell and (Pos('could not connect', Why) > 0), 'no server: ' + Why);
    LiveRetire(Link);

    { wss:// without Windows: refused with a reason, never a crash }
    Link := TLiveLink.Create('wss://example.invalid/ws', '');
    Fell := False;
    T0 := GetTickCount64;
    while (GetTickCount64 - T0 < 5000) and not Fell do
    begin
      Ev := Link.Poll;
      for I := 0 to High(Ev) do
        if Ev[I].Kind = lkClosed then
        begin
          Fell := True;
          Why := Ev[I].Text;
        end;
      Sleep(20);
    end;
    Check(Fell and (Pos('Windows', Why) > 0), 'wss here: ' + Why);
    LiveRetire(Link);

    { Finish while open: the thread ends and is freed }
    G.Refuse := False;
    G.Setup := '';
    G.AudioIn := 0;
    G.GotClose := False;
    Link := TLiveLink.Create('ws://127.0.0.1:' + IntToStr(G.Port) + '/ws', '{"setup":{}}');
    Opened := False;
    T0 := GetTickCount64;
    while (GetTickCount64 - T0 < 5000) and not Opened do
    begin
      Ev := Link.Poll;
      for I := 0 to High(Ev) do
        if Ev[I].Kind = lkOpen then Opened := True;
      Sleep(20);
    end;
    Check(Opened, 'open again');
    LiveRetire(Link);
    T0 := GetTickCount64;
    while GetTickCount64 - T0 < 3000 do
    begin
      G.Lock.Acquire;
      Fell := G.GotClose;
      G.Lock.Release;
      if Fell then Break;
      Sleep(20);
    end;
    Check(Fell, 'Finish sends a close frame');
    Sleep(200);
    LiveReap;
  finally
    L.Free;
    G.Free;
  end;
end;

procedure TestPlayer;
var
  P: TLivePlayer;
  B: TBytes;
begin
  P := TLivePlayer.Create;
  try
    Check(not P.Busy, 'a new speaker is idle');
    SetLength(B, 4800);           { 100 ms at 24 kHz }
    P.Play(B, 24000);
    P.Play(B, 24000);
    Check(P.Busy, 'busy while it plays');
    Sleep(120);
    Check(P.Busy, 'the second piece plays after the first');
    Sleep(150);
    P.Tick;
    Check(not P.Busy, 'idle once both have played');
    P.Play(B, 24000);
    P.Hush;
    Check(not P.Busy, 'Hush stops at once');
    Check(P.DeviceError <> '', 'says why nothing is heard here');
  finally
    P.Free;
  end;
end;

begin
  Randomize;
  TestPlayer;
  TestSha1;
  TestUrls;
  TestHandshake;
  TestFramesOut;
  TestFramesIn;
  TestOffer;
  TestMessages;
  TestAudio;
  TestSession;
  TestLink;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' of ', Checks, ' checks FAILED');
    Halt(1);
  end;
  WriteLn('client voice live: ', Checks, ' checks passed');
end.
