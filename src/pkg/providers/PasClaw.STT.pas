(*
  PasClaw.STT - speech to text: audio in, the words out.

  The other half of PasClaw.TTS, and built the same way: one function
  behind one gateway route (POST /v1/stt), so the web UI's microphone
  button, the desktops and Studio all hear through the same setting
  ("stt" in config.json).

  Engines:

    whisper     OpenAI's Whisper, run in this process by PasClaw.Whisper on
                the ONNX Runtime the memory embedder uses. Local: the audio
                never leaves the machine. Needs a model, which
                STTDownloadStart fetches from Hugging Face into
                <home>/cache/localvector/models/whisper-<name>/ (tiny.en is about
                150 MB, base.en 290 MB, small.en 970 MB).
    replicate   vaibhavs10/incredibly-fast-whisper on Replicate
                (replicate.com/vaibhavs10/incredibly-fast-whisper): Whisper
                large-v3 on a GPU. Uses the Replicate API key reading
                aloud uses (tts.replicate_api_key, else REPLICATE_API_TOKEN).
                The audio is sent to Replicate.
    off         never listen.
    ''          automatic: whisper when its model is downloaded and the
                runtime loads, else replicate when there is a key, else off.

  Audio: the whisper engine reads WAV (any rate, any channel count); the
  web UI's microphone button records exactly that. Anything else is
  converted with ffmpeg when ffmpeg is on PATH, and refused with that
  explanation when it is not.
*)
unit PasClaw.STT;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Config;

