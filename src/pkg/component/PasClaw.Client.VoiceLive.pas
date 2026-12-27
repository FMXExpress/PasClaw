(*
  PasClaw.Client.VoiceLive - a live voice conversation (Gemini's Live API)
  for the FireMonkey clients, with no UI: what the web UI does in
  webui.html's voiceLive* functions, here so that Studio does the same and
  it is tested under Free Pascal (make test-client-voice-live).

  How the web UI holds one (webui.html, "live voice conversation"):
    1. GET /v1/tts says whether live is available (live.available).
    2. POST /v1/voice/live answers {token, url, model, voice, setup,
       input_rate, output_rate}: a token good for one session, made on the
       PasClaw machine with its Gemini key (the key never leaves it), and
       the WebSocket address. The token fixes the model, the instruction
       and that there are no tools: a live conversation is talk only.
    3. The page opens <url>?access_token=<token> -- Google's, not the
       gateway's -- sends {"setup":...}, waits for {"setupComplete":{}},
       then streams the microphone as
         {"realtimeInput":{"audio":{"data":<base64>,"mimeType":"audio/pcm;rate=16000"}}}
       (16-bit little-endian mono PCM) and receives
         {"serverContent":{"modelTurn":{"parts":[{"inlineData":{data,mimeType}}]},
           "inputTranscription":{"text"}, "outputTranscription":{"text"},
           "interrupted", "generationComplete", "turnComplete"}}, {"goAway"}
       with the spoken answer as 24 kHz 16-bit PCM. The messages are JSON
       in text frames or in binary ones.
    4. What was said and answered arrive as transcriptions and become
       ordinary turns of the open chat, saved the way a typed turn is.
    5. Speaking over the answer: Google says "interrupted", the answer
       stops where it is, and the turn ends with what was answered so far.
       The Voice button while it speaks does the same on this side.
    6. If the live path cannot start (no token, the socket closes before
       setupComplete) the normal voice conversation is used, and the
       composer says why. A close after it started ends the conversation.

  What is here:
    - LiveParseOffer / LiveConnectUrl: POST /v1/voice/live's answer;
    - the messages: LiveSetupMessage, LiveAudioMessage, LiveParseMessage;
    - the audio: microphone samples to 16 kHz PCM (the web's averaging
      resampler), PCM bytes back to samples;
    - TLiveSession: the conversation's state (the button's phase, the turn
      being heard and answered, what to play, when to stop playing), fed
      events and drained of actions by the UI;
    - the WebSocket itself (RFC 6455, client side): the URL, the opening
      handshake and its Sec-WebSocket-Accept (SHA-1), masked frames out,
      TLiveWsReader for frames in (fragments, ping, close). Studio uses it
      for ws:// addresses (a stand-in, a gateway on the LAN); wss:// (Google)
      goes through Windows' own WebSocket client, which does TLS and the
      proxy (PasClaw.Client.VoiceLiveWire).
*)
unit PasClaw.Client.VoiceLive;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}{$Q-}{$R-}

interface

uses
  SysUtils, Classes,
  PasClaw.Client.Voice;     { TVoiceSamples }

const
  LiveInputRate = 16000;     { what the model is sent }
  LiveOutputRate = 24000;    { what it answers in, unless a part says otherwise }
  LiveAudioMime = 'audio/pcm;rate=16000';
  { the button says "Hearing you" until this long a quiet }
  LiveHearQuietMs = 2500;
  (* While the answer plays, a block quieter than this goes to the model as
     silence: Windows' microphone has no echo cancelling (the browser's
     has), and the model would hear its own voice from the speaker as
     someone speaking over it. Speaking up over it still interrupts. *)
  LiveBargeRms = 0.08;

  { WebSocket opcodes }
  WsContinuation = 0;
  WsText = 1;
  WsBinary = 2;
  WsClose = 8;
  WsPing = 9;
  WsPong = 10;

