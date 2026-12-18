unit PasClaw.Sherpa;

(*
  Voices and speech recognition that run on this computer, through
  sherpa-onnx (https://github.com/k2-fsa/sherpa-onnx, Apache-2.0):

    reading aloud   Kokoro (28 English voices in one model), Piper voices
    listening       NVIDIA Parakeet TDT 0.6B v3, Moonshine tiny and base

  PasClaw does not link sherpa-onnx. It runs sherpa-onnx's own two
  command-line programs (sherpa-onnx-offline-tts, sherpa-onnx-offline) as
  helpers, one run per request. That keeps its ONNX Runtime apart from the
  one PasClaw loads for Whisper and memory (two versions of that library in
  one process do not mix), needs no binding to its C structs, which change
  between versions, and a helper that crashes takes nothing with it. The
  cost is that the model is loaded again for every request: about a second
  for Piper and Moonshine, a few for Kokoro and Parakeet.

  Nothing ships with PasClaw. A download fetches, once:
    - the two programs and their onnxruntime library, from the sherpa-onnx
      wheels on PyPI (zip files; the version and each file's SHA-256 are
      fixed below), into <home>/cache/sherpa-onnx/runtime-<version>/
    - the chosen model's files from Hugging Face into
      <home>/cache/sherpa-onnx/models/

  For tests: PASCLAW_SHERPA_DIR names a folder that already holds the two
  programs (no runtime download), and PASCLAW_SHERPA_MIRROR is an address
  every model URL is fetched from instead (https://host/path becomes
  <mirror>/host/path).
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Utils,     { TStringArray, for Delphi }
  PasClaw.JSON;

const
  SherpaVersion = '2.0.4';
  { the two kinds of thing there is to download }
  SherpaKindVoice  = 'voice';
  SherpaKindListen = 'listen';
  SherpaDefaultVoice = 'kokoro:af_heart';
  { longest stretch handed to a model that only takes short audio }
  SherpaChunkSec = 25;

type
  TSherpaItem = record
    Name:   string;    { what is downloaded: kokoro, piper-amy, parakeet-v3, ... }
    Kind:   string;    { SherpaKindVoice | SherpaKindListen }
    Family: string;    { kokoro | piper | parakeet | moonshine }
    Title:  string;
    Note:   string;
    MB:     Integer;
  end;
  TSherpaItems = array of TSherpaItem;
  TSherpaIntArray = array of Integer;

{ Whether sherpa-onnx publishes a build for this operating system and CPU. }
function SherpaPlatformOk: Boolean;

{ Everything there is to download, of one kind ('' for both). }
function SherpaCatalog(const Kind: string): TSherpaItems;
function SherpaFindItem(const Name: string; out Item: TSherpaItem): Boolean;

{ The programs are there to run. }
function SherpaRuntimePresent(const Home: string): Boolean;
{ Every file of the item is there. }
function SherpaItemPresent(const Home, Name: string): Boolean;

(* Voices are named family:voice -- kokoro:af_heart, piper:amy. Every voice
   of the catalog, downloaded or not; and the item a voice belongs to. *)
function SherpaVoices: TStringArray;
function SherpaVoiceItem(const Voice: string): string;
(* The voice to speak with: Wanted when its model is downloaded, else the
   first voice of a model that is ('' when none is). The same for the model
   to listen with. *)
function SherpaPickVoice(const Home, Wanted: string): string;
function SherpaPickModel(const Home, Wanted: string): string;

(* Speak Text with Voice into Wav (a whole WAV file). False with Err, in
   words for a person. *)
function SherpaSpeak(const Home, Voice, Text: string; Wav: TStream;
  out Err: string): Boolean;

(* The words in a WAV file (PCM, 16 bit). False with Err. *)
function SherpaTranscribe(const Home, Model, WavPath: string;
  out Text, Err: string): Boolean;

(* Start downloading an item (and the programs, when they are not there)
   in the background. False with Err when the name is unknown, there is no
   build for this platform, or a download is running. *)
function SherpaDownloadStart(const Home, Name: string; out Err: string): Boolean;

(* For a status answer: "items" (the catalog of Kind, each with "present"),
   "runtime" and "download" {active, item, step, error}. *)
procedure SherpaStatusInto(O: TJsonObject; const Home, Kind: string);

{ ---- public for tests ---- }

var
  { When set, used in place of the two environment variables above. }
  SherpaTestRuntimeDir: string = '';
  SherpaTestMirror: string = '';

{ The pronunciation lexicon a voice reads with. }
function SherpaVoiceLexicon(const ModelsDir, Voice: string): string;
{ The helper's arguments for speaking, without the text. }
procedure SherpaSpeakArgs(const ModelsDir, Voice, OutWav: string; Threads: Integer;
  Args: TStrings);
{ The helper's arguments for listening, without the audio files. }
procedure SherpaListenArgs(const ModelsDir, Model: string; Threads: Integer;
  Args: TStrings);
{ The text of every result the listening helper printed, in order, joined. }
function SherpaParseTranscript(const Output: string): string;
(* Where to cut 16-bit mono PCM into stretches of at most MaxSec, each cut
   at the quietest tenth of a second in the last third of its stretch.
   Returns the sample index each stretch starts at (the first is 0). *)
function SherpaChunkStarts(const Pcm: TBytes; Rate, MaxSec: Integer): TSherpaIntArray;
(* The programs (Programs True) or the onnxruntime library found anywhere
   under Dir, copied into Dest: what unpacking a wheel is followed by.
   Returns how many of them Dest holds afterwards. *)
function SherpaCollect(const Dir, Dest: string; Programs: Boolean): Integer;
{ A URL as fetched: itself, or under PASCLAW_SHERPA_MIRROR. }
function SherpaMirrored(const Url: string): string;

implementation

uses
  StrUtils, SyncObjs, Math,
  {$IFDEF FPC}{$IFDEF UNIX} BaseUnix, {$ENDIF}{$ELSE}
  System.IOUtils,
  {$IFDEF POSIX} Posix.SysStat, {$ENDIF}{$ENDIF}
  PasClaw.Logger,
  PasClaw.Platform,
  PasClaw.Net.Download,
  PasClaw.Sherpa.Text,
  PasClaw.Skills.Zip,
  PasClaw.Updater;

type
  TFileSpec = record
    Item:  string;   { the catalog item it belongs to }
    Url:   string;
    Local: string;   { under the models folder, '/' separated }
  end;
  TWheel = record
    Url, Sha: string;
  end;

const
  HF = 'https://huggingface.co/csukuangfj/';
  PyPI = 'https://files.pythonhosted.org/packages/';
  ExeTTS = 'sherpa-onnx-offline-tts';
  ExeASR = 'sherpa-onnx-offline';
  LexiconUS = 'shared/lexicon-en-us.txt';
  HelperTimeoutMs = 180000;

  Catalog: array[0..6] of TSherpaItem = (
    (Name: 'kokoro'; Kind: SherpaKindVoice; Family: 'kokoro';
     Title: 'Kokoro'; Note: '28 English voices, the most natural here; a few seconds per reply'; MB: 150),
    (Name: 'piper-amy'; Kind: SherpaKindVoice; Family: 'piper';
     Title: 'Piper: Amy'; Note: 'US English, fast'; MB: 70),
    (Name: 'piper-lessac'; Kind: SherpaKindVoice; Family: 'piper';
     Title: 'Piper: Lessac'; Note: 'US English, fast'; MB: 70),
    (Name: 'piper-ryan'; Kind: SherpaKindVoice; Family: 'piper';
     Title: 'Piper: Ryan'; Note: 'US English, fast'; MB: 70),
    (Name: 'parakeet-v3'; Kind: SherpaKindListen; Family: 'parakeet';
     Title: 'Parakeet TDT 0.6B v3'; Note: '25 European languages, very accurate, with punctuation'; MB: 660),
    (Name: 'moonshine-tiny'; Kind: SherpaKindListen; Family: 'moonshine';
     Title: 'Moonshine tiny'; Note: 'English, smallest and fastest'; MB: 120),
    (Name: 'moonshine-base'; Kind: SherpaKindListen; Family: 'moonshine';
     Title: 'Moonshine base'; Note: 'English, more accurate than tiny'; MB: 280));

  Files: array[0..27] of TFileSpec = (
    (Item: 'kokoro'; Url: HF + 'kokoro-int8-multi-lang-v1_0/resolve/main/model.int8.onnx'; Local: 'kokoro/model.int8.onnx'),
    (Item: 'kokoro'; Url: HF + 'kokoro-int8-multi-lang-v1_0/resolve/main/voices.bin'; Local: 'kokoro/voices.bin'),
    (Item: 'kokoro'; Url: HF + 'kokoro-int8-multi-lang-v1_0/resolve/main/tokens.txt'; Local: 'kokoro/tokens.txt'),
    (Item: 'kokoro'; Url: HF + 'kokoro-int8-multi-lang-v1_0/resolve/main/lexicon-us-en.txt'; Local: 'kokoro/lexicon-us-en.txt'),
    (Item: 'kokoro'; Url: HF + 'kokoro-int8-multi-lang-v1_0/resolve/main/lexicon-gb-en.txt'; Local: 'kokoro/lexicon-gb-en.txt'),
    (Item: 'piper-amy'; Url: HF + 'vits-piper-en_US-amy-low/resolve/main/en_US-amy-low.onnx'; Local: 'piper-amy/model.onnx'),
    (Item: 'piper-amy'; Url: HF + 'vits-piper-en_US-amy-low/resolve/main/tokens.txt'; Local: 'piper-amy/tokens.txt'),
    (Item: 'piper-amy'; Url: 'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/lexicon-en-us.txt'; Local: LexiconUS),
    (Item: 'piper-lessac'; Url: HF + 'vits-piper-en_US-lessac-medium/resolve/main/en_US-lessac-medium.onnx'; Local: 'piper-lessac/model.onnx'),
    (Item: 'piper-lessac'; Url: HF + 'vits-piper-en_US-lessac-medium/resolve/main/tokens.txt'; Local: 'piper-lessac/tokens.txt'),
    (Item: 'piper-lessac'; Url: 'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/lexicon-en-us.txt'; Local: LexiconUS),
    (Item: 'piper-ryan'; Url: HF + 'vits-piper-en_US-ryan-medium/resolve/main/en_US-ryan-medium.onnx'; Local: 'piper-ryan/model.onnx'),
    (Item: 'piper-ryan'; Url: HF + 'vits-piper-en_US-ryan-medium/resolve/main/tokens.txt'; Local: 'piper-ryan/tokens.txt'),
    (Item: 'piper-ryan'; Url: 'https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/lexicon-en-us.txt'; Local: LexiconUS),
    (Item: 'parakeet-v3'; Url: HF + 'sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/main/encoder.int8.onnx'; Local: 'parakeet-v3/encoder.int8.onnx'),
    (Item: 'parakeet-v3'; Url: HF + 'sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/main/decoder.int8.onnx'; Local: 'parakeet-v3/decoder.int8.onnx'),
    (Item: 'parakeet-v3'; Url: HF + 'sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/main/joiner.int8.onnx'; Local: 'parakeet-v3/joiner.int8.onnx'),
    (Item: 'parakeet-v3'; Url: HF + 'sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8/resolve/main/tokens.txt'; Local: 'parakeet-v3/tokens.txt'),
    (Item: 'moonshine-tiny'; Url: HF + 'sherpa-onnx-moonshine-tiny-en-int8/resolve/main/preprocess.onnx'; Local: 'moonshine-tiny/preprocess.onnx'),
    (Item: 'moonshine-tiny'; Url: HF + 'sherpa-onnx-moonshine-tiny-en-int8/resolve/main/encode.int8.onnx'; Local: 'moonshine-tiny/encode.int8.onnx'),
    (Item: 'moonshine-tiny'; Url: HF + 'sherpa-onnx-moonshine-tiny-en-int8/resolve/main/uncached_decode.int8.onnx'; Local: 'moonshine-tiny/uncached_decode.int8.onnx'),
    (Item: 'moonshine-tiny'; Url: HF + 'sherpa-onnx-moonshine-tiny-en-int8/resolve/main/cached_decode.int8.onnx'; Local: 'moonshine-tiny/cached_decode.int8.onnx'),
    (Item: 'moonshine-tiny'; Url: HF + 'sherpa-onnx-moonshine-tiny-en-int8/resolve/main/tokens.txt'; Local: 'moonshine-tiny/tokens.txt'),
    (Item: 'moonshine-base'; Url: HF + 'sherpa-onnx-moonshine-base-en-int8/resolve/main/preprocess.onnx'; Local: 'moonshine-base/preprocess.onnx'),
    (Item: 'moonshine-base'; Url: HF + 'sherpa-onnx-moonshine-base-en-int8/resolve/main/encode.int8.onnx'; Local: 'moonshine-base/encode.int8.onnx'),
    (Item: 'moonshine-base'; Url: HF + 'sherpa-onnx-moonshine-base-en-int8/resolve/main/uncached_decode.int8.onnx'; Local: 'moonshine-base/uncached_decode.int8.onnx'),
    (Item: 'moonshine-base'; Url: HF + 'sherpa-onnx-moonshine-base-en-int8/resolve/main/cached_decode.int8.onnx'; Local: 'moonshine-base/cached_decode.int8.onnx'),
    (Item: 'moonshine-base'; Url: HF + 'sherpa-onnx-moonshine-base-en-int8/resolve/main/tokens.txt'; Local: 'moonshine-base/tokens.txt'));

  (* Kokoro v1.0's English voices, in the order of the model's speaker ids
     (a = American, b = British; f = female, m = male). *)
  KokoroVoices: array[0..27] of string = (
    'af_alloy', 'af_aoede', 'af_bella', 'af_heart', 'af_jessica', 'af_kore',
    'af_nicole', 'af_nova', 'af_river', 'af_sarah', 'af_sky', 'am_adam',
    'am_echo', 'am_eric', 'am_fenrir', 'am_liam', 'am_michael', 'am_onyx',
    'am_puck', 'am_santa', 'bf_alice', 'bf_emma', 'bf_isabella', 'bf_lily',
    'bm_daniel', 'bm_fable', 'bm_george', 'bm_lewis');

  (* The sherpa-onnx wheels on PyPI for this platform: the one with the
     programs and the one with the onnxruntime library they load. *)
{$IF DEFINED(MSWINDOWS) AND (DEFINED(CPUX86_64) OR DEFINED(CPUX64))}
  HavePlatform = True;
  WheelBin: TWheel = (Url: PyPI + '5e/bf/f3b28c07d853841d163e5e9a4b4b8fbdf12fae46ac27709b1830ad52ab0b/sherpa_onnx_bin-2.0.4-py3-none-win_amd64.whl';
    Sha: '9e5f3b53046bcc065a6ea8bd8624b754515b2b7a43c94c66616df0c15488ba3d');
  WheelCore: TWheel = (Url: PyPI + '17/1c/c257f40d17c228c627961f7d65fbb2aa4397c7393cb6779b99eeb32f9947/sherpa_onnx_core-2.0.4-py3-none-win_amd64.whl';
    Sha: 'c4ae7a06bedc35b52f1278c2dbddd5d33758ae0573a11357bcf87577c8502574');
{$ELSEIF DEFINED(LINUX) AND (DEFINED(CPUX86_64) OR DEFINED(CPUX64))}
  HavePlatform = True;
  WheelBin: TWheel = (Url: PyPI + '5f/40/d38c70d2564bc5b272c615e4d5bb1de6b14870ec7833ea5b4cfcf3f0ae69/sherpa_onnx_bin-2.0.4-py3-none-manylinux2014_x86_64.whl';
    Sha: '6d833cf1226f5686b4a885eb22c774b9ed2c5b708b37cc02fb0e8f6e4219de0e');
  WheelCore: TWheel = (Url: PyPI + 'eb/49/72fc824414b42d3f0729f9b6ed7f43c1c506b085b0f927f6217ebcbe6c02/sherpa_onnx_core-2.0.4-py3-none-manylinux2014_x86_64.whl';
    Sha: '085a997fd0d12f1b0dcc98c72dfeed8127be31d88399fb28122c524cb4585698');
{$ELSEIF DEFINED(LINUX) AND (DEFINED(CPUAARCH64) OR DEFINED(CPUARM64))}
  HavePlatform = True;
  WheelBin: TWheel = (Url: PyPI + 'eb/2a/2c7bef00b1407553d2213ea07e4df44866533a6bebf686bd599f585311d6/sherpa_onnx_bin-2.0.4-py3-none-manylinux2014_aarch64.whl';
    Sha: 'dfdfc0796c477b4354e8fef0a859b68394b2e95e7491d2174eb73078be5d843e');
  WheelCore: TWheel = (Url: PyPI + '5a/70/2f2e7e829a55e445dd63ab1833e4fdb7853f22eb35d165dff7175356ffec/sherpa_onnx_core-2.0.4-py3-none-manylinux2014_aarch64.whl';
    Sha: 'a3660eb06de68740740877fc9362ef871f2ea37f9bc4b9daf1b6309f5ede54a0');
{$ELSEIF (DEFINED(DARWIN) OR DEFINED(MACOS)) AND (DEFINED(CPUAARCH64) OR DEFINED(CPUARM64))}
  HavePlatform = True;
  WheelBin: TWheel = (Url: PyPI + '4e/d9/83250c1db04525a92cc3cc2fe09de92a2f28b8e3a1d81442b3bd4e00e1da/sherpa_onnx_bin-2.0.4-py3-none-macosx_11_0_arm64.whl';
    Sha: '27c2da777f08037356a086182057995a109bdf064dcede5f502fd42cde2720f9');
  WheelCore: TWheel = (Url: PyPI + '23/9b/28d6b76762ced68a3f90328b14117edece2e833f276526b4ef24a1d1197e/sherpa_onnx_core-2.0.4-py3-none-macosx_11_0_arm64.whl';
    Sha: 'e5ee190b0ec1ffb00b8bacb1b4b3aed1ad6ae4d4d16b9a4f245244cfe9c18e4a');
{$ELSEIF (DEFINED(DARWIN) OR DEFINED(MACOS)) AND (DEFINED(CPUX86_64) OR DEFINED(CPUX64))}
  HavePlatform = True;
  WheelBin: TWheel = (Url: PyPI + '17/2b/10025e23167b65bfca0ea074c349ae4f418d5271b133e889007f0916d5c0/sherpa_onnx_bin-2.0.4-py3-none-macosx_10_15_x86_64.whl';
    Sha: 'bc3fc1781fd26a70b3528aee9211865d8e3b1e7e81ea182766619a895874df60');
  WheelCore: TWheel = (Url: PyPI + '45/a3/2f56430a1ee89285ff7777d340a1ea243cec3344e72d2c57b8987477fdb2/sherpa_onnx_core-2.0.4-py3-none-macosx_10_15_x86_64.whl';
    Sha: 'aa987e6d3bc75b09608cb15b77d6310f5ca68e20c0ed0fd47cf973b1b3f852ca');
{$ELSE}
  HavePlatform = False;
  WheelBin: TWheel = (Url: ''; Sha: '');
  WheelCore: TWheel = (Url: ''; Sha: '');
{$IFEND}

var
  Lock: TCriticalSection;
  DlActive: Boolean = False;
  DlItem, DlStep, DlError: string;

{ ------------------------------------------------------------------ paths -- }

function ExeName(const Base: string): string;
begin
  Result := Base {$IFDEF MSWINDOWS} + '.exe' {$ENDIF};
end;

function BaseDir(const Home: string): string;
begin
  Result := JoinPath(JoinPath(Home, 'cache'), 'sherpa-onnx');
end;

function ModelsDir(const Home: string): string;
begin
  Result := JoinPath(BaseDir(Home), 'models');
end;

function TestRuntimeDir: string;
begin
  Result := SherpaTestRuntimeDir;
  if Result = '' then
    Result := Trim(SysUtils.GetEnvironmentVariable('PASCLAW_SHERPA_DIR'));
end;

function RuntimeDir(const Home: string): string;
begin
  Result := TestRuntimeDir;
  if Result = '' then Result := JoinPath(BaseDir(Home), 'runtime-' + SherpaVersion);
end;

function LocalPath(const Root, Rel: string): string;
begin
  Result := JoinPath(Root, StringReplace(Rel, '/', PathDelim, [rfReplaceAll]));
end;

function SherpaPlatformOk: Boolean;
begin
  Result := HavePlatform or (TestRuntimeDir <> '');
end;

function SherpaRuntimePresent(const Home: string): Boolean;
var
  D: string;
begin
  D := RuntimeDir(Home);
  Result := FileExists(JoinPath(D, ExeName(ExeTTS))) and
            FileExists(JoinPath(D, ExeName(ExeASR))) and
            ((TestRuntimeDir <> '') or FileExists(JoinPath(D, 'ok')));
end;

{ ---------------------------------------------------------------- catalog -- }

function SherpaCatalog(const Kind: string): TSherpaItems;
var
  I, N: Integer;
begin
  SetLength(Result, Length(Catalog));
  N := 0;
  for I := 0 to High(Catalog) do
    if (Kind = '') or (Catalog[I].Kind = Kind) then
    begin
      Result[N] := Catalog[I];
      Inc(N);
    end;
  SetLength(Result, N);
end;

function SherpaFindItem(const Name: string; out Item: TSherpaItem): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(Catalog) do
    if SameText(Catalog[I].Name, Trim(Name)) then
    begin
      Item := Catalog[I];
      Exit(True);
    end;
  Item := Default(TSherpaItem);
  Result := False;
end;

function SherpaItemPresent(const Home, Name: string): Boolean;
var
  I: Integer;
  Any: Boolean;
begin
  Any := False;
  for I := 0 to High(Files) do
    if SameText(Files[I].Item, Trim(Name)) then
    begin
      Any := True;
      if not FileExists(LocalPath(ModelsDir(Home), Files[I].Local)) then Exit(False);
    end;
  Result := Any;
end;

function SherpaVoices: TStringArray;
var
  I, N: Integer;
begin
  SetLength(Result, Length(KokoroVoices) + Length(Catalog));
  N := 0;
  for I := 0 to High(KokoroVoices) do
  begin
    Result[N] := 'kokoro:' + KokoroVoices[I];
    Inc(N);
  end;
  for I := 0 to High(Catalog) do
    if Catalog[I].Family = 'piper' then
    begin
      Result[N] := 'piper:' + Copy(Catalog[I].Name, Length('piper-') + 1, MaxInt);
      Inc(N);
    end;
  SetLength(Result, N);
end;

function SherpaVoiceItem(const Voice: string): string;
var
  V, Fam, Nm: string;
  P, I: Integer;
  It: TSherpaItem;
begin
  Result := '';
  V := LowerCase(Trim(Voice));
  P := Pos(':', V);
  if P = 0 then Exit;
  Fam := Copy(V, 1, P - 1);
  Nm := Copy(V, P + 1, MaxInt);
  if Fam = 'kokoro' then
  begin
    for I := 0 to High(KokoroVoices) do
      if KokoroVoices[I] = Nm then Exit('kokoro');
  end
  else if (Fam = 'piper') and SherpaFindItem('piper-' + Nm, It) and (It.Family = 'piper') then
    Result := It.Name;
end;

function SherpaPickVoice(const Home, Wanted: string): string;
var
  V: TStringArray;
  I: Integer;
  It: string;
begin
  It := SherpaVoiceItem(Wanted);
  if (It <> '') and SherpaItemPresent(Home, It) then Exit(LowerCase(Trim(Wanted)));
  Result := '';
  { the default voice first, when its model is the one that is there }
  if SherpaItemPresent(Home, SherpaVoiceItem(SherpaDefaultVoice)) then Exit(SherpaDefaultVoice);
  V := SherpaVoices;
  for I := 0 to High(V) do
    if SherpaItemPresent(Home, SherpaVoiceItem(V[I])) then Exit(V[I]);
end;

function SherpaPickModel(const Home, Wanted: string): string;
var
  I: Integer;
  It: TSherpaItem;
begin
  if SherpaFindItem(Wanted, It) and (It.Kind = SherpaKindListen) and
     SherpaItemPresent(Home, It.Name) then Exit(It.Name);
  Result := '';
  for I := 0 to High(Catalog) do
    if (Catalog[I].Kind = SherpaKindListen) and SherpaItemPresent(Home, Catalog[I].Name) then
      Exit(Catalog[I].Name);
end;

{ ------------------------------------------------------------------ helper -- }

function Threads: Integer;
begin
  Result := TThread.ProcessorCount;
  if Result > 4 then Result := 4;
  if Result < 1 then Result := 1;
end;

function TempBase(const Tag: string): string;
begin
  Result := IncludeTrailingPathDelimiter(
      {$IFDEF FPC}GetTempDir{$ELSE}TPath.GetTempPath{$ENDIF}) +
    'pasclaw-' + Tag + '-' + FormatDateTime('hhnnsszzz', Now) + '-' + IntToStr(Random(1000000));
end;

function SherpaVoiceLexicon(const ModelsDir, Voice: string): string;
var
  V, Nm: string;
begin
  V := LowerCase(Trim(Voice));
  Nm := Copy(V, Pos(':', V) + 1, MaxInt);
  if SherpaVoiceItem(V) <> 'kokoro' then
    Result := LocalPath(ModelsDir, LexiconUS)
  { British voices read with the British lexicon }
  else if (Nm <> '') and (Nm[1] = 'b') then
    Result := JoinPath(JoinPath(ModelsDir, 'kokoro'), 'lexicon-gb-en.txt')
  else
    Result := JoinPath(JoinPath(ModelsDir, 'kokoro'), 'lexicon-us-en.txt');
end;

procedure SherpaSpeakArgs(const ModelsDir, Voice, OutWav: string; Threads: Integer;
  Args: TStrings);
var
  V, Nm, Item, Dir: string;
  P, I, Sid: Integer;
begin
  V := LowerCase(Trim(Voice));
  P := Pos(':', V);
  Nm := Copy(V, P + 1, MaxInt);
  Item := SherpaVoiceItem(V);
  Dir := JoinPath(ModelsDir, Item);
  Args.Add('--print-args=false');
  Args.Add('--num-threads=' + IntToStr(Threads));
  if Item = 'kokoro' then
  begin
    Sid := 0;
    for I := 0 to High(KokoroVoices) do
      if KokoroVoices[I] = Nm then Sid := I;
    Args.Add('--kokoro-model=' + JoinPath(Dir, 'model.int8.onnx'));
    Args.Add('--kokoro-voices=' + JoinPath(Dir, 'voices.bin'));
    Args.Add('--kokoro-tokens=' + JoinPath(Dir, 'tokens.txt'));
    Args.Add('--kokoro-lexicon=' + SherpaVoiceLexicon(ModelsDir, V));
    Args.Add('--sid=' + IntToStr(Sid));
  end
  else
  begin
    Args.Add('--vits-model=' + JoinPath(Dir, 'model.onnx'));
    Args.Add('--vits-tokens=' + JoinPath(Dir, 'tokens.txt'));
    Args.Add('--vits-lexicon=' + SherpaVoiceLexicon(ModelsDir, V));
  end;
  Args.Add('--output-filename=' + OutWav);
end;

procedure SherpaListenArgs(const ModelsDir, Model: string; Threads: Integer;
  Args: TStrings);
var
  It: TSherpaItem;
  Dir: string;
begin
  SherpaFindItem(Model, It);
  Dir := JoinPath(ModelsDir, It.Name);
  Args.Add('--print-args=false');
  Args.Add('--num-threads=' + IntToStr(Threads));
  if It.Family = 'moonshine' then
  begin
    Args.Add('--moonshine-preprocessor=' + JoinPath(Dir, 'preprocess.onnx'));
    Args.Add('--moonshine-encoder=' + JoinPath(Dir, 'encode.int8.onnx'));
    Args.Add('--moonshine-uncached-decoder=' + JoinPath(Dir, 'uncached_decode.int8.onnx'));
    Args.Add('--moonshine-cached-decoder=' + JoinPath(Dir, 'cached_decode.int8.onnx'));
  end
  else
  begin
    Args.Add('--encoder=' + JoinPath(Dir, 'encoder.int8.onnx'));
    Args.Add('--decoder=' + JoinPath(Dir, 'decoder.int8.onnx'));
    Args.Add('--joiner=' + JoinPath(Dir, 'joiner.int8.onnx'));
    Args.Add('--model-type=nemo_transducer');
  end;
  Args.Add('--tokens=' + JoinPath(Dir, 'tokens.txt'));
end;

function SherpaParseTranscript(const Output: string): string;
var
  L: TStringList;
  I: Integer;
  Ln, T: string;
  O: TJsonObject;
begin
  Result := '';
  L := TStringList.Create;
  try
    L.Text := Output;
    for I := 0 to L.Count - 1 do
    begin
      Ln := Trim(L[I]);
      if (Ln = '') or (Ln[1] <> '{') or (Pos('"text"', Ln) = 0) then Continue;
      try O := TJsonObject.Parse(Ln); except O := nil; end;
      if O = nil then Continue;
      try
        T := Trim(O.GetStr('text', ''));
      finally
        O.Free;
      end;
      if T = '' then Continue;
      if Result <> '' then Result := Result + ' ';
      Result := Result + T;
    end;
  finally
    L.Free;
  end;
end;

(* The last lines of what a helper printed, as the reason it failed. *)
function HelperSaid(const Output: string): string;
var
  L: TStringList;
  I: Integer;
begin
  Result := '';
  L := TStringList.Create;
  try
    L.Text := Output;
    for I := L.Count - 1 downto 0 do
      if Trim(L[I]) <> '' then
      begin
        Result := Trim(L[I]);
        Break;
      end;
  finally
    L.Free;
  end;
  if Length(Result) > 300 then Result := Copy(Result, 1, 300) + '...';
end;

function SherpaSpeak(const Home, Voice, Text: string; Wav: TStream;
  out Err: string): Boolean;
var
  Args: TStringList;
  OutWav, Output, Say, Item: string;
  Code: Integer;
  F: TFileStream;
  Lex: TStringList;
begin
  Result := False;
  Err := '';
  Item := SherpaVoiceItem(Voice);
  if (Item = '') or not SherpaItemPresent(Home, Item) then
  begin
    Err := 'The voice "' + Voice + '" is not downloaded.';
    Exit;
  end;
  if not SherpaRuntimePresent(Home) then
  begin
    Err := 'The sherpa-onnx programs are not downloaded yet.';
    Exit;
  end;
  (* numbers written out, and words the voice's lexicon lacks broken up
     or spelled: the voice says nothing at all for what it cannot look up *)
  Lex := SherpaLexiconWords(SherpaVoiceLexicon(ModelsDir(Home), Voice));
  { not a real lexicon: do not spell every word out because of it }
  if (Lex <> nil) and (Lex.Count < 1000) then Lex := nil;
  Say := SherpaSayable(Text, Lex);
  { the helper takes an argument that starts with - as an option }
  if (Say <> '') and (Say[1] = '-') then Say := ' ' + Say;
  OutWav := TempBase('tts') + '.wav';
  Args := TStringList.Create;
  try
    SherpaSpeakArgs(ModelsDir(Home), Voice, OutWav, Threads, Args);
    Args.Add(Say);
    Code := RunArgvCapture(JoinPath(RuntimeDir(Home), ExeName(ExeTTS)), Args,
      RuntimeDir(Home), Output, HelperTimeoutMs);
    if (Code <> 0) or not FileExists(OutWav) then
    begin
      if Code = -1 then
        Err := 'The voice program could not be started.'
      else
        Err := 'The voice program failed: ' + HelperSaid(Output);
      Exit;
    end;
    F := TFileStream.Create(OutWav, fmOpenRead or fmShareDenyWrite);
    try
      if F.Size < 45 then
      begin
        Err := 'The voice program wrote no audio.';
        Exit;
      end;
      Wav.CopyFrom(F, 0);
    finally
      F.Free;
    end;
    Result := True;
  finally
    Args.Free;
    if FileExists(OutWav) then SysUtils.DeleteFile(OutWav);
  end;
end;

function SherpaChunkStarts(const Pcm: TBytes; Rate, MaxSec: Integer): TSherpaIntArray;
var
  Total, MaxLen, Frame, Start, From_, Until_, Best, N, I, J: Integer;
  E, BestE: Double;
  S: SmallInt;
begin
  SetLength(Result, 1);
  Result[0] := 0;
  Total := Length(Pcm) div 2;
  MaxLen := Rate * MaxSec;
  Frame := Rate div 10;
  if (Rate <= 0) or (MaxLen <= 0) or (Frame <= 0) then Exit;
  Start := 0;
  N := 1;
  while Total - Start > MaxLen do
  begin
    { the quietest tenth of a second in the last third of this stretch }
    From_ := Start + (MaxLen div 3) * 2;
    Until_ := Start + MaxLen - Frame;
    Best := Until_;
    BestE := -1;
    I := From_;
    while I <= Until_ do
    begin
      E := 0;
      for J := I to I + Frame - 1 do
      begin
        S := SmallInt(Pcm[J * 2] or (Pcm[J * 2 + 1] shl 8));
        E := E + Abs(S);
      end;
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

(* The PCM of a 16-bit WAV, with its rate and channel count. *)
function ReadPcm16(const Path: string; out Pcm: TBytes; out Rate, Chans: Integer): Boolean;
var
  B: TBytes;
  F: TFileStream;
  P, Sz, Bits: Integer;
  Id: string;
begin
  Result := False;
  Rate := 0; Chans := 0; Bits := 0;
  SetLength(Pcm, 0);
  F := TFileStream.Create(Path, fmOpenRead or fmShareDenyWrite);
  try
    SetLength(B, F.Size);
    if Length(B) > 0 then F.ReadBuffer(B[0], Length(B));
  finally
    F.Free;
  end;
  if (Length(B) < 44) or (B[0] <> Ord('R')) or (B[8] <> Ord('W')) then Exit;
  P := 12;
  while P + 8 <= Length(B) do
  begin
    Id := Char(B[P]) + Char(B[P + 1]) + Char(B[P + 2]) + Char(B[P + 3]);
    Sz := B[P + 4] or (B[P + 5] shl 8) or (B[P + 6] shl 16) or (B[P + 7] shl 24);
    Inc(P, 8);
    if (Sz < 0) or (P + Sz > Length(B)) then Sz := Length(B) - P;
    if (Id = 'fmt ') and (Sz >= 16) then
    begin
      Chans := B[P + 2] or (B[P + 3] shl 8);
      Rate := B[P + 4] or (B[P + 5] shl 8) or (B[P + 6] shl 16) or (B[P + 7] shl 24);
      Bits := B[P + 14] or (B[P + 15] shl 8);
    end
    else if Id = 'data' then
    begin
      Pcm := Copy(B, P, Sz);
      Break;
    end;
    Inc(P, Sz + (Sz and 1));
  end;
  Result := (Bits = 16) and (Rate > 0) and (Chans >= 1) and (Length(Pcm) > 0);
end;

procedure WritePcm16(const Path: string; const Pcm: TBytes; From_, Count, Rate: Integer);
var
  F: TFileStream;
  H: array[0..43] of Byte;
  Bytes: Integer;
  procedure Put32(At: Integer; V: Cardinal);
  begin
    H[At] := V and $FF; H[At + 1] := (V shr 8) and $FF;
    H[At + 2] := (V shr 16) and $FF; H[At + 3] := (V shr 24) and $FF;
  end;
begin
  Bytes := Count * 2;
  FillChar(H, SizeOf(H), 0);
  H[0] := Ord('R'); H[1] := Ord('I'); H[2] := Ord('F'); H[3] := Ord('F');
  Put32(4, 36 + Bytes);
  H[8] := Ord('W'); H[9] := Ord('A'); H[10] := Ord('V'); H[11] := Ord('E');
  H[12] := Ord('f'); H[13] := Ord('m'); H[14] := Ord('t'); H[15] := Ord(' ');
  Put32(16, 16);
  H[20] := 1; H[22] := 1;
  Put32(24, Rate);
  Put32(28, Rate * 2);
  H[32] := 2; H[34] := 16;
  H[36] := Ord('d'); H[37] := Ord('a'); H[38] := Ord('t'); H[39] := Ord('a');
  Put32(40, Bytes);
  F := TFileStream.Create(Path, fmCreate);
  try
    F.WriteBuffer(H, SizeOf(H));
    if Bytes > 0 then F.WriteBuffer(Pcm[From_ * 2], Bytes);
  finally
    F.Free;
  end;
end;

function SherpaTranscribe(const Home, Model, WavPath: string;
  out Text, Err: string): Boolean;
var
  It: TSherpaItem;
  Args, Parts: TStringList;
  Output, Base: string;
  Code, I, Rate, Chans, Stop: Integer;
  Pcm: TBytes;
  Starts: TSherpaIntArray;
begin
  Result := False;
  Text := '';
  Err := '';
  if not SherpaFindItem(Model, It) or (It.Kind <> SherpaKindListen) or
     not SherpaItemPresent(Home, It.Name) then
  begin
    Err := 'The speech model "' + Model + '" is not downloaded.';
    Exit;
  end;
  if not SherpaRuntimePresent(Home) then
  begin
    Err := 'The sherpa-onnx programs are not downloaded yet.';
    Exit;
  end;
  Args := TStringList.Create;
  Parts := TStringList.Create;
  try
    SherpaListenArgs(ModelsDir(Home), It.Name, Threads, Args);
    (* Moonshine was trained on short stretches and repeats itself on long
       ones: a long mono recording goes to it in stretches cut at pauses,
       all in one run so the model loads once. *)
    SetLength(Starts, 0);
    if (It.Family = 'moonshine') and ReadPcm16(WavPath, Pcm, Rate, Chans) and (Chans = 1) then
      Starts := SherpaChunkStarts(Pcm, Rate, SherpaChunkSec);
    if Length(Starts) > 1 then
    begin
      Base := TempBase('stt-part');
      for I := 0 to High(Starts) do
      begin
        if I < High(Starts) then Stop := Starts[I + 1] else Stop := Length(Pcm) div 2;
        Parts.Add(Base + '-' + IntToStr(I) + '.wav');
        WritePcm16(Parts[I], Pcm, Starts[I], Stop - Starts[I], Rate);
        Args.Add(Parts[I]);
      end;
    end
    else
      Args.Add(WavPath);
    Code := RunArgvCapture(JoinPath(RuntimeDir(Home), ExeName(ExeASR)), Args,
      RuntimeDir(Home), Output, HelperTimeoutMs * 2);
    if Code <> 0 then
    begin
      if Code = -1 then
        Err := 'The speech recognition program could not be started.'
      else
        Err := 'The speech recognition program failed: ' + HelperSaid(Output);
      Exit;
    end;
    Text := SherpaParseTranscript(Output);
    Result := True;
  finally
    for I := 0 to Parts.Count - 1 do
      if FileExists(Parts[I]) then SysUtils.DeleteFile(Parts[I]);
    Parts.Free;
    Args.Free;
  end;
end;

{ ---------------------------------------------------------------- download -- }

function SherpaMirrored(const Url: string): string;
var
  M: string;
begin
  M := SherpaTestMirror;
  if M = '' then M := Trim(SysUtils.GetEnvironmentVariable('PASCLAW_SHERPA_MIRROR'));
  if (M = '') or not AnsiStartsText('https://', Url) then Exit(Url);
  while (M <> '') and (M[Length(M)] = '/') do SetLength(M, Length(M) - 1);
  Result := M + '/' + Copy(Url, Length('https://') + 1, MaxInt);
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

procedure MakeExecutable(const Path: string);
begin
  {$IFDEF FPC}{$IFDEF UNIX}
  FpChmod(Path, &755);
  {$ENDIF}{$ELSE}{$IFDEF POSIX}
  chmod(PAnsiChar(UTF8String(Path)), $1ED);
  {$ENDIF}{$ENDIF}
end;

(* Every file under Dir (at any depth) whose name Wanted accepts, copied
   into Dest. Returns how many are in Dest for it: the ones copied now and
   the ones an earlier attempt already put there, so a download that
   stopped halfway is picked up, not refused. A file goes in under a
   .part name and is renamed, so one that is there is whole. *)
type
  TWantFile = function(const Name: string): Boolean;

function CopyWanted(const Dir, Dest: string; Wanted: TWantFile): Integer;
var
  SR: TSearchRec;
  Src, Dst: TFileStream;
  Target, Part: string;
begin
  Result := 0;
  if FindFirst(JoinPath(Dir, '*'), faAnyFile, SR) <> 0 then Exit;
  try
    repeat
      if (SR.Name = '.') or (SR.Name = '..') then Continue;
      if (SR.Attr and faDirectory) <> 0 then
        Inc(Result, CopyWanted(JoinPath(Dir, SR.Name), Dest, Wanted))
      else if Wanted(SR.Name) then
      begin
        Target := JoinPath(Dest, SR.Name);
        if not FileExists(Target) then
        begin
          Part := Target + '.part';
          Src := TFileStream.Create(JoinPath(Dir, SR.Name), fmOpenRead or fmShareDenyWrite);
          try
            Dst := TFileStream.Create(Part, fmCreate);
            try
              Dst.CopyFrom(Src, 0);
            finally
              Dst.Free;
            end;
          finally
            Src.Free;
          end;
          if not RenameFile(Part, Target) then
            raise Exception.Create('could not put ' + SR.Name + ' in place');
          MakeExecutable(Target);
        end;
        Inc(Result);
      end;
    until FindNext(SR) <> 0;
  finally
    SysUtils.FindClose(SR);
  end;
end;

function WantProgram(const Name: string): Boolean;
begin
  Result := SameText(Name, ExeName(ExeTTS)) or SameText(Name, ExeName(ExeASR));
end;

{ the onnxruntime library the programs load from their own folder }
function WantLibrary(const Name: string): Boolean;
var
  N: string;
begin
  N := LowerCase(Name);
  Result := (Pos('onnxruntime', N) > 0) and
            ((Pos('.so', N) > 0) or AnsiEndsStr('.dll', N) or AnsiEndsStr('.dylib', N));
end;

function SherpaCollect(const Dir, Dest: string; Programs: Boolean): Integer;
begin
  if Programs then Result := CopyWanted(Dir, Dest, WantProgram)
  else Result := CopyWanted(Dir, Dest, WantLibrary);
end;

procedure FetchWheel(const W: TWheel; const Work, Dest: string; Wanted: TWantFile;
  const What: string);
var
  Zip, Dir, Err: string;
  Checked: Boolean;
begin
  Zip := JoinPath(Work, What + '.zip');
  Dir := JoinPath(Work, What);
  if not DownloadAsset(W.Url, Zip, 'sha256:' + W.Sha, Checked, Err) then
    raise Exception.Create('downloading the sherpa-onnx ' + What + ': ' + Err);
  ForceDirectories(Dir);
  if not ExtractZipToDir(Zip, Dir, Err) then
    raise Exception.Create('unpacking the sherpa-onnx ' + What + ': ' + Err);
  SysUtils.DeleteFile(Zip);
  if CopyWanted(Dir, Dest, Wanted) = 0 then
    raise Exception.Create('the sherpa-onnx ' + What + ' download holds none of the files expected');
end;

procedure ProvisionRuntime(const Home: string);
var
  Dest, Work, Err: string;
  F: TFileStream;
begin
  if not HavePlatform then
    raise Exception.Create('sherpa-onnx publishes no build for this kind of computer');
  Dest := RuntimeDir(Home);
  ForceDirectories(Dest);
  if not CreatePrivateWorkDir(Work, Err) then
    raise Exception.Create('no folder to unpack in: ' + Err);
  try
    FetchWheel(WheelBin, Work, Dest, WantProgram, 'programs');
    FetchWheel(WheelCore, Work, Dest, WantLibrary, 'library');
  finally
    RemoveTree(Work);
  end;
  { written last: a runtime folder without it is a download that stopped }
  F := TFileStream.Create(JoinPath(Dest, 'ok'), fmCreate);
  F.Free;
end;

type
  TDlThread = class(TThread)
  private
    FHome: string;
    FItem: TSherpaItem;
  protected
    procedure Execute; override;
  end;

procedure TDlThread.Execute;
var
  I, N, K: Integer;
  Dest, Part, Nm: string;
begin
  try
    if not SherpaRuntimePresent(FHome) then
    begin
      DlSet('the sherpa-onnx programs (about 50 MB)', '', True);
      ProvisionRuntime(FHome);
    end;
    N := 0;
    for I := 0 to High(Files) do
      if Files[I].Item = FItem.Name then Inc(N);
    K := 0;
    for I := 0 to High(Files) do
    begin
      if Files[I].Item <> FItem.Name then Continue;
      Inc(K);
      Dest := LocalPath(ModelsDir(FHome), Files[I].Local);
      if FileExists(Dest) then Continue;       { shared, or a download picked up again }
      Nm := ExtractFileName(Dest);
      DlSet(Format('%s (%d of %d)', [Nm, K, N]), '', True);
      ForceDirectories(ExtractFileDir(Dest));
      Part := Dest + '.part';
      DownloadURLToFile(SherpaMirrored(Files[I].Url), Part, 'pasclaw');
      if FileExists(Dest) then SysUtils.DeleteFile(Dest);
      if not RenameFile(Part, Dest) then
        raise Exception.Create('could not put ' + Nm + ' in place');
    end;
    DlSet('done', '', False);
    LogInfo('sherpa: %s is in %s', [FItem.Name, ModelsDir(FHome)]);
  except
    on E: Exception do
    begin
      DlSet('', E.Message, False);
      LogWarn('sherpa: download of %s failed: %s', [FItem.Name, E.Message]);
    end;
  end;
end;

function SherpaDownloadStart(const Home, Name: string; out Err: string): Boolean;
var
  It: TSherpaItem;
  Th: TDlThread;
begin
  Result := False;
  Err := '';
  if not SherpaFindItem(Name, It) then
  begin
    Err := 'There is nothing called "' + Name + '" to download.';
    Exit;
  end;
  if not SherpaPlatformOk then
  begin
    Err := 'sherpa-onnx publishes no build for this kind of computer, so its ' +
           'voices and speech models cannot run here.';
    Exit;
  end;
  Lock.Acquire;
  try
    if DlActive then
    begin
      Err := 'A download is already running (' + DlItem + ').';
      Exit;
    end;
    DlActive := True;
    DlItem := It.Name;
    DlStep := 'starting';
    DlError := '';
  finally
    Lock.Release;
  end;
  Th := TDlThread.Create(True);
  Th.FHome := Home;
  Th.FItem := It;
  Th.FreeOnTerminate := True;
  Th.Start;
  Result := True;
end;

procedure SherpaStatusInto(O: TJsonObject; const Home, Kind: string);
var
  A: TJsonArray;
  M, D: TJsonObject;
  I: Integer;
begin
  A := TJsonArray.Create;
  for I := 0 to High(Catalog) do
    if (Kind = '') or (Catalog[I].Kind = Kind) then
    begin
      M := TJsonObject.Create;
      M.PutStr ('name',    Catalog[I].Name);
      M.PutStr ('family',  Catalog[I].Family);
      M.PutStr ('title',   Catalog[I].Title);
      M.PutStr ('note',    Catalog[I].Note);
      M.PutInt ('mb',      Catalog[I].MB);
      M.PutBool('present', SherpaItemPresent(Home, Catalog[I].Name));
      A.AddObject(M);
    end;
  O.PutArray('items', A);
  O.PutBool('platform_ok', SherpaPlatformOk);
  O.PutBool('runtime', SherpaRuntimePresent(Home));
  O.PutStr ('version', SherpaVersion);
  D := TJsonObject.Create;
  Lock.Acquire;
  try
    D.PutBool('active', DlActive);
    D.PutStr ('item',   DlItem);
    D.PutStr ('step',   DlStep);
    D.PutStr ('error',  DlError);
  finally
    Lock.Release;
  end;
  O.PutObject('download', D);
end;

initialization
  Lock := TCriticalSection.Create;

finalization
  Lock.Free;

end.