const
  STTEngineWhisper   = 'whisper';
  STTEngineReplicate = 'replicate';
  STTEngineSherpa    = 'sherpa';     { Parakeet and Moonshine, on this computer }
  STTEngineWyoming   = 'wyoming';    { a Wyoming server, e.g. wyoming-faster-whisper }
  STTEngineGemini    = 'gemini';     { a Gemini model, with the Gemini provider's key }
  STTEngineOff       = 'off';
  STTDefaultModel    = 'base.en';
  STTReplicateModel  = 'vaibhavs10/incredibly-fast-whisper';
  { one request: about ten minutes of 16 kHz mono 16-bit WAV }
  STTMaxAudioBytes   = 20 * 1024 * 1024;

type
  TSTTStatus = record
    Engine:       string;    { the engine that would listen: whisper | replicate | off }
    Setting:      string;    { what config says: '' (automatic), whisper, replicate, off }
    Available:    Boolean;
    Reason:       string;    { why not, in words for a person }
    Model:        string;    { the whisper model's name }
    ModelPresent: Boolean;
    RuntimeOk:    Boolean;   { the ONNX Runtime loads }
    HasKey:       Boolean;   { a Replicate key is there }
    Language:     string;
    SherpaModel:  string;    { the Parakeet or Moonshine model that is downloaded, '' when none }
  end;

{ What would listen right now, and if nothing would, why. Home is
  PASCLAW_HOME: the models are under its cache. }
function STTStatusOf(const S: TSTTConfig; const T: TTTSConfig; const Home: string): TSTTStatus;

{ The status as JSON for GET /v1/stt: also the models there are to
  download, which are present, and a download that is running. }
function STTStatusJSON(const S: TSTTConfig; const T: TTTSConfig; const Home: string): string;

(* Audio (a whole file, from the stream's current position) to text. Mime
   is what the sender called it; Language '' uses the configured one. On
   False, Err says why in words for a person and Status is the HTTP status
   to answer with (400 bad audio, 503 not set up, 502 the engine failed). *)
function Transcribe(const S: TSTTConfig; const T: TTTSConfig; const Home: string;
  Audio: TStream; const Mime, Language: string;
  out Text, Err: string; out Status: Integer): Boolean;

(* Start downloading a whisper model (and the ONNX Runtime when it is not
   loadable) in the background. False with Err when the name is not one
   this knows or a download is already running. Progress is in
   STTStatusJSON's "download". *)
function STTDownloadStart(const Home, ModelName: string; out Err: string): Boolean;

{ The folder a whisper model lives in. }
function STTModelDir(const Home, ModelName: string): string;

{ Whether Name is a model this can download. }
function STTKnownModel(const Name: string): Boolean;

implementation

uses
  StrUtils, SyncObjs, DateUtils, Math,
  {$IFNDEF FPC}System.IOUtils,{$ENDIF}
  PasClaw.JSON,
  PasClaw.Utils,
  PasClaw.Logger,
  PasClaw.Platform,
  PasClaw.Crypto.HMAC,          { BytesToBase64 }
  PasClaw.Providers.HTTP,
  PasClaw.Net.Download,
  PasClaw.Memory.Provision,     { OrtLoadable }
  {$IFNDEF MSWINDOWS}
  PasClaw.Memory.OrtPosix,
  {$ENDIF}
  LocalVector.OrtProvision,
  PasClaw.TTS,                  { the Replicate key and address }
  PasClaw.Sherpa,
  PasClaw.Wyoming,
  PasClaw.Speech.Providers,
  PasClaw.Whisper;

type
  TModelEntry = record
    Name, Repo, Note: string;
    MB: Integer;
    Enc, Dec: string;      { the two model files under onnx/ ('' = the plain ones) }
  end;

const
  HFBase = 'https://huggingface.co/';
  (* The decoder is the merged one: the same weights as decoder_model.onnx
     in a file that can also keep what it worked out between words, which
     is what makes decoding fast (PasClaw.Whisper). A model folder from
     before, with decoder_model.onnx alone, still works, the slow way.
     Turbo comes quantized: about a gigabyte instead of over three. *)
  PlainEnc = 'encoder_model.onnx';
  PlainDec = 'decoder_model_merged.onnx';
  Catalog: array[0..6] of TModelEntry = (
    (Name: 'tiny.en';  Repo: 'onnx-community/whisper-tiny.en';  Note: 'English, fastest';            MB: 150; Enc: ''; Dec: ''),
    (Name: 'base.en';  Repo: 'onnx-community/whisper-base.en';  Note: 'English, a good default';     MB: 290; Enc: ''; Dec: ''),
    (Name: 'small.en'; Repo: 'onnx-community/whisper-small.en'; Note: 'English, more accurate';      MB: 970; Enc: ''; Dec: ''),
    (Name: 'tiny';     Repo: 'onnx-community/whisper-tiny';     Note: 'Many languages, fastest';     MB: 150; Enc: ''; Dec: ''),
    (Name: 'base';     Repo: 'onnx-community/whisper-base';     Note: 'Many languages';              MB: 290; Enc: ''; Dec: ''),
    (Name: 'small';    Repo: 'onnx-community/whisper-small';    Note: 'Many languages, more accurate'; MB: 970; Enc: ''; Dec: ''),
    (Name: 'turbo';    Repo: 'onnx-community/whisper-large-v3-turbo'; Note: 'Many languages, the most accurate here (large-v3-turbo, quantized); slow without a fast CPU';
     MB: 1040; Enc: 'encoder_model_quantized.onnx'; Dec: 'decoder_model_merged_quantized.onnx'));
  ModelFiles: array[0..3] of string = (
    'config.json', 'generation_config.json', 'vocab.json', 'added_tokens.json');

var
  Lock: TCriticalSection;
  UseLock: TCriticalSection;       { the loaded model, while it is chosen and used }
  { the loaded model: one at a time, replaced when the setting changes }
  Loaded: TWhisperModel = nil;
  { the download job }
  DlActive: Boolean = False;
  DlName, DlStep, DlError: string;

{ where the memory models and the ONNX Runtime live too (PasClaw.Memory.Provision) }
function CacheDir(const Home: string): string;
begin
  Result := JoinPath(JoinPath(Home, 'cache'), 'localvector');
end;

function FindModel(const Name: string; out E: TModelEntry): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(Catalog) do
    if SameText(Catalog[I].Name, Trim(Name)) then
    begin
      E := Catalog[I];
      Exit(True);
    end;
  Result := False;
end;

function STTKnownModel(const Name: string): Boolean;
var
  E: TModelEntry;
begin
  Result := FindModel(Name, E);
end;

function STTModelDir(const Home, ModelName: string): string;
var
  N: string;
  I: Integer;
begin
  { a name, never a path }
  N := '';
  for I := 1 to Length(ModelName) do
    if CharInSet(ModelName[I], ['a'..'z', 'A'..'Z', '0'..'9', '.', '-', '_']) then
      N := N + ModelName[I];
  if (N = '') or (Pos('..', N) > 0) then N := STTDefaultModel;
  Result := JoinPath(JoinPath(CacheDir(Home), 'models'), 'whisper-' + LowerCase(N));
end;

function ModelPresent(const Home, Name: string): Boolean;
var
  Why: string;
begin
  Result := WhisperModelUsable(STTModelDir(Home, Name), Why);
end;

(* The model in use: the one config names; with none named, the default
   when it is downloaded, else whichever one is, so a model downloaded and
   never picked is still heard through. *)
function ModelName(const S: TSTTConfig; const Home: string): string;
var
  I: Integer;
begin
  Result := LowerCase(Trim(S.Model));
  if Result <> '' then Exit;
  Result := STTDefaultModel;
  if ModelPresent(Home, Result) then Exit;
  for I := 0 to High(Catalog) do
    if ModelPresent(Home, Catalog[I].Name) then Exit(Catalog[I].Name);
end;

{ ---------------------------------------------------------------- status -- }

function STTStatusOf(const S: TSTTConfig; const T: TTTSConfig; const Home: string): TSTTStatus;
var
  TS: TTTSStatus;
  WHost: string;
  WPort: Integer;
  HasWyoming, HasGemini: Boolean;
begin
  Result := Default(TSTTStatus);
  Result.Setting := LowerCase(Trim(S.Engine));
  Result.Model := ModelName(S, Home);
  Result.Language := LowerCase(Trim(S.Language));
  Result.ModelPresent := ModelPresent(Home, Result.Model);
  Result.RuntimeOk := Result.ModelPresent and OrtLoadable(Home);
  TS := TTSStatusOf(T);
  Result.HasKey := TS.HasKey;
  Result.Engine := STTEngineOff;

  if Result.Setting = STTEngineOff then
  begin
    Result.Reason := 'Speech to text is turned off.';
    Exit;
  end;
  if (Result.Setting <> '') and (Result.Setting <> STTEngineWhisper) and
     (Result.Setting <> STTEngineReplicate) and (Result.Setting <> STTEngineSherpa) and
     (Result.Setting <> STTEngineWyoming) and (Result.Setting <> STTEngineGemini) then
  begin
    Result.Reason := 'This PasClaw has no speech-to-text engine called "' +
      Result.Setting + '" (it has: whisper, sherpa, wyoming, gemini, replicate).';
    Exit;
  end;
  HasGemini := SpeechKeys.GeminiKey <> '';
  if Result.Setting = STTEngineGemini then
  begin
    if not HasGemini then
    begin
      Result.Reason := 'Speech to text with Gemini uses the Gemini provider''s API key, and ' +
        'PasClaw has no Gemini provider with one: add it in setup (Provider).';
      Exit;
    end;
    Result.Engine := STTEngineGemini;
    Result.Available := True;
    Exit;
  end;
  HasWyoming := WyomingParseAddress(S.Wyoming, WyomingDefaultSTTPort, WHost, WPort);
  if Result.Setting = STTEngineWyoming then
  begin
    if not HasWyoming then
    begin
      if Trim(S.Wyoming) = '' then
        Result.Reason := 'Speech to text through a Wyoming server needs its address ' +
          '(host:port): add it in setup (Voice).'
      else
        Result.Reason := '"' + Trim(S.Wyoming) + '" is not a Wyoming server address (host:port).';
      Exit;
    end;
    Result.Engine := STTEngineWyoming;
    Result.Available := True;
    Exit;
  end;
  if SherpaRuntimePresent(Home) then
    Result.SherpaModel := SherpaPickModel(Home, S.SherpaModel);
  if Result.Setting = STTEngineSherpa then
  begin
    if Result.SherpaModel = '' then
    begin
      Result.Reason := 'No Parakeet or Moonshine model is downloaded yet: download ' +
        'one in setup (Voice), or choose another engine.';
      Exit;
    end;
    Result.Engine := STTEngineSherpa;
    Result.Available := True;
    Exit;
  end;

  if (Result.Setting = STTEngineWhisper) or (Result.Setting = '') then
  begin
    if Result.ModelPresent and Result.RuntimeOk then
    begin
      Result.Engine := STTEngineWhisper;
      Result.Available := True;
      Exit;
    end;
    if Result.Setting = STTEngineWhisper then
    begin
      if not Result.ModelPresent then
        Result.Reason := 'The Whisper model "' + Result.Model + '" is not downloaded yet: ' +
          'download it in setup (Voice), or choose another engine.'
      else
        Result.Reason := 'The Whisper model is there but the ONNX Runtime did not load: ' +
          'download it in setup (Voice), or install onnxruntime.';
      Exit;
    end;
  end;

  { automatic: a Wyoming server someone gave the address of is next }
  if (Result.Setting = '') and HasWyoming then
  begin
    Result.Engine := STTEngineWyoming;
    Result.Available := True;
    Exit;
  end;
  { then a Parakeet or Moonshine model downloaded on purpose }
  if (Result.Setting = '') and (Result.SherpaModel <> '') then
  begin
    Result.Engine := STTEngineSherpa;
    Result.Available := True;
    Exit;
  end;
  if Result.HasKey then
  begin
    Result.Engine := STTEngineReplicate;
    Result.Available := True;
    Exit;
  end;
  { automatic, nothing else: the Gemini provider PasClaw already talks to }
  if (Result.Setting = '') and HasGemini then
  begin
    Result.Engine := STTEngineGemini;
    Result.Available := True;
    Exit;
  end;
  if Result.Setting = STTEngineReplicate then
    Result.Reason := 'Speech to text on Replicate needs a Replicate API key: add one in ' +
      'setup, set REPLICATE_API_TOKEN where PasClaw runs, or connect the Replicate MCP server.'
  else
    Result.Reason := 'Speech to text needs a Whisper model or another that runs here ' +
      '(download one in setup, under Voice), a Gemini provider, or a Replicate API key.';
end;

function STTStatusJSON(const S: TSTTConfig; const T: TTTSConfig; const Home: string): string;
var
  St: TSTTStatus;
  O, M, D, Sh: TJsonObject;
  A: TJsonArray;
  I: Integer;
begin
  St := STTStatusOf(S, T, Home);
  O := TJsonObject.Create;
  try
    O.PutStr ('engine',        St.Engine);
    O.PutStr ('setting',       St.Setting);
    O.PutBool('available',     St.Available);
    O.PutStr ('reason',        St.Reason);
    O.PutStr ('model',         St.Model);
    O.PutBool('model_present', St.ModelPresent);
    O.PutBool('runtime_ok',    St.RuntimeOk);
    O.PutBool('has_key',       St.HasKey);
    O.PutStr ('language',      St.Language);
    O.PutStr('wyoming', Trim(S.Wyoming));
    O.PutBool('has_gemini', SpeechKeys.GeminiKey <> '');
    O.PutStr('gemini_model', IfThen(Trim(S.GeminiModel) <> '', Trim(S.GeminiModel), GeminiDefaultSTTModel));
    if St.Engine = STTEngineGemini then
      O.PutStr('sends_to', 'Google (Gemini, with the Gemini provider''s key)')
    else if St.Engine = STTEngineWyoming then
      O.PutStr('sends_to', 'the Wyoming server at ' + Trim(S.Wyoming))
    else if St.Engine = STTEngineReplicate then
      O.PutStr('sends_to', 'Replicate (' + STTReplicateModel + ')')
    else
      O.PutStr('sends_to', '');
    A := TJsonArray.Create;
    for I := 0 to High(Catalog) do
    begin
      M := TJsonObject.Create;
      M.PutStr ('name', Catalog[I].Name);
      M.PutStr ('note', Catalog[I].Note);
      M.PutInt ('mb', Catalog[I].MB);
      M.PutBool('present', ModelPresent(Home, Catalog[I].Name));
      A.AddObject(M);
    end;
    O.PutArray('models', A);
    { Parakeet and Moonshine: the one in use, what is downloaded or downloading }
    (* nothing listens and nothing was chosen: the one download that makes
       it work, for a client to offer instead of sending the person to
       setup -- the smallest Whisper model, which needs nothing else *)
    if (not St.Available) and (St.Setting = '') then
    begin
      M := TJsonObject.Create;
      M.PutStr('name', Catalog[0].Name);
      M.PutStr('title', 'Whisper ' + Catalog[0].Name);
      M.PutInt('mb', Catalog[0].MB);
      O.PutObject('suggest', M);
      { the same, flat, for clients that read one level }
      O.PutStr('suggest_name', Catalog[0].Name);
      O.PutStr('suggest_title', 'Whisper ' + Catalog[0].Name);
      O.PutInt('suggest_mb', Catalog[0].MB);
    end;
    O.PutStr('sherpa_model', St.SherpaModel);
    O.PutStr('sherpa_model_setting', LowerCase(Trim(S.SherpaModel)));
    Sh := TJsonObject.Create;
    SherpaStatusInto(Sh, Home, SherpaKindListen);
    O.PutObject('sherpa', Sh);
    A := TJsonArray.Create;
    A.AddStr(STTEngineWhisper);
    A.AddStr(STTEngineSherpa);
    A.AddStr(STTEngineWyoming);
    A.AddStr(STTEngineGemini);
    A.AddStr(STTEngineReplicate);
    A.AddStr(STTEngineOff);
    O.PutArray('engines', A);
    D := TJsonObject.Create;
    Lock.Acquire;
    try
      D.PutBool('active', DlActive);
      D.PutStr ('model',  DlName);
      D.PutStr ('step',   DlStep);
      D.PutStr ('error',  DlError);
      O.PutBool('downloading', DlActive);
      O.PutStr ('download_step', DlStep);
      O.PutStr ('download_error', DlError);
    finally
      Lock.Release;
    end;
    O.PutObject('download', D);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

{ -------------------------------------------------------------- download -- }

type
  TDlThread = class(TThread)
  private
    FHome: string;
    FEntry: TModelEntry;
  protected
    procedure Execute; override;
  end;

procedure DlSet(const Step, Error: string; Active: Boolean);
begin
  Lock.Acquire;
  try
    DlStep := Step;
    DlError := Error;
    DlActive := Active;
  finally
    Lock.Release;
  end;
end;

procedure TDlThread.Execute;
var
  Dir, Part, Dest, Cache: string;
  I: Integer;
  Want: array of string;
  {$IFNDEF MSWINDOWS}
  Msg: string;
  {$ENDIF}
begin
  try
    Cache := CacheDir(FHome);
    ForceDirectories(Cache);
    if not OrtLoadable(FHome) then
    begin
      DlSet('ONNX Runtime', '', True);
      {$IFNDEF MSWINDOWS}
      EnsurePosixOrt(Cache, Msg);
      {$ENDIF}
      try
        EnsureOnnxRuntime(Cache, {AAllowDownload=} True, {AVerbose=} False);
      except
        on E: Exception do LogWarn('stt: onnxruntime: %s', [E.Message]);
      end;
    end;
    Dir := STTModelDir(FHome, FEntry.Name);
    ForceDirectories(JoinPath(Dir, 'onnx'));
    SetLength(Want, Length(ModelFiles) + 2);
    for I := 0 to High(ModelFiles) do Want[I] := ModelFiles[I];
    if FEntry.Enc <> '' then Want[Length(ModelFiles)] := 'onnx/' + FEntry.Enc
    else Want[Length(ModelFiles)] := 'onnx/' + PlainEnc;
    if FEntry.Dec <> '' then Want[Length(ModelFiles) + 1] := 'onnx/' + FEntry.Dec
    else Want[Length(ModelFiles) + 1] := 'onnx/' + PlainDec;
    for I := 0 to High(Want) do
    begin
      Dest := JoinPath(Dir, StringReplace(Want[I], '/', PathDelim, [rfReplaceAll]));
      if FileExists(Dest) then Continue;       { a download picked up again }
      DlSet(Format('%s (%d of %d)', [Want[I], I + 1, Length(Want)]), '', True);
      Part := Dest + '.part';
      DownloadURLToFile(HFBase + FEntry.Repo + '/resolve/main/' + Want[I], Part, 'pasclaw');
      if FileExists(Dest) then SysUtils.DeleteFile(Dest);
      if not RenameFile(Part, Dest) then
        raise Exception.Create('could not put ' + Want[I] + ' in place');
    end;
    (* The model in memory was opened from this folder as it was: let it
       go, so the next transcription opens what was just downloaded (the
       merged decoder a folder from before did not have). Under UseLock,
       so a transcription that is running finishes with its model first. *)
    UseLock.Acquire;
    try
      if (Loaded <> nil) and SameText(Loaded.Dir, Dir) then FreeAndNil(Loaded);
    finally
      UseLock.Release;
    end;
    if not OrtLoadable(FHome) then
      DlSet('', 'The model is downloaded, but the ONNX Runtime is not loadable: install it ' +
            '(Debian: apt install libonnxruntime-dev; macOS: brew install onnxruntime).', False)
    else
      DlSet('done', '', False);
    LogInfo('stt: whisper model %s is in %s', [FEntry.Name, Dir]);
  except
    on E: Exception do
    begin
      DlSet('', E.Message, False);
      LogWarn('stt: model download failed: %s', [E.Message]);
    end;
  end;
end;

function STTDownloadStart(const Home, ModelName: string; out Err: string): Boolean;
var
  E: TModelEntry;
  Th: TDlThread;
  It: TSherpaItem;
begin
  Result := False;
  Err := '';
  { a Parakeet or Moonshine model: sherpa-onnx's own download }
  if SherpaFindItem(ModelName, It) and (It.Kind = SherpaKindListen) then
    Exit(SherpaDownloadStart(Home, It.Name, Err));
  if not FindModel(ModelName, E) then
  begin
    Err := 'There is no Whisper model called "' + ModelName + '" to download.';
    Exit;
  end;
  Lock.Acquire;
  try
    if DlActive then
    begin
      Err := 'A model download is already running (' + DlName + ').';
      Exit;
    end;
    DlActive := True;
    DlName := E.Name;
    DlStep := 'starting';
    DlError := '';
  finally
    Lock.Release;
  end;
  Th := TDlThread.Create(True);
  Th.FHome := Home;
  Th.FEntry := E;
  Th.FreeOnTerminate := True;
  Th.Start;
  Result := True;
end;

{ --------------------------------------------------------------- whisper -- }

function IsWav(const B: TBytes): Boolean;
begin
  Result := (Length(B) >= 12) and (B[0] = Ord('R')) and (B[1] = Ord('I')) and
            (B[2] = Ord('F')) and (B[3] = Ord('F')) and (B[8] = Ord('W')) and
            (B[9] = Ord('A')) and (B[10] = Ord('V')) and (B[11] = Ord('E'));
end;

function OnPath(const Exe: string): Boolean;
var
  P: string;
begin
  P := SysUtils.GetEnvironmentVariable('PATH');
  Result := (FileSearch(Exe, P) <> '') {$IFDEF MSWINDOWS} or (FileSearch(Exe + '.exe', P) <> '') {$ENDIF};
end;

(* Audio that is not WAV, made WAV by ffmpeg. False when there is no
   ffmpeg or it could not read the file. *)
function ToWavWithFfmpeg(var B: TBytes; out Err: string): Boolean;
var
  Tmp, InF, OutF, Output: string;
  Args: TStringList;
  F: TFileStream;
  Code: Integer;
begin
  Result := False;
  Err := '';
  if not OnPath('ffmpeg') then
  begin
    Err := 'That audio is not a WAV file, and there is no ffmpeg here to convert it. ' +
           'Send WAV (the web UI''s microphone button does).';
    Exit;
  end;
  Tmp := IncludeTrailingPathDelimiter({$IFDEF FPC}GetTempDir{$ELSE}TPath.GetTempPath{$ENDIF}) +
         'pasclaw-stt-' + FormatDateTime('hhnnsszzz', Now) + '-' + IntToStr(Random(1000000));
  InF := Tmp + '.in';
  OutF := Tmp + '.wav';
  try
    F := TFileStream.Create(InF, fmCreate);
    try
      if Length(B) > 0 then F.WriteBuffer(B[0], Length(B));
    finally
      F.Free;
    end;
    Args := TStringList.Create;
    try
      Args.Add('-nostdin'); Args.Add('-y'); Args.Add('-loglevel'); Args.Add('error');
      Args.Add('-i'); Args.Add(InF);
      Args.Add('-ac'); Args.Add('1'); Args.Add('-ar'); Args.Add('16000');
      Args.Add('-f'); Args.Add('wav'); Args.Add(OutF);
      Code := RunArgvCapture('ffmpeg', Args, '', Output, 120000);
    finally
      Args.Free;
    end;
    if (Code <> 0) or not FileExists(OutF) then
    begin
      Err := 'That audio could not be read (ffmpeg did not recognise it). Send WAV.';
      Exit;
    end;
    F := TFileStream.Create(OutF, fmOpenRead or fmShareDenyWrite);
    try
      SetLength(B, F.Size);
      if F.Size > 0 then F.ReadBuffer(B[0], F.Size);
    finally
      F.Free;
    end;
    Result := True;
  finally
    if FileExists(InF) then SysUtils.DeleteFile(InF);
    if FileExists(OutF) then SysUtils.DeleteFile(OutF);
  end;
end;

function TranscribeWhisper(const Home, Model, Language: string; var B: TBytes;
  out Text, Err: string; out Status: Integer): Boolean;
var
  Mem: TBytesStream;
  Samples: TSamples;
  Dir: string;
  M: TWhisperModel;
begin
  Result := False;
  Text := '';
  Status := 400;
  if not IsWav(B) and not ToWavWithFfmpeg(B, Err) then Exit;
  Mem := TBytesStream.Create(B);
  try
    if not LoadWav(Mem, Samples, Err) then
    begin
      Err := 'Could not read the audio: ' + Err + '.';
      Exit;
    end;
  finally
    Mem.Free;
  end;
  if Length(Samples) < WhisperSampleRate div 10 then
  begin
    Err := 'That recording is too short to hold a word.';
    Exit;
  end;
  Status := 502;
  Dir := STTModelDir(Home, Model);
  try
    EnsureOnnxRuntime(CacheDir(Home), {AAllowDownload=} False, {AVerbose=} False);
    (* UseLock is held from picking the model to the end of the
       transcription, so a request that wants a different model waits for
       this one to finish before it frees the model this one is using.
       (One transcription at a time either way: the model serialises its
       own calls.) Lock alone guards the status and the download job, which
       must not wait on a transcription. *)
    UseLock.Acquire;
    try
      if (Loaded <> nil) and not SameText(Loaded.Dir, Dir) then FreeAndNil(Loaded);
      if Loaded = nil then
      begin
        Loaded := TWhisperModel.Create(Dir);
        if Loaded.Cached then
          LogInfo('stt: whisper model %s opened (merged decoder: decoding keeps its work)', [Model])
        else
          LogInfo('stt: whisper model %s opened (plain decoder: download the model again for the faster one)', [Model]);
      end;
      M := Loaded;
      Text := M.Transcribe(Samples, Language, False);
    finally
      UseLock.Release;
    end;
    Status := 200;
    Result := True;
  except
    on E: Exception do
      Err := 'Whisper could not transcribe that: ' + E.Message;
  end;
end;

{ ------------------------------------------------------------- replicate -- }

function ReplicateText(const Body: string; out State, Text_, PollURL, PredErr: string): Boolean;
var
  O, Sub: TJsonObject;
begin
  State := ''; Text_ := ''; PollURL := ''; PredErr := '';
  Result := False;
  O := JsonTryParse(Body);
  if O = nil then Exit;
  try
    State := O.GetStr('status', '');
    PredErr := O.GetStr('error', '');
    if PredErr = '' then PredErr := O.GetStr('detail', '');
    Sub := O.ChildObject('output');
    if Sub <> nil then
    try
      Text_ := Sub.GetStr('text', '');
    finally
      Sub.Free;
    end
    else
      Text_ := O.GetStr('output', '');
    Sub := O.ChildObject('urls');
    if Sub <> nil then
    try
      PollURL := Sub.GetStr('get', '');
    finally
      Sub.Free;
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
  Result := (Copy(L, 1, 8) = 'https://') or (Copy(L, 1, 17) = 'http://127.0.0.1:') or
            (Copy(L, 1, 17) = 'http://localhost:');
end;

function TranscribeReplicate(const T: TTTSConfig; const B: TBytes; const Mime, Language: string;
  out Text, Err: string; out Status: Integer): Boolean;
var
  Key, Src, Base, Version, State, PollURL, PredErr, M, Pred: string;
  R: THTTPResult;
  O, Sub, Input: TJsonObject;
  Waited: Int64;
  PollStart: TDateTime;
begin
  Result := False;
  Text := '';
  Status := 502;
  Key := TTSReplicateKey(T, Src);
  Base := TTSReplicateBase(T);

  if Src = ReplicateViaMCPSource then
  begin
    { through the Replicate MCP server; a community model, so by its current version }
    M := Trim(Mime);
    if (M = '') or (Pos('/', M) = 0) then M := 'audio/wav';
    if Pos(';', M) > 0 then M := Trim(Copy(M, 1, Pos(';', M) - 1));
    Input := TJsonObject.Create;
    try
      Input.PutStr('audio', 'data:' + M + ';base64,' + BytesToBase64(B));
      Input.PutStr('task', 'transcribe');
      if Trim(Language) <> '' then Input.PutStr('language', LowerCase(Trim(Language)));
      Input.PutInt('batch_size', 24);
      Version := Input.ToJSON;
    finally
      Input.Free;
    end;
    if not ReplicateMCPRun(ReplicateLatestPrefix + STTReplicateModel, Version, 240, Pred, Err) then
    begin
      Err := 'Replicate (through its MCP server): ' + Err;
      Exit;
    end;
    if not ReplicateText(Pred, State, Text, PollURL, PredErr) or (State <> 'succeeded') then
    begin
      if PredErr <> '' then Err := 'Replicate could not transcribe it: ' + PredErr
      else Err := 'Replicate did not finish in time (status: ' + State + ').';
      Text := '';
      Exit;
    end;
    Text := Trim(Text);
    Status := 200;
    Exit(True);
  end;

  { a community model is run by its version: ask which is current }
  R := GetJSONURL(Base + '/v1/models/' + STTReplicateModel,
                  [MakeHeader('Authorization', 'Bearer ' + Key)], 30);
  if R.StatusCode <= 0 then
  begin
    Err := 'Could not reach Replicate: ' + R.ErrorMsg;
    Exit;
  end;
  if (R.StatusCode = 401) or (R.StatusCode = 403) then
  begin
    Status := 503;
    Err := 'Replicate did not accept the API key (' + Src + ').';
    Exit;
  end;
  Version := '';
  O := JsonTryParse(R.Body);
  if O <> nil then
  try
    Sub := O.ChildObject('latest_version');
    if Sub <> nil then
    try
      Version := Sub.GetStr('id', '');
    finally
      Sub.Free;
    end;
  finally
    O.Free;
  end;
  if Version = '' then
  begin
    Err := Format('Replicate answered %d without a version of %s to run.', [R.StatusCode, STTReplicateModel]);
    Exit;
  end;

  M := Trim(Mime);
  if (M = '') or (Pos('/', M) = 0) then M := 'audio/wav';
  if Pos(';', M) > 0 then M := Trim(Copy(M, 1, Pos(';', M) - 1));
  O := TJsonObject.Create;
  try
    O.PutStr('version', Version);
    Input := TJsonObject.Create;
    Input.PutStr('audio', 'data:' + M + ';base64,' + BytesToBase64(B));
    Input.PutStr('task', 'transcribe');
    if Trim(Language) <> '' then Input.PutStr('language', LowerCase(Trim(Language)));
    Input.PutInt('batch_size', 24);
    O.PutObject('input', Input);
    R := PostJSON(Base + '/v1/predictions', O.ToJSON,
                  [MakeHeader('Authorization', 'Bearer ' + Key), MakeHeader('Prefer', 'wait')], 90);
  finally
    O.Free;
  end;
  if R.StatusCode <= 0 then
  begin
    Err := 'Could not reach Replicate: ' + R.ErrorMsg;
    Exit;
  end;
  if not ReplicateText(R.Body, State, Text, PollURL, PredErr) then
  begin
    Err := Format('Replicate answered %d with something that is not a prediction.', [R.StatusCode]);
    Exit;
  end;
  if (R.StatusCode < 200) or (R.StatusCode >= 300) then
  begin
    Err := Format('Replicate answered %d', [R.StatusCode]) + IfThen(PredErr <> '', ': ' + PredErr, '.');
    Exit;
  end;
  { a cold model takes longer than "Prefer: wait" holds the request }
  PollStart := Now;
  while (State <> 'succeeded') and (State <> 'failed') and (State <> 'canceled') and
        (PollURL <> '') and HttpsOrLocal(PollURL) do
  begin
    { by the clock: a slow poll counts against the four minutes too }
    Waited := MilliSecondsBetween(Now, PollStart) + 1000;
    if Waited >= 240000 then Break;
    Sleep(1000);
    R := GetJSONURL(PollURL, [MakeHeader('Authorization', 'Bearer ' + Key)],
                    Max(1, Min(30, (240000 - Waited + 999) div 1000)));
    if not ReplicateText(R.Body, State, Text, PollURL, PredErr) then Break;
  end;
  if State <> 'succeeded' then
  begin
    if PredErr <> '' then Err := 'Replicate could not transcribe it: ' + PredErr
    else Err := 'Replicate did not finish in time (status: ' + State + ').';
    Text := '';
    Exit;
  end;
  Text := Trim(Text);
  Status := 200;
  Result := True;
end;

{ ---------------------------------------------------------------- sherpa -- }

function TranscribeSherpa(const Home, Model: string; var B: TBytes;
  out Text, Err: string; out Status: Integer): Boolean;
var
  Tmp: string;
  F: TFileStream;
begin
  Result := False;
  Text := '';
  Status := 400;
  if not IsWav(B) and not ToWavWithFfmpeg(B, Err) then Exit;
  Tmp := IncludeTrailingPathDelimiter({$IFDEF FPC}GetTempDir{$ELSE}TPath.GetTempPath{$ENDIF}) +
         'pasclaw-stt-' + FormatDateTime('hhnnsszzz', Now) + '-' + IntToStr(Random(1000000)) + '.wav';
  try
    F := TFileStream.Create(Tmp, fmCreate);
    try
      if Length(B) > 0 then F.WriteBuffer(B[0], Length(B));
    finally
      F.Free;
    end;
    Status := 502;
    Result := SherpaTranscribe(Home, Model, Tmp, Text, Err);
    if Result then Status := 200;
  finally
    if FileExists(Tmp) then SysUtils.DeleteFile(Tmp);
  end;
end;

function TranscribeWyoming(const Address, Language: string; var B: TBytes;
  out Text, Err: string; out Status: Integer): Boolean;
var
  Host: string;
  Port: Integer;
  Mem: TBytesStream;
begin
  Result := False;
  Text := '';
  Status := 400;
  if not IsWav(B) and not ToWavWithFfmpeg(B, Err) then Exit;
  Status := 502;
  WyomingParseAddress(Address, WyomingDefaultSTTPort, Host, Port);
  Mem := TBytesStream.Create(B);
  try
    Result := WyomingTranscribe(Host, Port, Mem, Language, 180000, Text, Err);
  finally
    Mem.Free;
  end;
  if Result then
  begin
    Text := Trim(Text);
    Status := 200;
  end;
end;

{ ------------------------------------------------------------ transcribe -- }

function Transcribe(const S: TSTTConfig; const T: TTTSConfig; const Home: string;
  Audio: TStream; const Mime, Language: string;
  out Text, Err: string; out Status: Integer): Boolean;
var
  St: TSTTStatus;
  B: TBytes;
  N: Int64;
  Lang: string;
  Keys: TSpeechKeys;
begin
  Result := False;
  Text := '';
  Err := '';
  St := STTStatusOf(S, T, Home);
  if not St.Available then
  begin
    Status := 503;
    Err := St.Reason;
    Exit;
  end;
  N := Audio.Size - Audio.Position;
  if N <= 0 then
  begin
    Status := 400;
    Err := 'There is no audio in that request.';
    Exit;
  end;
  if N > STTMaxAudioBytes then
  begin
    Status := 400;
    Err := Format('That recording is too large (%d MB; the limit is %d MB).',
                  [N div (1024 * 1024), STTMaxAudioBytes div (1024 * 1024)]);
    Exit;
  end;
  SetLength(B, N);
  Audio.ReadBuffer(B[0], N);
  Lang := LowerCase(Trim(Language));
  if Lang = '' then Lang := St.Language;
  if St.Engine = STTEngineWhisper then
    Result := TranscribeWhisper(Home, St.Model, Lang, B, Text, Err, Status)
  else if St.Engine = STTEngineSherpa then
    Result := TranscribeSherpa(Home, St.SherpaModel, B, Text, Err, Status)
  else if St.Engine = STTEngineWyoming then
    Result := TranscribeWyoming(S.Wyoming, Lang, B, Text, Err, Status)
  else if St.Engine = STTEngineGemini then
  begin
    { the spoken language only when someone set one: Gemini finds it itself }
    Keys := SpeechKeys;
    Result := GeminiTranscribe(Keys.GeminiBase, Keys.GeminiKey, S.GeminiModel, B, Mime,
      Trim(IfThen(Trim(Language) <> '', Language, S.Language)), Text, Err, Status);
  end
  else
    Result := TranscribeReplicate(T, B, Mime, Lang, Text, Err, Status);
  if Result then
    LogInfo('stt: %d bytes of audio -> %d characters (%s)', [N, Length(Text), St.Engine])
  else
    LogWarn('stt: %s', [Err]);
end;

initialization
  Lock := TCriticalSection.Create;
  UseLock := TCriticalSection.Create;
finalization
  FreeAndNil(Loaded);
  UseLock.Free;
  Lock.Free;
end.
