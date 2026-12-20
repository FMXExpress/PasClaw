(*
  PasClaw.Whisper - speech to text, in Pascal.

  OpenAI's Whisper run in-process: no whisper.cpp binary, no Python, no
  service. The two networks (encoder and decoder) are ONNX files run by the
  ONNX Runtime PasClaw already loads for its memory embedder; everything
  around them is here:

    audio     a WAV file read and brought to 16 kHz mono (LoadWav);
    features  Whisper's log-mel spectrogram: a 400-point Hann STFT every
              160 samples, the Slaney mel filter bank, log10, clamped and
              scaled exactly as the reference does (LogMel);
    decoding  greedy, 30 seconds at a time, with the task tokens
              (<|startoftranscript|>, the language, <|transcribe|>,
              <|notimestamps|>) forced and the special tokens kept out;
    text      token ids back to UTF-8 through the model's byte-level BPE
              vocabulary (vocab.json).

  A model is a folder in the layout Hugging Face's ONNX exports use
  (onnx-community/whisper-tiny.en, whisper-base, whisper-small, ...
  large-v3-turbo):

    config.json  generation_config.json  vocab.json  added_tokens.json
    onnx/encoder_model.onnx  onnx/decoder_model.onnx
      (or the _quantized / _fp16 / _int8 / _q4 variant of each, and the
       files may sit beside the JSON instead of under onnx/)

  English-only (.en) and multilingual models both work; the mel size (80,
  or 128 for large-v3) comes from config.json.

  Limits, on purpose for a first version: greedy decoding without
  timestamps, so audio over 30 seconds is cut into 30-second pieces that are
  transcribed one by one (a word on a boundary can be split); the decoder
  is run without its key/value cache, which is simple and fine for the
  small models and dictation-length audio, and slow for the large ones.
*)
unit PasClaw.Whisper;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, SyncObjs,
  onnxruntime_pas_api, onnxruntime;

const
  WhisperSampleRate = 16000;
  WhisperChunkSamples = 30 * WhisperSampleRate;
  WhisperFrames = 3000;           { 30 s at one frame per 160 samples }

