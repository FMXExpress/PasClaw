(*
  PasClaw.Client.Voice - what a client needs to talk with PasClaw: the
  hands-free voice conversation's ear (when someone is speaking, and when
  what they said has ended), the WAV a recording is sent as, what a reply
  said last (what is read aloud), the question cards a reply's stream
  announces, and the voices this computer has of its own.

  The web UI does all of this in JavaScript (webui.html: voiceFeed,
  lastSaid, dictateWav). Studio (studio/MasterDetail.pas) does it here, so
  the logic is the same for every FireMonkey client and is tested under
  Free Pascal (make test-client-voice) -- the FMX half only draws buttons.

  The microphone: FireMonkey's TAudioCaptureDevice only records to a file
  and hands no samples over while it records, which is fine for dictation
  (record, stop, send) but cannot hear a pause. TVoiceMic reads Windows'
  waveIn device instead, a block every tenth of a second, polled from the
  UI thread's timer (no callback threads). Off Windows, and under Free
  Pascal, only its file source works: a WAV played as if it came from the
  microphone, in real time, which is also how a voice conversation is
  tested where no microphone is (Studio's PASCLAW_STUDIO_VOICE_WAV).

  "This device": LocalVoiceEngines/LocalSpeak are the voices that run on
  this computer rather than on the PasClaw machine. Windows' own voices
  for now; another engine (a built-in voice) is one more case in each.
*)
unit PasClaw.Client.Voice;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

{$IFDEF MSWINDOWS}{$IFNDEF FPC}{$DEFINE VOICE_WIN}{$ENDIF}{$ENDIF}

interface