type
  { POST /v1/voice/live's answer }
  TLiveOffer = record
    Token, Url, Model, Voice, Setup: string;
    InputRate, OutputRate: Integer;
    Error: string;
  end;

  TLiveAudio = record
    Data: TBytes;          { 16-bit little-endian mono PCM }
    Rate: Integer;
  end;

  { one message from the Live API, as far as a conversation needs it }
  TLiveMessage = record
    SetupComplete, GoAway: Boolean;
    Content: Boolean;      { a serverContent }
    Heard, Said: string;   { input / output transcription pieces }
    ModelTurn: Boolean;
    Audio: array of TLiveAudio;
    Interrupted, TurnComplete, GenerationComplete: Boolean;
  end;

  { the Voice button's phase, as the web's voicePhase names them }
  TLivePhase = (lpOff, lpConnect, lpListen, lpHear, lpSpeak);

  TLiveActionKind = (
    laPhase,      { the button changes: Phase }
    laTurn,       { the turn so far: User and Reply (either may be '') }
    laPlay,       { play Audio at Rate, after what is already playing }
    laHush,       { stop what plays and forget what is queued }
    laCommit,     { the turn is over: keep User and Reply as turns of the chat }
    laNotice,     { say Text in the composer }
    laFallback,   { the live path could not start (Text): the normal conversation }
    laEnded       { the live conversation ended (Text) }
  );

  TLiveAction = record
    Kind: TLiveActionKind;
    Phase: TLivePhase;
    User, Reply, Text: string;
    Audio: TBytes;
    Rate: Integer;
  end;
  TLiveActions = array of TLiveAction;

  (* The conversation, as the web's voiceLive object: events in (Start,
     Opened, Message, Mic, Drained, Press, Closed, Stop), actions out
     (Take). It never blocks and never touches a device or a socket. *)
  TLiveSession = class
  private
    FPhase: TLivePhase;
    FReady, FDrop, FDone, FCut: Boolean;
    FUser, FReply: string;
    FHasTurn: Boolean;
    FFloor: Double;
    FQuietMs: Double;
    FOutRate: Integer;
    FActions: TLiveActions;
    FPlaying: Boolean;
    procedure Push(const A: TLiveAction);
    procedure SetPhase(P: TLivePhase);
    procedure TurnChanged;
    procedure Commit;
    procedure Hush;
  public
    constructor Create;
    { the button was pressed: connecting }
    procedure Start(OutputRate: Integer);
    { the socket is open: what to send first }
    function Opened(const SetupJSON: string): string;
    procedure Message(const M: TLiveMessage);
    (* One block of microphone samples: the message to send ('' for none).
       While the answer plays, a block under LiveBargeRms is sent as
       silence. *)
    function Mic(const Samples: TVoiceSamples; Count, Rate: Integer): string;
    { everything queued has been played }
    procedure Drained;
    (* The Voice button, while on. True: handled (it was speaking: the rest
       of the answer is not played, and it listens); False: the caller ends
       the conversation (Stop). *)
    function Press: Boolean;
    { the socket closed or failed, Why in words }
    procedure Closed(const Why: string);
    { the conversation is over: keep what was said }
    procedure Stop;
    function Take: TLiveActions;
    property Phase: TLivePhase read FPhase;
    property Ready: Boolean read FReady;
    property Playing: Boolean read FPlaying;
    property OutRate: Integer read FOutRate;
  end;

  { frames in: Feed what arrived, then Next until False }
  TLiveWsFrame = record
    Opcode: Integer;
    Data: TBytes;          { a whole message (fragments joined), or a control frame }
  end;

  TLiveWsReader = class
  private
    FBuf: TBytes;
    FLen: Integer;
    FMsg: TBytes;
    FMsgLen: Integer;
    FMsgOp: Integer;
    FError: string;
  public
    procedure Feed(const Data: TBytes; Count: Integer);
    { a whole message or control frame; False when more bytes are needed
      (or Error is set: a broken stream) }
    function Next(out Frame: TLiveWsFrame): Boolean;
    property Error: string read FError;
  end;

{ ---- the offer ---- }

(* Code and Body: POST /v1/voice/live's status and answer. False, with
   Offer.Error in words, when there is no token or address. *)