type
  EWhisper = class(Exception);
  TSamples = array of Single;

  TWhisperModel = class
  private
    FDir: string;
    FEncPath, FDecPath: string;
    FLoaded: Boolean;
    FLock: TCriticalSection;
    FEnc, FDec: TORTSession;
    FEncOpt, FDecOpt: TORTSessionOptions;
    FMels: Integer;
    FVocab: array of RawByteString;    { id -> the token's bytes }
    FSot, FEot, FTranscribe, FTranslate, FNoTimestamps: Integer;
    FMultilingual: Boolean;
    FSuppress: array of Boolean;       { by id }
    FBeginSuppress: array of Integer;
    FMaxTokens: Integer;
    FCached: Boolean;                  { the decoder is the merged one }
    FLayers, FHeads, FDModel: Integer;
    procedure LoadVocab;
    procedure LoadConfig;
    function LangToken(const Language: string): Integer;
    function DecodeChunk(const Mel: TSamples; const Language: string;
      Translate: Boolean): RawByteString;
    function PickToken(const Logits: TORTValue; First: Boolean): Integer;
  public
    (* Dir: the model folder. Raises EWhisper when a file it needs is not
       there. Nothing is loaded until the first use (or Load). *)
    constructor Create(const Dir: string);
    destructor Destroy; override;
    procedure Load;
    (* Samples: 16 kHz mono in -1..1. Language: 'en', 'de', ... ('' = 'en');
       ignored by an English-only model. Translate: into English instead of
       transcribing (multilingual models). Returns UTF-8 text. Calls are
       serialised: one transcription at a time per model. *)
    function Transcribe(const Samples: TSamples; const Language: string = '';
      Translate: Boolean = False): string;
    property Dir: string read FDir;
    property Multilingual: Boolean read FMultilingual;
    property MelBins: Integer read FMels;
    { decoding keeps what it worked out between words (the merged decoder) }
    property Cached: Boolean read FCached;
  end;

type
  TWhisperCuts = array of Integer;

(* Where a recording is cut into stretches of at most MaxLen samples, each
   cut at the quietest tenth of a second in the last third of its stretch,
   so a cut falls in a pause and not in a word. Returns the sample each
   stretch starts at (the first is 0). *)
function WhisperChunkStarts(const Samples: TSamples; MaxLen: Integer): TWhisperCuts;

(* Whether Dir holds a model this unit can run; Why says what is missing. *)
function WhisperModelUsable(const Dir: string; out Why: string): Boolean;

(* A WAV (RIFF) stream as 16 kHz mono samples: PCM 8/16/24/32-bit or 32-bit
   float, any channel count (averaged) and any rate (resampled linearly).
   False with Err when it is not a WAV this reads. *)
function LoadWav(Stream: TStream; out Samples: TSamples; out Err: string): Boolean;

(* Whisper's input features for one 30-second window starting at Offset:
   Mels rows of 3000 frames, row-major. Audio past the end is silence.
   Public for tests. *)
function LogMel(const Samples: TSamples; Offset, Mels: Integer): TSamples;

implementation

uses
  Math,
  PasClaw.JSON,
  LocalVector.Runtime;

const
  NFFT = 400;
  Hop = 160;
  NBins = NFFT div 2 + 1;

{ ------------------------------------------------------------------ files -- }

function FirstExisting(const Dir: string; const Names: array of string): string;
var
  I: Integer;
  P: string;
begin
  Result := '';
  for I := 0 to High(Names) do
  begin
    P := IncludeTrailingPathDelimiter(Dir) + 'onnx' + PathDelim + Names[I];
    if FileExists(P) then Exit(P);
    P := IncludeTrailingPathDelimiter(Dir) + Names[I];
    if FileExists(P) then Exit(P);
  end;
end;

function EncoderFile(const Dir: string): string;
begin
  Result := FirstExisting(Dir, ['encoder_model.onnx', 'encoder_model_quantized.onnx',
    'encoder_model_int8.onnx', 'encoder_model_q4.onnx', 'encoder_model_fp16.onnx']);
end;

(* The merged decoder: one file that decodes with or without the cache of
   what it already worked out. With it each new word costs one small step;
   without it every word re-reads all the words before it. *)
function MergedDecoderFile(const Dir: string): string;
begin
  Result := FirstExisting(Dir, ['decoder_model_merged.onnx', 'decoder_model_merged_quantized.onnx',
    'decoder_model_merged_int8.onnx', 'decoder_model_merged_q4.onnx', 'decoder_model_merged_fp16.onnx']);
end;

function DecoderFile(const Dir: string): string;
begin
  Result := MergedDecoderFile(Dir);
  if Result <> '' then Exit;
  Result := FirstExisting(Dir, ['decoder_model.onnx', 'decoder_model_quantized.onnx',
    'decoder_model_int8.onnx', 'decoder_model_q4.onnx', 'decoder_model_fp16.onnx']);
end;

function WhisperModelUsable(const Dir: string; out Why: string): Boolean;
begin
  Why := '';
  if (Dir = '') or not DirectoryExists(Dir) then
    Why := 'the model folder is not there'
  else if EncoderFile(Dir) = '' then
    Why := 'no encoder_model.onnx in the model folder'
  else if DecoderFile(Dir) = '' then
    Why := 'no decoder_model.onnx in the model folder'
  else if not FileExists(IncludeTrailingPathDelimiter(Dir) + 'vocab.json') then
    Why := 'no vocab.json in the model folder';
  Result := Why = '';
end;

function ReadFileBytes(const Path: string): RawByteString;
var
  F: TFileStream;
begin
  Result := '';
  F := TFileStream.Create(Path, fmOpenRead or fmShareDenyWrite);
  try
    SetLength(Result, F.Size);
    if F.Size > 0 then F.ReadBuffer(Result[1], F.Size);
  finally
    F.Free;
  end;
end;

function ReadJsonFile(const Path: string): TJsonObject;
var
  Raw: RawByteString;
begin
  Result := nil;
  if not FileExists(Path) then Exit;
  Raw := ReadFileBytes(Path);
  {$IFDEF FPC}
  Result := JsonTryParse(string(Raw));
  {$ELSE}
  Result := JsonTryParse(UTF8ToString(Raw));
  {$ENDIF}
end;

{ ------------------------------------------------------------------- wav -- }

function LoadWav(Stream: TStream; out Samples: TSamples; out Err: string): Boolean;
var
  Hdr: array[0..11] of Byte;
  Tag: array[0..3] of AnsiChar;
  Size: Cardinal;
  Fmt, Channels, Bits, BlockAlign: Word;
  Rate: Cardinal;
  HaveFmt: Boolean;
  Data: array of Byte;
  FmtBuf: array[0..39] of Byte;
  N, I, C, BytesPer, Frames, OutN, J: Integer;
  P: PByte;
  V, Acc: Double;
  Mono: TSamples;
  Pos_, Frac: Double;
  I32: Integer;
  F32: Single;
  NextPos: Int64;
begin
  Result := False;
  Err := '';
  Samples := nil;
  if (Stream.Size - Stream.Position < 12) then begin Err := 'not a WAV file (too short)'; Exit; end;
  Stream.ReadBuffer(Hdr, 12);
  if not ((Hdr[0] = Ord('R')) and (Hdr[1] = Ord('I')) and (Hdr[2] = Ord('F')) and (Hdr[3] = Ord('F')) and
          (Hdr[8] = Ord('W')) and (Hdr[9] = Ord('A')) and (Hdr[10] = Ord('V')) and (Hdr[11] = Ord('E'))) then
  begin
    Err := 'not a WAV file';
    Exit;
  end;
  HaveFmt := False;
  Fmt := 0; Channels := 0; Bits := 0; Rate := 0; BlockAlign := 0;
  Data := nil;
  while Stream.Size - Stream.Position >= 8 do
  begin
    Stream.ReadBuffer(Tag, 4);
    Stream.ReadBuffer(Size, 4);
    NextPos := Stream.Position + Int64(Size) + (Size and 1);
    if (Tag[0] = 'f') and (Tag[1] = 'm') and (Tag[2] = 't') and (Tag[3] = ' ') then
    begin
      if Size < 16 then begin Err := 'a WAV with a broken format chunk'; Exit; end;
      FillChar(FmtBuf, SizeOf(FmtBuf), 0);
      N := Size;
      if N > SizeOf(FmtBuf) then N := SizeOf(FmtBuf);
      Stream.ReadBuffer(FmtBuf, N);
      Fmt := FmtBuf[0] or (FmtBuf[1] shl 8);
      Channels := FmtBuf[2] or (FmtBuf[3] shl 8);
      Rate := FmtBuf[4] or (FmtBuf[5] shl 8) or (FmtBuf[6] shl 16) or (Cardinal(FmtBuf[7]) shl 24);
      BlockAlign := FmtBuf[12] or (FmtBuf[13] shl 8);
      Bits := FmtBuf[14] or (FmtBuf[15] shl 8);
      { WAVE_FORMAT_EXTENSIBLE: the real format is the sub-format's first word }
      if (Fmt = $FFFE) and (N >= 26) then Fmt := FmtBuf[24] or (FmtBuf[25] shl 8);
      HaveFmt := True;
    end
    else if (Tag[0] = 'd') and (Tag[1] = 'a') and (Tag[2] = 't') and (Tag[3] = 'a') then
    begin
      { a streamed WAV can carry a size of 0 or FFFFFFFF: take what is there }
      if (Size = 0) or (Int64(Size) > Stream.Size - Stream.Position) then
        Size := Stream.Size - Stream.Position;
      SetLength(Data, Size);
      if Size > 0 then Stream.ReadBuffer(Data[0], Size);
      Break;
    end;
    if NextPos > Stream.Size then Break;
    Stream.Position := NextPos;
  end;
  if not HaveFmt then begin Err := 'a WAV with no format chunk'; Exit; end;
  if Length(Data) = 0 then begin Err := 'a WAV with no audio in it'; Exit; end;
  if (Channels = 0) or (Rate = 0) then begin Err := 'a WAV with no channels or no rate'; Exit; end;
  if not (((Fmt = 1) and ((Bits = 8) or (Bits = 16) or (Bits = 24) or (Bits = 32))) or
          ((Fmt = 3) and (Bits = 32))) then
  begin
    Err := Format('a WAV in a format this does not read (format %d, %d bits)', [Fmt, Bits]);
    Exit;
  end;
  BytesPer := Bits div 8;
  if BlockAlign < BytesPer * Channels then BlockAlign := BytesPer * Channels;
  Frames := Length(Data) div BlockAlign;
  SetLength(Mono, Frames);
  for I := 0 to Frames - 1 do
  begin
    Acc := 0;
    for C := 0 to Channels - 1 do
    begin
      P := @Data[I * BlockAlign + C * BytesPer];
      if Fmt = 3 then
      begin
        Move(P^, F32, 4);
        V := F32;
      end
      else
        case Bits of
          8:  V := (Integer(P^) - 128) / 128.0;
          16: V := SmallInt(Word(P^) or (Word(PByte(NativeUInt(P) + 1)^) shl 8)) / 32768.0;
          24:
            begin
              I32 := Integer(P^) or (Integer(PByte(NativeUInt(P) + 1)^) shl 8) or
                     (Integer(PByte(NativeUInt(P) + 2)^) shl 16);
              if (I32 and $800000) <> 0 then I32 := I32 - $1000000;
              V := I32 / 8388608.0;
            end;
        else
          begin
            Move(P^, I32, 4);
            V := I32 / 2147483648.0;
          end;
        end;
      Acc := Acc + V;
    end;
    Mono[I] := Acc / Channels;
  end;
  if Integer(Rate) = WhisperSampleRate then
    Samples := Mono
  else
  begin
    { linear: enough for speech going down from 44.1/48 kHz }
    OutN := Trunc(Int64(Frames) * WhisperSampleRate / Rate);
    SetLength(Samples, OutN);
    for I := 0 to OutN - 1 do
    begin
      Pos_ := I * (Rate / WhisperSampleRate);
      J := Trunc(Pos_);
      Frac := Pos_ - J;
      if J + 1 < Frames then
        Samples[I] := Mono[J] * (1 - Frac) + Mono[J + 1] * Frac
      else if J < Frames then
        Samples[I] := Mono[J]
      else
        Samples[I] := 0;
    end;
  end;
  Result := True;
end;

{ ------------------------------------------------------------------- mel -- }

type
  { named, so a copy of one is the same type to Delphi }
  TDoubleArr = array of Double;
  TIntArr = array of Integer;

var
  MelLock: TCriticalSection;
  CosT, SinT: array[0..NFFT - 1] of Double;
  Hann: array[0..NFFT - 1] of Double;
  TablesReady: Boolean = False;
  FilterMels: Integer = 0;
  Filters: TDoubleArr;               { FilterMels x NBins }
  FilterLo, FilterHi: TIntArr;

function HzToMel(F: Double): Double;
const
  FSp = 200.0 / 3.0;
  MinLogHz = 1000.0;
begin
  if F < MinLogHz then Result := F / FSp
  else Result := MinLogHz / FSp + Ln(F / MinLogHz) / (Ln(6.4) / 27.0);
end;

function MelToHz(M: Double): Double;
const
  FSp = 200.0 / 3.0;
  MinLogHz = 1000.0;
begin
  if M < MinLogHz / FSp then Result := M * FSp
  else Result := MinLogHz * Exp((Ln(6.4) / 27.0) * (M - MinLogHz / FSp));
end;

procedure EnsureTables(Mels: Integer);
var
  I, M, K: Integer;
  Pts: array of Double;
  MLo, MHi, F, Lower, Upper, W, Enorm: Double;
begin
  MelLock.Acquire;
  try
    if not TablesReady then
    begin
      for I := 0 to NFFT - 1 do
      begin
        CosT[I] := Cos(2 * Pi * I / NFFT);
        SinT[I] := Sin(2 * Pi * I / NFFT);
        Hann[I] := 0.5 - 0.5 * Cos(2 * Pi * I / NFFT);   { periodic }
      end;
      TablesReady := True;
    end;
    if FilterMels = Mels then Exit;
    { the Slaney filter bank, 0..8000 Hz, area-normalised (librosa's default) }
    SetLength(Pts, Mels + 2);
    MLo := HzToMel(0);
    MHi := HzToMel(WhisperSampleRate / 2);
    for I := 0 to Mels + 1 do
      Pts[I] := MelToHz(MLo + (MHi - MLo) * I / (Mels + 1));
    SetLength(Filters, Mels * NBins);
    SetLength(FilterLo, Mels);
    SetLength(FilterHi, Mels);
    for M := 0 to Mels - 1 do
    begin
      Enorm := 2.0 / (Pts[M + 2] - Pts[M]);
      FilterLo[M] := NBins;
      FilterHi[M] := -1;
      for K := 0 to NBins - 1 do
      begin
        F := K * (WhisperSampleRate / NFFT);
        Lower := (F - Pts[M]) / (Pts[M + 1] - Pts[M]);
        Upper := (Pts[M + 2] - F) / (Pts[M + 2] - Pts[M + 1]);
        W := Min(Lower, Upper);
        if W < 0 then W := 0;
        Filters[M * NBins + K] := W * Enorm;
        if W > 0 then
        begin
          if K < FilterLo[M] then FilterLo[M] := K;
          if K > FilterHi[M] then FilterHi[M] := K;
        end;
      end;
    end;
    FilterMels := Mels;
  finally
    MelLock.Release;
  end;
end;

function LogMel(const Samples: TSamples; Offset, Mels: Integer): TSamples;
var
  Padded: array of Double;
  Frame: array[0..NFFT - 1] of Double;
  Power: array[0..NBins - 1] of Double;
  LocalF: TDoubleArr;
  LocalLo, LocalHi: TIntArr;
  T, N, K, M, Idx, Src, Total: Integer;
  Re, Im, S, MaxV, V: Double;
begin
  EnsureTables(Mels);
  { a private copy of the filter bank: another model's mel size may
    replace the shared one while this runs }
  MelLock.Acquire;
  try
    LocalF := Copy(Filters, 0, Length(Filters));
    LocalLo := Copy(FilterLo, 0, Length(FilterLo));
    LocalHi := Copy(FilterHi, 0, Length(FilterHi));
    if FilterMels <> Mels then raise EWhisper.Create('mel filter bank changed size');
  finally
    MelLock.Release;
  end;

  { 30 s of audio (silence past the end), reflected 200 samples at each end
    the way a centred STFT pads }
  Total := WhisperChunkSamples + NFFT;
  SetLength(Padded, Total);
  for N := 0 to Total - 1 do
  begin
    Src := N - NFFT div 2;
    if Src < 0 then Src := -Src
    else if Src >= WhisperChunkSamples then Src := 2 * (WhisperChunkSamples - 1) - Src;
    Idx := Offset + Src;
    if (Idx >= 0) and (Idx < Length(Samples)) then Padded[N] := Samples[Idx]
    else Padded[N] := 0;
  end;

  SetLength(Result, Mels * WhisperFrames);
  MaxV := -1e30;
  for T := 0 to WhisperFrames - 1 do
  begin
    S := 0;
    for N := 0 to NFFT - 1 do
    begin
      Frame[N] := Padded[T * Hop + N] * Hann[N];
      S := S + Abs(Frame[N]);
    end;
    if S = 0 then
      for K := 0 to NBins - 1 do Power[K] := 0
    else
      for K := 0 to NBins - 1 do
      begin
        Re := 0; Im := 0;
        Idx := 0;
        for N := 0 to NFFT - 1 do
        begin
          Re := Re + Frame[N] * CosT[Idx];
          Im := Im - Frame[N] * SinT[Idx];
          Inc(Idx, K);
          if Idx >= NFFT then Dec(Idx, NFFT);
        end;
        Power[K] := Re * Re + Im * Im;
      end;
    for M := 0 to Mels - 1 do
    begin
      S := 0;
      for K := LocalLo[M] to LocalHi[M] do
        S := S + LocalF[M * NBins + K] * Power[K];
      if S < 1e-10 then S := 1e-10;
      V := Log10(S);
      Result[M * WhisperFrames + T] := V;
      if V > MaxV then MaxV := V;
    end;
  end;
  for N := 0 to High(Result) do
  begin
    V := Result[N];
    if V < MaxV - 8.0 then V := MaxV - 8.0;
    Result[N] := (V + 4.0) / 4.0;
  end;
end;

{ ----------------------------------------------------------------- model -- }

constructor TWhisperModel.Create(const Dir: string);
var
  Why: string;
begin
  inherited Create;
  FDir := ExcludeTrailingPathDelimiter(Dir);
  FLock := TCriticalSection.Create;
  if not WhisperModelUsable(FDir, Why) then
    raise EWhisper.Create('Whisper model at ' + FDir + ': ' + Why);
  FEncPath := EncoderFile(FDir);
  FDecPath := DecoderFile(FDir);
  FCached := (FDecPath <> '') and (FDecPath = MergedDecoderFile(FDir));
end;

destructor TWhisperModel.Destroy;
begin
  FLock.Free;
  inherited;
end;

(* The byte a character of a GPT-2 style vocabulary entry stands for. The
   vocabulary writes each byte as one printable character: the printable
   Latin-1 ones as themselves, the other 68 as U+0100.. in byte order. *)
var
  ByteOfCode: array[0..323] of Integer;
  ByteMapReady: Boolean = False;

procedure EnsureByteMap;
var
  B, N: Integer;
begin
  if ByteMapReady then Exit;
  for B := 0 to High(ByteOfCode) do ByteOfCode[B] := -1;
  N := 0;
  for B := 0 to 255 do
    if ((B >= 33) and (B <= 126)) or ((B >= 161) and (B <= 172)) or (B >= 174) then
      ByteOfCode[B] := B
    else
    begin
      ByteOfCode[256 + N] := B;
      Inc(N);
    end;
  ByteMapReady := True;
end;

function TokenBytes(const Key: string): RawByteString;
var
  I, Cp, N: Integer;
  {$IFDEF FPC}
  B: Byte;
  {$ENDIF}
begin
  SetLength(Result, Length(Key));
  N := 0;
  I := 1;
  while I <= Length(Key) do
  begin
    {$IFDEF FPC}
    B := Ord(Key[I]);
    if B < $80 then begin Cp := B; Inc(I); end
    else if (B and $E0) = $C0 then
    begin
      Cp := (B and $1F) shl 6;
      if I + 1 <= Length(Key) then Cp := Cp or (Ord(Key[I + 1]) and $3F);
      Inc(I, 2);
    end
    else if (B and $F0) = $E0 then
    begin
      Cp := (B and $0F) shl 12;
      if I + 2 <= Length(Key) then
        Cp := Cp or ((Ord(Key[I + 1]) and $3F) shl 6) or (Ord(Key[I + 2]) and $3F);
      Inc(I, 3);
    end
    else begin Cp := -1; Inc(I, 4); end;
    {$ELSE}
    Cp := Ord(Key[I]);
    Inc(I);
    {$ENDIF}
    if (Cp >= 0) and (Cp <= High(ByteOfCode)) and (ByteOfCode[Cp] >= 0) then
    begin
      Inc(N);
      Result[N] := AnsiChar(ByteOfCode[Cp]);
    end;
  end;
  SetLength(Result, N);
end;

procedure TWhisperModel.LoadVocab;
var
  O: TJsonObject;
  Keys: TStringList;
  I, Id, MaxId: Integer;
begin
  EnsureByteMap;
  O := ReadJsonFile(IncludeTrailingPathDelimiter(FDir) + 'vocab.json');
  if O = nil then raise EWhisper.Create('vocab.json could not be read');
  try
    Keys := O.Keys;
    try
      MaxId := -1;
      for I := 0 to Keys.Count - 1 do
      begin
        Id := O.GetInt(Keys[I], -1);
        if Id > MaxId then MaxId := Id;
      end;
      SetLength(FVocab, MaxId + 1);
      for I := 0 to Keys.Count - 1 do
      begin
        Id := O.GetInt(Keys[I], -1);
        if Id >= 0 then FVocab[Id] := TokenBytes(Keys[I]);
      end;
    finally
      Keys.Free;
    end;
  finally
    O.Free;
  end;
end;

procedure TWhisperModel.LoadConfig;
var
  Cfg, Gen, Added: TJsonObject;
  Arr: TJsonArray;
  I, Id, VocabSize: Integer;

  function AddedId(const Name: string; Default: Integer): Integer;
  begin
    if Added <> nil then Result := Added.GetInt(Name, Default) else Result := Default;
  end;

begin
  FMels := 80;
  FLayers := 0; FHeads := 0; FDModel := 0;
  VocabSize := 0;
  FMaxTokens := 448;
  Cfg := ReadJsonFile(IncludeTrailingPathDelimiter(FDir) + 'config.json');
  if Cfg <> nil then
  try
    FMels := Cfg.GetInt('num_mel_bins', 80);
    VocabSize := Cfg.GetInt('vocab_size', 0);
    FMaxTokens := Cfg.GetInt('max_target_positions', 448);
    FLayers := Cfg.GetInt('decoder_layers', 0);
    FHeads := Cfg.GetInt('decoder_attention_heads', 0);
    FDModel := Cfg.GetInt('d_model', 0);
  finally
    Cfg.Free;
  end;
  Added := ReadJsonFile(IncludeTrailingPathDelimiter(FDir) + 'added_tokens.json');
  Gen := ReadJsonFile(IncludeTrailingPathDelimiter(FDir) + 'generation_config.json');
  try
    (* English-only models have no language or task step, and their ids sit
       one lower. Their added_tokens.json lists <|en|> all the same, so the
       model's own word (generation_config.json) decides, else its size. *)
    if (Gen <> nil) and Gen.Has('is_multilingual') then
      FMultilingual := Gen.GetBool('is_multilingual', True)
    else
      FMultilingual := VocabSize >= 51865;
    if FMultilingual then
    begin
      FEot := 50257;
      FSot := AddedId('<|startoftranscript|>', 50258);
      FTranslate := AddedId('<|translate|>', 50358);
      FTranscribe := AddedId('<|transcribe|>', 50359);
      FNoTimestamps := AddedId('<|notimestamps|>', 50363);
    end
    else
    begin
      FEot := 50256;
      FSot := AddedId('<|startoftranscript|>', 50257);
      FTranslate := AddedId('<|translate|>', 50357);
      FTranscribe := AddedId('<|transcribe|>', 50358);
      FNoTimestamps := AddedId('<|notimestamps|>', 50362);
    end;
    if Gen <> nil then
    begin
      FEot := Gen.GetInt('eos_token_id', FEot);
      FSot := Gen.GetInt('decoder_start_token_id', FSot);
      FNoTimestamps := Gen.GetInt('no_timestamps_token_id', FNoTimestamps);
    end;

    if VocabSize <= 0 then VocabSize := FNoTimestamps + 1502;
    SetLength(FSuppress, VocabSize);
    { everything above <|endoftext|> is a control or timestamp token }
    for I := 0 to VocabSize - 1 do FSuppress[I] := I > FEot;
    SetLength(FBeginSuppress, 0);
    if Gen <> nil then
    begin
      Arr := Gen.ChildArray('suppress_tokens');
      if Arr <> nil then
      try
        for I := 0 to Arr.Count - 1 do
        begin
          Id := Arr.ItemInt(I, -1);
          if (Id >= 0) and (Id < VocabSize) and (Id <> FEot) then FSuppress[Id] := True;
        end;
      finally
        Arr.Free;
      end;
      Arr := Gen.ChildArray('begin_suppress_tokens');
      if Arr <> nil then
      try
        SetLength(FBeginSuppress, Arr.Count);
        for I := 0 to Arr.Count - 1 do FBeginSuppress[I] := Arr.ItemInt(I, -1);
      finally
        Arr.Free;
      end;
    end;
    if Length(FBeginSuppress) = 0 then
    begin
      { a blank, or the end, as the very first token is never the answer }
      SetLength(FBeginSuppress, 2);
      FBeginSuppress[0] := 220;
      FBeginSuppress[1] := FEot;
    end;
  finally
    Added.Free;
    Gen.Free;
  end;
end;

function TWhisperModel.LangToken(const Language: string): Integer;
var
  Added: TJsonObject;
  L: string;
begin
  L := LowerCase(Trim(Language));
  if L = '' then L := 'en';
  Result := -1;
  Added := ReadJsonFile(IncludeTrailingPathDelimiter(FDir) + 'added_tokens.json');
  if Added <> nil then
  try
    Result := Added.GetInt('<|' + L + '|>', -1);
    if Result < 0 then Result := Added.GetInt('<|en|>', -1);
  finally
    Added.Free;
  end;
  if Result < 0 then Result := FSot + 1;    { <|en|> }
end;

procedure OpenSession(var Session: TORTSession; var Opt: TORTSessionOptions; const ModelPath: string);
var
  {$IFDEF MSWINDOWS}
  Path: WideString;
  {$ELSE}
  Path: AnsiString;
  {$ENDIF}
begin
  { its own options object, with the CPU provider registered once: see
    LocalVector.Embedder.Load for why not the shared one }
  if not Assigned(Opt.p_) then
    ThrowOnError(GetApi().CreateSessionOptions(PPOrtSessionOptions(@Opt.p_)));
  ThrowOnError(OrtSessionOptionsAppendExecutionProvider_CPU(Opt.p_, 1));
  {$IFDEF MSWINDOWS}
  Path := ModelPath;
  Session := TORTSession.Create(DefaultEnv, PORTCHAR_T(Path), Opt);
  {$ELSE}
  Path := AnsiString(ModelPath);
  Session := TORTSession.Create(DefaultEnv, PORTCHAR_T(PAnsiChar(Path)), Opt);
  {$ENDIF}
end;

procedure TWhisperModel.Load;
begin
  FLock.Acquire;
  try
    if FLoaded then Exit;
    LoadConfig;
    LoadVocab;
    EnsureOrtDefaults;
    try
      OpenSession(FEnc, FEncOpt, FEncPath);
      OpenSession(FDec, FDecOpt, FDecPath);
    except
      on E: Exception do
        raise EWhisper.Create('could not load the Whisper model: ' + E.Message);
    end;
    FLoaded := True;
  finally
    FLock.Release;
  end;
end;

(* The most likely next token in a decoder answer's last position, leaving
   out the ones Whisper is told never to say. -1 when there is none. *)
function TWhisperModel.PickToken(const Logits: TORTValue; First: Boolean): Integer;
var
  Shape: TArray<Int64>;
  T: TORTTensor<Single>;
  Vocab, Base, I, B: Integer;
  BestV, V: Single;
begin
  Shape := Logits.GetTensorTypeAndShapeInfo.GetShape;   { [1, n, vocab] }
  if Length(Shape) <> 3 then raise EWhisper.Create('the decoder output has an unexpected shape');
  Vocab := Shape[2];
  T := TORTTensor<Single>.FromValue(Logits);
  Base := (Shape[1] - 1) * Vocab;
  Result := -1;
  BestV := 0;
  for I := 0 to Vocab - 1 do
  begin
    if (I < Length(FSuppress)) and FSuppress[I] then Continue;
    if First then
    begin
      B := 0;
      while (B < Length(FBeginSuppress)) and (FBeginSuppress[B] <> I) do Inc(B);
      if B < Length(FBeginSuppress) then Continue;
    end;
    V := T.Index1[Base + I];
    if (Result < 0) or (V > BestV) then
    begin
      Result := I;
      BestV := V;
    end;
  end;
end;

function TWhisperModel.DecodeChunk(const Mel: TSamples; const Language: string;
  Translate: Boolean): RawByteString;
const
  PresentPrefix = 'present.';
  PastPrefix = 'past_key_values.';
var
  Feat: TORTTensor<Single>;
  Empty: TORTTensor<Single>;
  Flag: TORTTensor<Boolean>;
  Ids: TORTTensor<Int64>;
  Hidden: TORTTensor<Single>;
  Inputs, Outputs: TORTNameValueList;
  Shape, Rev: TArray<Int64>;
  Tokens: array of Int64;
  I, N, Prompt, Step, Best, Limit, L, K, P: Integer;
  HidLen, HidDim: Int64;
  Key, Name: string;
  UseCache: Boolean;
  { what the decoder keeps between words: copies, by input name }
  PastNames: array of string;
  PastT: array of TORTTensor<Single>;
begin
  Result := '';
  { [1, mels, 3000]: the binding takes the shape reversed }
  Feat := TORTTensor<Single>.Create([WhisperFrames, FMels, 1]);
  for I := 0 to High(Mel) do Feat.Index1[I] := Mel[I];
  Inputs.Add('input_features', Feat.ToValue);
  Outputs := FEnc.Run(Inputs);
  if Outputs.Count = 0 then raise EWhisper.Create('the encoder returned nothing');
  Shape := Outputs.Values[0].GetTensorTypeAndShapeInfo.GetShape;      { [1, 1500, dim] }
  if Length(Shape) <> 3 then raise EWhisper.Create('the encoder output has an unexpected shape');
  HidLen := Shape[1];
  HidDim := Shape[2];
  (* a copy of our own: a value one run returned is not safe to hand to
     the next run through this binding *)
  Hidden := TORTTensor<Single>.FromValue(Outputs.Values[0]);

  SetLength(Tokens, 0);
  if FMultilingual then
  begin
    SetLength(Tokens, 4);
    Tokens[0] := FSot;
    Tokens[1] := LangToken(Language);
    if Translate then Tokens[2] := FTranslate else Tokens[2] := FTranscribe;
    Tokens[3] := FNoTimestamps;
  end
  else
  begin
    SetLength(Tokens, 2);
    Tokens[0] := FSot;
    Tokens[1] := FNoTimestamps;
  end;
  Prompt := Length(Tokens);
  Limit := FMaxTokens div 2;          { 224 text tokens for 30 s, as the reference }
  UseCache := FCached and (FLayers > 0) and (FHeads > 0) and (FDModel > 0);
  SetLength(PastNames, 0);
  SetLength(PastT, 0);

  for Step := 0 to Limit - 1 do
  begin
    N := Length(Tokens);
    (* start each step with no inputs. Not Default(TORTNameValueList):
       on a generic record with Initialize/Finalize operators dcc32 stops
       with internal error C32048; emptying both arrays is the same reset *)
    SetLength(Inputs.Keys, 0);
    SetLength(Inputs.Values, 0);
    if UseCache and (Step > 0) then
    begin
      (* only the newest token: the rest is in what the decoder kept *)
      Ids := TORTTensor<Int64>.Create([1, 1]);
      Ids.Index1[0] := Tokens[N - 1];
    end
    else
    begin
      Ids := TORTTensor<Int64>.Create([N, 1]);
      for I := 0 to N - 1 do Ids.Index1[I] := Tokens[I];
    end;
    Inputs.Add('input_ids', Ids.ToValue);
    Hidden.Shape := [HidDim, HidLen, 1];
    Inputs.Add('encoder_hidden_states', Hidden.ToValue);
    if UseCache then
    begin
      Flag := TORTTensor<Boolean>.Create([1]);
      Flag.Index1[0] := Step > 0;
      Inputs.Add('use_cache_branch', Flag.ToValue);
      if Step = 0 then
      begin
        (* nothing kept yet: empty tensors of the right shape,
           [1, heads, 0, dim / heads] *)
        for L := 0 to FLayers - 1 do
          for K := 0 to 3 do
          begin
            Empty := TORTTensor<Single>.Create([FDModel div FHeads, 0, FHeads, 1]);
            case K of
              0: Name := 'decoder.key';
              1: Name := 'decoder.value';
              2: Name := 'encoder.key';
            else
              Name := 'encoder.value';
            end;
            Inputs.Add(ortstring(PastPrefix + IntToStr(L) + '.' + Name), Empty.ToValue);
          end;
      end
      else
        for I := 0 to High(PastT) do Inputs.Add(ortstring(PastNames[I]), PastT[I].ToValue);
    end;
    Outputs := FDec.Run(Inputs);
    if Outputs.Count = 0 then raise EWhisper.Create('the decoder returned nothing');
    if UseCache then
    begin
      (* keep what it worked out: the words so far from every step, what
         it read of the audio from the first step only (later steps hand
         that back empty) *)
      for I := 0 to Outputs.Count - 1 do
      begin
        Key := string(Outputs.Keys[I]);
        if Copy(Key, 1, Length(PresentPrefix)) <> PresentPrefix then Continue;
        if (Step > 0) and (Pos('.encoder.', Key) > 0) then Continue;
        Name := PastPrefix + Copy(Key, Length(PresentPrefix) + 1, MaxInt);
        P := 0;
        while (P < Length(PastNames)) and (PastNames[P] <> Name) do Inc(P);
        if P = Length(PastNames) then
        begin
          SetLength(PastNames, P + 1);
          SetLength(PastT, P + 1);
          PastNames[P] := Name;
        end;
        Shape := Outputs.Values[I].GetTensorTypeAndShapeInfo.GetShape;
        SetLength(Rev, Length(Shape));
        for K := 0 to High(Shape) do Rev[K] := Shape[High(Shape) - K];
        PastT[P] := TORTTensor<Single>.FromValue(Outputs.Values[I]);
        PastT[P].Shape := Rev;
      end;
      if Length(PastT) <> FLayers * 4 then
        raise EWhisper.Create('the decoder did not hand back what it keeps between words');
    end;
    Best := PickToken(Outputs.Values[0], Step = 0);
    if (Best < 0) or (Best = FEot) then Break;
    SetLength(Tokens, N + 1);
    Tokens[N] := Best;
    { a decoder stuck on one token says nothing more }
    if (N - Prompt >= 12) and (Tokens[N - 1] = Best) and (Tokens[N - 2] = Best) and
       (Tokens[N - 3] = Best) and (Tokens[N - 4] = Best) then Break;
  end;

  for I := Prompt to High(Tokens) do
    if (Tokens[I] >= 0) and (Tokens[I] < Length(FVocab)) then
      Result := Result + FVocab[Tokens[I]];
end;

function WhisperChunkStarts(const Samples: TSamples; MaxLen: Integer): TWhisperCuts;
var
  Total, Frame, Start, From_, Until_, Best, N, I, J: Integer;
  E, BestE: Double;
begin
  SetLength(Result, 1);
  Result[0] := 0;
  Total := Length(Samples);
  Frame := WhisperSampleRate div 10;
  if MaxLen < Frame * 3 then Exit;
  Start := 0;
  N := 1;
  while Total - Start > MaxLen do
  begin
    From_ := Start + (MaxLen div 3) * 2;
    Until_ := Start + MaxLen - Frame;
    Best := Until_;
    BestE := -1;
    I := From_;
    while I <= Until_ do
    begin
      E := 0;
      for J := I to I + Frame - 1 do E := E + Abs(Samples[J]);
      { on a tie the later one: fewer, longer stretches }
      if (BestE < 0) or (E <= BestE) then
      begin
        BestE := E;
        Best := I + Frame div 2;
      end;
      Inc(I, Frame);
    end;
    Start := Best;
    SetLength(Result, N + 1);
    Result[N] := Start;
    Inc(N);
  end;
end;

function TWhisperModel.Transcribe(const Samples: TSamples; const Language: string;
  Translate: Boolean): string;
var
  Offset, Stop, I, C: Integer;
  Bytes, Piece: RawByteString;
  Peak: Single;
  Cuts: TWhisperCuts;
  Part: TSamples;
begin
  Result := '';
  if Length(Samples) = 0 then Exit;
  Load;
  FLock.Acquire;
  try
    Bytes := '';
    (* Whisper takes 30 seconds at a time. A longer recording goes to it in
       stretches cut at pauses, each on its own: a fixed 30-second grid cut
       words in two. *)
    Cuts := WhisperChunkStarts(Samples, WhisperChunkSamples);
    for C := 0 to High(Cuts) do
    begin
      Offset := Cuts[C];
      if C < High(Cuts) then Stop := Cuts[C + 1] else Stop := Length(Samples);
      { a silent stretch has nothing in it, and Whisper invents words for one }
      Peak := 0;
      for I := Offset to Stop - 1 do
        if Abs(Samples[I]) > Peak then Peak := Abs(Samples[I]);
      { under a tenth of a second is not speech either }
      if (Peak < 0.003) or (Stop - Offset < WhisperSampleRate div 10) then Continue;
      Part := Copy(Samples, Offset, Stop - Offset);
      Piece := DecodeChunk(LogMel(Part, 0, FMels), Language, Translate);
      Bytes := Bytes + Piece;
    end;
  finally
    FLock.Release;
  end;
  {$IFDEF FPC}
  Result := Trim(string(Bytes));
  {$ELSE}
  Result := Trim(UTF8ToString(Bytes));
  {$ENDIF}
end;

initialization
  MelLock := TCriticalSection.Create;
finalization
  MelLock.Free;
end.
