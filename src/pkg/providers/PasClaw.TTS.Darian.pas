(*
  PasClaw.TTS.Darian - a small English voice that is part of PasClaw.

  A Pascal port of Darian (github.com/AustinAWay/Darian-Voice, MIT licence,
  code and weights): text in, 24 kHz mono speech out, on the CPU, with no
  key, nothing downloaded, nothing sent anywhere and no GPU. The voices'
  weights and the pronunciation dictionary are compiled into PasClaw
  (darian.res, built from darian/ by make darian-res), so the "darian"
  voice engine works on a fresh install of any operating system PasClaw
  builds for.

  Three voices, as in Darian:

    pico    93,087 parameters  pico.bin  + compact.lex
    nano   161,543 parameters  nano.bin  + english.lex
    clear  756,399 parameters  clear.bin + english.lex

  (each total includes the 31,580 parameters of the letter-to-sound model
  that pronounces words the dictionary does not have).

  What is ported, from Darian's native runtime (speech.h, layers.cpp,
  signal.cpp, words.h -- the whole-phrase "render" path, not the streaming
  device one):

    text      numbers, money, times, ordinals, initials, titles, UTF-8
              accents and quotes made into words (words.h);
    words     the dictionary, the letter-to-sound network for words it
              does not have, spelling for initialisms, the stressed and
              weak forms of the short words (speech.h, Phrase::tokens);
    reader    the phone encoder with its attention, durations, the
              prosody network and its shaping, the frame decoder
              (Phrase::context, timing, phrase, expand, decode);
    vocoder   the 85-value frames made into a waveform: the control
              network, a pitch-synchronous band-limited carrier and noise
              shaped by a minimum-phase filter per 128 samples, overlap-
              added (signal.cpp: excite, filters);
    breath    the inhale between long sentences (speech.h, inhale).

  The weights are read from Darian's own files: a .bin is a SHA-256, a JSON
  header (bits, the reader's shape, the waveform model's name, the voice
  profiles) and the tensors in PyTorch's state_dict order, each 2-D one in
  blocks of 64 five-bit values with a 16-bit scale and every other one in
  16-bit floats; a .lex is the letter-to-sound network ("LEX1") followed by
  the zlib-compressed dictionary (CMUdict-derived; its licence,
  darian/CMUDICT-LICENSE, travels with it). The tensor layout is rebuilt
  here from the model definitions (reader.py, vocoder.py, letters.py), and
  checked: the bytes must come out exactly.

  Float maths is in Single as in the original, the random numbers are the
  same xorshift generator with the same seeds (376 by default), and the
  fast exp and sin/cos approximations are the original's. It is not bit-
  for-bit the C++ (that is compiled with -ffast-math), but it is the same
  algorithm step by step.

  Threads: a loaded voice is read-only; every request makes its own work
  buffers (about 9 MB for the largest voice), so requests can run at once.
  English only.
*)
unit PasClaw.TTS.Darian;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$R-}{$Q-}

interface

uses
  SysUtils, Classes,
  PasClaw.Utils;     { TStringArray, for Delphi }

const
  DarianSampleRate = 24000;
  DarianDefaultSeed = 376;
  DarianVoicePico  = 'pico';
  DarianVoiceNano  = 'nano';
  DarianVoiceClear = 'clear';
  DarianDefaultVoice = DarianVoiceClear;