function LiveParseOffer(Code: Integer; const Body: string; out Offer: TLiveOffer): Boolean;
{ the address with the token in its access_token parameter }
function LiveConnectUrl(const Offer: TLiveOffer): string;
(* GET /v1/tts's answer: live conversation is on, with a key, there *)
function LiveAvailable(const TtsStatusJSON: string): Boolean;

{ ---- messages ---- }

function LiveSetupMessage(const SetupJSON: string): string;
function LiveAudioMessage(const Pcm: TBytes): string;
(* One message as text. False when it is not a JSON object. DefaultRate is
   used for audio whose mimeType names none. *)
function LiveParseMessage(const Text: string; DefaultRate: Integer; out M: TLiveMessage): Boolean;

{ ---- audio ---- }

(* Samples at Rate as 16 kHz 16-bit little-endian PCM: each output sample
   the average of the input samples it covers (the web's voiceLiveFeed). *)
function LivePcm16k(const Samples: TVoiceSamples; Count, Rate: Integer): TBytes;
function LivePcmSamples(const Pcm: TBytes): TVoiceSamples;
{ how long Pcm plays at Rate, in milliseconds }
function LivePcmMs(const Pcm: TBytes; Rate: Integer): Integer;
{ the rate in a mimeType such as audio/pcm;rate=24000, else Default }
function LiveMimeRate(const Mime: string; Default: Integer): Integer;

{ ---- the WebSocket ---- }

(* ws://host[:port]/path?query or wss://...: False when it is neither. *)
function LiveParseWsUrl(const Url: string; out Secure: Boolean; out Host: string;
  out Port: Integer; out Resource: string): Boolean;
{ 16 random bytes, base64 }
function LiveWsNewKey: string;
{ what the server must answer to Key: base64(SHA-1(Key + the GUID)) }
function LiveWsAccept(const Key: string): string;
function LiveWsRequest(const Host: string; Port: Integer; Secure: Boolean;
  const Resource, Key: string): string;
(* Head: the server's answer up to the empty line. False with Err when it
   is not a 101 with the right Sec-WebSocket-Accept. *)
function LiveWsCheckAnswer(const Head, Key: string; out Err: string): Boolean;
{ one frame from the client: FIN set, masked with Mask (4 bytes) }
function LiveWsFrame(Opcode: Integer; const Payload: TBytes; const Mask: TBytes): TBytes;
{ a close frame's payload: the code, then the reason }
function LiveWsClosePayload(Code: Integer; const Reason: string): TBytes;
procedure LiveWsCloseOf(const Payload: TBytes; out Code: Integer; out Reason: string);

function LiveSha1(const Data: TBytes): TBytes;
function LiveUtf8(const S: string): TBytes;
function LiveText(const B: TBytes): string;

implementation

uses
  PasClaw.JSON,
  PasClaw.Crypto.HMAC;     { base64 }

const
  WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

{ ---- text and bytes ---- }

function LiveUtf8(const S: string): TBytes;
begin
  Result := StringToBytes(S);
end;

function LiveText(const B: TBytes): string;
{$IFDEF FPC}
var
  Raw: RawByteString;
{$ENDIF}
begin
  Result := '';
  if Length(B) = 0 then
    Exit;
  {$IFDEF FPC}
  SetLength(Raw, Length(B));
  Move(B[0], Raw[1], Length(B));
  SetCodePage(Raw, CP_UTF8, False);
  Result := string(Raw);
  {$ELSE}
  Result := TEncoding.UTF8.GetString(B);
  {$ENDIF}
end;

{ ---- SHA-1 (FIPS 180-4), for Sec-WebSocket-Accept only ---- }

function Rol(X: UInt32; N: Integer): UInt32; inline;
begin
  Result := (X shl N) or (X shr (32 - N));
end;

function LiveSha1(const Data: TBytes): TBytes;
var
  H: array[0..4] of UInt32;
  W: array[0..79] of UInt32;
  Msg: TBytes;
  Len, Total, I, T, Blk: Integer;
  A, B, C, D, E, F, K, Tmp: UInt32;
  Bits: UInt64;
begin
  H[0] := $67452301; H[1] := $EFCDAB89; H[2] := $98BADCFE;
  H[3] := $10325476; H[4] := $C3D2E1F0;
  Len := Length(Data);
  Total := ((Len + 8) div 64 + 1) * 64;
  SetLength(Msg, Total);
  FillChar(Msg[0], Total, 0);
  if Len > 0 then
    Move(Data[0], Msg[0], Len);
  Msg[Len] := $80;
  Bits := UInt64(Len) * 8;
  for I := 0 to 7 do
    Msg[Total - 1 - I] := Byte(Bits shr (8 * I));
  Blk := 0;
  while Blk < Total do
  begin
    for T := 0 to 15 do
      W[T] := (UInt32(Msg[Blk + 4 * T]) shl 24) or (UInt32(Msg[Blk + 4 * T + 1]) shl 16) or
        (UInt32(Msg[Blk + 4 * T + 2]) shl 8) or UInt32(Msg[Blk + 4 * T + 3]);
    for T := 16 to 79 do
      W[T] := Rol(W[T - 3] xor W[T - 8] xor W[T - 14] xor W[T - 16], 1);
    A := H[0]; B := H[1]; C := H[2]; D := H[3]; E := H[4];
    for T := 0 to 79 do
    begin
      if T < 20 then
      begin
        F := (B and C) or ((not B) and D);
        K := $5A827999;
      end
      else if T < 40 then
      begin
        F := B xor C xor D;
        K := $6ED9EBA1;
      end
      else if T < 60 then
      begin
        F := (B and C) or (B and D) or (C and D);
        K := $8F1BBCDC;
      end
      else
      begin
        F := B xor C xor D;
        K := $CA62C1D6;
      end;
      Tmp := Rol(A, 5) + F + E + K + W[T];
      E := D; D := C; C := Rol(B, 30); B := A; A := Tmp;
    end;
    H[0] := H[0] + A; H[1] := H[1] + B; H[2] := H[2] + C;
    H[3] := H[3] + D; H[4] := H[4] + E;
    Inc(Blk, 64);
  end;
  SetLength(Result, 20);
  for I := 0 to 4 do
  begin
    Result[4 * I] := Byte(H[I] shr 24);
    Result[4 * I + 1] := Byte(H[I] shr 16);
    Result[4 * I + 2] := Byte(H[I] shr 8);
    Result[4 * I + 3] := Byte(H[I]);
  end;
end;

{ ---- the offer ---- }

function LiveParseOffer(Code: Integer; const Body: string; out Offer: TLiveOffer): Boolean;
var
  O: TJsonObject;
begin
  Offer := Default(TLiveOffer);
  Offer.InputRate := LiveInputRate;
  Offer.OutputRate := LiveOutputRate;
  Result := False;
  O := JsonTryParse(Body);
  try
    if O <> nil then
    begin
      Offer.Error := O.GetStr('error', '');
      Offer.Token := O.GetStr('token', '');
      Offer.Url := O.GetStr('url', '');
      Offer.Model := O.GetStr('model', '');
      Offer.Voice := O.GetStr('voice', '');
      Offer.Setup := O.GetRaw('setup', '');
      if O.GetInt('input_rate', 0) > 0 then
        Offer.InputRate := O.GetInt('input_rate', 0);
      if O.GetInt('output_rate', 0) > 0 then
        Offer.OutputRate := O.GetInt('output_rate', 0);
    end;
  finally
    O.Free;
  end;
  if (Code < 200) or (Code >= 300) then
  begin
    if Offer.Error = '' then
    begin
      if Code = 0 then
        Offer.Error := 'the gateway did not answer'
      else
        Offer.Error := 'the gateway answered ' + IntToStr(Code);
    end;
    Exit;
  end;
  if Offer.Error <> '' then
    Exit;
  if (Offer.Token = '') or (Offer.Url = '') then
  begin
    Offer.Error := 'the gateway gave no token';
    Exit;
  end;
  Result := True;
end;

function UrlEnc(const S: string): string;
const
  Hex: array[0..15] of Char = '0123456789ABCDEF';
var
  B: TBytes;
  I: Integer;
  C: Byte;
begin
  Result := '';
  B := LiveUtf8(S);
  for I := 0 to High(B) do
  begin
    C := B[I];
    if ((C >= Ord('A')) and (C <= Ord('Z'))) or ((C >= Ord('a')) and (C <= Ord('z'))) or
       ((C >= Ord('0')) and (C <= Ord('9'))) or (C = Ord('-')) or (C = Ord('_')) or
       (C = Ord('.')) or (C = Ord('~')) then
      Result := Result + Char(C)
    else
      Result := Result + '%' + Hex[C shr 4] + Hex[C and 15];
  end;
end;

function LiveConnectUrl(const Offer: TLiveOffer): string;
begin
  Result := Offer.Url;
  if Pos('?', Result) > 0 then
    Result := Result + '&'
  else
    Result := Result + '?';
  Result := Result + 'access_token=' + UrlEnc(Offer.Token);
end;

function LiveAvailable(const TtsStatusJSON: string): Boolean;
var
  O, L: TJsonObject;
begin
  Result := False;
  O := JsonTryParse(TtsStatusJSON);
  if O = nil then
    Exit;
  try
    L := O.ChildObject('live');
    if L <> nil then
    try
      Result := L.GetBool('available', False);
    finally
      L.Free;
    end;
  finally
    O.Free;
  end;
end;

{ ---- messages ---- }

function LiveSetupMessage(const SetupJSON: string): string;
var
  S: string;
begin
  S := Trim(SetupJSON);
  if (S = '') or (S[1] <> '{') then
    S := '{}';
  Result := '{"setup":' + S + '}';
end;

function LiveAudioMessage(const Pcm: TBytes): string;
begin
  Result := '{"realtimeInput":{"audio":{"data":"' + BytesToBase64(Pcm) +
    '","mimeType":"' + LiveAudioMime + '"}}}';
end;

function LiveMimeRate(const Mime: string; Default: Integer): Integer;
var
  P, I, V: Integer;
  L: string;
begin
  Result := Default;
  L := LowerCase(Mime);
  P := Pos('rate=', L);
  if P = 0 then
    Exit;
  I := P + 5;
  V := 0;
  while (I <= Length(L)) and CharInSet(L[I], ['0'..'9']) do
  begin
    V := V * 10 + Ord(L[I]) - Ord('0');
    if V > 1000000 then
      Exit;
    Inc(I);
  end;
  if V > 0 then
    Result := V;
end;

function LiveParseMessage(const Text: string; DefaultRate: Integer; out M: TLiveMessage): Boolean;
var
  O, SC, T, MT, P, ID: TJsonObject;
  Parts: TJsonArray;
  I, N: Integer;
  Data: string;
begin
  M := Default(TLiveMessage);
  O := JsonTryParse(Text);
  Result := O <> nil;
  if O = nil then
    Exit;
  try
    M.SetupComplete := O.Has('setupComplete');
    M.GoAway := O.Has('goAway');
    SC := O.ChildObject('serverContent');
    if SC = nil then
      Exit;
    try
      M.Content := True;
      T := SC.ChildObject('inputTranscription');
      if T <> nil then
      try
        M.Heard := T.GetStr('text', '');
      finally
        T.Free;
      end;
      T := SC.ChildObject('outputTranscription');
      if T <> nil then
      try
        M.Said := T.GetStr('text', '');
      finally
        T.Free;
      end;
      MT := SC.ChildObject('modelTurn');
      if MT <> nil then
      try
        Parts := MT.ChildArray('parts');
        if Parts <> nil then
        try
          M.ModelTurn := True;
          for I := 0 to Parts.Count - 1 do
          begin
            P := Parts.ItemObject(I);
            if P = nil then
              Continue;
            try
              ID := P.ChildObject('inlineData');
              if ID <> nil then
              try
                Data := ID.GetStr('data', '');
                if Data <> '' then
                begin
                  N := Length(M.Audio);
                  SetLength(M.Audio, N + 1);
                  M.Audio[N].Data := Base64ToBytes(Data);
                  M.Audio[N].Rate := LiveMimeRate(ID.GetStr('mimeType', ''), DefaultRate);
                end;
              finally
                ID.Free;
              end;
            finally
              P.Free;
            end;
          end;
        finally
          Parts.Free;
        end;
      finally
        MT.Free;
      end;
      M.Interrupted := SC.GetBool('interrupted', False);
      M.TurnComplete := SC.GetBool('turnComplete', False);
      M.GenerationComplete := SC.GetBool('generationComplete', False);
    finally
      SC.Free;
    end;
  finally
    O.Free;
  end;
end;

{ ---- audio ---- }

function LivePcm16k(const Samples: TVoiceSamples; Count, Rate: Integer): TBytes;
var
  Ratio: Double;
  N, I, A, B, K: Integer;
  T: Int64;
  V: Integer;
begin
  Result := nil;
  if (Count <= 0) or (Rate <= 0) then
    Exit;
  if Count > Length(Samples) then
    Count := Length(Samples);
  Ratio := Rate / LiveInputRate;
  N := Trunc(Count / Ratio);
  SetLength(Result, N * 2);
  for I := 0 to N - 1 do
  begin
    A := Trunc(I * Ratio);
    B := Trunc((I + 1) * Ratio);
    if B > Count then B := Count;
    if B < A + 1 then B := A + 1;
    if A >= Count then A := Count - 1;
    T := 0;
    for K := A to B - 1 do
      T := T + Samples[K];
    V := T div (B - A);
    if V > 32767 then V := 32767;
    if V < -32768 then V := -32768;
    Result[2 * I] := Byte(V and $FF);
    Result[2 * I + 1] := Byte((V shr 8) and $FF);
  end;
end;

function LivePcmSamples(const Pcm: TBytes): TVoiceSamples;
var
  I, N: Integer;
begin
  N := Length(Pcm) div 2;
  SetLength(Result, N);
  for I := 0 to N - 1 do
    Result[I] := SmallInt(Word(Pcm[2 * I]) or (Word(Pcm[2 * I + 1]) shl 8));
end;

function LivePcmMs(const Pcm: TBytes; Rate: Integer): Integer;
begin
  if Rate <= 0 then
    Result := 0
  else
    Result := Round((Length(Pcm) div 2) * 1000.0 / Rate);
end;

{ ---- the conversation ---- }

constructor TLiveSession.Create;
begin
  inherited Create;
  FFloor := 0.004;
  FOutRate := LiveOutputRate;
  FDone := True;
end;

procedure TLiveSession.Push(const A: TLiveAction);
var
  N: Integer;
begin
  N := Length(FActions);
  SetLength(FActions, N + 1);
  FActions[N] := A;
end;

procedure TLiveSession.SetPhase(P: TLivePhase);
var
  A: TLiveAction;
begin
  if P = FPhase then
    Exit;
  FPhase := P;
  A := Default(TLiveAction);
  A.Kind := laPhase;
  A.Phase := P;
  Push(A);
end;

procedure TLiveSession.TurnChanged;
var
  A: TLiveAction;
begin
  FHasTurn := True;
  A := Default(TLiveAction);
  A.Kind := laTurn;
  A.User := Trim(FUser);
  A.Reply := Trim(FReply);
  Push(A);
end;

procedure TLiveSession.Commit;
var
  A: TLiveAction;
begin
  if FHasTurn then
  begin
    A := Default(TLiveAction);
    A.Kind := laCommit;
    A.User := Trim(FUser);
    A.Reply := Trim(FReply);
    Push(A);
  end;
  FUser := '';
  FReply := '';
  FHasTurn := False;
end;

procedure TLiveSession.Hush;
var
  A: TLiveAction;
begin
  FPlaying := False;
  A := Default(TLiveAction);
  A.Kind := laHush;
  Push(A);
end;

procedure TLiveSession.Start(OutputRate: Integer);
begin
  FReady := False;
  FDrop := False;
  FDone := True;
  FCut := False;
  FUser := '';
  FReply := '';
  FHasTurn := False;
  FQuietMs := 0;
  FFloor := 0.004;
  FPlaying := False;
  if OutputRate > 0 then FOutRate := OutputRate else FOutRate := LiveOutputRate;
  SetPhase(lpConnect);
end;

function TLiveSession.Opened(const SetupJSON: string): string;
begin
  Result := LiveSetupMessage(SetupJSON);
end;

procedure TLiveSession.Message(const M: TLiveMessage);
var
  I: Integer;
  A: TLiveAction;
begin
  if FPhase = lpOff then
    Exit;
  if M.SetupComplete then
  begin
    FReady := True;
    if FPhase = lpConnect then
      SetPhase(lpListen);
    Exit;
  end;
  if M.GoAway then
  begin
    A := Default(TLiveAction);
    A.Kind := laNotice;
    A.Text := 'The live conversation is about to end on Google''s side. ' +
      'Press Voice twice to start a new one.';
    Push(A);
    Exit;
  end;
  if not M.Content then
    Exit;
  if M.Heard <> '' then
  begin
    FUser := FUser + M.Heard;
    TurnChanged;
  end;
  if M.Said <> '' then
  begin
    FCut := False;
    FReply := FReply + M.Said;
    TurnChanged;
  end;
  if M.ModelTurn then
  begin
    FCut := False;
    FDone := False;
    for I := 0 to High(M.Audio) do
    begin
      if FDrop or (Length(M.Audio[I].Data) < 2) then
        Continue;
      A := Default(TLiveAction);
      A.Kind := laPlay;
      A.Audio := M.Audio[I].Data;
      A.Rate := M.Audio[I].Rate;
      if A.Rate <= 0 then A.Rate := FOutRate;
      Push(A);
      FPlaying := True;
      SetPhase(lpSpeak);
    end;
  end;
  (* spoken over: stop the answer where it is and listen. The turn ends
     here with what was answered so far; what is said next is a new one
     (the turnComplete that follows an interruption closes nothing). *)
  if M.Interrupted then
  begin
    FDrop := False;
    FCut := True;
    Hush;
    Commit;
    if FPhase = lpSpeak then
      SetPhase(lpListen);
  end;
  if M.TurnComplete then
  begin
    FDrop := False;
    FDone := True;
    if FCut then
      FCut := False
    else
      Commit;
    if (not FPlaying) and (FPhase = lpSpeak) then
      SetPhase(lpListen);
  end;
end;

function Quiet(Count: Integer): TVoiceSamples;
begin
  SetLength(Result, Count);
  if Count > 0 then
    FillChar(Result[0], Count * SizeOf(SmallInt), 0);
end;

function TLiveSession.Mic(const Samples: TVoiceSamples; Count, Rate: Integer): string;
var
  I: Integer;
  Sum, Rms, Ms, X: Double;
  Loud: Boolean;
begin
  Result := '';
  if (FPhase = lpOff) or (Count <= 0) or (Rate <= 0) then
    Exit;
  if Count > Length(Samples) then
    Count := Length(Samples);
  Sum := 0;
  for I := 0 to Count - 1 do
  begin
    X := Samples[I] / 32768.0;
    Sum := Sum + X * X;
  end;
  Rms := Sqrt(Sum / Count);
  Ms := Count / Rate * 1000;
  { the button says when it hears something; the model decides what was said }
  if FFloor * 3 > 0.012 then
    Loud := Rms > FFloor * 3
  else
    Loud := Rms > 0.012;
  if not Loud then
    FFloor := FFloor * 0.95 + Rms * 0.05;
  if (FPhase = lpListen) and Loud then
  begin
    FQuietMs := 0;
    SetPhase(lpHear);
  end
  else if FPhase = lpHear then
  begin
    if Loud then FQuietMs := 0 else FQuietMs := FQuietMs + Ms;
    if FQuietMs >= LiveHearQuietMs then
      SetPhase(lpListen);
  end;
  if not FReady then
    Exit;
  if FPlaying and (Rms < LiveBargeRms) then
    Result := LiveAudioMessage(LivePcm16k(Quiet(Count), Count, Rate))
  else
    Result := LiveAudioMessage(LivePcm16k(Samples, Count, Rate));
end;

procedure TLiveSession.Drained;
begin
  FPlaying := False;
  if FPhase = lpSpeak then
    SetPhase(lpListen);
end;

function TLiveSession.Press: Boolean;
begin
  Result := False;
  if FPhase <> lpSpeak then
    Exit;
  (* the rest of this answer is not played -- when there is a rest: one that
     was already all sent (it comes faster than it plays) has none, and the
     flag would silence the next answer instead *)
  FDrop := not FDone;
  Hush;
  SetPhase(lpListen);
  Result := True;
end;

procedure TLiveSession.Closed(const Why: string);
var
  A: TLiveAction;
begin
  if FPhase = lpOff then
    Exit;
  A := Default(TLiveAction);
  A.Text := Why;
  if not FReady then
    A.Kind := laFallback
  else
  begin
    Hush;
    Commit;
    A.Kind := laEnded;
  end;
  FReady := False;
  Push(A);
  FPhase := lpOff;
end;

procedure TLiveSession.Stop;
begin
  if FPhase = lpOff then
    Exit;
  FReady := False;
  FCut := False;
  FDrop := False;
  Hush;
  Commit;
  SetPhase(lpOff);
end;

function TLiveSession.Take: TLiveActions;
begin
  Result := FActions;
  FActions := nil;
end;

{ ---- the WebSocket ---- }

function LiveParseWsUrl(const Url: string; out Secure: Boolean; out Host: string;
  out Port: Integer; out Resource: string): Boolean;
var
  S, HostPort: string;
  P, Q: Integer;
begin
  Result := False;
  Secure := False;
  Host := '';
  Port := 0;
  Resource := '/';
  S := Trim(Url);
  if SameText(Copy(S, 1, 6), 'wss://') then
  begin
    Secure := True;
    Delete(S, 1, 6);
  end
  else if SameText(Copy(S, 1, 5), 'ws://') then
    Delete(S, 1, 5)
  else
    Exit;
  P := Pos('/', S);
  Q := Pos('?', S);
  if (Q > 0) and ((P = 0) or (Q < P)) then
  begin
    HostPort := Copy(S, 1, Q - 1);
    Resource := '/' + Copy(S, Q, MaxInt);
  end
  else if P > 0 then
  begin
    HostPort := Copy(S, 1, P - 1);
    Resource := Copy(S, P, MaxInt);
  end
  else
    HostPort := S;
  if Secure then Port := 443 else Port := 80;
  if (HostPort <> '') and (HostPort[1] = '[') then
  begin
    { [v6]:port }
    P := Pos(']', HostPort);
    if P = 0 then
      Exit;
    Host := Copy(HostPort, 2, P - 2);
    Delete(HostPort, 1, P);
    if (HostPort <> '') and (HostPort[1] = ':') then
      Port := StrToIntDef(Copy(HostPort, 2, MaxInt), -1);
  end
  else
  begin
    P := Pos(':', HostPort);
    if P > 0 then
    begin
      Host := Copy(HostPort, 1, P - 1);
      Port := StrToIntDef(Copy(HostPort, P + 1, MaxInt), -1);
    end
    else
      Host := HostPort;
  end;
  Result := (Host <> '') and (Port > 0) and (Port < 65536);
end;

function LiveWsNewKey: string;
var
  B: TBytes;
  I: Integer;
begin
  SetLength(B, 16);
  for I := 0 to 15 do
    B[I] := Byte(Random(256));
  Result := BytesToBase64(B);
end;

function LiveWsAccept(const Key: string): string;
begin
  Result := BytesToBase64(LiveSha1(LiveUtf8(Trim(Key) + WS_GUID)));
end;

function LiveWsRequest(const Host: string; Port: Integer; Secure: Boolean;
  const Resource, Key: string): string;
var
  HostHdr: string;
begin
  HostHdr := Host;
  if Pos(':', HostHdr) > 0 then
    HostHdr := '[' + HostHdr + ']';
  if not ((Secure and (Port = 443)) or ((not Secure) and (Port = 80))) then
    HostHdr := HostHdr + ':' + IntToStr(Port);
  Result := 'GET ' + Resource + ' HTTP/1.1'#13#10 +
    'Host: ' + HostHdr + #13#10 +
    'Upgrade: websocket'#13#10 +
    'Connection: Upgrade'#13#10 +
    'Sec-WebSocket-Key: ' + Key + #13#10 +
    'Sec-WebSocket-Version: 13'#13#10 +
    'User-Agent: PasClaw-Studio'#13#10 +
    #13#10;
end;

function HeaderValue(const Head, Name: string): string;
var
  L: TStringList;
  I, P: Integer;
begin
  Result := '';
  L := TStringList.Create;
  try
    L.Text := StringReplace(Head, #13, '', [rfReplaceAll]);
    for I := 1 to L.Count - 1 do
    begin
      P := Pos(':', L[I]);
      if (P > 0) and SameText(Trim(Copy(L[I], 1, P - 1)), Name) then
        Exit(Trim(Copy(L[I], P + 1, MaxInt)));
    end;
  finally
    L.Free;
  end;
end;

function LiveWsCheckAnswer(const Head, Key: string; out Err: string): Boolean;
var
  First: string;
  P, Code: Integer;
begin
  Result := False;
  Err := '';
  P := Pos(#10, Head);
  if P > 0 then First := Trim(Copy(Head, 1, P - 1)) else First := Trim(Head);
  { HTTP/1.1 101 Switching Protocols }
  Code := 0;
  P := Pos(' ', First);
  if (P > 0) and SameText(Copy(First, 1, 5), 'HTTP/') then
    Code := StrToIntDef(Copy(First, P + 1, 3), 0);
  if Code <> 101 then
  begin
    if Code = 0 then
      Err := 'the server did not answer the WebSocket request'
    else
      Err := 'the server answered ' + IntToStr(Code) + ' instead of opening the WebSocket';
    Exit;
  end;
  if not SameText(HeaderValue(Head, 'Upgrade'), 'websocket') then
  begin
    Err := 'the server did not switch to the WebSocket protocol';
    Exit;
  end;
  if HeaderValue(Head, 'Sec-WebSocket-Accept') <> LiveWsAccept(Key) then
  begin
    Err := 'the server''s Sec-WebSocket-Accept does not match the key sent';
    Exit;
  end;
  Result := True;
end;

function LiveWsFrame(Opcode: Integer; const Payload: TBytes; const Mask: TBytes): TBytes;
var
  N, H, I: Integer;
  M: array[0..3] of Byte;
begin
  N := Length(Payload);
  for I := 0 to 3 do
    if I < Length(Mask) then M[I] := Mask[I] else M[I] := 0;
  if N < 126 then
    H := 2
  else if N < 65536 then
    H := 4
  else
    H := 10;
  SetLength(Result, H + 4 + N);
  Result[0] := $80 or (Opcode and $0F);
  if N < 126 then
    Result[1] := $80 or N
  else if N < 65536 then
  begin
    Result[1] := $80 or 126;
    Result[2] := Byte(N shr 8);
    Result[3] := Byte(N);
  end
  else
  begin
    Result[1] := $80 or 127;
    for I := 0 to 7 do
      Result[2 + I] := Byte(UInt64(N) shr (8 * (7 - I)));
  end;
  for I := 0 to 3 do
    Result[H + I] := M[I];
  for I := 0 to N - 1 do
    Result[H + 4 + I] := Payload[I] xor M[I and 3];
end;

function LiveWsClosePayload(Code: Integer; const Reason: string): TBytes;
var
  R: TBytes;
begin
  R := LiveUtf8(Reason);
  if Length(R) > 120 then
    SetLength(R, 120);
  SetLength(Result, 2 + Length(R));
  Result[0] := Byte(Code shr 8);
  Result[1] := Byte(Code);
  if Length(R) > 0 then
    Move(R[0], Result[2], Length(R));
end;

procedure LiveWsCloseOf(const Payload: TBytes; out Code: Integer; out Reason: string);
var
  R: TBytes;
begin
  Code := 0;
  Reason := '';
  if Length(Payload) < 2 then
    Exit;
  Code := (Payload[0] shl 8) or Payload[1];
  if Length(Payload) > 2 then
  begin
    SetLength(R, Length(Payload) - 2);
    Move(Payload[2], R[0], Length(R));
    Reason := LiveText(R);
  end;
end;

procedure TLiveWsReader.Feed(const Data: TBytes; Count: Integer);
begin
  if Count <= 0 then
    Exit;
  if FLen + Count > Length(FBuf) then
    SetLength(FBuf, (FLen + Count) * 2);
  Move(Data[0], FBuf[FLen], Count);
  Inc(FLen, Count);
end;

function TLiveWsReader.Next(out Frame: TLiveWsFrame): Boolean;
const
  MaxMessage = 64 * 1024 * 1024;
var
  Fin, Masked: Boolean;
  Op, H, I: Integer;
  N: UInt64;
  M: array[0..3] of Byte;
  Used: Integer;
begin
  Result := False;
  Frame.Opcode := -1;
  Frame.Data := nil;
  while FError = '' do
  begin
    if FLen < 2 then
      Exit;
    Fin := (FBuf[0] and $80) <> 0;
    Op := FBuf[0] and $0F;
    Masked := (FBuf[1] and $80) <> 0;
    N := FBuf[1] and $7F;
    H := 2;
    if N = 126 then
    begin
      if FLen < 4 then Exit;
      N := (UInt64(FBuf[2]) shl 8) or FBuf[3];
      H := 4;
    end
    else if N = 127 then
    begin
      if FLen < 10 then Exit;
      N := 0;
      for I := 0 to 7 do
        N := (N shl 8) or FBuf[2 + I];
      H := 10;
    end;
    if N > MaxMessage then
    begin
      FError := 'a WebSocket frame was too large';
      Exit;
    end;
    if Masked then
    begin
      if FLen < H + 4 then Exit;
      for I := 0 to 3 do
        M[I] := FBuf[H + I];
      Inc(H, 4);
    end;
    if UInt64(FLen) < UInt64(H) + N then
      Exit;
    Used := H + Integer(N);
    if Masked then
      for I := 0 to Integer(N) - 1 do
        FBuf[H + I] := FBuf[H + I] xor M[I and 3];
    if Op >= 8 then
    begin
      { a control frame, never fragmented, may come between fragments }
      Frame.Opcode := Op;
      SetLength(Frame.Data, N);
      if N > 0 then
        Move(FBuf[H], Frame.Data[0], N);
      Move(FBuf[Used], FBuf[0], FLen - Used);
      Dec(FLen, Used);
      Exit(True);
    end;
    if Op <> WsContinuation then
    begin
      if FMsgOp > 0 then
      begin
        FError := 'a new WebSocket message began inside another';
        Exit;
      end;
      FMsgOp := Op;
      FMsgLen := 0;
    end
    else if FMsgOp = 0 then
    begin
      FError := 'a WebSocket continuation came with no message to continue';
      Exit;
    end;
    if FMsgLen + Integer(N) > MaxMessage then
    begin
      FError := 'a WebSocket message was too large';
      Exit;
    end;
    if FMsgLen + Integer(N) > Length(FMsg) then
      SetLength(FMsg, (FMsgLen + Integer(N)) * 2 + 16);
    if N > 0 then
      Move(FBuf[H], FMsg[FMsgLen], N);
    Inc(FMsgLen, Integer(N));
    Move(FBuf[Used], FBuf[0], FLen - Used);
    Dec(FLen, Used);
    if Fin then
    begin
      Frame.Opcode := FMsgOp;
      SetLength(Frame.Data, FMsgLen);
      if FMsgLen > 0 then
        Move(FMsg[0], Frame.Data[0], FMsgLen);
      FMsgOp := 0;
      FMsgLen := 0;
      Exit(True);
    end;
  end;
end;

end.
