(*
  PasClaw.TTS - reading a reply aloud.

  One function for every surface: text in, an audio file's bytes out. The
  gateway serves it as POST /v1/tts, so the web UI, the web desktop, Studio
  and the FireMonkey desktop all speak through the same code and the same
  setting.

  The engine is a setting ("tts": {"engine": ...}) because there will be
  more than one. This unit has the first:

    replicate   MiniMax Speech 2.8 Turbo on Replicate
                (replicate.com/minimax/speech-2.8-turbo). Needs a Replicate
                API key: "tts": {"replicate_api_key": ...} in config.json,
                or REPLICATE_API_TOKEN in the environment.
    windows     the voices built into Windows (PasClaw.TTS.Windows), on a
                PasClaw that runs on Windows: no key, nothing downloaded,
                nothing sent anywhere. "tts": {"windows_voice": ...} picks
                one of the installed voices.
    beeps       no words: beeping sounds that say what a reply means
                (PasClaw.Sounds) -- an earcon, then a short chatter of its
                first words. No key, nothing downloaded, nothing sent.
    darian      a small English voice built into PasClaw (PasClaw.TTS.
                Darian, a port of Darian by Austin Way, MIT): no key,
                nothing downloaded, nothing sent, any operating system.
                "tts": {"darian_voice": "clear" | "nano" | "pico"}.
    off         never speak.
    ''          automatic: darian, the voice built in -- local, on any
                operating system, nothing sent anywhere. Every other engine
                speaks only when it is chosen. Only on a build without
                darian does automatic look further: a Wyoming server, a
                downloaded voice, the Windows voices, and last the services
                that are sent the text (Gemini, OpenAI, Replicate with a
                key).

  The key is a secret like a provider's: it stays on the gateway, is masked
  in GET /v1/config, and the status this unit reports says only whether
  there is one and where it came from.

  What is sent to Replicate is the reply's text, cleaned for speaking
  (SpeakableText) -- so the setting says plainly that turning this on sends
  what is read aloud to that service.
*)
unit PasClaw.TTS;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Utils,     { TStringArray, for Delphi }
  PasClaw.Config;

const
  TTSEngineReplicate = 'replicate';
  TTSEngineWindows   = 'windows';
  TTSEngineSherpa    = 'sherpa';     { Kokoro and Piper, on this computer }
  TTSEngineWyoming   = 'wyoming';    { a Wyoming server, e.g. wyoming-piper }
  TTSEngineGemini    = 'gemini';     { Gemini's speech models, with the Gemini provider's key }
  TTSEngineOpenAI    = 'openai';     { OpenAI, or any server with its /audio/speech route }
  TTSEngineBeeps     = 'beeps';      { beeping sounds instead of words (PasClaw.Sounds) }
  TTSEngineDarian    = 'darian';     { the small English voice built in (PasClaw.TTS.Darian) }
  TTSReplicateQwen   = 'qwen3-tts';  { tts.replicate_model: Qwen3-TTS instead of MiniMax }
  TTSQwenModel       = 'qwen/qwen3-tts';
  TTSQwenDefaultVoice = 'Serena';
  TTSEngineOff       = 'off';
  TTSDefaultVoice    = 'Wise_Woman';
  TTSReplicateModel  = 'minimax/speech-2.8-turbo';
  { What one request may speak. The model takes 10,000 characters; a reply
    longer than this is cut at a sentence, and the status says so. }
  TTSMaxChars        = 6000;

type
  TTTSStatus = record
    Engine:    string;    { the engine that would speak: replicate | off }
    Setting:   string;    { what config says: '' (automatic), replicate, off }
    Available: Boolean;
    Reason:    string;    { why not, in words for a person; '' when available }
    HasKey:    Boolean;
    KeySource: string;    { config.json | env:REPLICATE_API_TOKEN | '' }
    Voice:     string;    { the voice the engine that would speak uses }
  end;

var
  (* For tests, which do not run on Windows: 0 asks the machine, 1 pretends
     the Windows voices in TTSTestWindowsVoices are installed, 2 pretends
     there are none. *)
  TTSTestWindows: Integer = 0;
  TTSTestWindowsVoices: TStringArray;
  (* For tests: 0 asks the build, 1 pretends the Darian voices are built
     in, 2 pretends they are not. *)
  TTSTestDarian: Integer = 0;