uses
  {$IFDEF FPC}SysUtils, Classes, DateUtils{$ELSE}System.SysUtils, System.Classes,
  System.DateUtils{$ENDIF},
  {$IFDEF VOICE_WIN}Winapi.Windows, Winapi.MMSystem,{$ENDIF}
  PasClaw.Utils,          { TStringArray }
  PasClaw.TTS.Windows;    { this computer's own voices }

const
  { the web UI's numbers (VOICE_END_MS, VOICE_MIN_MS, VOICE_MAX_MS) }
  VoiceEndMs = 900;       { this long a pause ends what is being said }
  VoiceMinMs = 250;       { shorter than this was a click, not speech }
  VoiceMaxMs = 60000;     { one message is at most a minute }
  VoiceRate = 16000;      { what the microphone is opened at }
  VoiceBlockMs = 100;     { the ear judges a tenth of a second at a time }
  VoicePreBlocks = 4;     { kept from before the first word }

  { the local engines LocalSpeak knows }
  LocalEngineWindows = 'windows';

type
  TVoiceSamples = array of SmallInt;

  (* The composer bar, in the web UI's order: Build, Attach and Reply
     audio on the left; then Computer use, the model, Dictate, Voice and
     Send on the right (VoiceBarFit). *)
  TVoiceBarItem = (vbBuild, vbAttach, vbReplyAudio, vbComputer, vbModel,
    vbDictate, vbVoice, vbSend);

  (* What VoiceBarFit gives each: shown or left out, its width, and the one
     gap between neighbours (after each but Send). RaLabel and RaCaret:
     Reply audio shows its mode's name and its menu's caret; Slim: Send and
     Build show their sign alone. *)
  TVoiceBarFit = record
    Shown: array[TVoiceBarItem] of Boolean;
    Width: array[TVoiceBarItem] of Integer;
    Gap: Integer;
    Extra: Integer;     { the bar's other buttons, gaps and all }
    RaLabel, RaCaret, Slim: Boolean;
  end;

  (* The sizes the bar is made of. RaLabelW and RaCaretW are what the name
     and the caret add to Reply audio's icon (0 for no name: Off). *)
  TVoiceBarSizes = record
    BuildW, BuildSlimW, IconW, RaLabelW, RaCaretW, SendW, SendSlimW: Integer;
  end;

  { what one Feed found }
  TVoiceEvent = (
    veNone,       { nothing changed }
    veStarted,    { someone began speaking }
    veEnded,      { what they said has ended: TakeHeard has it }
    veTooShort    { it was a click or a cough, not speech: listening again }
  );

  (* The ear: microphone samples in, "they are speaking" and "they have
     finished" out. The room's own noise is followed while nobody speaks,
     so a fan does not count as speech; a stretch counts as loud above
     three times that, and never below 0.012 of full scale. *)
  TVoiceListener = class
  private
    FRate: Integer;
    FBlock: Integer;           { samples per judged block }
    FPart: TVoiceSamples;      { a block not yet complete }
    FPartLen: Integer;
    FPre: array of TVoiceSamples;
    FHeard: TVoiceSamples;     { the utterance so far }
    FHeardLen: Integer;
    FDone: TVoiceSamples;      { the last finished utterance }
    FSpeaking: Boolean;
    FQuietMs, FSpokeMs: Double;
    FFloor: Double;
    procedure Append(const S: TVoiceSamples; Count: Integer);
    function Judge(const Block: TVoiceSamples): TVoiceEvent;
  public
    constructor Create(Rate: Integer);
    { forget everything heard: listening from scratch }
    procedure Reset;
    (* Count samples. May complete several blocks; the first veEnded ends
       the call (the rest is not listened to: the caller is busy with what
       was said). Otherwise veStarted if speech began, else veNone or
       veTooShort. *)
    function Feed(const Samples: TVoiceSamples; Count: Integer): TVoiceEvent;
    { the utterance veEnded reported, once }
    function TakeHeard: TVoiceSamples;
    property Speaking: Boolean read FSpeaking;
    property Floor: Double read FFloor;
    property Rate: Integer read FRate;
  end;

  (* The microphone, as blocks of 16-bit mono samples. Start opens the
     default device (Windows only); StartFile plays a WAV instead, looped
     with GapMs of silence between plays. Read returns what arrived since
     the last Read. *)
  TVoiceMic = class
  private
    FActive: Boolean;
    FRate: Integer;
    FFile: TVoiceSamples;
    FFileGapMs: Integer;
    FStarted: TDateTime;
    FDoneTo: Int64;           { file mode: samples handed out so far }
    {$IFDEF VOICE_WIN}
    FWave: HWAVEIN;
    FHdrs: array of TWaveHdr;
    FBufs: array of TBytes;
    FNext: Integer;
    {$ENDIF}
    function FileSamplesTo(Upto: Int64; out Samples: TVoiceSamples): Integer;
  public
    destructor Destroy; override;
    function Start(Rate: Integer; out Err: string): Boolean;
    function StartFile(const FileName: string; GapMs: Integer; out Err: string): Boolean;
    procedure Stop;
    function Read(out Samples: TVoiceSamples): Integer;
    { file mode, for tests: what the first ElapsedMs since the start hold }
    function ReadAt(ElapsedMs: Int64; out Samples: TVoiceSamples): Integer;
    property Active: Boolean read FActive;
    property Rate: Integer read FRate;
  end;

  TLocalVoiceEngine = record
    Id: string;
    Title: string;
  end;
  TLocalVoiceEngines = array of TLocalVoiceEngine;
  { a client that does not use PasClaw.Utils names the voices' list by this }
  TLocalVoiceNames = TStringArray;

{ Samples as a WAV file: 16-bit mono PCM at Rate. }
function VoiceWav(const Samples: TVoiceSamples; Count, Rate: Integer): TBytes;

(* A WAV file's samples, mono 16-bit (8-bit and 16-bit PCM read; more
   channels mixed down). False with Err when it is not such a file. *)
function VoiceReadWav(const Data: TBytes; out Samples: TVoiceSamples;
  out Rate: Integer; out Err: string): Boolean;

(* What a reply said last: the text after its last tool line (a call "⏺",
   a result "⎿", a failure "✗"), which is the answer the turn ended on --
   not the "let me look" before its tools, and never the tools. A reply
   with no tools is all of it. The web UI's lastSaid. *)
function VoiceLastSaid(const Markdown: string): string;

(* A reply as it is read aloud on this device (the gateway does the same
   for its engines, PasClaw.TTS.SpeakableText): tool lines and code left
   out, markdown marks and link targets taken off, cut at a sentence past
   MaxChars. *)
function VoiceSpeakable(const Markdown: string; MaxChars: Integer): string;

(* The chat stream's question cards: ": pasclaw-ask {...}" comments open
   one, ": pasclaw-ask-resolved {...}" answers one. Pending holds an
   incomplete line between chunks; Open is how many wait now, Appeared
   counts the cards that came. *)
procedure VoiceScanAsks(var Pending: string; const Chunk: string;
  var Open, Appeared: Integer);

const
  VoiceBarGap = 8;                { the gap between two of them }
  VoiceBarGapTight = 2;           { ... when the bar is short of room }
  VoiceBarIconW = 34;             { an icon button: Attach, Dictate, ... }
  VoiceBarModelMin = 64;          { narrower than this the model box goes }

(* Studio's sizes: Build 94 (40 as its sign), icons 34, Send 84 (40 as its
   arrow), the caret 8; RaLabelW is the mode name's, or 0. *)
function VoiceBarDefaultSizes(RaLabelW: Integer): TVoiceBarSizes;

(* The composer bar in Room (its whole width). Extra is the width, gaps
   and all, of the bar's other buttons that are showing (Clear, Send to
   background). The icon buttons keep their size; what gives way, in turn,
   as in the web UI: the model box narrows (from ModelWant to
   VoiceBarModelMin), Reply audio drops its name, the gaps tighten (Narrow
   starts them tight) and its caret goes, Send and Build show their sign
   alone, and the model box is left out. Only if even that does not fit
   are Computer use, Reply audio and Attach left out, in turn: Build,
   Dictate, Voice and Send always show. What is shown is never wider than
   Room unless even those four do not fit. *)
function VoiceBarFit(Room, Extra, ModelWant: Integer;
  const Sizes: TVoiceBarSizes; Narrow: Boolean): TVoiceBarFit;

(* The width a fit takes: the shown items, the gaps between them, Extra. *)
function VoiceBarUsed(const Fit: TVoiceBarFit): Integer;

(* Whether a reply sound that has just arrived may still play: Sounds is
   on (Mode is not 'off' or empty), no voice conversation runs, it is the
   newest one asked for (Seq = CurrentSeq), and nothing cancelled sounds
   since it was asked for (Epoch = CurrentEpoch: Sounds turned off, a
   conversation begun, the chat changed). *)
function VoiceSoundMayPlay(const Mode: string; VoiceOn: Boolean;
  Seq, CurrentSeq, Epoch, CurrentEpoch: Integer): Boolean;

const
  VoiceSoundsOff   = 'off';
  VoiceSoundsTones = 'tones';
  VoiceSoundsDroid = 'droid';
  (* What Droid was called before. Read wherever a client reads a style
     (its ini, the gateway's setting) and sent only to a gateway too old
     to know 'droid'; these functions are the one place that knows it. *)
  VoiceSoundsLegacyDroid = 'r2';

(* A stored reply-sounds mode as it is named now: 'tones', 'droid' (its
   older name too, any case), and 'off' for anything else. *)
function VoiceSoundsMode(const Stored: string): string;
(* The gateway's sounds.style: 'droid' (its older name too) or 'tones'. *)
function VoiceSoundsStyle(const Name: string): string;
(* The style= of GET /v1/sounds/<kind> for a mode: 'tones' or 'droid'; to
   a gateway known to be older (OlderGateway), Droid's older name. *)
function VoiceSoundsStyleParam(const Mode: string; OlderGateway: Boolean): string;
(* Whether a refused sound is worth asking for again under Droid's older
   name: a gateway from before the rename answers 400 to style=droid. *)
function VoiceSoundsRetryOlder(const Mode: string; Status: Integer;
  OlderGateway: Boolean): Boolean;

{ The engines that speak on this computer, the first the default. }
function LocalVoiceEngines: TLocalVoiceEngines;
{ An engine's voices ('' first: its default). }
function LocalVoiceNames(const Engine: string): TLocalVoiceNames;
{ Speak Text (already speakable) into Audio as a WAV. Blocks; call it off
  the UI thread. }
function LocalSpeak(const Engine, Text, Voice: string; Audio: TStream;
  out Err: string): Boolean;

(* ---- what a client's voice controls do, without the drawing ----

   Studio's composer and the Desktop's chat windows have the same three
   controls (Voice, Reply audio, Read aloud among its modes). What each
   shows and when something may sound is decided here, once, and tested
   under Free Pascal; a client only draws the answer. *)

const
  { Reply audio: one of four, never two at once }
  ReplyAudioOff   = 'off';
  ReplyAudioTones = 'tones';
  ReplyAudioDroid = 'droid';
  ReplyAudioRead  = 'read';

  { a voice conversation's phases ('' when none runs) }
  VoicePhaseListen = 'listen';   { waiting for the first word }
  VoicePhaseHear   = 'hear';     { someone is speaking }
  VoicePhaseWrite  = 'write';    { what was said is being written down }
  VoicePhaseThink  = 'think';    { the reply is on its way }
  VoicePhaseSpeak  = 'speak';    { the reply is being read }

type
  { the colour a control shows its state in; the client picks the shade }
  TVoiceTint = (vtNone, vtAccent, vtOk, vtWarn);

  { what leaving a Reply audio mode stops }
  TReplyAudioLeave = record
    StopReading: Boolean;     { a reply being read for Read aloud }
    CancelSounds: Boolean;    { a tone on its way or playing }
  end;

  { what pressing Voice means now }
  TVoicePress = (vpStart, vpStopReading, vpEnd);

  { what a Tick found }
  TVoiceTickResult = (vtkNone, vtkPhase, vtkHeard);

  { what to do with what was just written down }
  TVoiceHeardNext = (
    vhEnd,       { it could not be written down: the conversation ends }
    vhNothing,   { the conversation ended meanwhile: drop it }
    vhListen,    { no words: listen again }
    vhNotSent,   { the chat changed while it was written: say so, listen }
    vhWait,      { a reply is still coming: wait for it }
    vhSend       { send it }
  );

  (* A row of buttons with a hint after them (the Desktop's voice row):
     which show their short caption, how wide each is, and the room left
     for the hint. Width is the wide or the slim width; when even the slim
     ones are too many for the room they share it in proportion, so the
     last never hangs over the edge. *)
  TVoiceRowFit = record
    Slim: array of Boolean;
    Width: array of Integer;
    Used: Integer;
    HintRoom: Integer;
  end;

  (* A voice conversation's microphone, ear and phase: Start opens the
     microphone (TestWav names a WAV to play as it instead), Tick --
     every VoiceBlockMs, from the UI's timer -- listens, and answers
     vtkHeard with the WAV of what was said once a pause ended it; the
     phase is then 'write' and the client has it written down and sent
     (VoiceHeardNext), and sets 'think', 'speak' and 'listen' as the
     reply comes and is read. Seq changes whenever what is in flight is
     no longer wanted (started, ended, reading stopped): a client keeps
     the Seq it began something under and drops the answer if it moved. *)
  TVoiceTalk = class
  private
    FMic: TVoiceMic;
    FEar: TVoiceListener;
    FOn: Boolean;
    FPhase: string;
    FSeq: Integer;
    function Step(const Got: TVoiceSamples; N: Integer; ReadingNow: Boolean;
      out Wav: TBytes): TVoiceTickResult;
  public
    destructor Destroy; override;
    function Start(const TestWav: string; out Err: string): Boolean;
    procedure Stop;
    { ReadingNow: is the reply still being read aloud? When it no longer
      is, 'speak' goes back to 'listen'. }
    function Tick(ReadingNow: Boolean; out Wav: TBytes): TVoiceTickResult;
    { the same against a test WAV's clock: what its first ElapsedMs hold }
    function TickAt(ElapsedMs: Int64; ReadingNow: Boolean;
      out Wav: TBytes): TVoiceTickResult;
    function Press: TVoicePress;
    { vpStopReading: listen again, and what is being read is not wanted }
    procedure StopReading;
    procedure SetPhase(const Phase: string);
    property Active: Boolean read FOn;
    property Phase: string read FPhase;
    property Seq: Integer read FSeq;
  end;

(* The WAV a conversation is tested with where there is no microphone
   (under Wine): PASCLAW_VOICE_WAV, or Studio's PASCLAW_STUDIO_VOICE_WAV.
   '' normally. Played again and again, VoiceTestGapMs between. *)
function VoiceTestWav: string;
{ of the two variables' values: the first that names something }
function VoiceTestWavOf(const Mine, Studios: string): string;

const
  VoiceTestGapMs = 4000;

(* A stored Reply audio mode as it is named now: 'tones', 'droid' (its
   older name too), 'read', and 'off' for anything else. *)
function ReplyAudioMode(const Stored: string): string;
(* The one mode two older settings come to (a "read aloud" switch and a
   sounds mode): Read aloud wins. *)
function ReplyAudioOf(ReadAloud: Boolean; const SoundsMode: string): string;
{ 'Off', 'Tones', 'Droid', 'Read aloud' }
function ReplyAudioTitle(const Mode: string): string;
{ a sentence for the control's hint }
function ReplyAudioHint(const Mode: string): string;
{ Tones or Droid: a short sound when a reply is done }
function ReplyAudioIsSound(const Mode: string): Boolean;
{ the mode after Mode, for a control that steps through them }
function ReplyAudioNext(const Mode: string): string;
function ReplyAudioLeaving(const Was, Now_: string): TReplyAudioLeave;

(* The voice button: its short name for the phase and its hint. *)
procedure VoicePhaseText(Active: Boolean; const Phase: string;
  out Caption, Hint: string);
function VoicePhaseTint(Active: Boolean; const Phase: string): TVoiceTint;

function VoiceHeardNext(Failed, StillOn: Boolean; const Words: string;
  ChatChanged, Sending: Boolean): TVoiceHeardNext;

(* What a voice conversation reads when its turn ends: what the reply
   said last, or '' (listen again) when the turn failed, was stopped,
   belonged to another chat or said nothing. Only in 'think'. *)
function VoiceTalkSays(const Phase, Reply: string; Failed, Aborted,
  ChatChanged: Boolean): string;

(* A finished turn's sound, before the gateway is asked which it is
   (POST /v1/sounds/classify): False for none -- the mode is not a sound,
   a voice conversation runs (it reads the reply itself), or the turn was
   stopped by the person (they know). Kind is the fallback: 'error',
   'question' or 'done'. *)
function VoiceTurnSound(const Mode: string; Failed, Aborted, Asking,
  VoiceOn: Boolean; out Kind: string): Boolean;
(* Which of the gateway's switches (sounds.on_reply, on_ask, on_failed)
   a kind answers to. *)
function VoiceSoundsEvent(const Kind: string; Failed, Asking: Boolean): string;
function VoiceSoundsEventOn(const Event: string; OnReply, OnAsk,
  OnFailed: Boolean): Boolean;
(* GET this for the sound: /v1/sounds/<kind>?style=...; Droid adds the
   reply's first words (at most 300 characters) for its chatter. *)
function VoiceSoundsPath(const Kind, Mode, Say: string; OlderGateway: Boolean): string;
(* Read aloud: is this finished turn read? Not one that failed or was
   stopped, not while a newer turn runs, not during a conversation. *)
function VoiceTurnReads(const Mode: string; Failed, Aborted, NewerTurn,
  VoiceOn: Boolean): Boolean;

(* Buttons in a row Room wide, Gap between, then a hint. They show their
   wide caption while all fit; short of room they go slim from the last
   one back. HintRoom is what is left after them (0 when under HintMin:
   the hint is then left out). *)
function VoiceRowFit(Room, Gap, HintMin: Integer;
  const Wide, Slim: array of Integer): TVoiceRowFit;

implementation

const
  {$IFDEF FPC}
  TOOL_CALL   = #$E2#$8F#$BA;
  TOOL_RESULT = #$E2#$8E#$BF;
  TOOL_ERROR  = #$E2#$9C#$97;
  {$ELSE}
  TOOL_CALL   = #$23FA;
  TOOL_RESULT = #$23BF;
  TOOL_ERROR  = #$2717;
  {$ENDIF}

{ ---- the ear ---- }

constructor TVoiceListener.Create(Rate: Integer);
begin
  inherited Create;
  if Rate <= 0 then Rate := VoiceRate;
  FRate := Rate;
  FBlock := Rate * VoiceBlockMs div 1000;
  if FBlock < 1 then FBlock := 1;
  SetLength(FPart, FBlock);
  Reset;
end;

procedure TVoiceListener.Reset;
begin
  FPartLen := 0;
  SetLength(FPre, 0);
  SetLength(FHeard, 0);
  FHeardLen := 0;
  FSpeaking := False;
  FQuietMs := 0;
  FSpokeMs := 0;
  FFloor := 0.004;
end;

procedure TVoiceListener.Append(const S: TVoiceSamples; Count: Integer);
var
  Cap: Integer;
begin
  if Count <= 0 then Exit;
  Cap := Length(FHeard);
  if FHeardLen + Count > Cap then
  begin
    if Cap < FRate then Cap := FRate;
    while FHeardLen + Count > Cap do Cap := Cap * 2;
    SetLength(FHeard, Cap);
  end;
  Move(S[0], FHeard[FHeardLen], Count * SizeOf(SmallInt));
  Inc(FHeardLen, Count);
end;

function TVoiceListener.Judge(const Block: TVoiceSamples): TVoiceEvent;
var
  I: Integer;
  Sum, V, Rms, Ms, TotalMs: Double;
  Loud: Boolean;
  Spoke: Double;
begin
  Result := veNone;
  Sum := 0;
  for I := 0 to High(Block) do
  begin
    V := Block[I] / 32768.0;
    Sum := Sum + V * V;
  end;
  if Length(Block) > 0 then Rms := Sqrt(Sum / Length(Block)) else Rms := 0;
  Ms := Length(Block) / FRate * 1000.0;
  if FFloor * 3 > 0.012 then
    Loud := Rms > FFloor * 3
  else
    Loud := Rms > 0.012;
  if not FSpeaking then
  begin
    if not Loud then FFloor := FFloor * 0.95 + Rms * 0.05;
    if Loud then
    begin
      FSpeaking := True;
      FHeardLen := 0;
      for I := 0 to High(FPre) do
        Append(FPre[I], Length(FPre[I]));
      Append(Block, Length(Block));
      SetLength(FPre, 0);
      FSpokeMs := Ms;
      FQuietMs := 0;
      Result := veStarted;
      Exit;
    end;
    { a moment before the first word }
    if Length(FPre) >= VoicePreBlocks then
    begin
      for I := 1 to High(FPre) do FPre[I - 1] := FPre[I];
      SetLength(FPre, Length(FPre) - 1);
    end;
    SetLength(FPre, Length(FPre) + 1);
    FPre[High(FPre)] := Copy(Block, 0, Length(Block));
    Exit;
  end;
  Append(Block, Length(Block));
  if Loud then
  begin
    FSpokeMs := FSpokeMs + Ms;
    FQuietMs := 0;
  end
  else
    FQuietMs := FQuietMs + Ms;
  TotalMs := FHeardLen / FRate * 1000.0;
  if (FQuietMs >= VoiceEndMs) or (TotalMs >= VoiceMaxMs) then
  begin
    Spoke := FSpokeMs;
    FSpeaking := False;
    FQuietMs := 0;
    FSpokeMs := 0;
    if Spoke < VoiceMinMs then
    begin
      FHeardLen := 0;
      Result := veTooShort;
      Exit;
    end;
    FDone := Copy(FHeard, 0, FHeardLen);
    FHeardLen := 0;
    Result := veEnded;
  end;
end;

function TVoiceListener.Feed(const Samples: TVoiceSamples; Count: Integer): TVoiceEvent;
var
  I, Take: Integer;
  Block: TVoiceSamples;
  E: TVoiceEvent;
begin
  Result := veNone;
  if Count > Length(Samples) then Count := Length(Samples);
  I := 0;
  while I < Count do
  begin
    Take := FBlock - FPartLen;
    if Take > Count - I then Take := Count - I;
    Move(Samples[I], FPart[FPartLen], Take * SizeOf(SmallInt));
    Inc(FPartLen, Take);
    Inc(I, Take);
    if FPartLen < FBlock then Break;
    FPartLen := 0;
    Block := Copy(FPart, 0, FBlock);
    E := Judge(Block);
    if E = veEnded then
    begin
      FPartLen := 0;
      Result := veEnded;
      Exit;
    end;
    if (E = veStarted) or ((E = veTooShort) and (Result = veNone)) then
      Result := E;
  end;
end;

function TVoiceListener.TakeHeard: TVoiceSamples;
begin
  Result := FDone;
  SetLength(FDone, 0);
end;

{ ---- WAV ---- }

procedure PutU32(var B: TBytes; At: Integer; V: Cardinal);
begin
  B[At] := Byte(V); B[At + 1] := Byte(V shr 8);
  B[At + 2] := Byte(V shr 16); B[At + 3] := Byte(V shr 24);
end;

procedure PutU16(var B: TBytes; At: Integer; V: Word);
begin
  B[At] := Byte(V); B[At + 1] := Byte(V shr 8);
end;

procedure PutTag(var B: TBytes; At: Integer; const Tag: string);
var
  I: Integer;
begin
  for I := 1 to 4 do B[At + I - 1] := Byte(Ord(Tag[I]));
end;

function VoiceWav(const Samples: TVoiceSamples; Count, Rate: Integer): TBytes;
var
  I, DataLen: Integer;
begin
  if Count > Length(Samples) then Count := Length(Samples);
  if Count < 0 then Count := 0;
  DataLen := Count * 2;
  Result := nil;
  SetLength(Result, 44 + DataLen);
  PutTag(Result, 0, 'RIFF');
  PutU32(Result, 4, 36 + DataLen);
  PutTag(Result, 8, 'WAVE');
  PutTag(Result, 12, 'fmt ');
  PutU32(Result, 16, 16);
  PutU16(Result, 20, 1);              { PCM }
  PutU16(Result, 22, 1);              { mono }
  PutU32(Result, 24, Rate);
  PutU32(Result, 28, Rate * 2);
  PutU16(Result, 32, 2);
  PutU16(Result, 34, 16);
  PutTag(Result, 36, 'data');
  PutU32(Result, 40, DataLen);
  for I := 0 to Count - 1 do
    PutU16(Result, 44 + I * 2, Word(Samples[I]));
end;

function GetU32(const B: TBytes; At: Integer): Cardinal;
begin
  Result := Cardinal(B[At]) or (Cardinal(B[At + 1]) shl 8) or
    (Cardinal(B[At + 2]) shl 16) or (Cardinal(B[At + 3]) shl 24);
end;

function GetU16(const B: TBytes; At: Integer): Word;
begin
  Result := Word(B[At]) or (Word(B[At + 1]) shl 8);
end;

function TagAt(const B: TBytes; At: Integer; const Tag: string): Boolean;
var
  I: Integer;
begin
  Result := At + 4 <= Length(B);
  if Result then
    for I := 1 to 4 do
      if B[At + I - 1] <> Byte(Ord(Tag[I])) then Exit(False);
end;

function VoiceReadWav(const Data: TBytes; out Samples: TVoiceSamples;
  out Rate: Integer; out Err: string): Boolean;
var
  P, Size, Fmt, Chans, Bits, DataAt, DataLen, Frames, I, C, Frame: Integer;
  Sum: Integer;
begin
  Result := False;
  SetLength(Samples, 0);
  Rate := 0;
  Err := '';
  if not (TagAt(Data, 0, 'RIFF') and TagAt(Data, 8, 'WAVE')) then
  begin
    Err := 'not a WAV file';
    Exit;
  end;
  Fmt := 0; Chans := 0; Bits := 0; DataAt := -1; DataLen := 0;
  P := 12;
  while P + 8 <= Length(Data) do
  begin
    Size := Integer(GetU32(Data, P + 4));
    if Size < 0 then Break;
    if TagAt(Data, P, 'fmt ') and (P + 8 + 16 <= Length(Data)) then
    begin
      Fmt := GetU16(Data, P + 8);
      Chans := GetU16(Data, P + 10);
      Rate := Integer(GetU32(Data, P + 12));
      Bits := GetU16(Data, P + 22);
    end
    else if TagAt(Data, P, 'data') then
    begin
      DataAt := P + 8;
      DataLen := Size;
      if DataAt + DataLen > Length(Data) then DataLen := Length(Data) - DataAt;
      Break;
    end;
    P := P + 8 + Size + (Size and 1);
  end;
  if (Fmt <> 1) and (Fmt <> $FFFE) then
  begin
    Err := 'the WAV is not PCM';
    Exit;
  end;
  if (Chans < 1) or (Rate <= 0) or ((Bits <> 8) and (Bits <> 16)) then
  begin
    Err := 'the WAV is not 8- or 16-bit PCM';
    Exit;
  end;
  if DataAt < 0 then
  begin
    Err := 'the WAV has no data';
    Exit;
  end;
  Frame := Chans * (Bits div 8);
  Frames := DataLen div Frame;
  SetLength(Samples, Frames);
  for I := 0 to Frames - 1 do
  begin
    Sum := 0;
    for C := 0 to Chans - 1 do
      if Bits = 16 then
        Sum := Sum + SmallInt(GetU16(Data, DataAt + I * Frame + C * 2))
      else
        Sum := Sum + (Integer(Data[DataAt + I * Frame + C]) - 128) * 256;
    Samples[I] := SmallInt(Sum div Chans);
  end;
  Result := True;
end;

{ ---- what a reply said ---- }

function SplitLines(const S: string): TStringList;
begin
  Result := TStringList.Create;
  Result.Text := StringReplace(StringReplace(S, #13#10, #10, [rfReplaceAll]),
    #13, #10, [rfReplaceAll]);
end;

function IsToolLine(const T: string): Boolean;
begin
  Result := (Copy(T, 1, Length(TOOL_CALL)) = TOOL_CALL) or
            (Copy(T, 1, Length(TOOL_RESULT)) = TOOL_RESULT) or
            (Copy(T, 1, Length(TOOL_ERROR)) = TOOL_ERROR);
end;

function VoiceLastSaid(const Markdown: string): string;
var
  L: TStringList;
  I, From: Integer;
  SB: string;
begin
  L := SplitLines(Markdown);
  try
    From := 0;
    for I := 0 to L.Count - 1 do
      if IsToolLine(TrimLeft(L[I])) then From := I + 1;
    SB := '';
    for I := From to L.Count - 1 do
    begin
      if I > From then SB := SB + #10;
      SB := SB + L[I];
    end;
    Result := Trim(SB);
  finally
    L.Free;
  end;
end;

function IsUrlStart(const S: string; I: Integer): Boolean;
begin
  Result := (Copy(S, I, 7) = 'http://') or (Copy(S, I, 8) = 'https://');
end;

{ one line with its inline markdown taken off (PasClaw.TTS's CleanLine) }
function CleanLine(const Line: string): string;
var
  I, J, K: Integer;
  S: string;
  C: Char;
begin
  S := Line;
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
    if (C = 'h') and IsUrlStart(S, I) then
    begin
      while (I <= Length(S)) and (S[I] > ' ') do Inc(I);
      Result := Result + 'link';
      Continue;
    end;
    if (C = '*') or (C = '`') or (C = '|') or (C = '~') then
    begin
      if C = '|' then Result := Result + ' ';
      Inc(I);
      Continue;
    end;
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
  while (Result <> '') and ((Result[1] = '#') or (Result[1] = '>')) do
    Result := Trim(Copy(Result, 2, MaxInt));
  if (Length(Result) > 1) and ((Result[1] = '-') or (Result[1] = '+')) and
     (Result[2] = ' ') then
    Result := Trim(Copy(Result, 3, MaxInt));
  K := 0;
  for I := 1 to Length(Result) do
    if not ((Result[I] = '-') or (Result[I] = ':') or (Result[I] = ' ')) then Inc(K);
  if K = 0 then Result := '';
end;

function VoiceSpeakable(const Markdown: string; MaxChars: Integer): string;
var
  L: TStringList;
  I, Cut: Integer;
  T: string;
  InCode: Boolean;
begin
  Result := '';
  L := SplitLines(Markdown);
  try
    InCode := False;
    for I := 0 to L.Count - 1 do
    begin
      T := Trim(L[I]);
      if (Copy(T, 1, 3) = '```') or (Copy(T, 1, 3) = '~~~') then
      begin
        InCode := not InCode;
        if InCode then Result := Result + 'Code omitted. ';
        Continue;
      end;
      if InCode or IsToolLine(T) then Continue;
      T := CleanLine(L[I]);
      if T = '' then Continue;
      if not CharInSet(T[Length(T)], ['.', '!', '?', ':', ';', ',']) then T := T + '.';
      Result := Result + T + ' ';
    end;
  finally
    L.Free;
  end;
  Result := Trim(Result);
  if (MaxChars > 0) and (Length(Result) > MaxChars) then
  begin
    { at the last sentence end before the limit, else at the limit }
    Cut := MaxChars;
    while (Cut > MaxChars div 2) and not CharInSet(Result[Cut], ['.', '!', '?']) do
      Dec(Cut);
    if Cut <= MaxChars div 2 then Cut := MaxChars;
    Result := Trim(Copy(Result, 1, Cut));
  end;
end;

procedure VoiceScanAsks(var Pending: string; const Chunk: string;
  var Open, Appeared: Integer);
var
  Buf, Line, Body: string;
  P: Integer;
begin
  Buf := StringReplace(Pending + Chunk, #13, #10, [rfReplaceAll]);
  while True do
  begin
    P := Pos(#10, Buf);
    if P = 0 then Break;
    Line := Copy(Buf, 1, P - 1);
    Delete(Buf, 1, P);
    if (Line = '') or (Line[1] <> ':') then Continue;
    Body := Trim(Copy(Line, 2, MaxInt));
    if Copy(Body, 1, 21) = 'pasclaw-ask-resolved ' then
    begin
      if Open > 0 then Dec(Open);
    end
    else if Copy(Body, 1, 12) = 'pasclaw-ask ' then
    begin
      Inc(Open);
      Inc(Appeared);
    end;
  end;
  { an incomplete line waits for the rest; a runaway one is not a comment }
  if Length(Buf) > 65536 then Buf := '';
  Pending := Buf;
end;

{ ---- this device's voices ---- }

function VoiceBarUsed(const Fit: TVoiceBarFit): Integer;
var
  I: TVoiceBarItem;
  N: Integer;
begin
  Result := Fit.Extra;
  N := 0;
  for I := Low(TVoiceBarItem) to High(TVoiceBarItem) do
    if Fit.Shown[I] then
    begin
      Inc(Result, Fit.Width[I]);
      Inc(N);
    end;
  if N > 1 then
    Inc(Result, Fit.Gap * (N - 1));
end;

function VoiceBarDefaultSizes(RaLabelW: Integer): TVoiceBarSizes;
begin
  Result.BuildW := 94;
  Result.BuildSlimW := 40;
  Result.IconW := VoiceBarIconW;
  Result.RaLabelW := RaLabelW;
  Result.RaCaretW := 8;
  Result.SendW := 84;
  Result.SendSlimW := 40;
end;

function VoiceBarFit(Room, Extra, ModelWant: Integer;
  const Sizes: TVoiceBarSizes; Narrow: Boolean): TVoiceBarFit;
var
  F: TVoiceBarFit;
  I: TVoiceBarItem;

  procedure Size;
  { the widths for the stage reached }
  begin
    F.Width[vbReplyAudio] := Sizes.IconW;
    if F.RaCaret then
      Inc(F.Width[vbReplyAudio], Sizes.RaCaretW);
    if F.RaLabel then
      Inc(F.Width[vbReplyAudio], Sizes.RaLabelW);
    if F.Slim then
    begin
      F.Width[vbBuild] := Sizes.BuildSlimW;
      F.Width[vbSend] := Sizes.SendSlimW;
    end
    else
    begin
      F.Width[vbBuild] := Sizes.BuildW;
      F.Width[vbSend] := Sizes.SendW;
    end;
  end;

  function ModelFits: Boolean;
  { give the model box what the others leave, up to ModelWant }
  var
    Left: Integer;
  begin
    Size;
    F.Shown[vbModel] := False;
    F.Width[vbModel] := 0;
    Left := Room - VoiceBarUsed(F) - F.Gap;
    if Left > ModelWant then
      Left := ModelWant;
    Result := Left >= VoiceBarModelMin;
    if Result then
    begin
      F.Shown[vbModel] := True;
      F.Width[vbModel] := Left;
    end;
  end;

begin
  if ModelWant < VoiceBarModelMin then
    ModelWant := VoiceBarModelMin;
  if Extra < 0 then
    Extra := 0;
  for I := Low(TVoiceBarItem) to High(TVoiceBarItem) do
  begin
    F.Shown[I] := True;
    F.Width[I] := Sizes.IconW;
  end;
  F.Extra := Extra;
  F.RaLabel := Sizes.RaLabelW > 0;
  F.RaCaret := True;
  F.Slim := False;
  if Narrow then
    F.Gap := VoiceBarGapTight
  else
    F.Gap := VoiceBarGap;
  if not ModelFits then
  begin
    F.RaLabel := False;
    if not ModelFits then
    begin
      F.Gap := VoiceBarGapTight;
      F.RaCaret := False;
      if not ModelFits then
      begin
        F.Slim := True;
        if not ModelFits then
        begin
          { the model box is out; then the icons that are settings }
          if VoiceBarUsed(F) > Room then
            F.Shown[vbComputer] := False;
          if VoiceBarUsed(F) > Room then
            F.Shown[vbReplyAudio] := False;
          if VoiceBarUsed(F) > Room then
            F.Shown[vbAttach] := False;
        end;
      end;
    end;
  end;
  for I := Low(TVoiceBarItem) to High(TVoiceBarItem) do
    if not F.Shown[I] then
      F.Width[I] := 0;
  Result := F;
end;

function VoiceSoundMayPlay(const Mode: string; VoiceOn: Boolean;
  Seq, CurrentSeq, Epoch, CurrentEpoch: Integer): Boolean;
begin
  Result := (Mode <> '') and (Mode <> 'off') and not VoiceOn and
    (Seq = CurrentSeq) and (Epoch = CurrentEpoch);
end;

function VoiceSoundsMode(const Stored: string): string;
var
  S: string;
begin
  S := LowerCase(Trim(Stored));
  if S = VoiceSoundsTones then
    Result := VoiceSoundsTones
  else if (S = VoiceSoundsDroid) or (S = VoiceSoundsLegacyDroid) then
    Result := VoiceSoundsDroid
  else
    Result := VoiceSoundsOff;
end;

function VoiceSoundsStyle(const Name: string): string;
begin
  if VoiceSoundsMode(Name) = VoiceSoundsDroid then
    Result := VoiceSoundsDroid
  else
    Result := VoiceSoundsTones;
end;

function VoiceSoundsStyleParam(const Mode: string; OlderGateway: Boolean): string;
begin
  Result := VoiceSoundsStyle(Mode);
  if OlderGateway and (Result = VoiceSoundsDroid) then
    Result := VoiceSoundsLegacyDroid;
end;

function VoiceSoundsRetryOlder(const Mode: string; Status: Integer;
  OlderGateway: Boolean): Boolean;
begin
  Result := (Status = 400) and not OlderGateway and
    (VoiceSoundsStyle(Mode) = VoiceSoundsDroid);
end;

function LocalVoiceEngines: TLocalVoiceEngines;
begin
  Result := nil;
  SetLength(Result, 0);
  if WindowsVoicesAvailable then
  begin
    SetLength(Result, 1);
    Result[0].Id := LocalEngineWindows;
    Result[0].Title := 'Windows voices';
  end;
  (* a built-in voice joins here, and in LocalVoiceNames and LocalSpeak *)
end;

function LocalVoiceNames(const Engine: string): TLocalVoiceNames;
var
  V: TStringArray;
  I: Integer;
begin
  Result := nil;
  SetLength(Result, 1);
  Result[0] := '';
  if SameText(Engine, LocalEngineWindows) or (Engine = '') then
  begin
    V := WindowsVoices;
    SetLength(Result, 1 + Length(V));
    for I := 0 to High(V) do Result[1 + I] := V[I];
  end;
end;

function LocalSpeak(const Engine, Text, Voice: string; Audio: TStream;
  out Err: string): Boolean;
begin
  Err := '';
  if Trim(Text) = '' then
  begin
    Err := 'there is nothing to read aloud';
    Exit(False);
  end;
  if SameText(Engine, LocalEngineWindows) or (Engine = '') then
  begin
    if not WindowsVoicesAvailable then
    begin
      Err := 'this computer has no Windows voices';
      Exit(False);
    end;
    Exit(WindowsSpeak(Text, Voice, Audio, Err));
  end;
  Err := 'this device cannot speak with "' + Engine + '"';
  Result := False;
end;

{ ---- the microphone ---- }

{ ---- what a client's voice controls do ---- }

function VoiceTestWavOf(const Mine, Studios: string): string;
begin
  Result := Trim(Mine);
  if Result = '' then Result := Trim(Studios);
end;

function VoiceTestWav: string;
begin
  Result := VoiceTestWavOf(GetEnvironmentVariable('PASCLAW_VOICE_WAV'),
    GetEnvironmentVariable('PASCLAW_STUDIO_VOICE_WAV'));
end;

function ReplyAudioMode(const Stored: string): string;
var
  S: string;
begin
  S := LowerCase(Trim(Stored));
  if S = ReplyAudioRead then
    Result := ReplyAudioRead
  else
    Result := VoiceSoundsMode(S);      { tones, droid (r2), else off }
end;

function ReplyAudioOf(ReadAloud: Boolean; const SoundsMode: string): string;
begin
  if ReadAloud then
    Result := ReplyAudioRead
  else
    Result := VoiceSoundsMode(SoundsMode);
end;

function ReplyAudioTitle(const Mode: string): string;
var
  M: string;
begin
  M := ReplyAudioMode(Mode);
  if M = ReplyAudioRead then Result := 'Read aloud'
  else if M = ReplyAudioDroid then Result := 'Droid'
  else if M = ReplyAudioTones then Result := 'Tones'
  else Result := 'Off';
end;

function ReplyAudioHint(const Mode: string): string;
var
  M: string;
begin
  M := ReplyAudioMode(Mode);
  if M = ReplyAudioRead then
    Result := 'Reply audio: read aloud -- when a reply finishes, what it said ' +
      'last is read out, not its tool calls.'
  else if M = ReplyAudioDroid then
    Result := 'Reply audio: Droid -- the tone, then droid-style chatter made ' +
      'from the reply''s first words.'
  else if M = ReplyAudioTones then
    Result := 'Reply audio: tones -- a short tone when a reply is done: yes, ' +
      'no, done, failed, needs you.'
  else
    Result := 'Reply audio: off. Choose a short tone, droid-style chatter or ' +
      'reading the reply aloud.';
end;

function ReplyAudioIsSound(const Mode: string): Boolean;
var
  M: string;
begin
  M := ReplyAudioMode(Mode);
  Result := (M = ReplyAudioTones) or (M = ReplyAudioDroid);
end;

function ReplyAudioNext(const Mode: string): string;
var
  M: string;
begin
  M := ReplyAudioMode(Mode);
  if M = ReplyAudioOff then Result := ReplyAudioTones
  else if M = ReplyAudioTones then Result := ReplyAudioDroid
  else if M = ReplyAudioDroid then Result := ReplyAudioRead
  else Result := ReplyAudioOff;
end;

function ReplyAudioLeaving(const Was, Now_: string): TReplyAudioLeave;
var
  W, N: string;
begin
  W := ReplyAudioMode(Was);
  N := ReplyAudioMode(Now_);
  Result.StopReading := (W = ReplyAudioRead) and (N <> ReplyAudioRead);
  Result.CancelSounds := ReplyAudioIsSound(W) and (N <> W);
end;

procedure VoicePhaseText(Active: Boolean; const Phase: string;
  out Caption, Hint: string);
const
  What = 'Voice conversation: ';
begin
  if not Active then
  begin
    Caption := 'Voice';
    Hint := What + 'talk, and a pause sends what you said; the reply is read ' +
      'aloud, then it listens again. Press again to end it.';
  end
  else if Phase = VoicePhaseListen then
  begin
    Caption := 'Listening';
    Hint := What + 'listening. Say something, and pause when you are done. ' +
      'Press to end it.';
  end
  else if Phase = VoicePhaseHear then
  begin
    Caption := 'Hearing you';
    Hint := What + 'hearing you. A pause sends it. Press to end it.';
  end
  else if Phase = VoicePhaseWrite then
  begin
    Caption := 'Writing it down';
    Hint := What + 'writing it down. Press to end it.';
  end
  else if Phase = VoicePhaseThink then
  begin
    Caption := 'Thinking';
    Hint := What + 'thinking. PasClaw is answering. Press to end it.';
  end
  else if Phase = VoicePhaseSpeak then
  begin
    Caption := 'Speaking';
    Hint := What + 'speaking. Press to stop reading and listen again.';
  end
  else
  begin
    Caption := 'Voice';
    Hint := What + 'on. Press to end it.';
  end;
end;

function VoicePhaseTint(Active: Boolean; const Phase: string): TVoiceTint;
begin
  if not Active then
    Result := vtNone
  else if Phase = VoicePhaseHear then
    Result := vtOk
  else if (Phase = VoicePhaseWrite) or (Phase = VoicePhaseThink) then
    Result := vtWarn
  else
    Result := vtAccent;
end;

function VoiceHeardNext(Failed, StillOn: Boolean; const Words: string;
  ChatChanged, Sending: Boolean): TVoiceHeardNext;
begin
  if Failed then Result := vhEnd
  else if not StillOn then Result := vhNothing
  else if Trim(Words) = '' then Result := vhListen
  else if ChatChanged then Result := vhNotSent
  else if Sending then Result := vhWait
  else Result := vhSend;
end;

function VoiceTalkSays(const Phase, Reply: string; Failed, Aborted,
  ChatChanged: Boolean): string;
begin
  Result := '';
  if (Phase <> VoicePhaseThink) or Failed or Aborted or ChatChanged then Exit;
  Result := VoiceLastSaid(Reply);
end;

function VoiceTurnSound(const Mode: string; Failed, Aborted, Asking,
  VoiceOn: Boolean; out Kind: string): Boolean;
begin
  Kind := '';
  Result := False;
  if not ReplyAudioIsSound(Mode) then Exit;
  if Aborted and not Failed then Exit;      { stopped: they know }
  if VoiceOn then Exit;                     { the conversation reads it }
  if Failed then Kind := 'error'
  else if Asking then Kind := 'question'
  else Kind := 'done';
  Result := True;
end;

function VoiceSoundsEvent(const Kind: string; Failed, Asking: Boolean): string;
begin
  if (Kind = 'error') and Failed then
    Result := 'on_failed'
  else if (Kind = 'question') and Asking then
    Result := 'on_ask'
  else
    Result := 'on_reply';
end;

function VoiceSoundsEventOn(const Event: string; OnReply, OnAsk,
  OnFailed: Boolean): Boolean;
begin
  if Event = 'on_failed' then Result := OnFailed
  else if Event = 'on_ask' then Result := OnAsk
  else Result := OnReply;
end;

{ percent-encoded UTF-8: letters, digits and - _ . ~ stay }
function VoiceUrlEncode(const S: string): string;
const
  Hex: array[0..15] of Char = ('0', '1', '2', '3', '4', '5', '6', '7', '8', '9',
    'A', 'B', 'C', 'D', 'E', 'F');
var
  U: UTF8String;
  I: Integer;
  B: Byte;
begin
  Result := '';
  U := UTF8String(S);
  for I := 1 to Length(U) do
  begin
    B := Ord(U[I]);
    if ((B >= Ord('A')) and (B <= Ord('Z'))) or ((B >= Ord('a')) and (B <= Ord('z'))) or
       ((B >= Ord('0')) and (B <= Ord('9'))) or (B = Ord('-')) or (B = Ord('_')) or
       (B = Ord('.')) or (B = Ord('~')) then
      Result := Result + Char(B)
    else
      Result := Result + '%' + Hex[B shr 4] + Hex[B and 15];
  end;
end;

{ the first Max characters, never half of one }
function VoiceFirstChars(const S: string; Max: Integer): string;
{$IFDEF FPC}
var
  I, N: Integer;
{$ENDIF}
begin
  {$IFDEF FPC}
  { bytes of UTF-8: count the ones that start a character }
  N := 0;
  I := 1;
  while I <= Length(S) do
  begin
    if (Ord(S[I]) and $C0) <> $80 then
    begin
      if N = Max then Break;
      Inc(N);
    end;
    Inc(I);
  end;
  Result := Copy(S, 1, I - 1);
  {$ELSE}
  Result := Copy(S, 1, Max);
  { not the first half of a pair }
  if (Result <> '') and (Result[Length(Result)] >= #$D800) and
     (Result[Length(Result)] <= #$DBFF) then
    SetLength(Result, Length(Result) - 1);
  {$ENDIF}
end;

function VoiceSoundsPath(const Kind, Mode, Say: string; OlderGateway: Boolean): string;
begin
  Result := '/v1/sounds/' + VoiceUrlEncode(Kind) + '?style=' +
    VoiceSoundsStyleParam(Mode, OlderGateway);
  if (VoiceSoundsStyle(Mode) = VoiceSoundsDroid) and (Say <> '') then
    Result := Result + '&text=' + VoiceUrlEncode(VoiceFirstChars(Say, 300));
end;

function VoiceTurnReads(const Mode: string; Failed, Aborted, NewerTurn,
  VoiceOn: Boolean): Boolean;
begin
  Result := (ReplyAudioMode(Mode) = ReplyAudioRead) and not Failed and
    not Aborted and not NewerTurn and not VoiceOn;
end;

function VoiceRowFit(Room, Gap, HintMin: Integer;
  const Wide, Slim: array of Integer): TVoiceRowFit;
var
  I, N, Have, Want: Integer;
begin
  N := Length(Wide);
  SetLength(Result.Slim, N);
  Result.Used := 0;
  for I := 0 to N - 1 do
  begin
    Result.Slim[I] := False;
    Inc(Result.Used, Wide[I]);
    if I > 0 then Inc(Result.Used, Gap);
  end;
  I := N - 1;
  while (Result.Used > Room) and (I >= 0) do
  begin
    if (I <= High(Slim)) and (Slim[I] < Wide[I]) then
    begin
      Result.Slim[I] := True;
      Dec(Result.Used, Wide[I] - Slim[I]);
    end;
    Dec(I);
  end;
  SetLength(Result.Width, N);
  for I := 0 to N - 1 do
    if Result.Slim[I] then Result.Width[I] := Slim[I] else Result.Width[I] := Wide[I];
  if (Result.Used > Room) and (N > 0) then
  begin
    { still too many: each keeps its share of what there is }
    Have := Room - (N - 1) * Gap;
    if Have < 0 then Have := 0;
    Want := Result.Used - (N - 1) * Gap;
    Result.Used := (N - 1) * Gap;
    for I := 0 to N - 1 do
    begin
      if Want > 0 then Result.Width[I] := (Result.Width[I] * Have) div Want
      else Result.Width[I] := 0;
      Inc(Result.Used, Result.Width[I]);
    end;
  end;
  Result.HintRoom := Room - Result.Used - Gap;
  if Result.HintRoom < HintMin then Result.HintRoom := 0;
end;

{ ---- TVoiceTalk ---- }

destructor TVoiceTalk.Destroy;
begin
  Stop;
  inherited Destroy;
end;

function TVoiceTalk.Start(const TestWav: string; out Err: string): Boolean;
var
  Ok: Boolean;
begin
  Err := '';
  if FOn then Exit(True);
  FMic := TVoiceMic.Create;
  if TestWav <> '' then
    Ok := FMic.StartFile(TestWav, VoiceTestGapMs, Err)
  else
    Ok := FMic.Start(VoiceRate, Err);
  if not Ok then
  begin
    FreeAndNil(FMic);
    Exit(False);
  end;
  FEar := TVoiceListener.Create(FMic.Rate);
  FOn := True;
  Inc(FSeq);
  FPhase := VoicePhaseListen;
  Result := True;
end;

procedure TVoiceTalk.Stop;
begin
  if not FOn and (FMic = nil) then Exit;
  FOn := False;
  Inc(FSeq);
  if FMic <> nil then
  try
    FMic.Stop;
  except
    { a microphone that will not close is no reason to fail the click }
  end;
  FreeAndNil(FMic);
  FreeAndNil(FEar);
  FPhase := '';
end;

function TVoiceTalk.Press: TVoicePress;
begin
  if not FOn then Result := vpStart
  else if FPhase = VoicePhaseSpeak then Result := vpStopReading
  else Result := vpEnd;
end;

procedure TVoiceTalk.StopReading;
begin
  if not FOn then Exit;
  Inc(FSeq);
  FPhase := VoicePhaseListen;
end;

procedure TVoiceTalk.SetPhase(const Phase: string);
begin
  if FOn then FPhase := Phase;
end;

function TVoiceTalk.Step(const Got: TVoiceSamples; N: Integer;
  ReadingNow: Boolean; out Wav: TBytes): TVoiceTickResult;
var
  Heard: TVoiceSamples;
begin
  Result := vtkNone;
  { the reading ended (or was stopped from elsewhere): listen again }
  if (FPhase = VoicePhaseSpeak) and not ReadingNow then
  begin
    FPhase := VoicePhaseListen;
    Result := vtkPhase;
  end;
  { what came while it was busy was read off the microphone and dropped }
  if (N = 0) or not ((FPhase = VoicePhaseListen) or (FPhase = VoicePhaseHear)) then
    Exit;
  case FEar.Feed(Got, N) of
    veStarted:
      begin
        FPhase := VoicePhaseHear;
        Result := vtkPhase;
      end;
    veTooShort:
      begin
        FPhase := VoicePhaseListen;
        Result := vtkPhase;
      end;
    veEnded:
      begin
        Heard := FEar.TakeHeard;
        Wav := VoiceWav(Heard, Length(Heard), FEar.Rate);
        FPhase := VoicePhaseWrite;
        Result := vtkHeard;
      end;
  end;
end;

function TVoiceTalk.Tick(ReadingNow: Boolean; out Wav: TBytes): TVoiceTickResult;
var
  Got: TVoiceSamples;
  N: Integer;
begin
  SetLength(Wav, 0);
  Result := vtkNone;
  if not FOn or (FMic = nil) or (FEar = nil) then Exit;
  { always read, so what came while it was busy is not heard later }
  N := FMic.Read(Got);
  Result := Step(Got, N, ReadingNow, Wav);
end;

function TVoiceTalk.TickAt(ElapsedMs: Int64; ReadingNow: Boolean;
  out Wav: TBytes): TVoiceTickResult;
var
  Got: TVoiceSamples;
  N: Integer;
begin
  SetLength(Wav, 0);
  Result := vtkNone;
  if not FOn or (FMic = nil) or (FEar = nil) then Exit;
  N := FMic.ReadAt(ElapsedMs, Got);
  Result := Step(Got, N, ReadingNow, Wav);
end;

destructor TVoiceMic.Destroy;
begin
  Stop;
  inherited;
end;

function TVoiceMic.Start(Rate: Integer; out Err: string): Boolean;
{$IFDEF VOICE_WIN}
const
  NBUF = 8;
var
  Fmt: TWaveFormatEx;
  R: MMRESULT;
  I, Bytes: Integer;
  Msg: array[0..255] of Char;
{$ENDIF}
begin
  Stop;
  Err := '';
  Result := False;
  if Rate <= 0 then Rate := VoiceRate;
  {$IFDEF VOICE_WIN}
  FillChar(Fmt, SizeOf(Fmt), 0);
  Fmt.wFormatTag := WAVE_FORMAT_PCM;
  Fmt.nChannels := 1;
  Fmt.nSamplesPerSec := Rate;
  Fmt.wBitsPerSample := 16;
  Fmt.nBlockAlign := 2;
  Fmt.nAvgBytesPerSec := Rate * 2;
  Fmt.cbSize := 0;
  FWave := 0;
  R := waveInOpen(@FWave, WAVE_MAPPER, @Fmt, 0, 0, CALLBACK_NULL);
  if R <> MMSYSERR_NOERROR then
  begin
    FillChar(Msg, SizeOf(Msg), 0);
    if waveInGetErrorText(R, @Msg[0], Length(Msg)) = MMSYSERR_NOERROR then
      Err := Trim(string(PChar(@Msg[0])))
    else
      Err := 'the microphone would not open (' + IntToStr(Integer(R)) + ')';
    if Err = '' then Err := 'the microphone would not open (' + IntToStr(Integer(R)) + ')';
    FWave := 0;
    Exit;
  end;
  Bytes := Rate * 2 * VoiceBlockMs div 1000;
  SetLength(FHdrs, NBUF);
  SetLength(FBufs, NBUF);
  for I := 0 to NBUF - 1 do
  begin
    SetLength(FBufs[I], Bytes);
    FillChar(FHdrs[I], SizeOf(TWaveHdr), 0);
    FHdrs[I].lpData := Pointer(@FBufs[I][0]);
    FHdrs[I].dwBufferLength := Bytes;
    waveInPrepareHeader(FWave, @FHdrs[I], SizeOf(TWaveHdr));
    waveInAddBuffer(FWave, @FHdrs[I], SizeOf(TWaveHdr));
  end;
  FNext := 0;
  R := waveInStart(FWave);
  if R <> MMSYSERR_NOERROR then
  begin
    Err := 'the microphone would not start (' + IntToStr(Integer(R)) + ')';
    FActive := True;     { so Stop lets the buffers go }
    Stop;
    Exit;
  end;
  FRate := Rate;
  FActive := True;
  Result := True;
  {$ELSE}
  Err := 'a voice conversation listens with Windows'' microphone; on this ' +
    'platform, use the Mic button';
  {$ENDIF}
end;

function TVoiceMic.StartFile(const FileName: string; GapMs: Integer;
  out Err: string): Boolean;
var
  F: TFileStream;
  Data: TBytes;
  R: Integer;
begin
  Stop;
  Result := False;
  Err := '';
  try
    F := TFileStream.Create(FileName, fmOpenRead or fmShareDenyNone);
    try
      SetLength(Data, F.Size);
      if Length(Data) > 0 then F.ReadBuffer(Data[0], Length(Data));
    finally
      F.Free;
    end;
  except
    on E: Exception do
    begin
      Err := E.Message;
      Exit;
    end;
  end;
  if not VoiceReadWav(Data, FFile, R, Err) then Exit;
  FRate := R;
  FFileGapMs := GapMs;
  FStarted := Now;
  FDoneTo := 0;
  FActive := True;
  Result := True;
end;

procedure TVoiceMic.Stop;
{$IFDEF VOICE_WIN}
var
  I: Integer;
{$ENDIF}
begin
  {$IFDEF VOICE_WIN}
  if FWave <> 0 then
  begin
    waveInReset(FWave);     { hands every buffer back }
    for I := 0 to High(FHdrs) do
      waveInUnprepareHeader(FWave, @FHdrs[I], SizeOf(TWaveHdr));
    waveInClose(FWave);
    FWave := 0;
  end;
  SetLength(FHdrs, 0);
  SetLength(FBufs, 0);
  {$ENDIF}
  SetLength(FFile, 0);
  FActive := False;
end;

function TVoiceMic.FileSamplesTo(Upto: Int64; out Samples: TVoiceSamples): Integer;
var
  Cycle, Pos_: Int64;
  I, N: Integer;
begin
  SetLength(Samples, 0);
  Result := 0;
  if Upto <= FDoneTo then Exit;
  N := Integer(Upto - FDoneTo);
  SetLength(Samples, N);
  Cycle := Length(FFile) + Int64(FFileGapMs) * FRate div 1000;
  if Cycle <= 0 then Cycle := 1;
  for I := 0 to N - 1 do
  begin
    Pos_ := (FDoneTo + I) mod Cycle;
    if Pos_ < Length(FFile) then
      Samples[I] := FFile[Pos_]
    else
      Samples[I] := 0;
  end;
  FDoneTo := Upto;
  Result := N;
end;

function TVoiceMic.ReadAt(ElapsedMs: Int64; out Samples: TVoiceSamples): Integer;
begin
  SetLength(Samples, 0);
  Result := 0;
  if not FActive or (Length(FFile) = 0) then Exit;
  Result := FileSamplesTo(ElapsedMs * FRate div 1000, Samples);
end;

function TVoiceMic.Read(out Samples: TVoiceSamples): Integer;
{$IFDEF VOICE_WIN}
var
  Got, Total: Integer;
{$ENDIF}
begin
  SetLength(Samples, 0);
  Result := 0;
  if not FActive then Exit;
  if Length(FFile) > 0 then
  begin
    Result := ReadAt(MilliSecondsBetween(Now, FStarted), Samples);
    Exit;
  end;
  {$IFDEF VOICE_WIN}
  Total := 0;
  { the buffers come back in the order they were added }
  while (Length(FHdrs) > 0) and ((FHdrs[FNext].dwFlags and WHDR_DONE) <> 0) do
  begin
    Got := FHdrs[FNext].dwBytesRecorded div 2;
    if Got > 0 then
    begin
      SetLength(Samples, Total + Got);
      Move(FBufs[FNext][0], Samples[Total], Got * 2);
      Inc(Total, Got);
    end;
    waveInUnprepareHeader(FWave, @FHdrs[FNext], SizeOf(TWaveHdr));
    FHdrs[FNext].dwFlags := 0;
    FHdrs[FNext].dwBytesRecorded := 0;
    waveInPrepareHeader(FWave, @FHdrs[FNext], SizeOf(TWaveHdr));
    waveInAddBuffer(FWave, @FHdrs[FNext], SizeOf(TWaveHdr));
    FNext := (FNext + 1) mod Length(FHdrs);
  end;
  Result := Total;
  {$ENDIF}
end;

end.