type
  TDarianSamples = array of Single;

  TDarianBlock = record
    Norm, Proj, Dilation: Integer;
  end;
  TDarianBlocks = array of TDarianBlock;

  TDarianLayout = record
    Name: string;      { the tensor's state_dict name without ".weight", '' for others }
    Size: Integer;     { > 0 a 2-D (quantised) tensor, < 0 a 16-bit float one }
  end;

  { One voice: its weights unpacked to floats, the dictionary, the filter bank. }
  TDarianModel = class
  private
    FLayout: array of TDarianLayout;
    procedure AddT(const Name: string; N: Integer; TwoD: Boolean);
    procedure AddLinear(const Name: string; A, B: Integer);
    procedure AddNorm(const Name: string; C: Integer);
    procedure AddMixer(const Name: string; C: Integer; Proj: Boolean);
    procedure AddAttn(const Name: string; C: Integer; Proj: Boolean);
    function Index(const Name: string): Integer;
  public
    Name: string;
    G, C, V, D, GDepth: Integer;
    W: array of Single;
    ParamCount: Int64;            { layout totals, profiles not counted }
    { offsets into W }
    GEmb, GProj, RPhone, RStress, RInfo, RProfile, RStyle, RPost, RDuration,
    RTime, RProsody, RPcond, RF0code, ROut, RTakes, RBreath, VPre, VProj,
    TemporalNorm, FineNorm: Integer;
    GBody, REncode, RBefore, RAfter, VTemporal, VFine: TDarianBlocks;
    Neutral, Excited: array[0..4] of Double;
    Peaks: array[0..79] of Single;
    { the filter bank (signal.cpp FilterBank) }
    Level, Phase: array of Single;    { (H+1)*80 each }
    Kernel: array of Single;          { 3H+1 }
    { the dictionary, sorted }
    LexWords, LexPhones: array of RawByteString;
    Notice: RawByteString;            { the dictionary's licence text }
    function Lex(const Word: RawByteString; out Phones: RawByteString): Boolean;
  end;

(* A voice from Darian's files' bytes: Voice a .bin, Lexicon a .lex. False
   with Err when they are not that. *)
function DarianModelFromBytes(const Name: string; const Voice, Lexicon: TBytes;
  out M: TDarianModel; out Err: string): Boolean;

(* One of the voices PasClaw carries (pico, nano, clear), loaded once and
   kept. nil with Err when the name is not one or the resource is missing. *)
function DarianVoice(const Name: string; out Err: string): TDarianModel;

{ The voices PasClaw carries. }
function DarianVoices: TStringArray;

{ Whether this build carries them (darian.res was linked in). }
function DarianBuiltIn: Boolean;

{ 'pico' | 'nano' | 'clear' for a setting ('' and unknown names: the default). }
function DarianPickVoice(const Setting: string): string;

(* Text (UTF-8) to samples at 24 kHz, -0.85..0.85 at the loudest. Speed
   0.5..2. False when there is nothing to say or a phrase could not be
   made; Err says why. *)
function DarianRender(M: TDarianModel; const Utf8Text: RawByteString; Speed: Double;
  Seed: Cardinal; out Samples: TDarianSamples; out Err: string): Boolean;

(* How the voice says one lower-case word: the dictionary's phones, else the
   letter-to-sound model's, else the word spelled. Darian's phone codes
   (lexicon.py MAP), each + 80 * its stress. For tests. *)
function DarianPronounce(M: TDarianModel; const Word: RawByteString): RawByteString;

{ Samples as a 16-bit mono WAV file at Rate. }
function DarianWav(const Samples: TDarianSamples; Rate: Integer): TBytes;

(* Speak Text (the platform's string) with the voice VoiceName as a WAV
   file. Err is in words for a person. *)
function DarianSpeak(const Text, VoiceName: string; Speed: Double; Seed: Cardinal;
  out Wav: TBytes; out Err: string): Boolean;

(* True when Text is clearly not English: most of its letters are from a
   script other than Latin. The voice is English only and would spell such
   text out as nonsense. *)
function DarianLooksNonEnglish(const Utf8Text: RawByteString): Boolean;

implementation

{$R darian.res}

uses
  Types, Math, SyncObjs,
  PasClaw.JSON,
  PasClaw.KB.PDF.Compat;   { InflateBytes: zlib, on either compiler }

const
  NFFT = 512;          { signal.cpp N }
  HH = 256;            { signal.cpp H: half the FFT, and the samples per frame }
  TMax = 640;          { phones in a phrase }
  FMax = 2400;         { frames in a phrase (25.6 s) }
  NLabels = 126;
  PiF: Single = 3.14159265358979323846;

type
  TFArr = array[0..$7FFFFFF] of Single;
  PF = ^TFArr;
  TBin = record a, b: Single; end;
  TBinArr = array[0..$3FFFFFF] of TBin;
  PBin = ^TBinArr;

var
  { signal.cpp Spectrum: the same for every voice, made once }
  SRoots: array[0..2 * NFFT - 1] of Single;
  SWindow: array[0..NFFT - 1] of Single;
  SReverse: array[0..NFFT - 1] of Word;
  Labels: array[0..NLabels - 1] of Byte;

function At(P: PF; N: Integer): PF; inline;
begin
  Result := PF(PAnsiChar(P) + NativeInt(N) * SizeOf(Single));
end;

function BinAt(P: PBin; N: Integer): PBin; inline;
begin
  Result := PBin(PAnsiChar(P) + NativeInt(N) * SizeOf(TBin));
end;

function BoundI(X, A, B: Integer): Integer; inline;
begin
  if X < A then Result := A else if X > B then Result := B else Result := X;
end;

function BoundD(X, A, B: Double): Double; inline;
begin
  if X < A then Result := A else if X > B then Result := B else Result := X;
end;

function ClampF(X, Lo, Hi: Single): Single; inline;
begin
  if X < Lo then Result := Lo else if X > Hi then Result := Hi else Result := X;
end;

function Nearest(X: Double): Integer; inline;
begin
  Result := Trunc(X + 0.5);
end;

function Bell(X: Double): Double; inline;
begin
  Result := Exp(-0.5 * X * X);
end;

function LerpF(A, B, X: Single): Single; inline;
begin
  Result := A + (B - A) * X;
end;

{ fast.h exponential: the original's polynomial, so the vocoder's numbers match }
function Exponential(X: Single): Single;
var
  Q, U, P: Single;
  Bits: Cardinal;
  Pow2: Single absolute Bits;
begin
  if X < -48 then X := -48 else if X > 48 then X := 48;
  Q := Round(X * 1.44269504);
  U := (X - Q * 0.69314575) - Q * 0.00000142860677;
  P := 1 + U * (1 + U * (0.5 + U * (0.16666667 + U * (0.04166667 + U * (0.00833333 + U * 0.00138889)))));
  Bits := Cardinal(Integer(Trunc(Q)) + 127) shl 23;
  Result := Pow2 * P;
end;

{ signal.cpp polar: Magnitude * (cos T, sin T) with the original's polynomials }
function Polar(T, Magnitude: Single): TBin;
var
  R, Angle, A, X, Z, S, C: Single;
begin
  R := Round(T * 0.159154943);
  Angle := (T - R * 6.28125) - R * 0.00193530718;
  A := Abs(Angle);
  if A > 1.57079633 then X := PiF - A else X := A;
  Z := X * X;
  S := X * (1 + Z * (-0.166666667 + Z * (0.008333333 + Z * (-0.000198413 + Z * (2.755732e-6 - Z * 2.505211e-8)))));
  C := 1 + Z * (-0.5 + Z * (0.041666667 + Z * (-0.001388889 + Z * (2.480159e-5 + Z * (-2.755732e-7 + Z * 2.087676e-9)))));
  if A > 1.57079633 then Result.a := -Magnitude * C else Result.a := Magnitude * C;
  if Angle < 0 then Result.b := -Magnitude * S else Result.b := Magnitude * S;
end;

{ ---------------------------------------------------------------- random -- }

type
  TDarianRandom = record
    State: Cardinal;
    NextOne: Boolean;
    Spare: Double;
    procedure Init(Seed: Cardinal);
    function Step: Cardinal;
    function Uniform: Double;
    function Draw: Double;
  end;

procedure TDarianRandom.Init(Seed: Cardinal);
begin
  if Seed = 0 then State := 1 else State := Seed;
  NextOne := False;
  Spare := 0;
end;

function TDarianRandom.Step: Cardinal;
begin
  State := State xor (State shl 13);
  State := State xor (State shr 17);
  State := State xor (State shl 5);
  Result := State;
end;

function TDarianRandom.Uniform: Double;
begin
  Result := (Step + 0.5) * (1.0 / 4294967296.0);
end;

function TDarianRandom.Draw: Double;
var
  Radius, A: Double;
begin
  NextOne := not NextOne;
  if not NextOne then Exit(Spare);
  Radius := Sqrt(-2 * Ln(Uniform));
  A := 6.283185307179586 * Uniform;
  Spare := Radius * Sin(A);
  Result := Radius * Cos(A);
end;

{ ---------------------------------------------------------------- layers -- }

procedure Norm(X, P, Y: PF; N, C: Integer);
var
  T, J: Integer;
  Avg, Vr, R, Dd: Single;
  Xi, Yi: PF;
begin
  for T := 0 to N - 1 do
  begin
    Xi := At(X, T * C);
    Yi := At(Y, T * C);
    Avg := 0;
    for J := 0 to C - 1 do Avg := Avg + Xi^[J];
    Avg := Avg / C;
    Vr := 0;
    for J := 0 to C - 1 do
    begin
      Dd := Xi^[J] - Avg;
      Vr := Vr + Dd * Dd;
    end;
    R := 1 / Sqrt(Vr / C + 1e-5);
    for J := 0 to C - 1 do Yi^[J] := P^[J + C] + (Xi^[J] - Avg) * R * P^[J];
  end;
end;

(* Four rows' dot products with one weight row at once: the weights are
   read once for four rows (layers.cpp batches rows the same way, "tile"). *)
procedure Dot4(W, X0, X1, X2, X3: PSingle; N: Integer; var S0, S1, S2, S3: Single);
var
  K: Integer;
  Wk, A0, A1, A2, A3: Single;
begin
  A0 := S0; A1 := S1; A2 := S2; A3 := S3;
  for K := 1 to N do
  begin
    Wk := W^;
    A0 := A0 + X0^ * Wk;
    A1 := A1 + X1^ * Wk;
    A2 := A2 + X2^ * Wk;
    A3 := A3 + X3^ * Wk;
    Inc(W); Inc(X0); Inc(X1); Inc(X2); Inc(X3);
  end;
  S0 := A0; S1 := A1; S2 := A2; S3 := A3;
end;

function Dot1(W, X: PSingle; N: Integer; S: Single): Single;
var
  K: Integer;
begin
  for K := 1 to N do
  begin
    S := S + X^ * W^;
    Inc(W); Inc(X);
  end;
  Result := S;
end;

{ y[n][b] = x[n][a] W^T + bias, W b rows of a, the bias after it }
procedure Project(X, P, Y: PF; N, A, B: Integer);
var
  T, J: Integer;
  S0, S1, S2, S3: Single;
  Bias: PF;
begin
  Bias := At(P, A * B);
  T := 0;
  while T + 4 <= N do
  begin
    for J := 0 to B - 1 do
    begin
      S0 := Bias^[J]; S1 := S0; S2 := S0; S3 := S0;
      Dot4(@P^[J * A], @X^[T * A], @X^[(T + 1) * A], @X^[(T + 2) * A], @X^[(T + 3) * A], A, S0, S1, S2, S3);
      Y^[T * B + J] := S0;
      Y^[(T + 1) * B + J] := S1;
      Y^[(T + 2) * B + J] := S2;
      Y^[(T + 3) * B + J] := S3;
    end;
    Inc(T, 4);
  end;
  while T < N do
  begin
    for J := 0 to B - 1 do
      Y^[T * B + J] := Dot1(@P^[J * A], @X^[T * A], A, Bias^[J]);
    Inc(T);
  end;
end;

type
  TDarianRun = class;

  TPhrase = class
  public
    R: TDarianRun;
    N, Phones: Integer;
    T, S, L: array[0..TMax - 1] of Integer;
    Wh, Brief, Prev, More: Boolean;
    Seed: Cardinal;
    Delta: array[0..25] of Double;
    constructor Create(ARun: TDarianRun);
    function Add(Q: Integer): Boolean;
    function Tokens(First, Len: Integer; Comma: Boolean): Boolean;
    function Read(var I, Cut, Mark: Integer): Integer;
    procedure Context(Ctx: PF);
    function Contour(K: Integer; Rr: Double): Double;
    function Timing(Ctx: PF; Speed: Double; Ending: Boolean): Integer;
    procedure Shape(F: Integer; Ending: Boolean);
    procedure Expand(Ctx: PF; F: Integer);
    procedure Decode(Total: Integer);
    function Ends: Boolean;
    function Plan(Speed: Double): Integer;
  end;

  TDarianWord = record
    W: RawByteString;
    Mark: Integer;
    Caps: Boolean;
  end;

  { One request: its buffers and its words. }
  TDarianRun = class
  public
    M: TDarianModel;
    X, Z, Tmp, H, Pros, Micro: array of Single;
    Noise, Carrier: array of Single;
    Words: array of TDarianWord;
    NWords: Integer;
    Valid: Boolean;
    constructor Create(AModel: TDarianModel);
    function WP(Ofs: Integer): PF; inline;
    procedure MixRows(Xp, P: PF; N, C, Dilation: Integer; Up: PF);
    procedure Attend(Xp, P: PF; N, C: Integer; Proj: PF);
    procedure Blocks(Y: PF; N, C: Integer; const Layers: TDarianBlocks);
    procedure Head(InP: PF; POfs: Integer; OutP: PF; N, C, B: Integer);
    procedure Mlp(InP: PF; POfs: Integer; OutP: PF; N, A, B, Mid: Integer);
    function Spell(const W: RawByteString): RawByteString;
    function Lookup(const W: RawByteString): RawByteString;
    procedure Controls(F: Integer; Air: Boolean);
    procedure Wave(F: Integer; var Rng: TDarianRandom; OutP: PF; Air: Boolean);
    procedure Synth(F: Integer; OutP: PF);
    function Inhale(Buf: PF; Join, Left, Right: Integer; Seed: Cardinal): Boolean;
    { words.h Text }
    procedure AddWord(const S: RawByteString; Caps: Boolean; Mark: Integer);
    procedure Cardinal_(Xv: UInt64);
    procedure Ordinal;
    function Parse(const Text: RawByteString): Boolean;
  end;

constructor TDarianRun.Create(AModel: TDarianModel);
var
  Width, Rows, Features: Integer;
begin
  inherited Create;
  M := AModel;
  Width := Max(M.C, 2 * M.V);
  SetLength(Tmp, Max(FMax * Width, 4 * TMax * M.C));
  SetLength(Z, Max(FMax * Width, 130 * M.G));
  Rows := Max(85 * FMax, Max(FMax * Max(M.C, 26), 36 * TMax));
  Features := Max(Rows, 2 * FMax);
  SetLength(X, Features);
  SetLength(H, Max(FMax * Max(M.C, M.V), 2 * NLabels * 130));
  SetLength(Pros, 5 * FMax);
  SetLength(Micro, 4 * 642);
end;

function TDarianRun.WP(Ofs: Integer): PF;
begin
  Result := PF(@M.W[Ofs]);
end;

procedure TDarianRun.MixRows(Xp, P: PF; N, C, Dilation: Integer; Up: PF);
var
  Zp, Local, Down, Zr, Wk: PF;
  Work: array[0..3, 0..255] of Single;
  Hid: array[0..3, 0..511] of Single;
  T, J, I, K, Mm, R, Dd: Integer;
  S0, S1, S2, S3: Single;
begin
  Zp := PF(@Tmp[0]);
  Norm(Xp, P, Zp, N, C);
  Local := At(P, 2 * C);
  Down := At(Up, 2 * C * (C + 1));
  T := 0;
  while T < N do
  begin
    Dd := Min(4, N - T);
    for R := 0 to 3 do
    begin
      if R >= Dd then
      begin
        for J := 0 to C - 1 do Work[R][J] := 0;
        Continue;
      end;
      Zr := At(Zp, (T + R) * C);
      for J := 0 to C - 1 do Work[R][J] := Zr^[J] + Local^[5 * C + J];
      for I := 0 to 4 do
      begin
        K := T + R + (I - 2) * Dilation;
        if (K >= 0) and (K < N) then
        begin
          Zr := At(Zp, K * C);
          for J := 0 to C - 1 do Work[R][J] := Work[R][J] + Local^[5 * J + I] * Zr^[J];
        end;
      end;
    end;
    { up, SiLU, down }
    for Mm := 0 to 2 * C - 1 do
    begin
      S0 := Up^[2 * C * C + Mm]; S1 := S0; S2 := S0; S3 := S0;
      Dot4(@Up^[Mm * C], @Work[0][0], @Work[1][0], @Work[2][0], @Work[3][0], C, S0, S1, S2, S3);
      Hid[0][Mm] := S0 / (1 + Exponential(-S0));
      Hid[1][Mm] := S1 / (1 + Exponential(-S1));
      Hid[2][Mm] := S2 / (1 + Exponential(-S2));
      Hid[3][Mm] := S3 / (1 + Exponential(-S3));
    end;
    for J := 0 to C - 1 do
    begin
      S0 := Down^[2 * C * C + J]; S1 := S0; S2 := S0; S3 := S0;
      Dot4(@Down^[J * 2 * C], @Hid[0][0], @Hid[1][0], @Hid[2][0], @Hid[3][0], 2 * C, S0, S1, S2, S3);
      Wk := At(Xp, T * C);
      Wk^[J] := Wk^[J] + S0;
      if Dd > 1 then Wk^[C + J] := Wk^[C + J] + S1;
      if Dd > 2 then Wk^[2 * C + J] := Wk^[2 * C + J] + S2;
      if Dd > 3 then Wk^[3 * C + J] := Wk^[3 * C + J] + S3;
    end;
    Inc(T, 4);
  end;
end;

procedure TDarianRun.Attend(Xp, P: PF; N, C: Integer; Proj: PF);
const
  Scales: array[0..3] of Single = (0.015, 0.06, 0.18, 0.45);
var
  Zp, Qkv, Q, OutW, Wr: PF;
  A: array[0..TMax - 1] of Single;
  Vv: array[0..255] of Single;
  I, J, K, Hd, Wd: Integer;
  Mx, Sum, Rr, Dt, Sx, S: Single;
begin
  Wd := C div 4;
  Rr := 1 / Sqrt(Wd);
  Zp := PF(@Tmp[0]);
  Qkv := At(Zp, N * C);
  Norm(Xp, P, Zp, N, C);
  Project(Zp, Proj, Qkv, N, C, 3 * C);
  OutW := At(Proj, 3 * C * (C + 1));
  for I := 0 to N - 1 do
  begin
    for Hd := 0 to 3 do
    begin
      Mx := -1e30;
      Sum := 0;
      Q := At(Qkv, Hd * Wd);
      for J := 0 to N - 1 do
      begin
        Dt := 0;
        for K := 0 to Wd - 1 do Dt := Dt + Q^[3 * C * I + K] * Q^[(3 * J + 1) * C + K];
        A[J] := Dt * Rr - Scales[Hd] * Abs(J - I);
        if A[J] > Mx then Mx := A[J];
      end;
      for K := 0 to Wd - 1 do Vv[K + Hd * Wd] := 0;
      for J := 0 to N - 1 do
      begin
        Sx := Exp(A[J] - Mx);
        Sum := Sum + Sx;
        for K := 0 to Wd - 1 do Vv[K + Hd * Wd] := Vv[K + Hd * Wd] + Sx * Q^[(3 * J + 2) * C + K];
      end;
      for K := 0 to Wd - 1 do Vv[K + Hd * Wd] := Vv[K + Hd * Wd] / Sum;
    end;
    for K := 0 to C - 1 do
    begin
      Wr := At(OutW, K * C);
      S := 0;
      for J := 0 to C - 1 do S := S + Vv[J] * Wr^[J];
      Xp^[I * C + K] := Xp^[I * C + K] + (OutW^[C * C + K] + S);
    end;
  end;
end;

procedure TDarianRun.Blocks(Y: PF; N, C: Integer; const Layers: TDarianBlocks);
var
  I: Integer;
begin
  for I := 0 to High(Layers) do
    if Layers[I].Dilation > 0 then
      MixRows(Y, WP(Layers[I].Norm), N, C, Layers[I].Dilation, WP(Layers[I].Proj))
    else
      Attend(Y, WP(Layers[I].Norm), N, C, WP(Layers[I].Proj));
end;

procedure TDarianRun.Head(InP: PF; POfs: Integer; OutP: PF; N, C, B: Integer);
begin
  Norm(InP, WP(POfs), PF(@Tmp[0]), N, C);
  Project(PF(@Tmp[0]), WP(POfs + 2 * C), OutP, N, C, B);
end;

procedure TDarianRun.Mlp(InP: PF; POfs: Integer; OutP: PF; N, A, B, Mid: Integer);
var
  J: Integer;
begin
  Project(InP, WP(POfs), PF(@Tmp[0]), N, A, Mid);
  for J := 0 to N * Mid - 1 do Tmp[J] := Tmp[J] / (1 + Exp(-Tmp[J]));
  Project(PF(@Tmp[0]), WP(POfs + (A + 1) * Mid), OutP, N, Mid, B);
end;

{ ------------------------------------------------------------- the words -- }

{ byte order, as strcmp }
function CompareBytes(const A, B: RawByteString): Integer;
var
  I, N: Integer;
begin
  N := Min(Length(A), Length(B));
  for I := 1 to N do
    if A[I] <> B[I] then Exit(Ord(A[I]) - Ord(B[I]));
  Result := Length(A) - Length(B);
end;

(* Bytes onto S without any string conversion: the phone codes go up to
   235, and a Delphi string concatenation could take them through a code
   page. *)
procedure AppendBytes(var S: RawByteString; const T: RawByteString);
var
  N: Integer;
begin
  if T = '' then Exit;
  N := Length(S);
  SetLength(S, N + Length(T));
  Move(T[1], S[N + 1], Length(T));
end;

procedure AppendByte(var S: RawByteString; B: Byte);
var
  N: Integer;
begin
  N := Length(S);
  SetLength(S, N + 1);
  S[N + 1] := AnsiChar(B);
end;

function Bytes(const B: array of Byte): RawByteString;
var
  I: Integer;
begin
  SetLength(Result, Length(B));
  for I := 0 to High(B) do Result[I + 1] := AnsiChar(B[I]);
end;

function TDarianModel.Lex(const Word: RawByteString; out Phones: RawByteString): Boolean;
var
  Lo, Hi, Mid, C: Integer;
begin
  Phones := '';
  Lo := 0;
  Hi := High(LexWords);
  while Lo <= Hi do
  begin
    Mid := (Lo + Hi) div 2;
    C := CompareBytes(LexWords[Mid], Word);
    if C = 0 then
    begin
      Phones := LexPhones[Mid];
      Exit(True);
    end;
    if C < 0 then Lo := Mid + 1 else Hi := Mid - 1;
  end;
  Result := False;
end;

function TDarianRun.Spell(const W: RawByteString): RawByteString;
var
  I: Integer;
  P: RawByteString;
begin
  Result := '';
  for I := 1 to Length(W) do
  begin
    if W[I] = 'a' then
      AppendByte(Result, 139)
    else if M.Lex(RawByteString(W[I]), P) then
      AppendBytes(Result, P);
  end;
end;

function TDarianRun.Lookup(const W: RawByteString): RawByteString;
var
  N, K, I, J, A, Last, Hh: Integer;
  Scores, P: PF;
  Ph: RawByteString;
begin
  if M.Lex(W, Ph) then Exit(Ph);
  N := Length(W) + 2;
  K := NLabels;
  for I := 0 to N - 1 do
  begin
    if I = 0 then A := 1
    else if I = N - 1 then A := 2
    else if W[I] = '''' then A := 3
    else A := Ord(W[I]) - Ord('a') + 4;
    for J := 0 to M.G - 1 do Z[I * M.G + J] := M.W[M.GEmb + A * M.G + J];
  end;
  Blocks(PF(@Z[0]), N, M.G, M.GBody);
  Norm(PF(@Z[0]), WP(M.GProj), PF(@Tmp[0]), N, M.G);
  Scores := PF(@H[0]);
  Project(PF(@Tmp[0]), WP(M.GProj + 2 * M.G), Scores, N, M.G, 2 * K);
  Last := 0;
  Result := '';
  for I := 0 to 2 * N - 1 do
  begin
    P := At(Scores, I * K);
    A := 0;
    for Hh := 1 to K - 1 do
      if P^[Hh] > P^[A] then A := Hh;
    if (A <> 0) and (A <> Last) then AppendByte(Result, Labels[A]);
    Last := A;
  end;
  if Result = '' then Result := Spell(W);
end;

function WordIn(const W, List: RawByteString): Boolean;
begin
  Result := (W <> '') and (Pos(' ' + W + ' ', List) > 0);
end;

const
  Initials: RawByteString = ' ai api ceo cpu dna fbi html id io la nyc pc tts tv uk ufo us usa usb ';
  Weak: RawByteString = ' a am an and are as at be been but by can could do does for from had has have he her ' +
    'him his i if in is it its may might my of on or our shall she should so than that the their them there ' +
    'they this to was we were will with would you your ';
  Helpers: RawByteString = ' i you we they can could will would may might must should shall to please do did ' +
    'don''t didn''t let''s i''ll you''ll we''ll they''ll ';
  Objects: RawByteString = ' a an the it this that these those my your our their his her up down ';

type
  TRule = record W: RawByteString; P: array of Byte; end;

function Rule(const W: RawByteString; const P: array of Byte): TRule;
var
  I: Integer;
begin
  Result.W := W;
  SetLength(Result.P, Length(P));
  for I := 0 to High(P) do Result.P[I] := P[I];
end;

var
  Nouns, Verbs, Reduce: array of TRule;

function RuleBytes(const R: TRule): RawByteString;
var
  I: Integer;
begin
  SetLength(Result, Length(R.P));
  for I := 0 to High(R.P) do Result[I + 1] := AnsiChar(R.P[I]);
end;

function FindRule(const Rules: array of TRule; const W: RawByteString; out P: RawByteString): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(Rules) do
    if Rules[I].W = W then
    begin
      P := RuleBytes(Rules[I]);
      Exit(True);
    end;
  Result := False;
end;

procedure InitRules;
begin
  SetLength(Nouns, 2);
  Nouns[0] := Rule('record', [36, 130, 21, 45, 20]);
  Nouns[1] := Rule('wind', [38, 127, 33, 20]);
  SetLength(Verbs, 10);
  Verbs[0] := Rule('wind', [38, 140, 33, 20]);
  Verbs[1] := Rule('live', [35, 127, 24]);
  Verbs[2] := Rule('lead', [35, 129, 20]);
  Verbs[3] := Rule('close', [21, 35, 142, 28]);
  Verbs[4] := Rule('use', [37, 137, 28]);
  Verbs[5] := Rule('object', [44, 18, 40, 130, 21, 19]);
  Verbs[6] := Rule('present', [17, 36, 48, 28, 130, 33, 19]);
  Verbs[7] := Rule('project', [17, 36, 43, 40, 130, 21, 19]);
  Verbs[8] := Rule('conduct', [21, 53, 33, 20, 132, 21, 19]);
  Verbs[9] := Rule('record', [36, 43, 21, 147, 20]);
  SetLength(Reduce, 16);
  Reduce[0] := Rule('a', [44]);
  Reduce[1] := Rule('an', [44, 33]);
  Reduce[2] := Rule('the', [26, 43]);
  Reduce[3] := Rule('to', [19, 43]);
  Reduce[4] := Rule('my', [32, 60]);
  Reduce[5] := Rule('your', [37, 71]);
  Reduce[6] := Rule('of', [52, 24]);
  Reduce[7] := Rule('and', [51, 33, 20]);
  Reduce[8] := Rule('are', [66]);
  Reduce[9] := Rule('was', [38, 52, 28]);
  Reduce[10] := Rule('with', [38, 47, 26]);
  Reduce[11] := Rule('for', [23, 67]);
  Reduce[12] := Rule('his', [31, 47, 28]);
  Reduce[13] := Rule('i', [60]);
  Reduce[14] := Rule('you', [37, 57]);
  Reduce[15] := Rule('her', [31, 45]);
end;

{ ------------------------------------------------------------- the text -- }

procedure TDarianRun.AddWord(const S: RawByteString; Caps: Boolean; Mark: Integer);
begin
  if NWords = Length(Words) then SetLength(Words, NWords * 2 + 64);
  Words[NWords].W := S;
  Words[NWords].Caps := Caps;
  Words[NWords].Mark := Mark;
  Inc(NWords);
end;

const
  Small: array[0..19] of RawByteString = ('zero', 'one', 'two', 'three', 'four', 'five', 'six',
    'seven', 'eight', 'nine', 'ten', 'eleven', 'twelve', 'thirteen', 'fourteen', 'fifteen',
    'sixteen', 'seventeen', 'eighteen', 'nineteen');
  Tens: array[0..9] of RawByteString = ('', '', 'twenty', 'thirty', 'forty', 'fifty', 'sixty',
    'seventy', 'eighty', 'ninety');

procedure TDarianRun.Cardinal_(Xv: UInt64);
const
  Scales: array[0..4] of UInt64 = (1000000000000, 1000000000, 1000000, 1000, 100);
  Sizes: array[0..4] of RawByteString = ('trillion', 'billion', 'million', 'thousand', 'hundred');
var
  I: Integer;
begin
  if Xv < 20 then begin AddWord(Small[Xv], False, 0); Exit; end;
  if Xv < 100 then
  begin
    AddWord(Tens[Xv div 10], False, 0);
    if Xv mod 10 <> 0 then AddWord(Small[Xv mod 10], False, 0);
    Exit;
  end;
  for I := 0 to 4 do
    if Xv >= Scales[I] then
    begin
      Cardinal_(Xv div Scales[I]);
      AddWord(Sizes[I], False, 0);
      if Xv mod Scales[I] <> 0 then Cardinal_(Xv mod Scales[I]);
      Exit;
    end;
end;

procedure TDarianRun.Ordinal;
const
  FromW: array[0..6] of RawByteString = ('one', 'two', 'three', 'five', 'eight', 'nine', 'twelve');
  ToW: array[0..6] of RawByteString = ('first', 'second', 'third', 'fifth', 'eighth', 'ninth', 'twelfth');
var
  I: Integer;
  Q: RawByteString;
begin
  if NWords = 0 then Exit;
  Q := Words[NWords - 1].W;
  for I := 0 to 6 do
    if Q = FromW[I] then
    begin
      Words[NWords - 1].W := ToW[I];
      Exit;
    end;
  if (Q <> '') and (Q[Length(Q)] = 'y') then
    Words[NWords - 1].W := Copy(Q, 1, Length(Q) - 1) + 'ieth'
  else
    Words[NWords - 1].W := Q + 'th';
end;

function IsDigit(C: Byte): Boolean; inline;
begin
  Result := (C >= Ord('0')) and (C <= Ord('9'));
end;

function IsLetter(C: Byte): Boolean; inline;
begin
  Result := ((C or 32) >= Ord('a')) and ((C or 32) <= Ord('z'));
end;

(* The code point that starts at Text[I] (1-based) and how many bytes it
   takes. A byte that does not start a well-formed sequence is one byte of
   U+FFFD, so a broken text still moves on. *)
function Utf8CodePoint(const Text: RawByteString; I: Integer; out Len: Integer): Integer;
var
  B, Need, J, C: Integer;
begin
  B := Ord(Text[I]);
  Len := 1;
  Result := $FFFD;
  if B < $80 then begin Result := B; Exit; end;
  if (B >= $C2) and (B <= $DF) then begin Need := 1; Result := B and $1F; end
  else if (B >= $E0) and (B <= $EF) then begin Need := 2; Result := B and $0F; end
  else if (B >= $F0) and (B <= $F4) then begin Need := 3; Result := B and $07; end
  else Exit;
  for J := 1 to Need do
  begin
    if I + J > Length(Text) then begin Result := $FFFD; Exit; end;
    C := Ord(Text[I + J]);
    if (C and $C0) <> $80 then begin Result := $FFFD; Exit; end;
    Result := (Result shl 6) or (C and $3F);
  end;
  Len := Need + 1;
end;

(* A character that joins or marks the one before it rather than standing
   apart: combining accents, zero-width (non-)joiners, the soft hyphen,
   the emoji variation selectors and the emoji skin tones and tags. *)
function JoinsLetters(CP: Integer): Boolean;
begin
  Result := ((CP >= $0300) and (CP <= $036F)) or (CP = $00AD) or (CP = $200C) or (CP = $200D) or
    ((CP >= $FE00) and (CP <= $FE0F)) or (CP = $FEFF) or ((CP >= $1AB0) and (CP <= $1AFF)) or
    ((CP >= $1DC0) and (CP <= $1DFF)) or ((CP >= $20D0) and (CP <= $20FF));
end;

(* A letter of the Latin script, accented or not. *)
function LatinLetter(CP: Integer): Boolean;
begin
  if CP < $80 then Result := IsLetter(Byte(CP))
  else
    Result := ((CP >= $00C0) and (CP <= $024F) and (CP <> $00D7) and (CP <> $00F7)) or
      ((CP >= $1E00) and (CP <= $1EFF)) or ((CP >= $2C60) and (CP <= $2C7F)) or
      ((CP >= $A720) and (CP <= $A7FF)) or ((CP >= $FF21) and (CP <= $FF3A)) or
      ((CP >= $FF41) and (CP <= $FF5A));
end;

(* A letter of a script other than Latin: Greek, Cyrillic, Hebrew, Arabic,
   the Indic scripts, Thai, Georgian, Hangul, kana, the CJK ideographs ...
   Not emoji, symbols, punctuation (CJK's included), digits or marks. *)
function OtherScriptLetter(CP: Integer): Boolean;
begin
  if CP < $0370 then Exit(False);
  if CP < $2000 then
    Result := ((CP <= $03FF) and (CP <> $037E) and (CP <> $0387) and (CP <> $0375)) or
      ((CP >= $0400) and (CP <= $052F) and not ((CP >= $0482) and (CP <= $0489))) or
      ((CP >= $0531) and (CP <= $0587)) or
      ((CP >= $05D0) and (CP <= $05F2)) or
      ((CP >= $0620) and (CP <= $064A)) or ((CP >= $0671) and (CP <= $06D3)) or
      ((CP >= $0710) and (CP <= $074F)) or ((CP >= $0780) and (CP <= $07A5)) or
      ((CP >= $0900) and (CP <= $0DFF) and (CP <> $0964) and (CP <> $0965)) or
      ((CP >= $0E01) and (CP <= $0EFF)) or ((CP >= $0F00) and (CP <= $0FFF)) or
      ((CP >= $1000) and (CP <= $109F)) or ((CP >= $10A0) and (CP <= $10FF)) or
      ((CP >= $1100) and (CP <= $11FF)) or ((CP >= $1200) and (CP <= $139F)) or
      ((CP >= $13A0) and (CP <= $13FF)) or ((CP >= $1780) and (CP <= $17DD)) or
      ((CP >= $1820) and (CP <= $18AF)) or ((CP >= $1F00) and (CP <= $1FFF))
  else
    Result := ((CP >= $2D30) and (CP <= $2D7F)) or
      ((CP >= $3041) and (CP <= $3096)) or ((CP >= $30A1) and (CP <= $30FA)) or
      ((CP >= $3105) and (CP <= $312F)) or ((CP >= $3131) and (CP <= $318E)) or
      ((CP >= $31F0) and (CP <= $31FF)) or ((CP >= $3400) and (CP <= $4DBF)) or
      ((CP >= $4E00) and (CP <= $9FFF)) or ((CP >= $A000) and (CP <= $A4CF)) or
      ((CP >= $AC00) and (CP <= $D7A3)) or ((CP >= $F900) and (CP <= $FAFF)) or
      ((CP >= $FB1D) and (CP <= $FB4F)) or ((CP >= $FB50) and (CP <= $FDFB)) or
      ((CP >= $FE70) and (CP <= $FEFC)) or ((CP >= $FF66) and (CP <= $FF9F)) or
      ((CP >= $FFA0) and (CP <= $FFDC)) or ((CP >= $20000) and (CP <= $3134F));
end;

function TDarianRun.Parse(const Text: RawByteString): Boolean;
const
  Latin: RawByteString = 'aaaaaaaceeeeiiiidnoooooxouuuuypsaaaaaaaceeeeiiiidnoooooxouuuuypy';
  Punct: RawByteString = ',.?!;:';
  LatinA: RawByteString = 'aaaaaaccccccccddddeeeeeeeeeegggggggghhhhiiiiiiiiiiiijjkkklllllll' +
    'lllnnnnnnnnnoooooooorrrrrrssssssssttttttuuuuuuuuuuuuwwyyyzzzzzzs';
var
  Clean: array of Byte;
  K, I, Len, CP, CPLen: Integer;
  B: PByte;
  P, Q: Integer;

  function Ch(J: Integer): Byte;
  begin
    if (J >= 0) and (J < Length(Clean)) then Result := Clean[J] else Result := 0;
  end;

  function NumericAt(P: Integer): Integer;
  var
    Money, Decimal, Order: Boolean;
    Start, Digits, Cents, Minute: Integer;
    Xv: UInt64;
    Suffix: RawByteString;
    J: Integer;
  begin
    Money := Ch(P) = Ord('$');
    if Money then Inc(P);
    Start := P;
    Xv := 0;
    Digits := 0;
    while IsDigit(Ch(P)) do
    begin
      if Digits < 16 then Xv := Xv * 10 + UInt64(Ch(P) - Ord('0'));
      Inc(Digits);
      Inc(P);
      if (Ch(P) = Ord(',')) and IsDigit(Ch(P + 1)) and IsDigit(Ch(P + 2)) and IsDigit(Ch(P + 3)) and
         not IsDigit(Ch(P + 4)) then Inc(P);
    end;
    Decimal := (Ch(P) = Ord('.')) and IsDigit(Ch(P + 1));
    Order := False;
    if not Decimal and (Ch(P) <> 0) and (Ch(P + 1) <> 0) and not IsLetter(Ch(P + 2)) and
       not IsDigit(Ch(P + 2)) then
    begin
      Suffix := AnsiChar(Ch(P) or 32) + AnsiChar(Ch(P + 1) or 32);
      Order := (Suffix = 'st') or (Suffix = 'nd') or (Suffix = 'rd') or (Suffix = 'th');
    end;
    if not Money and (Digits <= 2) and (Ch(P) = Ord(':')) and (Ch(P + 1) >= Ord('0')) and
       (Ch(P + 1) <= Ord('5')) and IsDigit(Ch(P + 2)) then
    begin
      Cardinal_(Xv);
      Minute := 10 * (Ch(P + 1) - Ord('0')) + Ch(P + 2) - Ord('0');
      if Minute = 0 then AddWord('o''clock', False, 0)
      else
      begin
        if Minute < 10 then AddWord('oh', False, 0);
        Cardinal_(Minute);
      end;
      Exit(P + 3);
    end;
    Cents := 0;
    if Money and Decimal then
    begin
      Cents := 10 * (Ch(P + 1) - Ord('0'));
      if IsDigit(Ch(P + 2)) then Inc(Cents, Ch(P + 2) - Ord('0'));
    end;
    if (Digits >= 16) or (not Money and not Decimal and not Order and (Digits > 1) and (Ch(Start) = Ord('0'))) then
    begin
      for J := Start to P - 1 do
        if IsDigit(Ch(J)) then AddWord(Small[Ch(J) - Ord('0')], False, 0);
    end
    else if not Money and not Decimal and not Order and
            (((Xv >= 1100) and (Xv < 2000)) or ((Xv >= 2010) and (Xv < 2100))) then
    begin
      Cardinal_(Xv div 100);
      if Xv mod 100 = 0 then AddWord('hundred', False, 0)
      else
      begin
        if Xv mod 100 < 10 then AddWord('oh', False, 0);
        Cardinal_(Xv mod 100);
      end;
    end
    else if (Xv <> 0) or (Cents = 0) then
      Cardinal_(Xv);
    if Money then
    begin
      if (Xv <> 0) or (Cents = 0) then
      begin
        if Xv = 1 then AddWord('dollar', False, 0) else AddWord('dollars', False, 0);
      end;
      if Cents <> 0 then
      begin
        if Xv <> 0 then AddWord('and', False, 0);
        Cardinal_(Cents);
        if Cents = 1 then AddWord('cent', False, 0) else AddWord('cents', False, 0);
      end;
    end
    else if Order then
    begin
      Ordinal;
      Exit(P + 2);
    end
    else if Decimal then
      AddWord('point', False, 0);
    if Decimal then
    begin
      Inc(P);
      while IsDigit(Ch(P)) do
      begin
        if not Money then AddWord(Small[Ch(P) - Ord('0')], False, 0);
        Inc(P);
      end;
    end;
    Result := P;
  end;

  function WordAt(P: Integer): Integer;
  const
    TitleFrom: array[0..7] of RawByteString = ('dr', 'mr', 'mrs', 'ms', 'prof', 'sr', 'jr', 'st');
    TitleTo: array[0..7] of RawByteString = ('doctor', 'mister', 'missus', 'miz', 'professor',
      'senior', 'junior', 'saint');
  var
    S: RawByteString;
    Caps: Boolean;
    J: Integer;
  begin
    if (Ch(P + 1) = Ord('.')) and IsLetter(Ch(P + 2)) and (Ch(P + 3) = Ord('.')) then
    begin
      while IsLetter(Ch(P)) and (Ch(P + 1) = Ord('.')) do
      begin
        if (Ch(P) or 32) = Ord('a') then AddWord('ay', False, 0)
        else AddWord(AnsiChar(Ch(P) or 32), False, 0);
        Inc(P, 2);
      end;
      Exit(P);
    end;
    S := '';
    Caps := True;
    while IsLetter(Ch(P)) or ((Ch(P) = Ord('''')) and IsLetter(Ch(P + 1))) do
    begin
      if Length(S) = 128 then
      begin
        Valid := False;
        Exit(P);
      end;
      S := S + AnsiChar(Ch(P) or 32);
      if Ch(P) >= Ord('a') then Caps := False;
      Inc(P);
    end;
    if Ch(P) = Ord('.') then
      for J := 0 to 7 do
        if TitleFrom[J] = S then
        begin
          AddWord(TitleTo[J], False, 0);
          Exit(P + 1);
        end;
    AddWord(S, Caps, 0);
    Result := P;
  end;

begin
  NWords := 0;
  SetLength(Words, 0);
  Valid := True;
  Len := Length(Text);
  SetLength(Clean, Len);
  K := 0;
  I := 1;
  B := PByte(PAnsiChar(Text));
  while I <= Len do
  begin
    if B[I - 1] < 128 then
    begin
      Clean[K] := B[I - 1];
      Inc(K);
    end
    else if (B[I - 1] = 195) and (I < Len) and (B[I] >= 128) and (B[I] < 192) then
    begin
      Clean[K] := Ord(Latin[B[I] - 128 + 1]);
      Inc(K);
      Inc(I);
    end
    else if (B[I - 1] = 226) and (I + 1 < Len) and (B[I] = 128) and (B[I + 1] <> 0) then
    begin
      case B[I + 1] of
        152, 153: begin Clean[K] := Ord(''''); Inc(K); end;
        147, 148: begin Clean[K] := Ord(','); Inc(K); end;
        166: begin Clean[K] := Ord('.'); Inc(K); end;
        128..138, 168, 169, 175: begin Clean[K] := Ord(' '); Inc(K); end;
      end;
      Inc(I, 2);
    end
    else if (B[I - 1] = 226) and (I + 1 < Len) and (B[I] = 136) and (B[I + 1] = 146) then
    begin
      Clean[K] := Ord('-');
      Inc(K);
      Inc(I, 2);
    end
    else if ((B[I - 1] = 196) or (B[I - 1] = 197)) and (I < Len) and (B[I] >= 128) and (B[I] < 192) then
    begin
      (* Latin Extended-A, U+0100 to U+017F: the letter without its accent *)
      Clean[K] := Ord(LatinA[(B[I - 1] - 196) * 64 + B[I] - 128 + 1]);
      Inc(K);
      Inc(I);
    end
    else if B[I - 1] >= 192 then
    begin
      (* any other character -- an emoji, a symbol, a letter the voice
         cannot say -- is a gap between words, never glued onto one or
         spelt out; an accent, a joiner or a variation selector is not
         even that *)
      CP := Utf8CodePoint(Text, I, CPLen);
      if not JoinsLetters(CP) then
      begin
        Clean[K] := Ord(' ');
        Inc(K);
      end;
      Inc(I, CPLen - 1);
    end;
    Inc(I);
  end;
  SetLength(Clean, K);
  P := 0;
  while (P < K) and Valid do
  begin
    if IsLetter(Ch(P)) then
      P := WordAt(P)
    else if IsDigit(Ch(P)) or ((Ch(P) = Ord('$')) and IsDigit(Ch(P + 1))) or
            ((Ch(P) = Ord('.')) and IsDigit(Ch(P + 1)) and
             ((P = 0) or (not IsLetter(Ch(P - 1)) and (Ch(P - 1) <> Ord('.'))))) then
    begin
      P := NumericAt(P);
      Q := P;
      while (Ch(Q) = Ord(' ')) or (Ch(Q) = 9) do Inc(Q);
      if (((Ch(Q) or 32) = Ord('a')) or ((Ch(Q) or 32) = Ord('p'))) and ((Ch(Q + 1) or 32) = Ord('m')) and
         not IsLetter(Ch(Q + 2)) then
      begin
        if (Ch(Q) or 32) = Ord('a') then AddWord('ay', False, 0) else AddWord('p', False, 0);
        AddWord('m', False, 0);
        P := Q + 2;
      end;
    end
    else
    begin
      Q := Pos(AnsiChar(Ch(P)), Punct);
      if Q > 0 then AddWord('', False, 5 + Q - 1);
      if Ch(P) = Ord('&') then AddWord('and', False, 0);
      if Ch(P) = Ord('%') then AddWord('percent', False, 0);
      if Ch(P) = Ord('+') then AddWord('plus', False, 0);
      if (Ch(P) = Ord('-')) and (IsDigit(Ch(P + 1)) or (((Ch(P + 1) = Ord('$')) or (Ch(P + 1) = Ord('.'))) and
         IsDigit(Ch(P + 2)))) and ((P = 0) or (not IsLetter(Ch(P - 1)) and not IsDigit(Ch(P - 1)))) then
        AddWord('minus', False, 0);
      Inc(P);
    end;
  end;
  if (NWords > 0) and (Words[NWords - 1].Mark = 0) then AddWord('', False, 6);
  Result := Valid and (NWords > 0);
end;

{ ------------------------------------------------------------- a phrase -- }

constructor TPhrase.Create(ARun: TDarianRun);
begin
  inherited Create;
  R := ARun;
  N := 1;
  T[0] := 1;
  S[0] := 0;
  Seed := DarianDefaultSeed;
end;

function TPhrase.Add(Q: Integer): Boolean;
begin
  if N = TMax then Exit(False);
  T[N] := Q mod 80;
  S[N] := Q div 80;
  Inc(N);
  if Q mod 80 >= 17 then Inc(Phones);
  Result := True;
end;

function TPhrase.Tokens(First, Len: Integer; Comma: Boolean): Boolean;
var
  I, J: Integer;
  W, Left, Right: TDarianWord;
  Blank: TDarianWord;
  P, Look: RawByteString;
  HasP, Soft, Join: Boolean;
begin
  Blank.W := ''; Blank.Mark := 0; Blank.Caps := False;
  Wh := WordIn(R.Words[First].W, ' where when how why what who which ');
  Brief := Len <= 5;
  for I := 0 to Len - 1 do
  begin
    W := R.Words[First + I];
    if W.Mark <> 0 then
    begin
      if (T[N - 1] <> W.Mark) and not Add(W.Mark) then Exit(False);
      Continue;
    end;
    if I > 0 then Left := R.Words[First + I - 1] else Left := Blank;
    if I + 1 < Len then Right := R.Words[First + I + 1] else Right := Blank;
    Join := (W.W = 'the') and WordIn(Left.W, ' in of to on at for with from and ');
    if (T[N - 1] >= 17) and not Join and not Add(3) then Exit(False);
    HasP := False;
    Soft := False;
    P := '';
    if W.Caps and (Length(W.W) > 1) and (Length(W.W) <= 5) then
    begin
      J := 1;
      while (J <= Length(W.W)) and (Pos(W.W[J], RawByteString('aeiouy')) = 0) do Inc(J);
      if (J > Length(W.W)) or WordIn(W.W, Initials) then
      begin
        P := R.Spell(W.W);
        HasP := True;
      end;
    end;
    if (W.W = 'read') and not WordIn(Left.W, ' had has have already just ') then
    begin
      P := Bytes([36, 129, 20]);
      HasP := True;
    end;
    if WordIn(Left.W, Helpers) or ((Left.W = '') and WordIn(Right.W, Objects)) then
      if FindRule(Verbs, W.W, Look) then
      begin
        P := Look;
        HasP := True;
      end;
    if not HasP and FindRule(Nouns, W.W, Look) then
    begin
      P := Look;
      HasP := True;
    end;
    if not HasP and WordIn(W.W, Weak) and ((Right.W <> '') or WordIn(W.W, ' a the i ')) then
    begin
      if WordIn(W.W, ' to the ') and (Right.W <> '') then
      begin
        Look := R.Lookup(Right.W);
        if (Look <> '') and (Ord(Look[1]) mod 80 >= 43) then
        begin
          if W.W = 'the' then P := Bytes([26, 47]) else P := Bytes([19, 56]);
          HasP := True;
        end;
      end;
      if not HasP and FindRule(Reduce, W.W, Look) then
      begin
        P := Look;
        HasP := True;
      end;
      Soft := not HasP;
    end;
    if not HasP then P := R.Lookup(W.W);
    for J := 1 to Length(P) do
      if Soft then
      begin
        if not Add(Ord(P[J]) mod 80) then Exit(False);
      end
      else if not Add(Ord(P[J])) then Exit(False);
  end;
  Result := ((not Comma) or Add(5)) and Add(2);
end;

function TPhrase.Read(var I, Cut, Mark: Integer): Integer;
var
  Size, J: Integer;
begin
  Size := R.NWords;
  while (I < Size) and (R.Words[I].Mark <> 0) do Inc(I);
  if I = Size then Exit(-1);
  if Cut = 0 then
  begin
    Cut := Size - I;
    for J := 1 to Cut - 1 do
      if (R.Words[I + J].Mark >= 6) and (R.Words[I + J].Mark <= 8) then
      begin
        Cut := J + 1;
        Break;
      end;
    if Cut > 27 then
    begin
      Cut := 24;
      for J := 26 downto 9 do
        if R.Words[I + J].Mark <> 0 then
        begin
          Cut := J + 1;
          Break;
        end;
    end;
  end;
  Mark := R.Words[I + Cut - 1].Mark;
  More := I + Cut < Size;
  if Tokens(I, Cut, More and (Mark = 0)) and ((N <= 174) or (Cut = 1)) then Result := 1 else Result := 0;
end;

procedure TPhrase.Context(Ctx: PF);
var
  Rank, I, J, Q, A, B, C, Dd, M, Style: Integer;
  V: PF;
  Steps: array[0..7] of Integer;
  Rng: TDarianRandom;
  U, Rate: Double;
  Lead: Boolean;
  Bias, Wts: array[0..4] of Double;
  Profile: array[0..4] of Single;
  Turns: array[0..255] of Single;
  Md: TDarianModel;

  function Boundary(I, Dir, Kind: Integer): Integer;
  var
    J, Q: Integer;
  begin
    J := I;
    while (J > 0) and (J < N - 1) do
    begin
      Q := T[J];
      case Kind of
        0: if Q < 17 then Break;
        1: if ((Q >= 5) and (Q <= 10)) or (Q = 15) or (Q = 16) then Break;
      else
        if (S[J] <> 0) and (Q >= 43) then Break;
      end;
      Inc(J, Dir);
    end;
    Result := J;
  end;

  function B2F(X: Boolean): Single;
  begin
    if X then Result := 1 else Result := 0;
  end;

const
  Styles: array[0..4] of Integer = (0, 8, 2, 4, 5);
begin
  Md := R.M;
  Rank := 0;
  for I := 0 to N - 1 do
  begin
    Q := T[I];
    A := Boundary(I, -1, 0); B := Boundary(I, 1, 0);
    C := Boundary(I, -1, 1); Dd := Boundary(I, 1, 1);
    if Q >= 17 then Inc(Rank);
    V := PF(@R.X[I * 36]);
    V^[0] := B2F(Q >= 17);
    V^[1] := B2F(Q >= 43);
    V^[2] := B2F((Q >= 43) and (S[I] <> 0));
    V^[3] := B2F(Q = 3);
    V^[4] := B2F(Q = 5);
    V^[5] := B2F(Q = 7);
    V^[6] := B2F(Q = 8);
    V^[7] := B2F(T[Dd] = 7);
    V^[8] := B2F(T[Dd] = 8);
    V^[9] := B2F(T[Dd] = 5);
    V^[10] := B2F(T[C] = 5);
    V^[11] := B2F(((Q >= 17) and (Q <= 31) and Odd(Q)) or (Q = 39));
    V^[12] := B2F((Q >= 32) and (Q <= 38));
    V^[13] := (I - A) / (B - A + 1);
    V^[14] := (B - I) / (B - A + 1);
    V^[15] := (I - C) / (Dd - C + 1);
    V^[16] := (Dd - I) / (Dd - C + 1);
    V^[17] := (Rank + 0.5) / (Phones + 1);
    V^[18] := LnXP1(B - A) / 3;
    V^[19] := LnXP1(Dd - C) / 4;
    Steps[0] := I - A; Steps[1] := B - I; Steps[2] := I - C; Steps[3] := Dd - I;
    Steps[4] := I - Boundary(I, -1, 2); Steps[5] := Boundary(I, 1, 2) - I;
    Steps[6] := I; Steps[7] := N - 1 - I;
    for J := 0 to 7 do
    begin
      V^[20 + J * 2] := Exp(-Steps[J] * 0.45);
      V^[21 + J * 2] := Exp(-Steps[J] * 0.08);
    end;
  end;
  if Md.RTakes >= 0 then
  begin
    Rng.Init((Seed + 63) * Cardinal($9E3779B9));
    for J := 0 to 15 do
    begin
      U := BoundD(Rng.Draw, -1.9, 1.9) * 0.62;
      for I := 0 to 25 do Delta[I] := Delta[I] + Md.W[Md.RTakes + 16 * I + J] * U;
    end;
  end;
  M := T[N - 2];
  Lead := Brief and More;
  if M = 8 then Style := Styles[1]
  else if (M = 7) and not Wh then Style := Styles[2]
  else if Lead then Style := Styles[3]
  else if Prev then Style := Styles[4]
  else Style := Styles[0];
  if M = 8 then begin if More then Rate := 0.64 else Rate := 0.36; end
  else if M = 7 then begin if Wh then Rate := 0.04 else Rate := 0.145; end
  else if Lead then Rate := 0.36
  else if Prev then Rate := 0.11
  else Rate := 0;
  if Prev then Bias[0] := -0.055 else Bias[0] := 0.03;
  if Brief then Bias[1] := 0.39 else Bias[1] := 0.3;
  Bias[2] := 0.06;
  if Brief then Bias[3] := -0.19 else Bias[3] := 0.09;
  Bias[4] := -0.08;
  Wts[0] := 0.75; Wts[1] := 0.86; Wts[2] := 0.51; Wts[3] := 0.65; Wts[4] := 0.55;
  for J := 0 to 4 do
    Profile[J] := Md.Neutral[J] + Rate * (Md.Excited[J] - Md.Neutral[J]) + Bias[J] +
      Wts[J] * BoundD(Delta[J], -0.73, 0.73);
  Project(PF(@Profile[0]), R.WP(Md.RProfile), PF(@Turns[0]), 1, 5, Md.C);
  Project(PF(@R.X[0]), R.WP(Md.RInfo), PF(@R.Z[0]), N, 36, Md.C);
  for I := 0 to N - 1 do
    for J := 0 to Md.C - 1 do
      R.Z[I * Md.C + J] := R.Z[I * Md.C + J] + (Md.W[Md.RPhone + T[I] * Md.C + J] +
        0.31 * Md.W[Md.RStress + S[I] * Md.C + J] + 0.21 * Md.W[Md.RStyle + Style * Md.C + J] +
        0.47 * Turns[J]);
  R.Blocks(PF(@R.Z[0]), N, Md.C, Md.REncode);
  Norm(PF(@R.Z[0]), R.WP(Md.RPost), Ctx, N, Md.C);
end;

function TPhrase.Contour(K: Integer; Rr: Double): Double;
var
  A: Double;
  J, J2: Integer;
begin
  A := 6 * BoundD((Rr - 0.03) / 0.94, 0, 1);
  J := Trunc(A);
  if J < 6 then J2 := J + 1 else J2 := J;
  Result := (1 + J - A) * Delta[K + J] + (A - J) * Delta[K + J2];
end;

function TPhrase.Timing(Ctx: PF; Speed: Double; Ending: Boolean): Integer;
var
  I, J, Dd, Start, Rank, Frames: Integer;
  Final_, Strong: Boolean;
  Rest, U, F: Double;
  X: PF;

  procedure Hold(I, Dd: Integer);
  begin
    L[I] := BoundI(L[I], Nearest(Dd / Speed), 90);
  end;

begin
  X := PF(@R.X[0]);
  R.Mlp(Ctx, R.M.RDuration, X, N, R.M.C, 2, R.M.D);
  L[0] := 16;
  L[N - 1] := 20;
  for I := 1 to N - 2 do
  begin
    Dd := Nearest((Exp(BoundD(X^[2 * I] * 0.65 + 2.1, 0, 5)) - 1) / Speed);
    if T[I] >= 17 then L[I] := BoundI(Dd, 2, 60)
    else if X^[2 * I + 1] > 0 then L[I] := BoundI(Dd, 1, 90)
    else L[I] := 0;
  end;
  if Ending then
  begin
    L[N - 2] := 0;
    for I := N - 3 downto 1 do
    begin
      if T[I] >= 43 then
      begin
        L[I] := BoundI(Nearest(1.09 * L[I]), 8, 90);
        Break;
      end;
      if T[I] >= 17 then
      begin
        if I = N - 3 then L[I] := BoundI(L[I], 8, 90) else L[I] := BoundI(L[I], 4, 90);
      end;
    end;
  end;
  Final_ := False;
  for I := N - 2 downto 1 do
  begin
    if T[I] < 17 then Final_ := (T[I] >= 5) and (T[I] <= 10);
    if (T[I] = 3) and (L[I] < 14) then L[I] := 0;
    if T[I] < 43 then Continue;
    if S[I] = 1 then
    begin
      if Final_ then F := 1.14 else F := 1.09;
    end
    else if S[I] <> 0 then F := 1
    else F := 0.92;
    L[I] := BoundI(Nearest(L[I] * F), 2, 90);
  end;
  Start := 1;
  Strong := False;
  if Ending then
    for I := 1 to N - 2 do
    begin
      if T[I] >= 17 then
      begin
        Strong := Strong or (S[I] > 0);
        Continue;
      end;
      if (T[I] = 3) and not Strong then
      begin
        Rest := 0;
        for J := Start to I - 1 do
        begin
          if T[J] >= 43 then U := L[J] * 0.86 + Rest else U := L[J] * 0.9132 + Rest;
          L[J] := BoundI(Nearest(U), 2, 90);
          Rest := U - L[J];
        end;
      end;
      if (T[I] >= 5) and (T[I] <= 10) and (I < N - 2) and (L[I] > 4) then
        L[I] := BoundI(Nearest(0.78 * L[I]), 4, 90);
      Start := I + 1;
      Strong := False;
    end;
  Rank := 0;
  Rest := 0;
  if R.M.RTakes >= 0 then
    for I := 1 to N - 2 do
      if T[I] >= 17 then
      begin
        U := L[I] * Exp(0.95 * BoundD(Contour(19, (Rank + 0.5) / Phones), -0.21, 0.21)) + Rest;
        L[I] := BoundI(Nearest(U), 2, 70);
        Rest := BoundD(U - L[I], -0.5, 0.5);
        Inc(Rank);
      end;
  if N > 3 then
  begin
    if Ending and (T[1] = 18) and ((T[2] = 35) or (T[2] = 36)) then L[1] := BoundI(L[1], 8, 90);
    if (T[1] = 31) or (T[1] = 26) then Hold(1, 5);
    if (T[1] >= 35) and (T[1] <= 38) then Hold(1, 7);
    if (T[1] >= 17) and (T[1] < 43) and (T[2] >= 43) and (T[3] < 17) then Hold(2, 6);
    for I := 1 to N - 2 do
      if (T[I] = 44) and (T[I - 1] < 17) and (T[I + 1] < 17) then Hold(I, 5);
  end;
  Frames := 0;
  for I := 0 to N - 1 do Inc(Frames, L[I]);
  Result := Frames;
end;

procedure TPhrase.Shape(F: Integer; Ending: Boolean);
const
  Expr: array[0..3] of Double = (1.19, 0.55, 0.15, 0.043);
var
  P, X: PF;
  Marks: array of Single;
  M, First, Last, Count, I, J, Pos_, Rank: Integer;
  Aim, Sum, A, Cc, Width, U, Center, Diff, Arc, Total, Kk, Mid, Rise, Motion, Rr: Double;

  procedure Smooth(Radius: Integer);
  var
    I, J, A, B: Integer;
    Sm: Double;
  begin
    for I := 0 to F - 1 do
    begin
      Sm := 0;
      A := BoundI(I - Radius, 0, F);
      B := BoundI(I + Radius + 1, 0, F);
      for J := A to B - 1 do Sm := Sm + P^[5 * J];
      X^[I] := Sm / (B - A);
    end;
  end;

begin
  P := PF(@R.Pros[0]);
  X := PF(@R.X[0]);
  Smooth(3);
  for I := 0 to F - 1 do P^[5 * I] := X^[I];
  M := T[N - 2];
  First := 0; Last := 0; Count := 0;
  if M = 6 then
  begin
    if not Prev and More then Aim := -0.22 else if Prev then Aim := -0.33 else Aim := -0.42;
  end
  else if M = 7 then
  begin
    if Wh then Aim := -0.38 else Aim := 0.55;
  end
  else Aim := -0.1;
  Sum := 0;
  SetLength(Marks, F);
  Pos_ := 0;
  for I := 0 to N - 1 do
  begin
    if T[I] >= 43 then
    begin
      if Count = 0 then First := Pos_;
      for J := Pos_ to Pos_ + L[I] - 1 do Sum := Sum + P^[5 * J];
      Inc(Count, L[I]);
      Last := Pos_ + L[I] - 2;
      if S[I] <> 0 then
      begin
        if S[I] = 1 then A := Expr[2] else A := Expr[2] * 0.38;
        Cc := Pos_ + L[I] * 0.35;
        Width := BoundD(L[I] * 0.85, 5, 10);
        J := BoundI(Pos_ - 20, 0, F);
        while (J < Pos_ + L[I] + 24) and (J < F) do
        begin
          U := (J - Cc) / Width;
          Marks[J] := Marks[J] + A * (Bell(U) - 0.72 * Bell(U - 1.6));
          Inc(J);
        end;
      end;
    end;
    Inc(Pos_, L[I]);
  end;
  if Ending and (Count > 0) then
  begin
    Center := Sum / Count;
    Diff := BoundD(Center + Aim - P^[5 * Last], -0.6, 0.88);
    for I := First to F - 1 do
    begin
      J := I - Last;
      Arc := 0.82 * Diff * Bell(J / 11.0);
      P^[5 * I] := Center + 1.55 * Tanh((P^[5 * I] - Center + Arc) / 1.55);
      if J > -10 then P^[5 * I + 4] := P^[5 * I + 4] + 0.15 * Bell(J / 10.0);
    end;
  end;
  Sum := 0;
  Total := 0;
  Smooth(6);
  for I := 0 to F - 1 do
  begin
    Kk := BoundD(P^[5 * I + 2] + 0.3, 0, 1);
    Total := Total + Kk;
    Sum := Sum + Kk * P^[5 * I];
    X^[F + I] := P^[5 * I + 4];
  end;
  if Total > 1 then Mid := Sum / Total else Mid := Sum;
  for I := 0 to F - 1 do
  begin
    Rise := X^[F + BoundI(I + 2, 0, F - 1)] - X^[F + BoundI(I - 2, 0, F - 1)];
    Motion := Marks[I] + Expr[3] * Rise + Expr[1] * (P^[5 * I] - X^[I]);
    P^[5 * I] := Mid + BoundD(Expr[0] * (P^[5 * I] - Mid) + Motion, -1.58, 1.78);
    P^[5 * I + 4] := P^[5 * I + 4] + 0.16 * Marks[I];
  end;
  Rank := 0;
  if R.M.RTakes >= 0 then
  begin
    Pos_ := 0;
    for I := 0 to N - 1 do
    begin
      if T[I] >= 17 then
      begin
        for J := 0 to L[I] - 1 do
        begin
          Rr := (Rank + (J + 0.5) / L[I]) / Phones;
          P^[5 * (Pos_ + J)] := P^[5 * (Pos_ + J)] + 0.74 * BoundD(Contour(5, Rr), -0.51, 0.51);
          P^[5 * (Pos_ + J) + 4] := P^[5 * (Pos_ + J) + 4] + 0.62 * BoundD(Contour(12, Rr), -0.24, 0.24);
        end;
        Inc(Rank);
      end;
      Inc(Pos_, L[I]);
    end;
  end;
end;

procedure TPhrase.Expand(Ctx: PF; F: Integer);
var
  I, J, K, Len, A, C: Integer;
  Tm: PF;
  U: Double;
begin
  C := R.M.C;
  Tm := PF(@R.X[0]);
  K := 0;
  I := 0;
  while (I < N) and (K < F) do
  begin
    Len := L[I];
    J := 0;
    while (J < Len) and (K + J < F) do
    begin
      U := (J + 0.5) / Len;
      Tm^[0] := U;
      Tm^[1] := U * U;
      Tm^[2] := 0.4 * LnXP1(Len);
      Tm^[3] := Exp(-0.5 * (J + 0.5));
      Tm^[4] := Exp(-0.5 * (Len - J - 0.5));
      Tm^[5] := Abs(U - 0.5);
      Tm^[6] := Sin(3.141592653589793 * U);
      Tm^[7] := Cos(3.141592653589793 * U);
      Tm := At(Tm, 8);
      Inc(J);
    end;
    Inc(K, L[I]);
    Inc(I);
  end;
  R.Mlp(PF(@R.X[0]), R.M.RTime, PF(@R.Z[0]), F, 8, C, C);
  K := 0;
  I := 0;
  while (I < N) and (K < F) do
  begin
    J := K;
    while (J < K + L[I]) and (J < F) do
    begin
      for A := 0 to C - 1 do R.Z[J * C + A] := R.Z[J * C + A] + Ctx^[I * C + A];
      Inc(J);
    end;
    Inc(K, L[I]);
    Inc(I);
  end;
  R.Blocks(PF(@R.Z[0]), F, C, R.M.RBefore);
end;

function TPhrase.Ends: Boolean;
begin
  Result := (T[N - 2] >= 6) and (T[N - 2] <= 8);
end;

procedure TPhrase.Decode(Total: Integer);
var
  F, I, J, K, Q, C: Integer;
  P, X, A: PF;
  Angle, Floor_, Hi, Gain: Double;
  Partial: array[0..12] of Double;
  Pf32: Single;
begin
  C := R.M.C;
  F := Total;
  P := PF(@R.Pros[0]);
  X := PF(@R.X[0]);
  for J := 0 to 12 do
  begin
    Pf32 := Power(26.0, J / 12.0);   { torch's float32 logspace }
    Partial[J] := Pf32;
  end;
  for I := 0 to F - 1 do
    for J := 0 to 12 do
    begin
      Angle := P^[5 * I] * Partial[J];
      X^[I * 26 + J] := Cos(Angle);
      X^[I * 26 + J + 13] := Sin(Angle);
    end;
  Project(P, R.WP(R.M.RPcond), PF(@R.H[0]), F, 5, C);
  R.Mlp(X, R.M.RF0code, X, F, 26, C, C);
  for I := 0 to F * C - 1 do R.H[I] := R.H[I] + R.Z[I] + X^[I];
  R.Blocks(PF(@R.H[0]), F, C, R.M.RAfter);
  R.Head(PF(@R.H[0]), R.M.ROut, X, F, C, 80);
  for I := F - 1 downto 0 do
  begin
    for J := 79 downto 0 do X^[I * 85 + J] := X^[I * 80 + J] + 0.54 * P^[I * 5 + 4];
    for J := 0 to 4 do X^[I * 85 + 80 + J] := P^[I * 5 + J];
  end;
  { The nasal-ending fix. speech.h also keeps a carried floor for the
    streaming runtime; a whole phrase never needs it. }
  Floor_ := 1e9;
  J := N - 1;
  K := Total;
  while (J > 0) and (T[J] < 17) do
  begin
    Dec(K, L[J]);
    Dec(J);
  end;
  if Ends and (T[J] >= 32) and (T[J] <= 34) then
  begin
    I := Max(0, K - BoundI(L[J], 0, 18));
    while (I < K) and (I < F) do
    begin
      A := At(X, 85 * I);
      Hi := 0;
      for Q := 40 to 79 do Hi := Hi + A^[Q] / 40.0;
      if Hi < Floor_ then Floor_ := Hi;
      Gain := BoundD((A^[81] + 0.09) * 1.4, 0, 1) * BoundD(Hi - Floor_ - 0.17, 0, 0.89);
      for Q := 0 to 79 do A^[Q] := A^[Q] - Gain * BoundD((Q - 7) / 27.0, 0, 1);
      Inc(I);
    end;
  end;
end;

function TPhrase.Plan(Speed: Double): Integer;
var
  Ctx: PF;
  F: Integer;
begin
  Ctx := PF(@R.H[0]);
  Context(Ctx);
  F := Timing(Ctx, Speed, Ends);
  if F > FMax then Exit(0);
  Expand(Ctx, F);
  R.Head(PF(@R.Z[0]), R.M.RProsody, PF(@R.Pros[0]), F, R.M.C, 5);
  Shape(F, Ends);
  Decode(F);
  Result := F;
end;

{ ------------------------------------------------------------ the vocoder -- }

procedure TDarianRun.Controls(F: Integer; Air: Boolean);
var
  I, J: Integer;
  A: PF;
  Room, Breath: Double;
  Vv: Integer;
begin
  Vv := M.V;
  Project(PF(@X[0]), WP(M.VPre), PF(@H[0]), F, 85, Vv);
  Blocks(PF(@H[0]), F, Vv, M.VTemporal);
  Head(PF(@H[0]), M.TemporalNorm, PF(@Z[0]), F, Vv, 2 * Vv);
  Blocks(PF(@Z[0]), 2 * F, Vv, M.VFine);
  Norm(PF(@Z[0]), WP(M.FineNorm), PF(@Tmp[0]), 2 * F, Vv);
  for I := 0 to F - 1 do
  begin
    A := PF(@X[85 * I]);
    for J := 0 to 79 do A^[J] := A^[J] * 2.3 - 6;
    A^[80] := A^[80] / 2.4 + Ln(150.0);
    for J := 81 to 83 do A^[J] := (A^[J] + 1) * 0.5;
    A^[84] := A^[84] * 2 - 4;
    if Air then
    begin
      A^[82] := -9;
      Continue;
    end;
    Room := BoundD((-A^[84] - 4.15) / 1.9, 0, 1);
    Breath := Room * BoundD((0.8 - A^[81]) * 1.5, 0, 1);
    A^[82] := A^[82] - 1.7 * Breath;
    for J := 0 to 79 do A^[J] := A^[J] - 0.98 * Room * Breath;
  end;
end;

procedure Stages(Zz: PBin; Size: Integer; Inverse: Boolean);
var
  Step, I, J: Integer;
  Wa, Wb, Ya, Yb: Single;
  P, Q: ^TBin;
begin
  Step := 1;
  while Step < Size do
  begin
    I := 0;
    while I < Size do
    begin
      for J := 0 to Step - 1 do
      begin
        Wa := SRoots[2 * (J + Step)];
        Wb := SRoots[2 * (J + Step) + 1];
        if Inverse then Wb := -Wb;
        P := @Zz^[I + J];
        Q := @Zz^[I + J + Step];
        Ya := Q^.a * Wa - Q^.b * Wb;
        Yb := Q^.a * Wb + Q^.b * Wa;
        Q^.a := P^.a - Ya;
        Q^.b := P^.b - Yb;
        P^.a := P^.a + Ya;
        P^.b := P^.b + Yb;
      end;
      Inc(I, 2 * Step);
    end;
    Step := Step * 2;
  end;
end;

procedure InverseReal(Hb, Dst: PBin);
var
  J: Integer;
  A, B, V: TBin;
  Ra, Rb: Single;
begin
  for J := 0 to HH - 1 do
  begin
    A := Hb^[J];
    B.a := Hb^[HH - J].a;
    B.b := -Hb^[HH - J].b;
    { v = (a-b) * conj(root(H+j)) }
    Ra := SRoots[2 * (HH + J)];
    Rb := -SRoots[2 * (HH + J) + 1];
    V.a := (A.a - B.a) * Ra - (A.b - B.b) * Rb;
    V.b := (A.a - B.a) * Rb + (A.b - B.b) * Ra;
    Dst^[SReverse[J] shr 1].a := (A.a + B.a - V.b) * (0.5 / HH);
    Dst^[SReverse[J] shr 1].b := (A.b + B.b + V.a) * (0.5 / HH);
  end;
  Stages(Dst, HH, True);
end;

procedure TDarianRun.Synth(F: Integer; OutP: PF);
var
  Acc: Double;
  Tt, I, K, U, Left, Right, Origin, J, Pos_, N2: Integer;
  Center, Prv, Nxt, Uu, Fr, Dx, Arg, Sinc, Frac, Voicing, Odds: Single;
  Bands: array[0..1, 0..HH] of TBin;
  Input: array[0..NFFT] of TBin;
  Mag, Ang, Harmonic, Breath: array[0..HH] of Single;
  Index_: array[0..HH] of Integer;
  Delta: array[0..HH] of Single;
  Hidden, Pr, Mc, Xa, Kx, Ky: PF;
  G, Hb, Tone, Air, Pz, Mix: TBin;
  Total, Nc, Q, Jx: Integer;
  Aa, Yy: Single;
  Outpair: PBin;

  procedure MapBands(Frame: Integer; Dst: Integer);
  var
    K, J: Integer;
    A, B: Single;
    Xf, Lv, Ph: PF;
  begin
    Xf := PF(@X[85 * Frame]);
    for K := 0 to HH do
    begin
      A := 0; B := 0;
      Lv := PF(@M.Level[K * 80]);
      Ph := PF(@M.Phase[K * 80]);
      for J := 0 to 79 do
      begin
        A := A + Lv^[J] * Xf^[J];
        B := B + Ph^[J] * Xf^[J];
      end;
      Bands[Dst, K].a := A;
      Bands[Dst, K].b := B;
    end;
  end;

  function Interp(V: PF; K: Integer): Single;
  var
    Xi: Single;
    J: Integer;
  begin
    Xi := K * (63.0 / HH);
    if K = HH then J := 62 else J := Trunc(Xi);
    Result := LerpF(V^[J], V^[J + 1], Xi - J);
  end;

begin
  Total := F * HH;
  { excite: the carrier, a band-limited pulse train at the pitch }
  Acc := 0.31 + 0.5;
  Xa := PF(@X[0]);
  for Tt := 0 to F - 1 do
  begin
    Center := Exp(ClampF(Xa^[85 * Tt + 80], 4, 6.25));
    if Tt > 0 then Prv := Exp(ClampF(Xa^[85 * (Tt - 1) + 80], 4, 6.25)) else Prv := Center;
    if Tt + 1 < F then Nxt := Exp(ClampF(Xa^[85 * (Tt + 1) + 80], 4, 6.25)) else Nxt := Center;
    for I := 0 to HH - 1 do
    begin
      Uu := (I - 127.5) / 256;
      if I < 128 then Fr := LerpF(Prv, Center, Uu + 1) / 24000
      else Fr := LerpF(Center, Nxt, Uu) / 24000;
      K := Tt * HH + I;
      Acc := Acc + Fr;
      Dx := (Acc - System.Int(Acc) - 0.5) / Fr;
      if Abs(Dx) >= 11 then
      begin
        Carrier[K] := 0;
        Continue;
      end;
      Arg := Dx * (PiF * 0.936);
      if Arg = 0 then Sinc := 1 else Sinc := Sin(Arg) / Arg;
      Carrier[K] := Sinc * (0.5 + 0.5 * Cos(Dx * (PiF / 11))) * Sqrt(0.96 / Fr);
    end;
  end;
  for I := 0 to Total - 1 do OutP^[I] := 0;
  { filters }
  Hidden := PF(@Tmp[0]);
  Pr := WP(M.VProj);
  N2 := 2 * F;
  Outpair := PBin(@Input[HH + 1]);
  for U := 0 to N2 - 1 do
  begin
    { four sub-frames' controls at a time, as signal.cpp does (tile) }
    if U mod 4 = 0 then Project(At(Hidden, U * M.V), Pr, PF(@Micro[0]), Min(4, N2 - U), M.V, 642);
    Mc := PF(@Micro[(U mod 4) * 642]);
    Left := (U - 1) div 2;
    if U + 1 = N2 then Right := F - 1 else Right := (U + 1) div 2;
    if U = 0 then
      MapBands(Right, Right mod 2)
    else if (Left <> Right) and Odd(U) then
      MapBands(Right, Right mod 2);
    if Odd(U) then Frac := 0.25 else Frac := 0.75;
    Voicing := LerpF(Xa^[85 * Left + 82], Xa^[85 * Right + 82], Frac);
    { FilterBank::response }
    Nc := 0;
    for K := 0 to HH do
    begin
      Aa := LerpF(Bands[Left mod 2, K].a, Bands[Right mod 2, K].a, Frac) + Mc^[K] + 0.12;
      Yy := ClampF(Aa, -12, 1);
      if Aa <> Yy then
      begin
        Index_[Nc] := K;
        Delta[Nc] := Yy - Aa;
        Inc(Nc);
      end;
      Mag[K] := Yy;
      Ang[K] := LerpF(Bands[Left mod 2, K].b, Bands[Right mod 2, K].b, Frac) + Mc^[257 + K];
    end;
    for K := 0 to HH do Mag[K] := Exponential(Mag[K]);
    for Q := 0 to Nc - 1 do
    begin
      Jx := Index_[Q];
      Kx := PF(@M.Kernel[HH - Jx]);
      Ky := PF(@M.Kernel[HH + Jx]);
      if (Jx > 0) and (Jx < HH) then
      begin
        for K := 0 to HH do Ang[K] := Ang[K] + Delta[Q] * (Kx^[K] + Ky^[K]);
      end
      else
        for K := 0 to HH do Ang[K] := Ang[K] + Delta[Q] * Kx^[K];
    end;
    Origin := U * 128 - 192;
    for J := 0 to NFFT - 1 do
    begin
      Pos_ := Origin + J;
      if (Pos_ >= 0) and (Pos_ < Total) then
      begin
        Input[SReverse[J]].a := Carrier[Pos_] * SWindow[J];
        Input[SReverse[J]].b := Noise[Pos_] * SWindow[J];
      end
      else
      begin
        Input[SReverse[J]].a := 0;
        Input[SReverse[J]].b := 0;
      end;
    end;
    Stages(PBin(@Input[0]), NFFT, False);
    for K := 0 to HH do
    begin
      Harmonic[K] := Interp(At(Mc, 514), K);
      Breath[K] := Interp(At(Mc, 578), K);
    end;
    for K := 0 to HH do
    begin
      Odds := Exponential(Harmonic[K] + 5 * Voicing - 2.35 - 2.0 * K / HH);
      Harmonic[K] := Odds / (1 + Odds);
      Breath[K] := Exponential(ClampF(Breath[K], -3, 3)) / (1 + 0.778800783 * Odds);
    end;
    Input[NFFT] := Input[0];
    for K := 0 to HH do
    begin
      G := Input[K];
      Hb.a := Input[NFFT - K].a;
      Hb.b := -Input[NFFT - K].b;
      Tone.a := (G.a + Hb.a) * 0.5;
      Tone.b := (G.b + Hb.b) * 0.5;
      Air.a := (G.b - Hb.b) * 0.5;
      Air.b := (Hb.a - G.a) * 0.5;
      Mix.a := Tone.a * Harmonic[K] + Air.a * Breath[K];
      Mix.b := Tone.b * Harmonic[K] + Air.b * Breath[K];
      Pz := Polar(Ang[K], Mag[K]);
      Input[K].a := Pz.a * Mix.a - Pz.b * Mix.b;
      Input[K].b := Pz.a * Mix.b + Pz.b * Mix.a;
    end;
    Input[0].b := 0;
    Input[HH].b := 0;
    InverseReal(PBin(@Input[0]), Outpair);
    for J := 0 to HH - 1 do
    begin
      K := Origin + 2 * J;
      if (K >= 0) and (K < Total) then
      begin
        OutP^[K] := OutP^[K] + Outpair^[J].a * SWindow[2 * J] * (2.0 / 3);
        OutP^[K + 1] := OutP^[K + 1] + Outpair^[J].b * SWindow[2 * J + 1] * (2.0 / 3);
      end;
    end;
  end;
end;

procedure TDarianRun.Wave(F: Integer; var Rng: TDarianRandom; OutP: PF; Air: Boolean);
var
  I: Integer;
  Radius: Single;
  Pr: TBin;
begin
  if Length(Noise) < F * HH then
  begin
    SetLength(Noise, F * HH);
    SetLength(Carrier, F * HH);
  end;
  Controls(F, Air);
  for I := 0 to F * HH - 1 do Noise[I] := Rng.Uniform;
  I := 0;
  while I < F * HH do
  begin
    Radius := Sqrt(-2 * Ln(Noise[I]));
    Pr := Polar(6.28318530718 * Noise[I + 1], Radius);
    Noise[I] := Pr.a;
    Noise[I + 1] := Pr.b;
    Inc(I, 2);
  end;
  Synth(F, OutP);
end;

function Gap(Buf: PF; Start, N, Step: Integer): Integer;
var
  I: Integer;
begin
  I := 0;
  while (I < N) and (Abs(Buf^[Start + I * Step]) < 0.003) do Inc(I);
  if I > 330 then Result := I - 330 else Result := 0;
end;

function Rms(Buf: PF; Start, N: Integer): Double;
var
  I: Integer;
  Sum, Sv: Double;
begin
  Sum := 0;
  for I := 0 to N - 1 do
  begin
    Sv := Buf^[Start + I];
    Sum := Sum + Sv * Sv;
  end;
  if N > 0 then Result := Sqrt(Sum / N) else Result := 0;
end;

function TDarianRun.Inhale(Buf: PF; Join, Left, Right: Integer; Seed: Cardinal): Boolean;
var
  Lead, Tail, Room, I, J, K, N, Length_, Pivot: Integer;
  Rng: TDarianRandom;
  V: array[0..69] of Single;
  BreathBuf: array of Single;
  U, Tt, Ww, E, Level, Gain, Win: Double;
  A: PF;

  function AtV(I0: Integer; Uu: Double; Count: Integer): Double;
  var
    Av: Double;
    J: Integer;
  begin
    Av := BoundD(Uu, 0, Count - 1);
    J := Trunc(Av);
    Result := V[I0 + J] * (1 + J - Av) + V[I0 + BoundI(J + 1, 0, Count - 1)] * (Av - J);
  end;

  function Band(L: Integer; Kk: Integer): Double;
  begin
    Result := AtV(9 + 20 * L, (Kk - 1.5) / 4, 20);
  end;

begin
  Result := False;
  if M.RBreath < 0 then Exit;
  Lead := Gap(Buf, Join - 1, Left, -1);
  Tail := Gap(Buf, Join, Right, 1);
  Room := (Lead + Tail) div 256;
  if Room < 10 then Exit;
  Rng.Init((Seed + 173) * Cardinal($85EBCA6B));
  for J := 0 to 69 do V[J] := M.W[M.RBreath + J];
  for I := 1 to 6 do
  begin
    U := BoundD(Rng.Draw, -1.74, 1.74) * 0.91;
    for J := 0 to 69 do V[J] := V[J] + U * M.W[M.RBreath + 70 * I + J];
  end;
  N := BoundI(Nearest(Exp(V[69])), 12, 31);
  if Room < N then N := Room;
  for I := 0 to N - 1 do
  begin
    Tt := (I + 0.5) / N;
    Ww := BoundD((Tt - 0.125) / 0.375, 0, 2);
    E := AtV(0, Tt * 8, 9) - 5.38;
    J := Trunc(Ww);
    A := PF(@X[I * 85]);
    for K := 0 to 79 do
    begin
      Level := Band(J, K) * (1 + J - Ww) + Band(BoundI(J + 1, 0, 2), K) * (Ww - J);
      A^[K] := (Level + E + 6) / 2.3;
    end;
    A^[80] := -0.4; A^[81] := -1; A^[82] := -1; A^[83] := -1; A^[84] := (E + 4) * 0.5;
  end;
  SetLength(BreathBuf, 31 * 256);
  Wave(N, Rng, PF(@BreathBuf[0]), True);
  Length_ := N * 256;
  Pivot := Lead - Nearest(0.52 * (Lead + Tail - Length_));
  Gain := 0.011 * Rms(Buf, Join - Left, Left) / Math.Max(Rms(PF(@BreathBuf[0]), 0, Length_), 1e-5);
  for I := 0 to Length_ - 1 do
  begin
    if I < Length_ div 2 then K := I else K := Length_ - 1 - I;
    Win := Sin(1.570796 * BoundD(K / 570.0, 0, 1));
    Buf^[Join + I - Pivot] := Buf^[Join + I - Pivot] + Gain * Win * Win * BreathBuf[I];
  end;
  Result := True;
end;

{ -------------------------------------------------------------- render -- }

function DarianRender(M: TDarianModel; const Utf8Text: RawByteString; Speed: Double;
  Seed: Cardinal; out Samples: TDarianSamples; out Err: string): Boolean;
var
  Run: TDarianRun;
  A: TPhrase;
  Size, Elapsed, Last, Part, Cut, I, Mark, Valid, F, Lead, Length_: Integer;
  Finished: Boolean;
  Peak, G: Single;
  Rng: TDarianRandom;
  OutP: PF;
begin
  Result := False;
  SetLength(Samples, 0);
  Err := '';
  if M = nil then begin Err := 'No voice.'; Exit; end;
  if not ((Speed >= 0.5) and (Speed <= 2)) then
  begin
    Err := 'The speed is 0.5 to 2.';
    Exit;
  end;
  Run := TDarianRun.Create(M);
  try
    if not Run.Parse(Utf8Text) then
    begin
      Err := 'There are no words to say in that.';
      Exit;
    end;
    SetLength(Samples, 24000 * 10);
    Size := 0; Elapsed := 0; Last := 0;
    Finished := False;
    Part := 0; Cut := 0; I := 0;
    while True do
    begin
      A := TPhrase.Create(Run);
      try
        A.Seed := Seed + Cardinal(17 * Part);
        A.Prev := Part > 0;
        Valid := A.Read(I, Cut, Mark);
        if Valid < 0 then
        begin
          Result := Part > 0;
          if not Result then Err := 'There are no words to say in that.';
          Break;
        end;
        if Valid > 0 then F := A.Plan(Speed) else F := 0;
        if F > 0 then
        begin
          if Size + F * 256 > Length(Samples) then
            SetLength(Samples, Math.Max(2 * Length(Samples), Size + F * 256 + 24000));
          OutP := PF(@Samples[0]);
          Rng.Init(A.Seed xor $39A79);
          Run.Wave(F, Rng, At(OutP, Size), False);
          Lead := 0;
          if A.Prev then
          begin
            while (Lead < 1280) and (Abs(Samples[Size + Lead]) < 0.001) do Inc(Lead);
            if Lead = 1280 then
              Move(Samples[Size + Lead], Samples[Size], (F * 256 - Lead) * SizeOf(Single))
            else
              Lead := 0;
          end;
          Length_ := F * 256 - Lead;
          if Finished and (Elapsed >= 42960) and (Length_ >= 22080) and
             Run.Inhale(OutP, Size, Last, Length_, A.Seed) then Elapsed := -33000;
          Last := Length_;
          Inc(Elapsed, Length_);
          Finished := (Mark >= 6) and (Mark <= 8);
          Inc(Size, Length_);
          if not A.More then
          begin
            Result := True;
            Break;
          end;
          Inc(Part);
          Inc(I, Cut);
          Cut := 0;
        end
        else
        begin
          if Cut <= 1 then
          begin
            Err := 'A phrase was too long to say.';
            Break;
          end;
          Cut := (Cut + 1) div 2;
        end;
      finally
        A.Free;
      end;
    end;
  finally
    Run.Free;
  end;
  if not Result then
  begin
    SetLength(Samples, 0);
    Exit;
  end;
  SetLength(Samples, Size);
  Peak := 0.1;
  for I := 0 to Size - 1 do
    if Abs(Samples[I]) > Peak then Peak := Abs(Samples[I]);
  G := 0.85 / Peak;
  for I := 0 to Size - 1 do Samples[I] := Samples[I] * G;
end;

function DarianPronounce(M: TDarianModel; const Word: RawByteString): RawByteString;
var
  Run: TDarianRun;
begin
  Run := TDarianRun.Create(M);
  try
    Result := Run.Lookup(Word);
  finally
    Run.Free;
  end;
end;

function DarianWav(const Samples: TDarianSamples; Rate: Integer): TBytes;
var
  N, I, V: Integer;
  Bytes: Cardinal;
  X: Single;

  procedure Put32(At: Integer; Val: Cardinal);
  begin
    Result[At] := Val and $FF;
    Result[At + 1] := (Val shr 8) and $FF;
    Result[At + 2] := (Val shr 16) and $FF;
    Result[At + 3] := (Val shr 24) and $FF;
  end;

  procedure Put16(At: Integer; Val: Word);
  begin
    Result[At] := Val and $FF;
    Result[At + 1] := Val shr 8;
  end;

begin
  N := Length(Samples);
  Bytes := N * 2;
  SetLength(Result, 44 + N * 2);
  Result[0] := Ord('R'); Result[1] := Ord('I'); Result[2] := Ord('F'); Result[3] := Ord('F');
  Put32(4, Bytes + 36);
  Result[8] := Ord('W'); Result[9] := Ord('A'); Result[10] := Ord('V'); Result[11] := Ord('E');
  Result[12] := Ord('f'); Result[13] := Ord('m'); Result[14] := Ord('t'); Result[15] := Ord(' ');
  Put32(16, 16);
  Put16(20, 1);
  Put16(22, 1);
  Put32(24, Rate);
  Put32(28, Rate * 2);
  Put16(32, 2);
  Put16(34, 16);
  Result[36] := Ord('d'); Result[37] := Ord('a'); Result[38] := Ord('t'); Result[39] := Ord('a');
  Put32(40, Bytes);
  for I := 0 to N - 1 do
  begin
    X := ClampF(Samples[I], -1, 1);
    V := Round(32767 * X);
    Put16(44 + 2 * I, Word(SmallInt(V)));
  end;
end;

{ --------------------------------------------------------------- loading -- }

procedure TDarianModel.AddT(const Name: string; N: Integer; TwoD: Boolean);
var
  K: Integer;
begin
  K := Length(FLayout);
  SetLength(FLayout, K + 1);
  FLayout[K].Name := Name;
  if TwoD then FLayout[K].Size := N else FLayout[K].Size := -N;
end;

procedure TDarianModel.AddLinear(const Name: string; A, B: Integer);
begin
  AddT(Name, A * B, True);
  AddT('', B, False);
end;

procedure TDarianModel.AddNorm(const Name: string; C: Integer);
begin
  AddT(Name, C, False);
  AddT('', C, False);
end;

procedure TDarianModel.AddMixer(const Name: string; C: Integer; Proj: Boolean);
begin
  AddNorm(Name + '.norm', C);
  AddT(Name + '.local', 5 * C, False);    { a Conv1d's weight is 3-D: 16-bit floats }
  AddT('', C, False);
  if Proj then
  begin
    AddLinear(Name + '.up', C, 2 * C);
    AddLinear(Name + '.down', 2 * C, C);
  end;
end;

procedure TDarianModel.AddAttn(const Name: string; C: Integer; Proj: Boolean);
begin
  AddNorm(Name + '.norm', C);
  if Proj then
  begin
    AddLinear(Name + '.qkv', C, 3 * C);
    AddLinear(Name + '.out', C, C);
  end;
end;

function TDarianModel.Index(const Name: string): Integer;
var
  I, Ofs: Integer;
begin
  Ofs := 0;
  for I := 0 to High(FLayout) do
  begin
    if FLayout[I].Name = Name then Exit(Ofs);
    Inc(Ofs, Abs(FLayout[I].Size));
  end;
  Result := -1;
end;

function Half(P: PByte): Single;
var
  U, E: Integer;
  Mant: Single;
begin
  U := P[0] + 256 * P[1];
  E := (U shr 10) and 31;
  Mant := (U and 1023);
  if E <> 0 then Mant := Mant + 1024;
  if (U and 32768) <> 0 then Mant := -Mant;
  if E = 0 then E := 1;
  Result := Mant * IntPower(2.0, E - 25);
end;

(* speech.h unpack: N > 0 a 2-D tensor, blocks of 64 B-bit values with a
   16-bit scale each; N < 0 -N 16-bit floats. False when the data is short. *)
function Unpack(const Data: TBytes; var Pos: Integer; Dst: PF; var DPos: Integer; N, B: Integer): Boolean;
var
  J, K, Groups, Q, V: Integer;
  Scale: Single;
  Pp: PByte;
begin
  Result := False;
  if N < 0 then
  begin
    if Pos + 2 * (-N) > Length(Data) then Exit;
    for J := 0 to -N - 1 do
    begin
      Dst^[DPos] := Half(@Data[Pos]);
      Inc(DPos);
      Inc(Pos, 2);
    end;
    Exit(True);
  end;
  Groups := (N + 63) div 64;
  Q := Pos + 2 * Groups;
  if Q + Groups * 8 * B > Length(Data) then Exit;
  J := 0;
  while J < N do
  begin
    Scale := Half(@Data[Pos + 2 * (J div 64)]);
    K := J;
    while (K < J + 64) and (K < N) do
    begin
      Pp := @Data[Q + K * B div 8];
      V := Pp[0];
      if Q + K * B div 8 + 1 < Length(Data) then V := V + Pp[1] * 256;
      V := V shr (K * B mod 8);
      Dst^[DPos] := ((V and ((1 shl B) - 1)) - (1 shl (B - 1))) * Scale;
      Inc(DPos);
      Inc(K);
    end;
    Inc(J, 64);
  end;
  Pos := Q + Groups * 8 * B;
  Result := True;
end;

function U32(const D: TBytes; At: Integer): Cardinal;
begin
  Result := D[At] or (D[At + 1] shl 8) or (D[At + 2] shl 16) or (Cardinal(D[At + 3]) shl 24);
end;

procedure MelPeaks(var Peaks: array of Single);
const
  NB = 80;
var
  Xs: array[0..NB + 1] of Double;
  Y, LogStep, Start, Stop, F, M, Row: Double;
  Mm: array[0..512] of Single;
  B, K: Integer;
  Sum, Cell: Single;
begin
  LogStep := Ln(6.4) / 27;
  Start := 25 * 0.015;
  Stop := 15.0 + Ln(11600 / 1000) / LogStep;
  for B := 0 to NB + 1 do
  begin
    Y := Start + B * (Stop - Start) / (NB + 1);
    if Y < 15.0 then Xs[B] := Y / 0.015 else Xs[B] := 1000 * Exp(LogStep * (Y - 15.0));
  end;
  for B := 0 to NB - 1 do
  begin
    Row := 0;
    for K := 0 to 512 do
    begin
      F := K * (12000.0 / 512);
      M := Math.Min((F - Xs[B]) / (Xs[B + 1] - Xs[B]), (Xs[B + 2] - F) / (Xs[B + 2] - Xs[B + 1]));
      if M < 0 then M := 0;
      Mm[K] := M;
      Row := Row + M;
    end;
    if Row < 1e-6 then Row := 1e-6;
    Sum := 0;
    for K := 0 to 512 do
    begin
      Cell := Mm[K] / Row;
      Sum := Sum + Cell * K;
    end;
    Peaks[B] := Sum;
  end;
end;

(* signal.cpp FilterBank::fold: Angle (width columns, H+1 rows) becomes
   Scale*Angle plus the Hilbert kernel applied to Magnitude -- the minimum
   phase of a log magnitude, as a linear map. *)
procedure Fold(const Kernel: array of Single; Magnitude, Angle: PF; Width: Integer; Scale: Single);
var
  K, I, J: Integer;
  W: Single;
  Row: PF;
begin
  for K := 0 to HH do
  begin
    Row := At(Angle, K * Width);
    for I := 0 to Width - 1 do
      if Scale <> 0 then Row^[I] := Scale * Row^[I] else Row^[I] := 0;
    J := 1 - K mod 2;
    while J <= HH do
    begin
      W := Kernel[HH + K - J];
      if (J > 0) and (J < HH) then W := W + Kernel[HH + K + J];
      for I := 0 to Width - 1 do Row^[I] := Row^[I] + W * Magnitude^[J * Width + I];
      Inc(J, 2);
    end;
  end;
end;

procedure BuildBank(M: TDarianModel);
var
  K, Hi, J: Integer;
  F, Bin, Sum, T: Single;
  A: PF;
  Ang: Double;
begin
  SetLength(M.Level, (HH + 1) * 80);
  SetLength(M.Phase, (HH + 1) * 80);
  SetLength(M.Kernel, 3 * HH + 1);
  Hi := 1;
  for K := 0 to HH do
  begin
    A := PF(@M.Level[80 * K]);
    F := 2 * K;
    while (Hi < 79) and (M.Peaks[Hi] < F) do Inc(Hi);
    Bin := Hi - 1 + ClampF((F - M.Peaks[Hi - 1]) / (M.Peaks[Hi] - M.Peaks[Hi - 1]), 0, 1);
    Sum := 0;
    for J := 0 to 79 do
    begin
      T := (J - Bin) / 1.15;
      A^[J] := Exp(-0.5 * T * T);
      Sum := Sum + A^[J];
    end;
    for J := 0 to 79 do A^[J] := A^[J] / Sum;
  end;
  for J := -HH to 2 * HH do
  begin
    if J > HH then Ang := (J - NFFT) * (Pi / NFFT) else Ang := J * (Pi / NFFT);
    if Odd(J) then M.Kernel[J + HH] := -Cos(Ang) / (HH * Sin(Ang)) else M.Kernel[J + HH] := 0;
  end;
  Fold(M.Kernel, PF(@M.Level[0]), PF(@M.Phase[0]), 80, 0);
end;

function FindBlocks(M: TDarianModel; const Prefix: string; const Dils: array of Integer;
  out B: TDarianBlocks; Shared: TStrings): Boolean;
var
  I, N, Src: Integer;
  Base, Proj: string;
begin
  N := 0;
  SetLength(B, 0);
  I := 0;
  while M.Index(Prefix + '.' + IntToStr(I) + '.norm') >= 0 do
  begin
    Base := Prefix + '.' + IntToStr(I);
    Proj := Base;
    if Shared <> nil then
    begin
      Src := Shared.IndexOfName(Base);
      if Src >= 0 then Proj := Shared.ValueFromIndex[Src];
    end;
    SetLength(B, N + 1);
    B[N].Norm := M.Index(Base + '.norm');
    if M.Index(Proj + '.qkv') >= 0 then
    begin
      B[N].Proj := M.Index(Proj + '.qkv');
      B[N].Dilation := 0;
    end
    else
    begin
      B[N].Proj := M.Index(Proj + '.up');
      if I < Length(Dils) then B[N].Dilation := Dils[I] else B[N].Dilation := 1;
    end;
    if B[N].Proj < 0 then Exit(False);
    Inc(N);
    Inc(I);
  end;
  Result := N > 0;
end;

function JsonNumbers(A: TJsonArray; var Dst: array of Double): Boolean;
var
  I: Integer;
  Fs: TFormatSettings;
begin
  Result := False;
  if (A = nil) or (A.Count <> Length(Dst)) then Exit;
  Fs := FormatSettings;
  Fs.DecimalSeparator := '.';
  for I := 0 to High(Dst) do
    if not TryStrToFloat(A.ItemRaw(I, ''), Dst[I], Fs) then Exit;
  Result := True;
end;

function DarianModelFromBytes(const Name: string; const Voice, Lexicon: TBytes;
  out M: TDarianModel; out Err: string): Boolean;
var
  HLen, Bits, EBits, LexN, Pos, DPos, I, J, Total, C, Layers, Before, After, VC, Src, K: Integer;
  Header: RawByteString;
  Arr, Prof: TJsonArray;
  Params, Profiles: TJsonObject;
  Method, Vocoder: string;
  Fold_, Takes, Breath: Boolean;
  Shared: TStringList;
  Ids, AttnIds: array of Integer;
  IsAttn: array of Boolean;
  Raw: TBytes;
  Cnt, Chars, Sounds, Ia, Ib, Ic, Id, A, Mw, Bp, Hp: Integer;
  Wd, Ph: RawByteString;
const
  BeforeDil: array[0..4] of Integer = (1, 2, 4, 8, 1);
  AfterDil: array[0..7] of Integer = (1, 2, 4, 2, 1, 4, 1, 1);
  TemporalDil: array[0..3] of Integer = (1, 2, 4, 1);
  BodyDil: array[0..2] of Integer = (1, 1, 2);
  NoDil: array[0..0] of Integer = (1);
begin
  Result := False;
  M := nil;
  Err := '';
  if (Length(Voice) < 40) or (Length(Lexicon) < 11) or
     not ((Lexicon[0] = Ord('L')) and (Lexicon[1] = Ord('E')) and (Lexicon[2] = Ord('X')) and (Lexicon[3] = Ord('1'))) then
  begin
    Err := 'Not a Darian voice and dictionary.';
    Exit;
  end;
  HLen := U32(Voice, 32);
  if 36 + HLen > Length(Voice) then begin Err := 'The voice file is cut short.'; Exit; end;
  SetLength(Header, HLen);
  if HLen > 0 then Move(Voice[36], Header[1], HLen);
  M := TDarianModel.Create;
  Shared := TStringList.Create;
  Arr := nil;
  try
    M.Name := Name;
    try
      Arr := TJsonArray.Parse(string(Header));
    except
      Arr := nil;
    end;
    if (Arr = nil) or (Arr.Count < 5) or (Arr.ItemInt(0, 0) <> 1) then
    begin
      Err := 'The voice file''s header is not one this PasClaw reads.';
      Exit;
    end;
    Bits := Arr.ItemInt(1, 0);
    Params := Arr.ItemObject(2);
    Vocoder := Arr.ItemStr(3, '');
    Profiles := Arr.ItemObject(4);
    try
      if (Params = nil) or (Profiles = nil) then begin Err := 'The voice file''s header is incomplete.'; Exit; end;
      Method := Params.GetStr('method', 'plain');
      C := Params.GetInt('c', 96);
      Layers := Params.GetInt('layers', 5);
      Before := Params.GetInt('before', 3);
      After := Params.GetInt('after', 5);
      Takes := Params.GetInt('takes', 0) <> 0;
      Breath := Params.GetInt('breath', 0) <> 0;
      if (Params.GetInt('bridge', 0) <> 0) or (Params.GetInt('detail', 0) <> 0) or
         ((Method <> 'plain') and (Method <> 'fold')) or (Bits < 3) or (Bits > 8) or
         (C < 16) or (C > 256) or (C mod 4 <> 0) or (Before > 5) or (After > 8) or (Layers > 24) then
      begin
        Err := 'This kind of Darian voice ("' + Method + '") is not one this PasClaw speaks with.';
        Exit;
      end;
      Fold_ := Method = 'fold';
      Prof := Profiles.ChildArray('neutral');
      try
        if not JsonNumbers(Prof, M.Neutral) then begin Err := 'The voice has no neutral profile.'; Exit; end;
      finally
        Prof.Free;
      end;
      Prof := Profiles.ChildArray('excited');
      try
        if (Prof = nil) or not JsonNumbers(Prof, M.Excited) then M.Excited := M.Neutral;
      finally
        Prof.Free;
      end;
    finally
      Params.Free;
      Profiles.Free;
    end;
    if (Vocoder = 'nano') then VC := 16
    else if Vocoder = 'mini' then VC := 24
    else if (Vocoder = 'base') then VC := 64
    else if (Vocoder = 'micro') then VC := 32
    else
    begin
      Err := 'This Darian waveform model ("' + Vocoder + '") is not one this PasClaw speaks with.';
      Exit;
    end;
    M.C := C;
    M.V := VC;
    M.D := C div 2;
    M.G := Lexicon[4];
    M.GDepth := Lexicon[5];
    EBits := Lexicon[6];
    LexN := Integer(U32(Lexicon, 7));
    if (M.G < 8) or (M.G > 256) or (EBits < 3) or (EBits > 8) or (11 + LexN > Length(Lexicon)) then
    begin
      Err := 'The dictionary''s letter model is not one this PasClaw reads.';
      Exit;
    end;
    { the letter-to-sound network (letters.py Letters) }
    M.AddT('g.emb', 30 * M.G, True);
    for I := 0 to M.GDepth - 1 do M.AddMixer('g.body.' + IntToStr(I), M.G, True);
    M.AddNorm('g.proj.0', M.G);
    M.AddLinear('g.proj.1', M.G, 2 * NLabels);
    K := Length(M.FLayout);  { where the voice's own tensors start }
    { the reader (reader.py Reader, with make_reader's extras) }
    M.AddT('r.phone', 76 * C, True);
    M.AddT('r.stress', 3 * C, True);
    M.AddLinear('r.info', 36, C);
    M.AddT('r.style', 11 * C, True);
    M.AddLinear('r.profile', 5, C);
    { encode: a Mixer per layer, an Attn after the 2nd and 4th }
    SetLength(IsAttn, 0);
    for I := 0 to Layers - 1 do
    begin
      SetLength(IsAttn, Length(IsAttn) + 1);
      IsAttn[High(IsAttn)] := False;
      if (I = 1) or (I = 3) then
      begin
        SetLength(IsAttn, Length(IsAttn) + 1);
        IsAttn[High(IsAttn)] := True;
      end;
    end;
    { fold: from the third Mixer on and the second Attn on, the projections are shared }
    SetLength(Ids, 0);
    SetLength(AttnIds, 0);
    for I := 0 to High(IsAttn) do
      if IsAttn[I] then
      begin
        SetLength(AttnIds, Length(AttnIds) + 1);
        AttnIds[High(AttnIds)] := I;
      end
      else
      begin
        SetLength(Ids, Length(Ids) + 1);
        Ids[High(Ids)] := I;
      end;
    for I := 0 to High(IsAttn) do
    begin
      Src := -1;
      if Fold_ then
      begin
        if IsAttn[I] then
        begin
          for J := 1 to High(AttnIds) do
            if AttnIds[J] = I then Src := AttnIds[(J - 1) mod 1];
        end
        else
          for J := 2 to High(Ids) do
            if Ids[J] = I then Src := Ids[(J - 2) mod 2];
      end;
      if Src >= 0 then Shared.Values['r.encode.' + IntToStr(I)] := 'r.encode.' + IntToStr(Src);
      if IsAttn[I] then M.AddAttn('r.encode.' + IntToStr(I), C, Src < 0)
      else M.AddMixer('r.encode.' + IntToStr(I), C, Src < 0);
    end;
    M.AddNorm('r.post', C);
    M.AddLinear('r.duration.0', C, C div 2);
    M.AddLinear('r.duration.2', C div 2, 2);
    M.AddLinear('r.time.0', 8, C);
    M.AddLinear('r.time.2', C, C);
    for I := 0 to Before - 1 do
    begin
      Src := -1;
      if Fold_ and (I >= 2) then Src := (I - 2) mod 2;
      if Src >= 0 then Shared.Values['r.before.' + IntToStr(I)] := 'r.before.' + IntToStr(Src);
      M.AddMixer('r.before.' + IntToStr(I), C, Src < 0);
    end;
    M.AddNorm('r.prosody.0', C);
    M.AddLinear('r.prosody.1', C, 5);
    M.AddLinear('r.pcond', 5, C);
    M.AddLinear('r.f0code.0', 26, C);
    M.AddLinear('r.f0code.2', C, C);
    for I := 0 to After - 1 do
    begin
      Src := -1;
      if Fold_ and (I >= 2) then Src := (I - 2) mod 2;
      if Src >= 0 then Shared.Values['r.after.' + IntToStr(I)] := 'r.after.' + IntToStr(Src);
      M.AddMixer('r.after.' + IntToStr(I), C, Src < 0);
    end;
    M.AddNorm('r.out.0', C);
    M.AddLinear('r.out.1', C, 80);
    if Takes then M.AddT('r.takes', 26 * 16, True);
    if Breath then M.AddT('r.breath', 7 * 70, True);
    { the waveform model (vocoder.py Filters: depth 2, sub 1) }
    M.AddLinear('v.pre', 85, VC);
    M.AddMixer('v.temporal.0', VC, True);
    M.AddMixer('v.temporal.1', VC, True);
    M.AddNorm('v.temporal.2', VC);
    M.AddLinear('v.expand', VC, 2 * VC);
    M.AddMixer('v.fine.0', VC, True);
    M.AddNorm('v.fine.1', VC);
    M.AddLinear('v.proj', VC, 2 * (HH + 1) + 128);
    Total := 0;
    for I := 0 to High(M.FLayout) do Inc(Total, Abs(M.FLayout[I].Size));
    M.ParamCount := Total;
    SetLength(M.W, Total);
    { the letter network from the .lex, then the voice from the .bin }
    Pos := 11;
    DPos := 0;
    for I := 0 to K - 1 do
      if not Unpack(Lexicon, Pos, PF(@M.W[0]), DPos, M.FLayout[I].Size, EBits) then
      begin
        Err := 'The dictionary''s letter model is cut short.';
        Exit;
      end;
    if Pos <> 11 + LexN then
    begin
      Err := 'The dictionary''s letter model is not the shape this PasClaw expects.';
      Exit;
    end;
    Pos := 36 + HLen;
    for I := K to High(M.FLayout) do
      if not Unpack(Voice, Pos, PF(@M.W[0]), DPos, M.FLayout[I].Size, Bits) then
      begin
        Err := 'The voice file is cut short (or not the shape its header says).';
        Exit;
      end;
    if Pos <> Length(Voice) then
    begin
      Err := 'The voice file is not the shape its header says.';
      Exit;
    end;
    for I := 0 to Total - 1 do
      if IsNan(M.W[I]) or IsInfinite(M.W[I]) then
      begin
        Err := 'The voice has a weight that is not a number.';
        Exit;
      end;
    { where everything is }
    M.GEmb := M.Index('g.emb');
    M.GProj := M.Index('g.proj.0');
    M.RPhone := M.Index('r.phone');
    M.RStress := M.Index('r.stress');
    M.RInfo := M.Index('r.info');
    M.RProfile := M.Index('r.profile');
    M.RStyle := M.Index('r.style');
    M.RPost := M.Index('r.post');
    M.RDuration := M.Index('r.duration.0');
    M.RTime := M.Index('r.time.0');
    M.RProsody := M.Index('r.prosody.0');
    M.RPcond := M.Index('r.pcond');
    M.RF0code := M.Index('r.f0code.0');
    M.ROut := M.Index('r.out.0');
    M.RTakes := M.Index('r.takes');
    M.RBreath := M.Index('r.breath');
    M.VPre := M.Index('v.pre');
    M.VProj := M.Index('v.proj');
    M.TemporalNorm := M.Index('v.temporal.2');
    M.FineNorm := M.Index('v.fine.1');
    if not (FindBlocks(M, 'g.body', BodyDil, M.GBody, nil) and
            FindBlocks(M, 'r.encode', NoDil, M.REncode, Shared) and
            FindBlocks(M, 'r.before', BeforeDil, M.RBefore, Shared) and
            FindBlocks(M, 'r.after', AfterDil, M.RAfter, Shared) and
            FindBlocks(M, 'v.temporal', TemporalDil, M.VTemporal, nil) and
            FindBlocks(M, 'v.fine', NoDil, M.VFine, nil)) then
    begin
      Err := 'The voice is missing a layer.';
      Exit;
    end;
    MelPeaks(M.Peaks);
    BuildBank(M);
    { the minimum phase folded into the waveform model's last projection }
    Fold(M.Kernel, PF(@M.W[M.VProj]), PF(@M.W[M.VProj + (HH + 1) * VC]), VC, 1.5);
    Fold(M.Kernel, PF(@M.W[M.VProj + 642 * VC]), PF(@M.W[M.VProj + 642 * VC + HH + 1]), 1, 1.5);
    { the dictionary }
    try
      SetLength(Raw, Length(Lexicon) - 11 - LexN);
      if Length(Raw) > 0 then Move(Lexicon[11 + LexN], Raw[0], Length(Raw));
      Raw := InflateBytes(Raw);
    except
      SetLength(Raw, 0);
    end;
    if Length(Raw) < 12 then begin Err := 'The dictionary could not be read.'; Exit; end;
    Cnt := U32(Raw, 0);
    Chars := U32(Raw, 4);
    Sounds := U32(Raw, 8);
    Ia := 12 + 2 * Cnt;           { the words' new letters }
    Ib := Ia + Chars;             { the phones' shared/new counts }
    Ic := Ib + 2 * Cnt;           { the phones' new bytes }
    Id := Ic + Sounds;
    if (Cnt <= 0) or (Id > Length(Raw)) then begin Err := 'The dictionary is not the shape it should be.'; Exit; end;
    SetLength(M.LexWords, Cnt);
    SetLength(M.LexPhones, Cnt);
    Wd := '';
    Ph := '';
    Bp := Ia;
    Hp := Ic;
    for I := 0 to Cnt - 1 do
    begin
      A := Raw[12 + 2 * I];
      Mw := Raw[13 + 2 * I];
      Wd := Copy(Wd, 1, A);
      SetLength(Wd, A + Mw);
      if Mw > 0 then Move(Raw[Bp], Wd[A + 1], Mw);
      Inc(Bp, Mw);
      A := Raw[Ib + 2 * I];
      Mw := Raw[Ib + 2 * I + 1];
      Ph := Copy(Ph, 1, A);
      SetLength(Ph, A + Mw);
      if Mw > 0 then Move(Raw[Hp], Ph[A + 1], Mw);
      Inc(Hp, Mw);
      M.LexWords[I] := Wd;
      M.LexPhones[I] := Ph;
    end;
    if (Bp <> Ib) or (Hp <> Id) then begin Err := 'The dictionary is not the shape it should be.'; Exit; end;
    SetLength(M.Notice, Length(Raw) - Id);
    if Length(M.Notice) > 0 then Move(Raw[Id], M.Notice[1], Length(M.Notice));
    Result := True;
  finally
    Arr.Free;
    Shared.Free;
    if not Result then FreeAndNil(M);
  end;
end;

{ ------------------------------------------------------------ the voices -- }

var
  VoiceLock: TCriticalSection;
  Loaded: array[0..2] of TDarianModel;

function DarianVoices: TStringArray;
begin
  SetLength(Result, 3);
  Result[0] := DarianVoiceClear;
  Result[1] := DarianVoiceNano;
  Result[2] := DarianVoicePico;
end;

function DarianPickVoice(const Setting: string): string;
var
  S: string;
begin
  S := LowerCase(Trim(Setting));
  if (S = DarianVoicePico) or (S = DarianVoiceNano) or (S = DarianVoiceClear) then Result := S
  else Result := DarianDefaultVoice;
end;

function ResourceBytes(const Name: string; out B: TBytes): Boolean;
var
  RS: TResourceStream;
begin
  Result := False;
  SetLength(B, 0);
  try
    RS := TResourceStream.Create(HInstance, PChar(Name), PChar(RT_RCDATA));
    try
      SetLength(B, RS.Size);
      if RS.Size > 0 then RS.ReadBuffer(B[0], RS.Size);
      Result := RS.Size > 0;
    finally
      RS.Free;
    end;
  except
    SetLength(B, 0);
  end;
end;

var
  BuiltIn: Integer = -1;   { -1 not looked yet; set once, the same by every thread }

function HasResource(const Name: string): Boolean;
var
  RS: TResourceStream;
begin
  try
    RS := TResourceStream.Create(HInstance, PChar(Name), PChar(RT_RCDATA));
    try
      Result := RS.Size > 0;
    finally
      RS.Free;
    end;
  except
    Result := False;
  end;
end;

function DarianBuiltIn: Boolean;
begin
  if BuiltIn < 0 then
    BuiltIn := Ord(HasResource('DARIAN_PICO') and HasResource('DARIAN_NANO') and
      HasResource('DARIAN_CLEAR') and HasResource('DARIAN_COMPACT_LEX') and
      HasResource('DARIAN_ENGLISH_LEX'));
  Result := BuiltIn = 1;
end;

function DarianVoice(const Name: string; out Err: string): TDarianModel;
var
  Slot: Integer;
  VName, LName: string;
  VB, LB: TBytes;
  M: TDarianModel;
begin
  Result := nil;
  Err := '';
  if Name = DarianVoicePico then Slot := 0
  else if Name = DarianVoiceNano then Slot := 1
  else if Name = DarianVoiceClear then Slot := 2
  else
  begin
    Err := 'There is no Darian voice called "' + Name + '" (there are: clear, nano, pico).';
    Exit;
  end;
  VoiceLock.Acquire;
  try
    if Loaded[Slot] = nil then
    begin
      VName := 'DARIAN_' + UpperCase(Name);
      if Slot = 0 then LName := 'DARIAN_COMPACT_LEX' else LName := 'DARIAN_ENGLISH_LEX';
      if not (ResourceBytes(VName, VB) and ResourceBytes(LName, LB)) then
      begin
        Err := 'This PasClaw was built without the Darian voices (darian.res).';
        Exit;
      end;
      if not DarianModelFromBytes(Name, VB, LB, M, Err) then Exit;
      Loaded[Slot] := M;
    end;
    Result := Loaded[Slot];
  finally
    VoiceLock.Release;
  end;
end;

function DarianLooksNonEnglish(const Utf8Text: RawByteString): Boolean;
var
  I, Len, CP, Latin, Other: Integer;
begin
  (* count letters, one per code point: Latin ones (accented too, as in
     cafe or Dvorak written properly) against those of another script.
     Emoji, symbols, punctuation (curly quotes, dashes, CJK's), digits,
     marks and joiners count as neither, so "OK" and two thumbs-up emoji
     is still English. *)
  Latin := 0;
  Other := 0;
  I := 1;
  while I <= Length(Utf8Text) do
  begin
    CP := Utf8CodePoint(Utf8Text, I, Len);
    if LatinLetter(CP) then Inc(Latin)
    else if OtherScriptLetter(CP) then Inc(Other);
    Inc(I, Len);
  end;
  Result := (Other > 0) and (Other >= Latin);
end;

function DarianSpeak(const Text, VoiceName: string; Speed: Double; Seed: Cardinal;
  out Wav: TBytes; out Err: string): Boolean;
var
  M: TDarianModel;
  U: RawByteString;
  S: TDarianSamples;
begin
  Result := False;
  SetLength(Wav, 0);
  {$IFDEF FPC}
  U := RawByteString(Text);
  {$ELSE}
  U := UTF8Encode(Text);
  {$ENDIF}
  if DarianLooksNonEnglish(U) then
  begin
    Err := 'The Darian voice speaks English only, and this text is not English: choose ' +
      'another voice engine for it.';
    Exit;
  end;
  M := DarianVoice(DarianPickVoice(VoiceName), Err);
  if M = nil then Exit;
  if not DarianRender(M, U, Speed, Seed, S, Err) then Exit;
  Wav := DarianWav(S, DarianSampleRate);
  Result := True;
end;

procedure InitTables;
var
  Step, K, J, A, R, I: Integer;
  T: Double;
begin
  Step := 1;
  while Step < NFFT do
  begin
    for K := 0 to Step - 1 do
    begin
      T := K * Pi / Step;
      SRoots[2 * (Step + K)] := Cos(T);
      SRoots[2 * (Step + K) + 1] := -Sin(T);
    end;
    Step := Step * 2;
  end;
  SRoots[0] := 0; SRoots[1] := 0;
  for J := 0 to NFFT - 1 do
  begin
    SWindow[J] := 0.5 - 0.5 * Cos(J * Pi / HH);
    R := 0;
    A := 1;
    while A < NFFT do
    begin
      R := (R shl 1) or Ord((J and A) <> 0);
      A := A shl 1;
    end;
    SReverse[J] := R;
  end;
  { letters.py CODES: blank, the phones, and the stressed phones }
  I := 0;
  Labels[I] := 0; Inc(I);
  for J := 17 to 75 do begin Labels[I] := J; Inc(I); end;
  for J := 123 to 155 do begin Labels[I] := J; Inc(I); end;
  for J := 203 to 235 do begin Labels[I] := J; Inc(I); end;
end;

procedure FreeVoices;
var
  I: Integer;
begin
  for I := 0 to High(Loaded) do FreeAndNil(Loaded[I]);
end;

initialization
  InitTables;
  InitRules;
  VoiceLock := TCriticalSection.Create;

finalization
  FreeVoices;
  VoiceLock.Free;

end.