{ The installed Windows voices' names ([] where there are none). }
function TTSWindowsVoices: TStringArray;

(* What would speak right now, and if nothing would, why. Home is
   PASCLAW_HOME, where downloaded voices are; without it there are none. *)
function TTSStatusOf(const T: TTTSConfig): TTTSStatus; overload;
function TTSStatusOf(const T: TTTSConfig; const Home: string): TTTSStatus; overload;

{ The status as JSON for GET /v1/tts, with the voices to choose from. Never
  the key. }
function TTSStatusJSON(const T: TTTSConfig): string; overload;
function TTSStatusJSON(const T: TTTSConfig; const Home: string): string; overload;

(* Speak Text. On True, Audio holds the file and Mime its type
   (audio/mpeg). Voice '' uses the configured one. On False, Err says why
   in words for a person and Status is the HTTP status to answer with
   (400 nothing to say, 503 not set up, 502 the service failed). *)
function Speak(const T: TTTSConfig; const Text, Voice: string;
  Audio: TStream; out Mime, Err: string; out Status: Integer): Boolean; overload;
function Speak(const T: TTTSConfig; const Home, Text, Voice: string;
  Audio: TStream; out Mime, Err: string; out Status: Integer): Boolean; overload;

(* A reply as it should be read aloud: code blocks left out (said as "code
   omitted" once per block), the tool lines the chat shows as cards ("⏺"
   calls, "⎿" results, "✗" failures) left out entirely, markdown marks,
   link targets, tables' pipes and bare URLs removed, and the result cut at
   a sentence when it is longer than MaxChars. Public for tests. *)
function SpeakableText(const Markdown: string; MaxChars: Integer;
  out Truncated: Boolean): string;

{ The body of the Replicate prediction request. Public for tests. }
function ReplicateRequestJSON(const Text, Voice: string): string; overload;
{ The same for the Replicate model Model ('' = MiniMax, 'qwen3-tts'). }
function ReplicateRequestJSON(const Model, Text, Voice: string): string; overload;
{ Qwen3-TTS's preset speakers. }
function TTSQwenVoices: TStringArray;

(* What a Replicate prediction answer says: its status, the output URL when
   it has one, the URL to poll, and its error. False when Body is not a
   prediction. Public for tests. *)
function ParsePrediction(const Body: string; out State, OutputURL, PollURL,
  PredErr: string): Boolean;

(* The Replicate API key in effect (config.json's, else REPLICATE_API_TOKEN)
   and where it came from, and the API's address. Speech to text on
   Replicate uses the same ones. *)
function TTSReplicateKey(const T: TTTSConfig; out Source: string): string;
function TTSReplicateBase(const T: TTTSConfig): string;

(* Ask the Wyoming server at Address (host:port) what it offers: the names
   of its voices (Kind 'tts') or of its speech models (Kind 'asr'). False
   with Err when the address is not one or the server does not answer. *)
function WyomingOffers(const Address, Kind: string; out Names: TStringArray;
  out Err: string): Boolean;

{ The voices offered in settings: MiniMax's built-in ones. A voice id from
  MiniMax's voice-cloning model works too; it is typed, not listed. }
function TTSVoices: TStringArray;

implementation

uses
  StrUtils, DateUtils, Math, SyncObjs,
  PasClaw.JSON,
  PasClaw.Logger,
  PasClaw.TTS.Windows,
  PasClaw.Sherpa,
  PasClaw.Wyoming,
  PasClaw.Speech.Providers,
  PasClaw.Sounds,
  PasClaw.TTS.Darian,
  PasClaw.Providers.HTTP;

const
  ReplicateDefaultBase = 'https://api.replicate.com';
  { how long one reply may take to come back as audio }
  PredictTimeoutSec  = 60;
  PollEveryMs        = 700;
  PollForSec         = 45;
  MaxAudioBytes      = 32 * 1024 * 1024;

function TTSVoices: TStringArray;
const
  V: array[0..11] of string = (
    'Wise_Woman', 'Friendly_Person', 'Inspirational_girl', 'Deep_Voice_Man',
    'Calm_Woman', 'Casual_Guy', 'Lively_Girl', 'Patient_Man', 'Young_Knight',
    'Determined_Man', 'Lovely_Girl', 'Elegant_Man');
var
  I: Integer;
begin
  SetLength(Result, Length(V));
  for I := 0 to High(V) do Result[I] := V[I];
end;

{ ---------------------------------------------------------------- status -- }

function TTSQwenVoices: TStringArray;
const
  V: array[0..8] of string = ('Serena', 'Vivian', 'Sohee', 'Ono_anna', 'Aiden',
    'Dylan', 'Eric', 'Ryan', 'Uncle_fu');
var
  I: Integer;
begin
  SetLength(Result, Length(V));
  for I := 0 to High(V) do Result[I] := V[I];
end;

function IsQwen(const T: TTTSConfig): Boolean;
begin
  Result := SameText(Trim(T.ReplicateModel), TTSReplicateQwen);
end;

{ the configured voice when the Replicate model in use has it, else that model's default }
function ReplicateVoice(const T: TTTSConfig): string;
var
  V: TStringArray;
  I: Integer;
begin
  Result := Trim(T.Voice);
  if not IsQwen(T) then
  begin
    if Result = '' then Result := TTSDefaultVoice;
    Exit;
  end;
  V := TTSQwenVoices;
  for I := 0 to High(V) do
    if SameText(V[I], Result) then Exit(V[I]);
  Result := TTSQwenDefaultVoice;
end;

function ReplicateKey(const T: TTTSConfig; out Source: string): string;
var
  Via: string;
begin
  (* tts.replicate_via: "key" an API key only, "mcp" the Replicate MCP
     sign-in only, empty a key when there is one and the sign-in otherwise.
     Through MCP there is no key: Source says so and the result is a
     stand-in that is never sent anywhere. *)
  Via := LowerCase(Trim(T.ReplicateVia));
  Source := '';
  Result := '';
  if Via <> 'mcp' then
  begin
    Result := Trim(T.ReplicateAPIKey);
    (* a ${VAR} marker whose variable is unset is no key *)
    if (Copy(Result, 1, 2) = '${') then Result := '';
    if Result <> '' then
    begin
      Source := 'config.json';
      Exit;
    end;
    Result := Trim(GetEnvironmentVariable('REPLICATE_API_TOKEN'));
    if Result <> '' then
    begin
      Source := 'env:REPLICATE_API_TOKEN';
      Exit;
    end;
  end;
  if (Via <> 'key') and ReplicateMCPIsReady then
  begin
    Source := ReplicateViaMCPSource;
    Result := 'mcp';
  end;
end;

function ReplicateBase(const T: TTTSConfig): string;
begin
  Result := Trim(T.ReplicateBaseURL);
  if Result = '' then Result := Trim(GetEnvironmentVariable('REPLICATE_API_BASE'));
  if Result = '' then Result := ReplicateDefaultBase;
  while (Result <> '') and (Result[Length(Result)] = '/') do
    SetLength(Result, Length(Result) - 1);
end;

function TTSWindowsVoices: TStringArray;
begin
  case TTSTestWindows of
    1: Result := Copy(TTSTestWindowsVoices, 0, Length(TTSTestWindowsVoices));
    2: SetLength(Result, 0);
  else
    Result := WindowsVoices;
  end;
end;

(* The Windows voice to speak with: Wanted when it is installed, else the
   first installed one ('' when there are none). *)
function PickWindowsVoice(const Wanted: string): string;
var
  V: TStringArray;
  I: Integer;
begin
  V := TTSWindowsVoices;
  Result := '';
  if Length(V) = 0 then Exit;
  for I := 0 to High(V) do
    if SameText(V[I], Trim(Wanted)) then Exit(V[I]);
  Result := V[0];
end;

(* Whether the Darian voices are built in (TTSTestDarian can pretend). *)
function DarianHere: Boolean;
begin
  case TTSTestDarian of
    1: Result := True;
    2: Result := False;
  else
    Result := DarianBuiltIn;
  end;
end;

function TTSStatusOf(const T: TTTSConfig): TTTSStatus;
begin
  Result := TTSStatusOf(T, '');
end;

function TTSStatusOf(const T: TTTSConfig; const Home: string): TTTSStatus;
var
  Key, Local, WHost: string;
  HasWindows, HasWyoming, HasOpenAI: Boolean;
  WPort: Integer;
  Keys: TSpeechKeys;
begin
  Result := Default(TTTSStatus);
  Result.Setting := LowerCase(Trim(T.Engine));
  Result.Voice := ReplicateVoice(T);
  Keys := SpeechKeys;
  Key := ReplicateKey(T, Result.KeySource);
  Result.HasKey := Key <> '';

  if Result.Setting = TTSEngineOff then
  begin
    Result.Engine := TTSEngineOff;
    Result.Reason := 'Reading aloud is turned off.';
    Exit;
  end;
  if (Result.Setting <> '') and (Result.Setting <> TTSEngineReplicate) and
     (Result.Setting <> TTSEngineWindows) and (Result.Setting <> TTSEngineSherpa) and
     (Result.Setting <> TTSEngineWyoming) and (Result.Setting <> TTSEngineGemini) and
     (Result.Setting <> TTSEngineOpenAI) and (Result.Setting <> TTSEngineBeeps) and
     (Result.Setting <> TTSEngineDarian) then
  begin
    Result.Engine := TTSEngineOff;
    Result.Reason := 'This PasClaw has no voice engine called "' +
      Result.Setting + '" (it has: replicate, gemini, openai, sherpa, wyoming, windows, darian, beeps).';
    Exit;
  end;
  { darian: built in, chosen }
  if Result.Setting = TTSEngineDarian then
  begin
    if not DarianHere then
    begin
      Result.Engine := TTSEngineOff;
      Result.Reason := 'This PasClaw was built without its Darian voices: choose another voice engine.';
      Exit;
    end;
    Result.Engine := TTSEngineDarian;
    Result.Voice := DarianPickVoice(T.DarianVoice);
    Result.Available := True;
    Exit;
  end;
  (* automatic: the voice built in comes first -- local, any operating
     system, nothing sent anywhere. A Wyoming server, a downloaded voice,
     the Windows voices and the services that are sent the text speak
     when they are chosen; automatic looks for them only on a build
     without darian. *)
  if (Result.Setting = '') and DarianHere then
  begin
    Result.Engine := TTSEngineDarian;
    Result.Voice := DarianPickVoice(T.DarianVoice);
    Result.Available := True;
    Exit;
  end;
  { beeps: made here, from nothing but the text }
  if Result.Setting = TTSEngineBeeps then
  begin
    Result.Engine := TTSEngineBeeps;
    Result.Voice := '';
    Result.Available := True;
    Exit;
  end;
  { chosen: a provider PasClaw already has a key for, or a speech server }
  HasOpenAI := (Trim(T.OpenAIBaseURL) <> '') or (Trim(T.OpenAIAPIKey) <> '') or (Keys.OpenAIKey <> '');
  if Result.Setting = TTSEngineGemini then
  begin
    if Keys.GeminiKey = '' then
    begin
      Result.Engine := TTSEngineOff;
      Result.Reason := 'Reading aloud with Gemini uses the Gemini provider''s API key, and ' +
        'PasClaw has no Gemini provider with one: add it in setup (Provider).';
      Exit;
    end;
    Result.Engine := TTSEngineGemini;
    Result.Voice := Trim(T.GeminiVoice);
    if Result.Voice = '' then Result.Voice := GeminiDefaultVoice;
    Result.Available := True;
    Exit;
  end;
  if Result.Setting = TTSEngineOpenAI then
  begin
    if not HasOpenAI then
    begin
      Result.Engine := TTSEngineOff;
      Result.Reason := 'Reading aloud with OpenAI needs an OpenAI provider with an API key, ' +
        'or the address of a speech server of your own: add one in setup (Voice).';
      Exit;
    end;
    Result.Engine := TTSEngineOpenAI;
    Result.Voice := Trim(T.OpenAIVoice);
    if Result.Voice = '' then Result.Voice := OpenAIDefaultVoice;
    Result.Available := True;
    Exit;
  end;
  (* a Wyoming server someone gave the address of: chosen, or automatic on
     a build without darian *)
  HasWyoming := WyomingParseAddress(T.Wyoming, WyomingDefaultTTSPort, WHost, WPort);
  if (Result.Setting = TTSEngineWyoming) or
     ((Result.Setting = '') and HasWyoming) then
  begin
    if not HasWyoming then
    begin
      Result.Engine := TTSEngineOff;
      if Trim(T.Wyoming) = '' then
        Result.Reason := 'Reading aloud through a Wyoming server needs its address ' +
          '(host:port): add it in setup (Voice).'
      else
        Result.Reason := '"' + Trim(T.Wyoming) + '" is not a Wyoming server address (host:port).';
      Exit;
    end;
    Result.Engine := TTSEngineWyoming;
    Result.Voice := Trim(T.WyomingVoice);
    Result.Available := True;
    Exit;
  end;
  { a downloaded Kokoro or Piper voice, with the programs that run it }
  Local := '';
  if (Home <> '') and SherpaRuntimePresent(Home) then
    Local := SherpaPickVoice(Home, T.SherpaVoice);
  if Result.Setting = TTSEngineSherpa then
  begin
    if Local = '' then
    begin
      Result.Engine := TTSEngineOff;
      Result.Reason := 'No voice is downloaded for this computer yet: download ' +
        'Kokoro or a Piper voice in setup (Voice), or choose another voice engine.';
      Exit;
    end;
    Result.Engine := TTSEngineSherpa;
    Result.Voice := Local;
    Result.Available := True;
    Exit;
  end;
  HasWindows := Length(TTSWindowsVoices) > 0;
  (* From here on Setting is '', windows or replicate; '' only on a build
     without darian. Automatic: a voice downloaded on purpose, then the
     Windows voices -- both on this machine -- and only then the services
     that are sent the text. *)
  if (Result.Setting = '') and (Local <> '') then
  begin
    Result.Engine := TTSEngineSherpa;
    Result.Voice := Local;
    Result.Available := True;
    Exit;
  end;
  if (Result.Setting = TTSEngineWindows) or ((Result.Setting = '') and HasWindows) then
  begin
    if not HasWindows then
    begin
      Result.Engine := TTSEngineOff;
      Result.Reason := 'Windows voices are only there when PasClaw runs on ' +
        'Windows, and this one has none: choose another voice engine.';
      Exit;
    end;
    Result.Engine := TTSEngineWindows;
    Result.Voice := PickWindowsVoice(T.WindowsVoice);
    Result.Available := True;
    Exit;
  end;
  (* automatic with nothing local at all: the provider PasClaw already
     talks to, when that provider can speak -- Gemini, then OpenAI itself --
     then Replicate with a key *)
  if Result.Setting = '' then
  begin
    if Keys.GeminiKey <> '' then
    begin
      Result.Engine := TTSEngineGemini;
      Result.Voice := Trim(T.GeminiVoice);
      if Result.Voice = '' then Result.Voice := GeminiDefaultVoice;
      Result.Available := True;
      Exit;
    end;
    if Keys.OpenAIKey <> '' then
    begin
      Result.Engine := TTSEngineOpenAI;
      Result.Voice := Trim(T.OpenAIVoice);
      if Result.Voice = '' then Result.Voice := OpenAIDefaultVoice;
      Result.Available := True;
      Exit;
    end;
  end;
  if Result.HasKey then
  begin
    Result.Engine := TTSEngineReplicate;
    Result.Available := True;
    Exit;
  end;
  Result.Engine := TTSEngineOff;
  if (Result.Setting = TTSEngineReplicate) and SameText(Trim(T.ReplicateVia), 'mcp') then
    Result.Reason := 'Reading aloud is set to use the Replicate MCP server, and none is ' +
      'connected and signed in: add Replicate under MCP and sign in, or use an API key.'
  else if Result.Setting = TTSEngineReplicate then
    Result.Reason := 'Reading aloud needs a Replicate API key (add one in setup, or set ' +
      'REPLICATE_API_TOKEN where PasClaw runs) or the Replicate MCP server, signed in.'
  else
    Result.Reason := 'This PasClaw was built without its Darian voice, and nothing else ' +
      'that reads aloud is set up: download a voice in setup (Voice), or add a Replicate ' +
      'API key, a Gemini or OpenAI provider, or a Wyoming server.';
end;

function TTSStatusJSON(const T: TTTSConfig): string;
begin
  Result := TTSStatusJSON(T, '');
end;

function TTSStatusJSON(const T: TTTSConfig; const Home: string): string;
var
  S: TTTSStatus;
  C: TTTSConfig;
  O, Sh: TJsonObject;
  A: TJsonArray;
  V: TStringArray;
  I: Integer;
begin
  S := TTSStatusOf(T, Home);
  O := TJsonObject.Create;
  try
    O.PutStr ('engine',     S.Engine);
    O.PutStr ('setting',    S.Setting);
    (* what Automatic would use, whatever is chosen: darian whenever it is
       built in, so a client can say so beside the choice *)
    C := T;
    C.Engine := '';
    O.PutStr ('automatic',  TTSStatusOf(C, Home).Engine);
    O.PutBool('available',  S.Available);
    O.PutStr ('reason',     S.Reason);
    O.PutBool('has_key',    S.HasKey);
    O.PutStr ('key_source', S.KeySource);
    O.PutStr ('replicate_via', LowerCase(Trim(T.ReplicateVia)));
    O.PutBool('replicate_mcp', ReplicateMCPIsReady);
    O.PutStr ('voice',      S.Voice);
    { the Replicate voice, whichever engine speaks: the form shows both }
    O.PutStr('replicate_voice', ReplicateVoice(T));
    if IsQwen(T) then
    begin
      O.PutStr('replicate_model', TTSReplicateQwen);
      O.PutStr('model', TTSQwenModel);
    end
    else
    begin
      O.PutStr('replicate_model', '');
      O.PutStr('model', TTSReplicateModel);
    end;
    A := TJsonArray.Create;
    V := TTSQwenVoices;
    for I := 0 to High(V) do A.AddStr(V[I]);
    O.PutArray('qwen_voices', A);
    { Gemini and OpenAI: whether PasClaw has a key for them, and what is set }
    O.PutBool('has_gemini', SpeechKeys.GeminiKey <> '');
    O.PutBool('has_openai', SpeechKeys.OpenAIKey <> '');
    O.PutStr ('gemini_model', IfThen(Trim(T.GeminiModel) <> '', Trim(T.GeminiModel), GeminiDefaultTTSModel));
    O.PutStr ('gemini_voice', IfThen(Trim(T.GeminiVoice) <> '', Trim(T.GeminiVoice), GeminiDefaultVoice));
    A := TJsonArray.Create;
    V := GeminiVoices;
    for I := 0 to High(V) do A.AddStr(V[I]);
    O.PutArray('gemini_voices', A);
    (* live voice conversation: the web UI's Voice button uses it when
       available is true *)
    Sh := TJsonObject.Create;
    { opt-in: it is talk only, and the normal conversation is the one that runs tools }
    Sh.PutBool('available', (SpeechKeys.GeminiKey <> '') and SameText(Trim(T.Live), 'on'));
    if not SameText(Trim(T.Live), 'on') then
      Sh.PutStr('reason', 'Live conversation is not turned on (tts.live).')
    else if SpeechKeys.GeminiKey = '' then
      Sh.PutStr('reason', 'Live conversation needs a Gemini provider with a key.')
    else
      Sh.PutStr('reason', '');
    Sh.PutStr('model', IfThen(Trim(T.LiveModel) <> '', Trim(T.LiveModel), GeminiDefaultLiveModel));
    O.PutObject('live', Sh);
    O.PutStr ('openai_base_url', Trim(T.OpenAIBaseURL));
    O.PutBool('openai_has_key', Trim(T.OpenAIAPIKey) <> '');
    O.PutStr ('openai_model', IfThen(Trim(T.OpenAIModel) <> '', Trim(T.OpenAIModel), OpenAIDefaultTTSModel));
    O.PutStr ('openai_voice', IfThen(Trim(T.OpenAIVoice) <> '', Trim(T.OpenAIVoice), OpenAIDefaultVoice));
    if (S.Engine = TTSEngineWindows) or (S.Engine = TTSEngineSherpa) or (S.Engine = TTSEngineBeeps) or
       (S.Engine = TTSEngineDarian) then
      O.PutStr('sends_to', '')            { spoken on this machine }
    else if S.Engine = TTSEngineWyoming then
      O.PutStr('sends_to', 'the Wyoming server at ' + Trim(T.Wyoming))
    else if S.Engine = TTSEngineGemini then
      O.PutStr('sends_to', 'Google (Gemini, with the Gemini provider''s key)')
    else if S.Engine = TTSEngineOpenAI then
    begin
      if Trim(T.OpenAIBaseURL) <> '' then
        O.PutStr('sends_to', 'the speech server at ' + Trim(T.OpenAIBaseURL))
      else
        O.PutStr('sends_to', 'OpenAI (with the OpenAI provider''s key)');
    end
    else if IsQwen(T) then
      O.PutStr('sends_to', 'Replicate (Qwen3-TTS)')
    else
      O.PutStr('sends_to', 'Replicate (MiniMax Speech 2.8 Turbo)');
    A := TJsonArray.Create;
    V := TTSWindowsVoices;
    for I := 0 to High(V) do A.AddStr(V[I]);
    O.PutBool('windows_available', Length(V) > 0);
    O.PutStr ('windows_voice', PickWindowsVoice(T.WindowsVoice));
    O.PutArray('windows_voices', A);
    A := TJsonArray.Create;
    V := TTSVoices;
    for I := 0 to High(V) do A.AddStr(V[I]);
    O.PutArray('voices', A);
    (* Kokoro and Piper: the voice that would be used, every voice with
       the model it needs, and what is downloaded or downloading *)
    if Home <> '' then
    begin
      O.PutStr('sherpa_voice', SherpaPickVoice(Home, T.SherpaVoice));
      { what config says, which is not always what is used: a client
        saving a choice compares against this }
      O.PutStr('sherpa_voice_setting', LowerCase(Trim(T.SherpaVoice)));
      A := TJsonArray.Create;
      V := SherpaVoices;
      for I := 0 to High(V) do
      begin
        Sh := TJsonObject.Create;
        Sh.PutStr('voice', V[I]);
        Sh.PutStr('item', SherpaVoiceItem(V[I]));
        A.AddObject(Sh);
      end;
      O.PutArray('sherpa_voices', A);
      Sh := TJsonObject.Create;
      SherpaStatusInto(Sh, Home, SherpaKindVoice);
      O.PutObject('sherpa', Sh);
    end;
    O.PutStr('wyoming', Trim(T.Wyoming));
    O.PutStr('wyoming_voice', Trim(T.WyomingVoice));
    { the voice built in: whether it is, the one that would speak, what config says }
    O.PutBool('darian_available', DarianHere);
    O.PutStr('darian_voice', DarianPickVoice(T.DarianVoice));
    O.PutStr('darian_voice_setting', LowerCase(Trim(T.DarianVoice)));
    A := TJsonArray.Create;
    V := DarianVoices;
    for I := 0 to High(V) do A.AddStr(V[I]);
    O.PutArray('darian_voices', A);
    A := TJsonArray.Create;
    A.AddStr(TTSEngineReplicate);
    A.AddStr(TTSEngineGemini);
    A.AddStr(TTSEngineOpenAI);
    A.AddStr(TTSEngineSherpa);
    A.AddStr(TTSEngineWyoming);
    A.AddStr(TTSEngineWindows);
    A.AddStr(TTSEngineDarian);
    A.AddStr(TTSEngineBeeps);
    A.AddStr(TTSEngineOff);
    O.PutArray('engines', A);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function WyomingOffers(const Address, Kind: string; out Names: TStringArray;
  out Err: string): Boolean;
var
  Host, Info, Sub: string;
  Port, DefPort, I, J, N: Integer;
  O, P, V: TJsonObject;
  Progs, Items: TJsonArray;
begin
  Result := False;
  SetLength(Names, 0);
  if Kind = 'asr' then DefPort := WyomingDefaultSTTPort else DefPort := WyomingDefaultTTSPort;
  if not WyomingParseAddress(Address, DefPort, Host, Port) then
  begin
    Err := '"' + Trim(Address) + '" is not a Wyoming server address (host:port).';
    Exit;
  end;
  if not WyomingDescribe(Host, Port, 5000, Info, Err) then Exit;
  if Kind = 'asr' then Sub := 'models' else Sub := 'voices';
  try O := TJsonObject.Parse(Info); except O := nil; end;
  if O = nil then
  begin
    Err := 'The Wyoming server answered with something that is not its description.';
    Exit;
  end;
  N := 0;
  try
    Progs := O.ChildArray(Kind);
    if Progs <> nil then
    try
      for I := 0 to Progs.Count - 1 do
      begin
        P := Progs.ItemObject(I);
        if P = nil then Continue;
        try
          Items := P.ChildArray(Sub);
          if Items <> nil then
          try
            for J := 0 to Items.Count - 1 do
            begin
              V := Items.ItemObject(J);
              if V = nil then Continue;
              try
                if V.GetStr('name', '') <> '' then
                begin
                  SetLength(Names, N + 1);
                  Names[N] := V.GetStr('name', '');
                  Inc(N);
                end;
              finally
                V.Free;
              end;
            end;
          finally
            Items.Free;
          end;
        finally
          P.Free;
        end;
      end;
    finally
      Progs.Free;
    end;
  finally
    O.Free;
  end;
  if (N = 0) and (Kind <> 'asr') then
  begin
    Err := 'The server at ' + Trim(Address) + ' is a Wyoming server, but it offers no voices ' +
           '(is it a speech-to-text one?).';
    Exit;
  end;
  if (Kind = 'asr') and (N = 0) then
  begin
    Err := 'The server at ' + Trim(Address) + ' is a Wyoming server, but it offers no speech ' +
           'recognition (is it a text-to-speech one?).';
    Exit;
  end;
  Result := True;
end;

function TTSReplicateKey(const T: TTTSConfig; out Source: string): string;
begin
  Result := ReplicateKey(T, Source);
end;

function TTSReplicateBase(const T: TTTSConfig): string;
begin
  Result := ReplicateBase(T);
end;

{ ------------------------------------------------------------------ text -- }

function IsUrlStart(const S: string; I: Integer): Boolean;
begin
  Result := (Copy(S, I, 7) = 'http://') or (Copy(S, I, 8) = 'https://');
end;

{ One line with its inline markdown taken off. }
function CleanLine(const Line: string): string;
var
  I, J, K: Integer;
  S: string;
  C: Char;
begin
  S := Line;
  { images go, links keep their words: ![alt](url) -> '', [words](url) -> words }
  I := 1;
  Result := '';
  while I <= Length(S) do
  begin
    C := S[I];
    if (C = '!') and (I < Length(S)) and (S[I + 1] = '[') then
    begin
      J := Pos(']', Copy(S, I, MaxInt));
      if (J > 0) and (I + J <= Length(S)) and (S[I + J] = '(') then
      begin
        K := Pos(')', Copy(S, I + J, MaxInt));
        if K > 0 then
        begin
          Inc(I, J + K);
          Continue;
        end;
      end;
    end;
    if C = '[' then
    begin
      J := Pos(']', Copy(S, I, MaxInt));
      if (J > 0) and (I + J <= Length(S)) and (S[I + J] = '(') then
      begin
        K := Pos(')', Copy(S, I + J, MaxInt));
        if K > 0 then
        begin
          Result := Result + Copy(S, I + 1, J - 2);
          Inc(I, J + K);
          Continue;
        end;
      end;
    end;
    { a bare URL is noise read aloud }
    if (C = 'h') and IsUrlStart(S, I) then
    begin
      while (I <= Length(S)) and (S[I] > ' ') do Inc(I);
      Result := Result + 'link';
      Continue;
    end;
    { emphasis, code ticks, table pipes, strike-through }
    if (C = '*') or (C = '`') or (C = '|') or (C = '~') then
    begin
      if C = '|' then Result := Result + ' ';
      Inc(I);
      Continue;
    end;
    { _ only as emphasis: at a word's edge, not inside snake_case }
    if (C = '_') and ((I = 1) or (S[I - 1] <= ' ') or (I = Length(S)) or
                      (S[I + 1] <= ' ') or (S[I + 1] = '_') or (S[I - 1] = '_')) then
    begin
      Inc(I);
      Continue;
    end;
    Result := Result + C;
    Inc(I);
  end;
  Result := Trim(Result);
  { heading marks, quote marks, list bullets at the start }
  while (Result <> '') and ((Result[1] = '#') or (Result[1] = '>')) do
    Result := Trim(Copy(Result, 2, MaxInt));
  if (Length(Result) > 1) and ((Result[1] = '-') or (Result[1] = '+')) and
     (Result[2] = ' ') then
    Result := Trim(Copy(Result, 3, MaxInt));
  { a table's rule line: only dashes, colons and spaces }
  K := 0;
  for I := 1 to Length(Result) do
    if not ((Result[I] = '-') or (Result[I] = ':') or (Result[I] = ' ')) then Inc(K);
  if K = 0 then Result := '';
end;

(* The tool lines a reply's text carries (PasClaw.Gateway.ToolView): a
   call ("⏺ name(args)"), its result ("⎿ ..."), a failure ("✗ ..."). The
   chat draws them as cards; spoken, they were the tool's name and its
   arguments read out between the sentences. Encoded as ToolView does, for
   either compiler's string type. *)
const
  {$IFDEF FPC}
  SPEAK_SKIP_CALL   = #$E2#$8F#$BA;
  SPEAK_SKIP_RESULT = #$E2#$8E#$BF;
  SPEAK_SKIP_ERROR  = #$E2#$9C#$97;
  {$ELSE}
  SPEAK_SKIP_CALL   = #$23FA;
  SPEAK_SKIP_RESULT = #$23BF;
  SPEAK_SKIP_ERROR  = #$2717;
  {$ENDIF}

function IsToolLine(const T: string): Boolean;
begin
  Result := (Copy(T, 1, Length(SPEAK_SKIP_CALL)) = SPEAK_SKIP_CALL) or
            (Copy(T, 1, Length(SPEAK_SKIP_RESULT)) = SPEAK_SKIP_RESULT) or
            (Copy(T, 1, Length(SPEAK_SKIP_ERROR)) = SPEAK_SKIP_ERROR);
end;

function SpeakableText(const Markdown: string; MaxChars: Integer;
  out Truncated: Boolean): string;
var
  Lines: TStringList;
  I, Cut: Integer;
  L, T: string;
  InCode: Boolean;
begin
  Truncated := False;
  Result := '';
  Lines := TStringList.Create;
  try
    Lines.Text := StringReplace(Markdown, #13#10, #10, [rfReplaceAll]);
    InCode := False;
    for I := 0 to Lines.Count - 1 do
    begin
      L := Lines[I];
      T := Trim(L);
      if (Copy(T, 1, 3) = '```') or (Copy(T, 1, 3) = '~~~') then
      begin
        InCode := not InCode;
        if InCode then Result := Result + 'Code omitted. ';
        Continue;
      end;
      if InCode then Continue;
      { a tool's call or result: never read out }
      if IsToolLine(T) then Continue;
      T := CleanLine(L);
      if T = '' then Continue;
      { a line that does not end a sentence still ends a thought }
      if not CharInSet(T[Length(T)], ['.', '!', '?', ':', ';', ',']) then T := T + '.';
      Result := Result + T + ' ';
    end;
  finally
    Lines.Free;
  end;
  Result := Trim(Result);
  if (MaxChars > 0) and (Length(Result) > MaxChars) then
  begin
    Truncated := True;
    Cut := MaxChars;
    { back to the end of a sentence, when there is one in the last stretch }
    I := Cut;
    while (I > MaxChars - 400) and (I > 1) and
          not CharInSet(Result[I], ['.', '!', '?']) do Dec(I);
    if (I > 1) and CharInSet(Result[I], ['.', '!', '?']) then Cut := I;
    Result := Utf8SafeTruncate(Result, Cut);
  end;
end;

{ ------------------------------------------------------------- replicate -- }

function ReplicateRequestJSON(const Text, Voice: string): string;
begin
  Result := ReplicateRequestJSON('', Text, Voice);
end;

function ReplicateInputJSON(const Model, Text, Voice: string): string;
var
  Input: TJsonObject;
begin
  Input := TJsonObject.Create;
  try
    Input.PutStr('text', Text);
    if SameText(Trim(Model), TTSReplicateQwen) then
    begin
      { Qwen3-TTS: one of its preset speakers, the language found from the text }
      Input.PutStr('mode', 'custom_voice');
      Input.PutStr('speaker', Voice);
      Input.PutStr('language', 'auto');
    end
    else
    begin
      Input.PutStr('voice_id', Voice);
      Input.PutStr('audio_format', 'mp3');
      Input.PutStr('emotion', 'auto');
      Input.PutStr('language_boost', 'Automatic');
      Input.PutBool('english_normalization', True);
    end;
    Result := Input.ToJSON;
  finally
    Input.Free;
  end;
end;

function ReplicateRequestJSON(const Model, Text, Voice: string): string;
begin
  Result := '{"input":' + ReplicateInputJSON(Model, Text, Voice) + '}';
end;

function ParsePrediction(const Body: string; out State, OutputURL, PollURL,
  PredErr: string): Boolean;
var
  O, Urls: TJsonObject;
  Arr: TJsonArray;
begin
  State := ''; OutputURL := ''; PollURL := ''; PredErr := '';
  Result := False;
  O := JsonTryParse(Body);
  if O = nil then Exit;
  try
    State := O.GetStr('status', '');
    PredErr := O.GetStr('error', '');
    if PredErr = '' then PredErr := O.GetStr('detail', '');   { an API refusal }
    OutputURL := O.GetStr('output', '');
    if OutputURL = '' then
    begin
      { some models answer with a list of files }
      Arr := O.ChildArray('output');
      if Arr <> nil then
      try
        if Arr.Count > 0 then OutputURL := Arr.ItemStr(0, '');
      finally
        Arr.Free;      { a wrapper; the data stays O's }
      end;
    end;
    Urls := O.ChildObject('urls');
    if Urls <> nil then
    try
      PollURL := Urls.GetStr('get', '');
    finally
      Urls.Free;
    end;
    Result := (State <> '') or (PredErr <> '');
  finally
    O.Free;
  end;
end;

function HttpsOrLocal(const Url: string): Boolean;
var
  L: string;
begin
  L := LowerCase(Url);
  Result := (Copy(L, 1, 8) = 'https://') or
            (Copy(L, 1, 17) = 'http://127.0.0.1:') or
            (Copy(L, 1, 17) = 'http://localhost:');
end;

function SpeakReplicate(const T: TTTSConfig; const Text, Voice: string;
  Audio: TStream; out Mime, Err: string; out Status: Integer): Boolean;
var
  Key, Src, Base, State, OutURL, PollURL, PredErr, ModelPath, Body, Pred: string;
  R: THTTPResult;
  Waited: Int64;
  PollStart: TDateTime;
  Start: Int64;
begin
  Result := False;
  Mime := '';
  Status := 502;
  Key := ReplicateKey(T, Src);
  Base := ReplicateBase(T);
  if IsQwen(T) then ModelPath := TTSQwenModel else ModelPath := TTSReplicateModel;
  if Src = ReplicateViaMCPSource then
  begin
    { through the Replicate MCP server: it runs the prediction, the file is fetched as usual }
    Body := ReplicateInputJSON(T.ReplicateModel, Text, Voice);
    { a different variable for the answer: an out string is emptied on the way in }
    if not ReplicateMCPRun(ModelPath, Body, PollForSec, Pred, Err) then
    begin
      Err := 'Replicate (through its MCP server): ' + Err;
      Exit;
    end;
    if not ParsePrediction(Pred, State, OutURL, PollURL, PredErr) then
    begin
      Err := 'The Replicate MCP server answered with something that is not a prediction.';
      Exit;
    end;
    PollURL := '';
  end
  else
  begin
  R := PostJSON(Base + '/v1/models/' + ModelPath + '/predictions',
                ReplicateRequestJSON(T.ReplicateModel, Text, Voice),
                [MakeHeader('Authorization', 'Bearer ' + Key),
                 MakeHeader('Prefer', 'wait')],
                PredictTimeoutSec);
  if R.StatusCode <= 0 then
  begin
    Err := 'Could not reach Replicate: ' + R.ErrorMsg;
    Exit;
  end;
  if not ParsePrediction(R.Body, State, OutURL, PollURL, PredErr) then
  begin
    Err := Format('Replicate answered %d with something that is not a prediction.',
                  [R.StatusCode]);
    Exit;
  end;
  if (R.StatusCode = 401) or (R.StatusCode = 403) then
  begin
    Status := 503;
    Err := 'Replicate did not accept the API key (' + Src + ')' +
           IfThen(PredErr <> '', ': ' + PredErr, '.');
    Exit;
  end;
  if (R.StatusCode < 200) or (R.StatusCode >= 300) then
  begin
    Err := Format('Replicate answered %d', [R.StatusCode]) +
           IfThen(PredErr <> '', ': ' + PredErr, '.');
    Exit;
  end;

  { "Prefer: wait" usually returns it finished; when it does not, ask again }
  (* By the clock, not by the sleeps: a slow poll counts against the
     deadline too, and no single poll may run past it. *)
  PollStart := Now;
  while (State <> 'succeeded') and (State <> 'failed') and (State <> 'canceled') and
        (PollURL <> '') and HttpsOrLocal(PollURL) do
  begin
    Waited := MilliSecondsBetween(Now, PollStart) + PollEveryMs;
    if Waited >= PollForSec * 1000 then Break;
    Sleep(PollEveryMs);
    R := GetJSONURL(PollURL, [MakeHeader('Authorization', 'Bearer ' + Key)],
                    Max(1, (PollForSec * 1000 - Waited + 999) div 1000));
    if not ParsePrediction(R.Body, State, OutURL, PollURL, PredErr) then Break;
  end;
  end;
  if State <> 'succeeded' then
  begin
    if PredErr <> '' then Err := 'Replicate could not speak it: ' + PredErr
    else Err := 'Replicate did not finish in time (status: ' + State + ').';
    Exit;
  end;
  if (OutURL = '') or not HttpsOrLocal(OutURL) then
  begin
    Err := 'Replicate finished without an audio file.';
    Exit;
  end;

  Start := Audio.Position;
  R := GetURLToStream(OutURL, Audio, [], 60);
  if (R.StatusCode < 200) or (R.StatusCode >= 300) then
  begin
    Err := Format('Could not fetch the audio (%d %s).', [R.StatusCode, R.ErrorMsg]);
    Exit;
  end;
  if (Audio.Position - Start <= 0) or (Audio.Position - Start > MaxAudioBytes) then
  begin
    Err := 'The audio file was empty or too large.';
    Exit;
  end;
  { what the file host says it is, when it says audio; we asked for mp3 }
  Mime := LowerCase(Trim(R.ContentType));
  if Pos(';', Mime) > 0 then Mime := Trim(Copy(Mime, 1, Pos(';', Mime) - 1));
  if Copy(Mime, 1, 6) <> 'audio/' then
  begin
    if AnsiEndsText('.wav', OutURL) then Mime := 'audio/wav' else Mime := 'audio/mpeg';
  end;
  Status := 200;
  Result := True;
end;

function Speak(const T: TTTSConfig; const Text, Voice: string;
  Audio: TStream; out Mime, Err: string; out Status: Integer): Boolean;
begin
  Result := Speak(T, '', Text, Voice, Audio, Mime, Err, Status);
end;

(* ---------------------------------------------------------------- cache --
   What was just spoken, kept for a while: pressing Speak on the same reply
   again -- or a second client asking for it -- plays at once and is not
   paid for twice. In memory only; a different voice, engine, model, key or
   text is a different entry. *)
const
  SpeakCacheSeconds = 30 * 60;
  SpeakCacheEntries = 24;
  SpeakCacheBytes   = 48 * 1024 * 1024;

type
  TSpokenEntry = record
    Key, Mime: string;
    Data: TBytes;
    At: TDateTime;
  end;

var
  SpokenLock: TCriticalSection;
  Spoken: array of TSpokenEntry;

function SpokenKey(const T: TTTSConfig; const Home, Text, Voice: string): string;
var
  Src: string;
  Keys: TSpeechKeys;
begin
  Keys := SpeechKeys;
  ReplicateKey(T, Src);
  Result := string.Join(#1, [T.Engine, T.Voice, T.ReplicateModel, T.ReplicateVia, T.ReplicateAPIKey,
    T.ReplicateBaseURL, Src, T.GeminiModel, T.GeminiVoice, Keys.GeminiKey, T.OpenAIBaseURL,
    T.OpenAIAPIKey, T.OpenAIModel, T.OpenAIVoice, Keys.OpenAIKey, T.SherpaVoice, T.DarianVoice, T.Wyoming,
    T.WyomingVoice, T.WindowsVoice, Home, Voice, Text]);
end;

function SpokenGet(const Key: string; Audio: TStream; out Mime: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  SpokenLock.Acquire;
  try
    for I := 0 to High(Spoken) do
      if (Spoken[I].Key = Key) and (SecondsBetween(Now, Spoken[I].At) < SpeakCacheSeconds) and
         (Length(Spoken[I].Data) > 0) then
      begin
        Audio.WriteBuffer(Spoken[I].Data[0], Length(Spoken[I].Data));
        Mime := Spoken[I].Mime;
        Exit(True);
      end;
  finally
    SpokenLock.Release;
  end;
end;

procedure SpokenPut(const Key, Mime: string; Audio: TStream; Start: Int64);
var
  I, N, Oldest: Integer;
  Total: Int64;
  E: TSpokenEntry;
begin
  N := Audio.Position - Start;
  if (N <= 0) or (N > SpeakCacheBytes div 4) then Exit;
  E.Key := Key; E.Mime := Mime; E.At := Now;
  SetLength(E.Data, N);
  Audio.Position := Start;
  Audio.ReadBuffer(E.Data[0], N);
  SpokenLock.Acquire;
  try
    { out with the stale ones and this key's earlier one; then the oldest until it fits }
    for I := High(Spoken) downto 0 do
      if (Spoken[I].Key = Key) or (SecondsBetween(Now, Spoken[I].At) >= SpeakCacheSeconds) then
        Delete(Spoken, I, 1);
    repeat
      Total := N; Oldest := -1;
      for I := 0 to High(Spoken) do
      begin
        Inc(Total, Length(Spoken[I].Data));
        if (Oldest < 0) or (Spoken[I].At < Spoken[Oldest].At) then Oldest := I;
      end;
      if (Oldest >= 0) and ((Total > SpeakCacheBytes) or (Length(Spoken) >= SpeakCacheEntries)) then
        Delete(Spoken, Oldest, 1)
      else
        Break;
    until False;
    SetLength(Spoken, Length(Spoken) + 1);
    Spoken[High(Spoken)] := E;
  finally
    SpokenLock.Release;
  end;
end;

function SpeakNow(const T: TTTSConfig; const Home, Text, Voice: string;
  Audio: TStream; out Mime, Err: string; out Status: Integer): Boolean; forward;

function Speak(const T: TTTSConfig; const Home, Text, Voice: string;
  Audio: TStream; out Mime, Err: string; out Status: Integer): Boolean;
var
  Key: string;
  Start: Int64;
begin
  Err := '';
  Key := SpokenKey(T, Home, Text, Voice);
  if SpokenGet(Key, Audio, Mime) then
  begin
    Status := 200;
    LogInfo('tts: spoke %d characters again, from what was kept', [Length(Text)]);
    Exit(True);
  end;
  Start := Audio.Position;
  Result := SpeakNow(T, Home, Text, Voice, Audio, Mime, Err, Status);
  if Result then SpokenPut(Key, Mime, Audio, Start);
end;

function SpeakNow(const T: TTTSConfig; const Home, Text, Voice: string;
  Audio: TStream; out Mime, Err: string; out Status: Integer): Boolean;
var
  S: TTTSStatus;
  Say, V, WHost: string;
  Cut: Boolean;
  WPort, QI: Integer;
  Keys: TSpeechKeys;
  QV: TStringArray;
  Wav: TBytes;
begin
  Result := False;
  Mime := '';
  Err := '';
  S := TTSStatusOf(T, Home);
  if not S.Available then
  begin
    Status := 503;
    Err := S.Reason;
    Exit;
  end;
  Say := SpeakableText(Text, TTSMaxChars, Cut);
  if Say = '' then
  begin
    Status := 400;
    Err := 'There is nothing to read aloud in that.';
    Exit;
  end;
  if S.Engine = TTSEngineBeeps then
  begin
    { what the reply means, as an earcon, then a chatter of its first words }
    RenderSound(ClassifyReply(Text), SoundSayText(SoundFinalAnswer(Text, Cut), SoundMaxText), ssDroid, Audio);
    Mime := 'audio/wav';
    Status := 200;
    Result := True;
    LogInfo('tts: %d characters as beeps', [Length(Say)]);
    Exit;
  end;
  if S.Engine = TTSEngineGemini then
  begin
    Keys := SpeechKeys;
    Result := GeminiSpeak(Keys.GeminiBase, Keys.GeminiKey, T.GeminiModel, S.Voice, Say,
      Audio, Mime, Err, Status);
    if Result then
      LogInfo('tts: spoke %d characters with %s (gemini)', [Length(Say), S.Voice])
    else
      LogWarn('tts: %s', [Err]);
    Exit;
  end;
  if S.Engine = TTSEngineOpenAI then
  begin
    Keys := SpeechKeys;
    { a server of one's own with the key given for it; else OpenAI with its provider's }
    if Trim(T.OpenAIBaseURL) <> '' then
      Result := OpenAISpeak(T.OpenAIBaseURL, T.OpenAIAPIKey, T.OpenAIModel, S.Voice, Say,
        Audio, Mime, Err, Status)
    else
      Result := OpenAISpeak(Keys.OpenAIBase, IfThen(Trim(T.OpenAIAPIKey) <> '', T.OpenAIAPIKey, Keys.OpenAIKey),
        T.OpenAIModel, S.Voice, Say, Audio, Mime, Err, Status);
    if Result then
      LogInfo('tts: spoke %d characters with %s (openai)', [Length(Say), S.Voice])
    else
      LogWarn('tts: %s', [Err]);
    Exit;
  end;
  if S.Engine = TTSEngineWyoming then
  begin
    WyomingParseAddress(T.Wyoming, WyomingDefaultTTSPort, WHost, WPort);
    Result := WyomingSynthesize(WHost, WPort, Say, S.Voice, 120000, Audio, Err);
    if Result then
    begin
      Mime := 'audio/wav';
      Status := 200;
      LogInfo('tts: spoke %d characters (wyoming, %s)', [Length(Say), Trim(T.Wyoming)]);
    end
    else
    begin
      Status := 502;
      LogWarn('tts: %s', [Err]);
    end;
    Exit;
  end;
  if S.Engine = TTSEngineSherpa then
  begin
    { a voice in the request when its model is downloaded, else the configured one }
    V := S.Voice;
    if (Trim(Voice) <> '') and SameText(SherpaPickVoice(Home, Voice), Trim(Voice)) then
      V := LowerCase(Trim(Voice));
    Result := SherpaSpeak(Home, V, Say, Audio, Err);
    if Result then
    begin
      Mime := 'audio/wav';
      Status := 200;
      LogInfo('tts: spoke %d characters with %s (sherpa)', [Length(Say), V]);
    end
    else
    begin
      Status := 502;
      LogWarn('tts: %s', [Err]);
    end;
    Exit;
  end;
  if S.Engine = TTSEngineDarian then
  begin
    { a voice in the request when it is one of the built-in ones, else the configured one }
    V := S.Voice;
    if (Trim(Voice) <> '') and SameText(DarianPickVoice(Voice), Trim(Voice)) then
      V := DarianPickVoice(Voice);
    if DarianSpeak(Say, V, 1.0, DarianDefaultSeed, Wav, Err) then
    begin
      Audio.WriteBuffer(Wav[0], Length(Wav));
      Mime := 'audio/wav';
      Status := 200;
      Result := True;
      LogInfo('tts: spoke %d characters with %s (darian)', [Length(Say), V]);
    end
    else
    begin
      { English only: text in another script is refused, not mangled }
      if Pos('English', Err) > 0 then Status := 400 else Status := 502;
      LogWarn('tts: %s', [Err]);
    end;
    Exit;
  end;
  if S.Engine = TTSEngineWindows then
  begin
    { a voice in the request when it is installed, else the configured one }
    V := S.Voice;
    if (Trim(Voice) <> '') and SameText(PickWindowsVoice(Voice), Trim(Voice)) then
      V := PickWindowsVoice(Voice);
    Result := WindowsSpeak(Say, V, Audio, Err);
    if Result then
    begin
      Mime := 'audio/wav';
      Status := 200;
      LogInfo('tts: spoke %d characters with %s (windows)', [Length(Say), V]);
    end
    else
    begin
      Status := 502;
      LogWarn('tts: %s', [Err]);
    end;
    Exit;
  end;
  V := Trim(Voice);
  if V = '' then V := S.Voice;
  { a voice id, not a sentence: MiniMax's are letters, digits, _ and - }
  if (Length(V) > 80) or (Pos(' ', V) > 0) then V := S.Voice;
  { Qwen3-TTS takes only its own speakers }
  if IsQwen(T) then
  begin
    Cut := False;
    QV := TTSQwenVoices;
    for QI := 0 to High(QV) do
      if SameText(QV[QI], V) then
      begin
        V := QV[QI];
        Cut := True;
      end;
    if not Cut then V := S.Voice;
  end;
  Result := SpeakReplicate(T, Say, V, Audio, Mime, Err, Status);
  if Result then
    LogInfo('tts: spoke %d characters with %s (%s)', [Length(Say), V, S.Engine])
  else
    LogWarn('tts: %s', [Err]);
end;

initialization
  SpokenLock := TCriticalSection.Create;

finalization
  SpokenLock.Free;

end.
