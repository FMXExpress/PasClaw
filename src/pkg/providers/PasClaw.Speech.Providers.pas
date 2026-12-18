unit PasClaw.Speech.Providers;

(*
  Reading aloud and speech to text through a model provider PasClaw is
  already set up with, so a person who gave PasClaw a Gemini or an OpenAI
  key has a voice without a second key:

    Gemini   speech from its text-to-speech models (generateContent with
             the AUDIO modality), and transcription by handing a Gemini
             model the recording
    OpenAI   speech from POST <base>/audio/speech. The same route is what
             self-hosted speech servers offer (Chatterbox, Kokoro-FastAPI,
             Qwen3-TTS servers and others), so a base URL of one's own
             reaches those too

  The keys come from config.json's providers (SpeechKeysFromConfig); the
  gateway hands them over with SetSpeechKeys when it starts and whenever
  the providers change.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Utils,     { TStringArray, for Delphi }
  PasClaw.Config;

const
  GeminiDefaultBase     = 'https://generativelanguage.googleapis.com';
  GeminiDefaultTTSModel = 'gemini-3.8-flash-tts';
  GeminiDefaultVoice    = 'Kore';
  (* an alias Google keeps pointed at its current Flash-Lite model: it
     answers in a few seconds, where the larger Flash stalled on audio *)
  GeminiDefaultSTTModel = 'gemini-flash-lite-latest';
  (* The realtime speech-to-speech model live voice conversation talks to,
     unless tts.live_model names another. Taken from Google's Live API
     documentation as read on 2026-12-18, whose WebSocket examples all use
     it and which lists it as the stable model for BidiGenerateContent:
       https://aistudio.google.com/docs/live-api
       https://aistudio.google.com/docs/live-api/get-started-websocket *)
  GeminiDefaultLiveModel = 'gemini-live-1';
  (* Where a browser holding an ephemeral token connects (the token goes in
     the access_token query parameter). *)
  GeminiLiveWsPath      = '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained';
  OpenAIDefaultBase     = 'https://api.openai.com/v1';
  OpenAIDefaultTTSModel = 'gpt-4o-mini-tts';
  OpenAIDefaultVoice    = 'alloy';

type
  TSpeechKeys = record
    GeminiKey, GeminiBase: string;
    OpenAIKey, OpenAIBase: string;
  end;

(* The first Gemini provider with a key, and the first provider that is
   OpenAI itself (kind openai at api.openai.com or with no address) with
   one. Other OpenAI-compatible providers are not assumed to speak. *)
function SpeechKeysFromConfig(Cfg: TConfig): TSpeechKeys;
procedure SetSpeechKeys(const K: TSpeechKeys);
function SpeechKeys: TSpeechKeys;

{ Gemini's prebuilt voices. }
function GeminiVoices: TStringArray;

(* Speak Text. On True, Audio holds a whole audio file and Mime its type.
   On False, Err says why in words for a person and Status is the HTTP
   status to answer with (503 the key was refused, 502 the service failed). *)
function GeminiSpeak(const Base, Key, Model, Voice, Text: string; Audio: TStream;
  out Mime, Err: string; out Status: Integer): Boolean;
function OpenAISpeak(const Base, Key, Model, Voice, Text: string; Audio: TStream;
  out Mime, Err: string; out Status: Integer): Boolean;

(* The words in a recording, by a Gemini model. Mime is the recording's
   type (audio/wav, audio/webm, ...); Language '' leaves it to the model. *)
function GeminiTranscribe(const Base, Key, Model: string; const Audio: TBytes;
  const Mime, Language: string; out Text, Err: string; out Status: Integer): Boolean;

(* ---- live voice conversation (Gemini's Live API) ----

   The browser talks to Google directly over a WebSocket, microphone audio
   in and spoken audio out, and PasClaw's part is to hand it a short-lived
   token so the Gemini key never leaves the PasClaw machine:

     1. POST <base>/v1beta/auth_tokens with the key in x-goog-api-key and
        the whole session setup under bidiGenerateContentSetup. With no
        fieldMask the session's setup is "taken entirely from" that request
        and "the setup message from the Live API connection is ignored", so
        the model, the instruction and the absence of tools are fixed here
        and a page cannot change them. uses is 1: one session per token.
        By Google's defaults the token must be used within a minute and
        the session it opens takes messages for 30 minutes.
     2. The answer's "name" is the token. The browser opens
        wss://<host><GeminiLiveWsPath>?access_token=<token>, sends
        {"setup":...} first (required, though ignored here), waits for
        {"setupComplete":{}}, then sends
        {"realtimeInput":{"audio":{"data":<base64>,"mimeType":"audio/pcm;rate=16000"}}}
        (16-bit little-endian mono) and receives {"serverContent":{...}}
        with modelTurn.parts[].inlineData (24 kHz 16-bit PCM),
        inputTranscription.text, outputTranscription.text, interrupted,
        generationComplete and turnComplete.

   Followed, as they stood on 2026-12-18:
     https://aistudio.google.com/docs/live-api/get-started-websocket
     https://aistudio.google.com/docs/live-api/ephemeral-tokens
     https://aistudio.google.com/docs/live-api/capabilities
     https://aistudio.google.com/api-reference/live
     https://aistudio.google.com/api-reference/generate-content/create-token
   (ai.google.dev/api/live and ai.google.dev/gemini-api/docs/live-guide
   redirect to those.) Written from the documentation and run against a
   stand-in server only, never against Google. *)

(* The session setup, a JSON object: the model, spoken answers in Voice,
   both transcriptions on, PasClaw's instruction, and no tools. *)
function GeminiLiveSetup(const Model, Voice: string): string;
(* The WebSocket address for Base (a Gemini provider's api_base; '' is
   Google's): http becomes ws, https becomes wss. *)
function GeminiLiveWsUrl(const Base: string): string;
(* A one-session token for SetupJSON. On False, Err says why in words for a
   person and Status is the HTTP status to answer with. *)
function GeminiLiveToken(const Base, Key, SetupJSON: string; out Token, Err: string;
  out Status: Integer): Boolean;

{ ---- public for tests ---- }

function GeminiSpeakBody(const Voice, Text: string): string;
function GeminiTranscribeBody(const Audio: TBytes; const Mime, Language: string): string;
(* The audio in a Gemini answer: its bytes and type. Raw PCM (audio/L16)
   comes back as a WAV file. False with Err when there is none. *)
function GeminiAudioOf(const Body: string; out Bytes: TBytes; out Mime, Err: string): Boolean;
{ The text in a Gemini answer, or its error. }
function GeminiTextOf(const Body: string; out Text, Err: string): Boolean;

(* Replicate through its MCP server. Replicate's MCP signs in with OAuth,
   so someone can have Replicate connected and no API key anywhere. The
   gateway installs these two (PasClaw.MCP.Replicate); with neither set,
   Replicate is reached with an API key only.
     Ready   a Replicate MCP server is connected and signed in.
     Run     start the prediction and wait for it; Prediction is the
             finished prediction object as JSON (status, output, error). *)
type
  TReplicateMCPReady = function: Boolean;
  TReplicateMCPRun = function(const Version, InputJSON: string; TimeoutSec: Integer;
    out Prediction, Err: string): Boolean;
var
  ReplicateMCPReady: TReplicateMCPReady = nil;
  ReplicateMCPRun: TReplicateMCPRun = nil;

const
  { what stands in for the key when Replicate is reached through its MCP server }
  ReplicateViaMCPSource = 'mcp:replicate';
  { before a model name given to Run: run that model's current version }
  ReplicateLatestPrefix = '@latest:';

function ReplicateMCPIsReady: Boolean;

implementation

uses
  StrUtils, SyncObjs,
  PasClaw.JSON,
  PasClaw.Crypto.HMAC,          { base64 }
  PasClaw.Providers.HTTP;

const
  SpeakTimeoutSec = 90;
  ListenTimeoutSec = 180;

var
  Lock: TCriticalSection;
  Keys: TSpeechKeys;

function TrimBase(const S: string): string;
begin
  Result := Trim(S);
  while (Result <> '') and (Result[Length(Result)] = '/') do
    SetLength(Result, Length(Result) - 1);
end;

function ReplicateMCPIsReady: Boolean;
begin
  Result := Assigned(ReplicateMCPReady) and Assigned(ReplicateMCPRun) and ReplicateMCPReady();
end;

function SpeechKeysFromConfig(Cfg: TConfig): TSpeechKeys;
var
  I: Integer;
  Kind, Base: string;
begin
  Result := Default(TSpeechKeys);
  if Cfg = nil then Exit;
  for I := 0 to High(Cfg.Providers) do
  begin
    Kind := LowerCase(Trim(Cfg.Providers[I].Kind));
    if Kind = '' then Kind := LowerCase(Trim(Cfg.Providers[I].Name));
    Base := TrimBase(Cfg.Providers[I].APIBase);
    if Trim(Cfg.Providers[I].APIKey) = '' then Continue;
    if (Kind = 'gemini') and (Result.GeminiKey = '') then
    begin
      Result.GeminiKey := Trim(Cfg.Providers[I].APIKey);
      Result.GeminiBase := Base;
    end
    (* Gemini set up as an OpenAI-compatible provider, at Google's
       .../v1beta/openai address: the same key speaks at the native one *)
    else if (Result.GeminiKey = '') and (Pos('generativelanguage.googleapis.com', LowerCase(Base)) > 0) then
      Result.GeminiKey := Trim(Cfg.Providers[I].APIKey)
    else if (Kind = 'openai') and (Result.OpenAIKey = '') and
            ((Base = '') or (Pos('api.openai.com', LowerCase(Base)) > 0)) then
    begin
      Result.OpenAIKey := Trim(Cfg.Providers[I].APIKey);
      { The chat side adds /v1 to a base saved without it; speech needs
        the same, or https://api.openai.com gives /audio/speech. }
      if (Base <> '') and not SameText(Copy(Base, Length(Base) - 2, 3), '/v1') then
        Base := Base + '/v1';
      Result.OpenAIBase := Base;
    end;
  end;
end;

procedure SetSpeechKeys(const K: TSpeechKeys);
begin
  Lock.Acquire;
  try
    Keys := K;
  finally
    Lock.Release;
  end;
end;

function SpeechKeys: TSpeechKeys;
begin
  Lock.Acquire;
  try
    Result := Keys;
  finally
    Lock.Release;
  end;
end;

function GeminiVoices: TStringArray;
const
  V: array[0..29] of string = (
    'Kore', 'Puck', 'Zephyr', 'Charon', 'Fenrir', 'Leda', 'Orus', 'Aoede',
    'Callirrhoe', 'Autonoe', 'Enceladus', 'Iapetus', 'Umbriel', 'Algieba',
    'Despina', 'Erinome', 'Algenib', 'Rasalgethi', 'Laomedeia', 'Achernar',
    'Alnilam', 'Schedar', 'Gacrux', 'Pulcherrima', 'Achird', 'Zubenelgenubi',
    'Vindemiatrix', 'Sadachbia', 'Sadaltager', 'Sulafat');
var
  I: Integer;
begin
  SetLength(Result, Length(V));
  for I := 0 to High(V) do Result[I] := V[I];
end;

{ ---------------------------------------------------------------- gemini -- }

function GeminiSpeakBody(const Voice, Text: string): string;
var
  O, C, P, G, SC, VC, PV: TJsonObject;
  A, Parts, Mods: TJsonArray;
begin
  O := TJsonObject.Create;
  try
    P := TJsonObject.Create;
    P.PutStr('text', Text);
    Parts := TJsonArray.Create;
    Parts.AddObject(P);
    C := TJsonObject.Create;
    C.PutArray('parts', Parts);
    A := TJsonArray.Create;
    A.AddObject(C);
    O.PutArray('contents', A);
    G := TJsonObject.Create;
    Mods := TJsonArray.Create;
    Mods.AddStr('AUDIO');
    G.PutArray('responseModalities', Mods);
    PV := TJsonObject.Create;
    PV.PutStr('voiceName', Voice);
    VC := TJsonObject.Create;
    VC.PutObject('prebuiltVoiceConfig', PV);
    SC := TJsonObject.Create;
    SC.PutObject('voiceConfig', VC);
    G.PutObject('speechConfig', SC);
    O.PutObject('generationConfig', G);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function GeminiTranscribeBody(const Audio: TBytes; const Mime, Language: string): string;
var
  O, C, P, D, G: TJsonObject;
  A, Parts: TJsonArray;
  M, Ask: string;
begin
  M := Trim(Mime);
  if Pos(';', M) > 0 then M := Trim(Copy(M, 1, Pos(';', M) - 1));
  if (M = '') or (Pos('/', M) = 0) then M := 'audio/wav';
  Ask := 'Transcribe this recording word for word. Answer with the transcript only: ' +
         'no quotation marks, no comments, no timestamps. If nobody speaks, answer with nothing.';
  if Trim(Language) <> '' then
    Ask := Ask + ' The speech is in this language: ' + Trim(Language) + '.';
  O := TJsonObject.Create;
  try
    Parts := TJsonArray.Create;
    P := TJsonObject.Create;
    P.PutStr('text', Ask);
    Parts.AddObject(P);
    D := TJsonObject.Create;
    D.PutStr('mimeType', M);
    D.PutStr('data', BytesToBase64(Audio));
    P := TJsonObject.Create;
    P.PutObject('inlineData', D);
    Parts.AddObject(P);
    C := TJsonObject.Create;
    C.PutArray('parts', Parts);
    A := TJsonArray.Create;
    A.AddObject(C);
    O.PutArray('contents', A);
    G := TJsonObject.Create;
    G.PutInt('temperature', 0);
    O.PutObject('generationConfig', G);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

(* What an error answer says, '' when Body is not one. *)
function ErrorOf(const Body: string): string;
var
  O, E: TJsonObject;
begin
  Result := '';
  try O := TJsonObject.Parse(Body); except O := nil; end;
  if O = nil then Exit;
  try
    E := O.ChildObject('error');
    if E <> nil then
    try
      Result := E.GetStr('message', '');
    finally
      E.Free;
    end;
  finally
    O.Free;
  end;
  if Length(Result) > 300 then Result := Copy(Result, 1, 300) + '...';
end;

(* The parts of the first candidate of a Gemini answer; nil when there are
   none. The caller frees it. *)
function FirstParts(O: TJsonObject): TJsonArray;
var
  Cands: TJsonArray;
  Cand, Content: TJsonObject;
begin
  Result := nil;
  Cands := O.ChildArray('candidates');
  if Cands = nil then Exit;
  try
    Cand := Cands.ItemObject(0);
    if Cand = nil then Exit;
    try
      Content := Cand.ChildObject('content');
      if Content = nil then Exit;
      try
        Result := Content.ChildArray('parts');
      finally
        Content.Free;
      end;
    finally
      Cand.Free;
    end;
  finally
    Cands.Free;
  end;
end;

function WavOfPcm(const Pcm: TBytes; Rate: Integer): TBytes;
var
  N: Integer;
  procedure Put32(At: Integer; V: Cardinal);
  begin
    Result[At] := V and $FF; Result[At + 1] := (V shr 8) and $FF;
    Result[At + 2] := (V shr 16) and $FF; Result[At + 3] := (V shr 24) and $FF;
  end;
  procedure PutTag(At: Integer; const S: string);
  var
    K: Integer;
  begin
    for K := 1 to 4 do Result[At + K - 1] := Ord(S[K]);
  end;
begin
  N := Length(Pcm);
  SetLength(Result, 44 + N);
  FillChar(Result[0], 44, 0);
  PutTag(0, 'RIFF'); Put32(4, 36 + N); PutTag(8, 'WAVE'); PutTag(12, 'fmt ');
  Put32(16, 16);
  Result[20] := 1; Result[22] := 1;
  Put32(24, Rate); Put32(28, Rate * 2);
  Result[32] := 2; Result[34] := 16;
  PutTag(36, 'data'); Put32(40, N);
  if N > 0 then Move(Pcm[0], Result[44], N);
end;

function GeminiAudioOf(const Body: string; out Bytes: TBytes; out Mime, Err: string): Boolean;
var
  O, P, D: TJsonObject;
  Parts: TJsonArray;
  I, R, Rate: Integer;
  L, Num: string;
begin
  Result := False;
  SetLength(Bytes, 0);
  Mime := '';
  Err := '';
  try O := TJsonObject.Parse(Body); except O := nil; end;
  if O = nil then
  begin
    Err := 'Gemini answered with something that is not JSON.';
    Exit;
  end;
  try
    Parts := FirstParts(O);
    if Parts <> nil then
    try
      for I := 0 to Parts.Count - 1 do
      begin
        P := Parts.ItemObject(I);
        if P = nil then Continue;
        try
          D := P.ChildObject('inlineData');
          if D = nil then Continue;
          try
            Mime := D.GetStr('mimeType', '');
            Bytes := Base64ToBytes(D.GetStr('data', ''));
          finally
            D.Free;
          end;
        finally
          P.Free;
        end;
        if Length(Bytes) > 0 then Break;
      end;
    finally
      Parts.Free;
    end;
  finally
    O.Free;
  end;
  if Length(Bytes) = 0 then
  begin
    Err := ErrorOf(Body);
    if Err = '' then Err := 'Gemini answered without audio.'
    else Err := 'Gemini: ' + Err;
    Exit;
  end;
  { raw samples, as the earlier speech models send them: a WAV file of them }
  L := LowerCase(Mime);
  if (Pos('audio/l16', L) = 1) or (Pos('audio/pcm', L) = 1) then
  begin
    Rate := 24000;
    R := Pos('rate=', L);
    if R > 0 then
    begin
      Num := '';
      Inc(R, 5);
      while (R <= Length(L)) and CharInSet(L[R], ['0'..'9']) do
      begin
        Num := Num + L[R];
        Inc(R);
      end;
      Rate := StrToIntDef(Num, 24000);
    end;
    Bytes := WavOfPcm(Bytes, Rate);
    Mime := 'audio/wav';
  end;
  if Pos(';', Mime) > 0 then Mime := Trim(Copy(Mime, 1, Pos(';', Mime) - 1));
  if Mime = '' then Mime := 'audio/wav';
  Result := True;
end;

function GeminiTextOf(const Body: string; out Text, Err: string): Boolean;
var
  O, P: TJsonObject;
  Parts: TJsonArray;
  I: Integer;
  HadParts: Boolean;
begin
  Result := False;
  Text := '';
  Err := '';
  HadParts := False;
  try O := TJsonObject.Parse(Body); except O := nil; end;
  if O = nil then
  begin
    Err := 'Gemini answered with something that is not JSON.';
    Exit;
  end;
  try
    HadParts := O.Has('candidates');
    Parts := FirstParts(O);
    if Parts <> nil then
    try
      for I := 0 to Parts.Count - 1 do
      begin
        P := Parts.ItemObject(I);
        if P = nil then Continue;
        try
          if not P.GetBool('thought', False) then Text := Text + P.GetStr('text', '');
        finally
          P.Free;
        end;
      end;
    finally
      Parts.Free;
    end;
  finally
    O.Free;
  end;
  Text := Trim(Text);
  if (Text = '') and not HadParts then
  begin
    Err := ErrorOf(Body);
    if Err = '' then Err := 'Gemini answered without a transcript.'
    else Err := 'Gemini: ' + Err;
    Exit;
  end;
  { silence is an answer: no words }
  Result := True;
end;

function GeminiUrl(const Base, Model: string): string;
var
  B: string;
begin
  B := TrimBase(Base);
  if B = '' then B := GeminiDefaultBase;
  Result := B + '/v1beta/models/' + Model + ':generateContent';
end;

(* True when the status is a success; else Err and Status are set. *)
function Answered(const Who: string; const R: THTTPResult; out Err: string;
  out Status: Integer): Boolean;
var
  Said: string;
begin
  Result := False;
  Err := '';
  Status := 502;
  if R.StatusCode <= 0 then
  begin
    Err := 'Could not reach ' + Who + ': ' + R.ErrorMsg;
    Exit;
  end;
  if (R.StatusCode >= 200) and (R.StatusCode < 300) then Exit(True);
  Said := ErrorOf(R.Body);
  if (R.StatusCode = 401) or (R.StatusCode = 403) then
  begin
    Status := 503;
    Err := Who + ' did not accept the API key' + IfThen(Said <> '', ': ' + Said, '.');
  end
  else
    Err := Format('%s answered %d', [Who, R.StatusCode]) + IfThen(Said <> '', ': ' + Said, '.');
end;

function GeminiSpeak(const Base, Key, Model, Voice, Text: string; Audio: TStream;
  out Mime, Err: string; out Status: Integer): Boolean;
var
  R: THTTPResult;
  B: TBytes;
  M, V: string;
begin
  Result := False;
  Mime := '';
  M := Trim(Model);
  if M = '' then M := GeminiDefaultTTSModel;
  V := Trim(Voice);
  if V = '' then V := GeminiDefaultVoice;
  R := PostJSON(GeminiUrl(Base, M), GeminiSpeakBody(V, Text),
                [MakeHeader('x-goog-api-key', Key)], SpeakTimeoutSec);
  if not Answered('Gemini', R, Err, Status) then Exit;
  Status := 502;
  if not GeminiAudioOf(R.Body, B, Mime, Err) then Exit;
  Audio.WriteBuffer(B[0], Length(B));
  Status := 200;
  Result := True;
end;

function GeminiTranscribe(const Base, Key, Model: string; const Audio: TBytes;
  const Mime, Language: string; out Text, Err: string; out Status: Integer): Boolean;
var
  R: THTTPResult;
  M: string;
begin
  Result := False;
  Text := '';
  M := Trim(Model);
  if M = '' then M := GeminiDefaultSTTModel;
  R := PostJSON(GeminiUrl(Base, M), GeminiTranscribeBody(Audio, Mime, Language),
                [MakeHeader('x-goog-api-key', Key)], ListenTimeoutSec);
  if not Answered('Gemini', R, Err, Status) then Exit;
  Status := 502;
  if not GeminiTextOf(R.Body, Text, Err) then Exit;
  Status := 200;
  Result := True;
end;

{ ------------------------------------------------------------------ live -- }

const
  LiveInstruction =
    'You are PasClaw, an assistant, in a spoken conversation. Answer the way one ' +
    'speaks: short, plain sentences, no lists, no markup. In this conversation you ' +
    'cannot run tools, read or change files, browse the web or look anything up. ' +
    'When asked for something that needs that, say so in a sentence and say that it ' +
    'can be typed in the chat, or asked with live conversation turned off.';

function GeminiLiveSetup(const Model, Voice: string): string;
var
  O, G, SC, VC, PV, SI, P, E: TJsonObject;
  Mods, Parts: TJsonArray;
  M, V: string;
begin
  M := Trim(Model);
  if M = '' then M := GeminiDefaultLiveModel;
  if Pos('models/', M) <> 1 then M := 'models/' + M;
  V := Trim(Voice);
  if V = '' then V := GeminiDefaultVoice;
  O := TJsonObject.Create;
  try
    O.PutStr('model', M);
    G := TJsonObject.Create;
    Mods := TJsonArray.Create;
    Mods.AddStr('AUDIO');
    G.PutArray('responseModalities', Mods);
    PV := TJsonObject.Create;
    PV.PutStr('voiceName', V);
    VC := TJsonObject.Create;
    VC.PutObject('prebuiltVoiceConfig', PV);
    SC := TJsonObject.Create;
    SC.PutObject('voiceConfig', VC);
    G.PutObject('speechConfig', SC);
    O.PutObject('generationConfig', G);
    P := TJsonObject.Create;
    P.PutStr('text', LiveInstruction);
    Parts := TJsonArray.Create;
    Parts.AddObject(P);
    SI := TJsonObject.Create;
    SI.PutArray('parts', Parts);
    O.PutObject('systemInstruction', SI);
    E := TJsonObject.Create;
    O.PutObject('inputAudioTranscription', E);
    E := TJsonObject.Create;
    O.PutObject('outputAudioTranscription', E);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function GeminiLiveWsUrl(const Base: string): string;
var
  B: string;
begin
  B := TrimBase(Base);
  if B = '' then B := GeminiDefaultBase;
  if SameText(Copy(B, 1, 8), 'https://') then B := 'wss://' + Copy(B, 9, MaxInt)
  else if SameText(Copy(B, 1, 7), 'http://') then B := 'ws://' + Copy(B, 8, MaxInt);
  Result := B + GeminiLiveWsPath;
end;

function GeminiLiveToken(const Base, Key, SetupJSON: string; out Token, Err: string;
  out Status: Integer): Boolean;
var
  O: TJsonObject;
  R: THTTPResult;
  B, Body: string;
begin
  Result := False;
  Token := '';
  B := TrimBase(Base);
  if B = '' then B := GeminiDefaultBase;
  O := TJsonObject.Create;
  try
    O.PutInt('uses', 1);
    O.PutRaw('bidiGenerateContentSetup', SetupJSON);
    Body := O.ToJSON;
  finally
    O.Free;
  end;
  R := PostJSON(B + '/v1beta/auth_tokens', Body, [MakeHeader('x-goog-api-key', Key)], 30);
  if not Answered('Gemini', R, Err, Status) then Exit;
  Status := 502;
  try O := TJsonObject.Parse(R.Body); except O := nil; end;
  if O <> nil then
  try
    Token := Trim(O.GetStr('name', ''));
  finally
    O.Free;
  end;
  if Token = '' then
  begin
    Err := 'Gemini answered without a token for a live conversation.';
    Exit;
  end;
  Status := 200;
  Result := True;
end;

{ ---------------------------------------------------------------- openai -- }

function OpenAISpeak(const Base, Key, Model, Voice, Text: string; Audio: TStream;
  out Mime, Err: string; out Status: Integer): Boolean;
var
  O: TJsonObject;
  Body, B, M, V, Why, Said: string;
  Mem: TMemoryStream;
  Code: Integer;
  S: RawByteString;
  Ok: Boolean;
begin
  Result := False;
  Mime := '';
  Err := '';
  Status := 502;
  B := TrimBase(Base);
  if B = '' then B := OpenAIDefaultBase;
  M := Trim(Model);
  if M = '' then M := OpenAIDefaultTTSModel;
  V := Trim(Voice);
  if V = '' then V := OpenAIDefaultVoice;
  O := TJsonObject.Create;
  try
    O.PutStr('model', M);
    O.PutStr('input', Text);
    O.PutStr('voice', V);
    O.PutStr('response_format', 'wav');
    Body := O.ToJSON;
  finally
    O.Free;
  end;
  Mem := TMemoryStream.Create;
  try
    if Trim(Key) <> '' then
      Ok := PostJSONToStream(B + '/audio/speech', Body, Mem,
              [MakeHeader('Authorization', 'Bearer ' + Trim(Key))],
              SpeakTimeoutSec, '', 'audio/wav, audio/*, application/json', Code, Why)
    else
      Ok := PostJSONToStream(B + '/audio/speech', Body, Mem, [],
              SpeakTimeoutSec, '', 'audio/wav, audio/*, application/json', Code, Why);
    if (not Ok) and (Code <= 0) then
    begin
      Err := 'Could not reach the speech server at ' + B + ': ' + Why;
      Exit;
    end;
    if (Code < 200) or (Code >= 300) then
    begin
      SetString(S, PAnsiChar(Mem.Memory), Mem.Size);
      Said := ErrorOf(string(S));
      if (Code = 401) or (Code = 403) then
      begin
        Status := 503;
        Err := 'The speech server at ' + B + ' did not accept the API key' +
               IfThen(Said <> '', ': ' + Said, '.');
      end
      else
        Err := Format('The speech server at %s answered %d', [B, Code]) +
               IfThen(Said <> '', ': ' + Said, '.');
      Exit;
    end;
    if Mem.Size < 45 then
    begin
      Err := 'The speech server at ' + B + ' answered without audio.';
      Exit;
    end;
    { told by its first bytes: servers do not all send the type asked for }
    SetString(S, PAnsiChar(Mem.Memory), 4);
    if S = 'RIFF' then Mime := 'audio/wav'
    else if (S = 'OggS') then Mime := 'audio/ogg'
    else if (S = 'fLaC') then Mime := 'audio/flac'
    else Mime := 'audio/mpeg';
    Mem.Position := 0;
    Audio.CopyFrom(Mem, Mem.Size);
    Status := 200;
    Result := True;
  finally
    Mem.Free;
  end;
end;

initialization
  Lock := TCriticalSection.Create;

finalization
  Lock.Free;

end.
