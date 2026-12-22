(*
  PasClaw.Sounds - short sounds that say what a reply means.

  Beeps with a meaning: a "yes" sound, a "no" sound, done, failed, needs you,
  warning, background job finished -- so a person half-listening knows how
  a turn went without the whole reply being read aloud. Optionally the
  sound is followed by a short chatter of the reply's first words.

  The chatter is PasTiny's TinyVoice (github.com/FMXExpress/PasTiny,
  delphi13/TinyVoice.pas), ported here: every letter is a short square-wave
  sound -- vowels a two-formant buzz, S/Z/C/X and F/H/V/J a hiss of noise,
  P/T/K/Q a click, B/D/G, M/N and L/R/W short buzzes, digits pitched buzzes,
  punctuation a pause -- with the pitch drifting down across the message.
  24 kHz, 8-bit, mono WAV. The earcons are made on the same synth.

  Two layers decide which sound a reply gets, both pure (ClassifyReply):
    1. what the client already knows, passed in: the turn failed (error),
       it waits on an approval or a question (question), a background job
       finished (background), a tool failed during the turn (warning; also
       seen from a "✗" result line in the text);
    2. a word scanner on the reply's final answer -- the text after the
       last tool line -- with a small table of cues (SoundCues) and a fixed
       order of stages. Nothing matched: done.

  The gateway serves it (GET /v1/sounds/<kind>, POST /v1/sounds/classify)
  and the "beeps" voice engine (PasClaw.TTS) speaks with it.
*)
unit PasClaw.Sounds;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

type
  TSoundKind = (skDone, skYes, skNo, skError, skQuestion, skWarning, skBackground);
  (* ssTones: the earcon alone. ssDroid ("Droid"): the earcon, then a
     chatter of the text (when there is one). *)
  TSoundStyle = (ssTones, ssDroid);

  (* What the client knows about the turn; each one outranks the words. *)
  TSoundSignals = record
    Failed:     Boolean;   { the turn failed }
    Asking:     Boolean;   { it waits on an approval or a question }
    ToolFailed: Boolean;   { a tool failed during the turn }
    Background: Boolean;   { a background job finished }
  end;

const
  SoundRate        = 24000;
  SoundChatterMs   = 1500;    { the chatter after an earcon: at most this }
  SoundMaxText     = 300;     { characters a route takes for the chatter }
  SoundStyleTones  = 'tones';
  SoundStyleDroid  = 'droid';
  (* What the Droid style was called before; still read wherever a style
     is (config.json, ?style=), never written. SoundStyleOf is the one
     place that knows it. *)
  SoundStyleLegacyAlias = 'r2';

function SoundKindName(K: TSoundKind): string;
function SoundKindOf(const Name: string; out K: TSoundKind): Boolean;
function SoundStyleName(S: TSoundStyle): string;
(* A style by name, any case; the Droid style's older name is taken too. *)
function SoundStyleOf(const Name: string; out S: TSoundStyle): Boolean;
(* A stored style as it is written now: 'tones' or 'droid' (the older name
   for it included), and 'tones' for anything else. *)
function SoundStyleCanonical(const Name: string): string;

(* The WAV: the earcon for Kind, then (ssDroid, Text not empty) the chatter of
   Text's first words, capped at SoundChatterMs. Same input, same bytes. *)
procedure RenderSound(Kind: TSoundKind; const Text: string; Style: TSoundStyle;
  Wave: TStream);
(* TinyVoice's chatter alone, for Text's first words (MaxMs; 0 = all). *)
procedure RenderChatter(const Text: string; MaxMs: Integer; Wave: TStream);

(* The reply after its last tool line ("⏺" call, "⎿" result, "✗" error),
   and whether any tool line in it is a failure. *)
function SoundFinalAnswer(const Text: string; out ToolFailed: Boolean): string;
(* The word scanner on its own, on a final answer. *)
function ScanReplyWords(const Answer: string): TSoundKind;
(* Both layers: the signals first, then the words of the final answer. *)
function ClassifyReply(const Text: string; const Signals: TSoundSignals): TSoundKind; overload;
function ClassifyReply(const Text: string): TSoundKind; overload;
(* A final answer as plain words for the chatter: no code, no markdown
   marks, one line, at most MaxChars. *)
function SoundSayText(const Answer: string; MaxChars: Integer): string;

implementation

const
  {$IFDEF FPC}
  SND_CALL   = #$E2#$8F#$BA;   { U+23FA, the tool call line }
  SND_RESULT = #$E2#$8E#$BF;   { U+23BF, the tool result line }
  SND_ERR    = #$E2#$9C#$97;   { U+2717, a failed tool }
  SND_RSQUO  = #$E2#$80#$99;   { U+2019, a typographic apostrophe }
  {$ELSE}
  SND_CALL   = #$23FA;
  SND_RESULT = #$23BF;
  SND_ERR    = #$2717;
  SND_RSQUO  = #$2019;
  {$ENDIF}

const
  KindNames: array[TSoundKind] of string =
    ('done', 'yes', 'no', 'error', 'question', 'warning', 'background');
  StyleNames: array[TSoundStyle] of string = (SoundStyleTones, SoundStyleDroid);

function SoundKindName(K: TSoundKind): string;
begin
  Result := KindNames[K];
end;

function SoundKindOf(const Name: string; out K: TSoundKind): Boolean;
var
  I: TSoundKind;
begin
  Result := False;
  K := skDone;
  for I := Low(TSoundKind) to High(TSoundKind) do
    if SameText(Trim(Name), KindNames[I]) then
    begin
      K := I;
      Exit(True);
    end;
end;

function SoundStyleName(S: TSoundStyle): string;
begin
  Result := StyleNames[S];
end;

function SoundStyleOf(const Name: string; out S: TSoundStyle): Boolean;
var
  I: TSoundStyle;
begin
  Result := False;
  S := ssTones;
  for I := Low(TSoundStyle) to High(TSoundStyle) do
    if SameText(Trim(Name), StyleNames[I]) then
    begin
      S := I;
      Exit(True);
    end;
  if SameText(Trim(Name), SoundStyleLegacyAlias) then
  begin
    S := ssDroid;
    Result := True;
  end;
end;

function SoundStyleCanonical(const Name: string): string;
var
  S: TSoundStyle;
begin
  SoundStyleOf(Name, S);
  Result := StyleNames[S];
end;

{ ---------------- the synth ---------------- }

type
  TSynth = class
  private
    FBuf: TBytes;
    FCount: Integer;
    FLimit: Integer;
    FPhase: Integer;
    FNoise: Cardinal;
    procedure Put(V: Integer);
  public
    Shift: Integer;   { TinyVoice's pitch, in percent }
    Level: Integer;   { the square wave's height around 128 }
    constructor Create;
    procedure Rest(Ms: Integer);
    (* TinyVoice's Tone: Ms milliseconds of a square wave at Hz (0 = quiet) *)
    procedure Tone(Hz, Ms: Integer);
    procedure Buzz(F1, F2, Ms: Integer);
    procedure Hiss(Ms: Integer);
    (* an earcon's note: Hz0 gliding to Hz1, with a short rise and fall so
       it does not click; Warble adds a wobble of Vib Hz, VibHz a second *)
    procedure Warble(Hz0, Hz1, Ms, Vib, VibHz: Integer);
    procedure Note(Hz0, Hz1, Ms: Integer);
    (* an earcon's buzz: TinyVoice's two alternating tones, faded likewise *)
    procedure Growl(F1, F2, Ms: Integer);
    procedure WriteWav(Wave: TStream);
    property Count: Integer read FCount;
    property Limit: Integer read FLimit write FLimit;
  end;

constructor TSynth.Create;
begin
  inherited Create;
  FLimit := MaxInt;
  FNoise := 173;
  Shift := 115;
  Level := 28;
end;

procedure TSynth.Put(V: Integer);
begin
  if FCount >= FLimit then Exit;
  if V < 0 then V := 0;
  if V > 255 then V := 255;
  if FCount >= Length(FBuf) then
    SetLength(FBuf, FCount + SoundRate);
  FBuf[FCount] := Byte(V);
  Inc(FCount);
end;

procedure TSynth.Rest(Ms: Integer);
var
  I: Integer;
begin
  for I := 1 to Ms * (SoundRate div 1000) do Put(128);
end;

procedure TSynth.Tone(Hz, Ms: Integer);
var
  I: Integer;
begin
  for I := 1 to Ms * (SoundRate div 1000) do
  begin
    FPhase := (FPhase + Hz) mod SoundRate;
    if Hz = 0 then Put(128)
    else if FPhase < SoundRate div 2 then Put(128 + Level)
    else Put(128 - Level);
  end;
end;

procedure TSynth.Buzz(F1, F2, Ms: Integer);
begin
  while Ms > 0 do
  begin
    Tone(F1 * Shift div 100, 2);
    Tone(F2 * Shift div 100, 2);
    Dec(Ms, 4);
  end;
end;

procedure TSynth.Hiss(Ms: Integer);
begin
  while Ms > 0 do
  begin
    FNoise := FNoise xor (FNoise shl 13);
    FNoise := FNoise xor (FNoise shr 17);
    FNoise := FNoise xor (FNoise shl 5);
    Tone(2500 + Integer(FNoise mod 4500), 1);
    Dec(Ms);
  end;
end;

{ the height of sample I of N: up over 3 ms, down over the last 10 }
function Envelope(Level, I, N: Integer): Integer;
const
  Up = 3 * (SoundRate div 1000);
  Down = 10 * (SoundRate div 1000);
begin
  Result := Level;
  if I < Up then Result := Level * I div Up;
  if N - I < Down then Result := Result * (N - I) div Down;
end;

procedure TSynth.Note(Hz0, Hz1, Ms: Integer);
begin
  Warble(Hz0, Hz1, Ms, 0, 0);
end;

procedure TSynth.Warble(Hz0, Hz1, Ms, Vib, VibHz: Integer);
var
  I, N, Hz, A, Tri, P: Integer;
begin
  N := Ms * (SoundRate div 1000);
  for I := 0 to N - 1 do
  begin
    Hz := Hz0 + (Hz1 - Hz0) * I div N;
    if (Vib > 0) and (VibHz > 0) then
    begin
      { a triangle, -Vib .. +Vib, VibHz times a second }
      P := (I * VibHz) mod SoundRate;
      Tri := 4 * Vib * P div SoundRate;          { 0 .. 4*Vib }
      if Tri > 2 * Vib then Tri := 4 * Vib - Tri; { 0 .. 2*Vib .. 0 }
      Hz := Hz + Tri - Vib;
    end;
    FPhase := (FPhase + Hz) mod SoundRate;
    A := Envelope(Level, I, N);
    if FPhase < SoundRate div 2 then Put(128 + A) else Put(128 - A);
  end;
end;

procedure TSynth.Growl(F1, F2, Ms: Integer);
var
  I, N, Hz, A: Integer;
begin
  N := Ms * (SoundRate div 1000);
  for I := 0 to N - 1 do
  begin
    { 2 ms of each, as TinyVoice's Buzz }
    if (I div (2 * (SoundRate div 1000))) mod 2 = 0 then Hz := F1 else Hz := F2;
    FPhase := (FPhase + Hz) mod SoundRate;
    A := Envelope(Level, I, N);
    if FPhase < SoundRate div 2 then Put(128 + A) else Put(128 - A);
  end;
end;

procedure TSynth.WriteWav(Wave: TStream);

  procedure Tag(const S: AnsiString);
  begin
    Wave.WriteBuffer(S[1], 4);
  end;

  procedure Number(Value: Cardinal; Bytes: Integer);
  var
    B: Byte;
  begin
    while Bytes > 0 do
    begin
      B := Byte(Value and 255);
      Wave.WriteBuffer(B, 1);
      Value := Value shr 8;
      Dec(Bytes);
    end;
  end;

begin
  Tag('RIFF'); Number(Cardinal(36 + FCount), 4); Tag('WAVE'); Tag('fmt ');
  Number(16, 4); Number(1, 2); Number(1, 2); Number(SoundRate, 4);
  Number(SoundRate, 4); Number(1, 2); Number(8, 2);
  Tag('data'); Number(Cardinal(FCount), 4);
  if FCount > 0 then Wave.WriteBuffer(FBuf[0], FCount);
end;

{ ---------------- the earcons ----------------
  Each is short and has its own shape, so they tell apart by ear:
    yes         two rising notes, the second gliding up
    no          two falling notes, the second gliding down
    done        three rising notes
    error       a low double buzz, the second lower
    question    a warble rising from low to high, ending on a high note
    warning     a quick wobble between two notes
    background  done, an octave-ish lower and quieter }

procedure Earcon(S: TSynth; Kind: TSoundKind);
begin
  S.Level := 40;
  case Kind of
    skYes:
      begin
        S.Note(880, 880, 80); S.Rest(30); S.Note(1320, 1560, 120);
      end;
    skNo:
      begin
        S.Note(700, 700, 110); S.Rest(35); S.Note(440, 330, 180);
      end;
    skDone:
      begin
        S.Note(660, 660, 70); S.Rest(25); S.Note(880, 880, 70); S.Rest(25);
        S.Note(1320, 1400, 150);
      end;
    skError:
      begin
        S.Level := 44;
        S.Growl(150, 190, 150); S.Rest(70); S.Growl(110, 140, 190);
      end;
    skQuestion:
      begin
        S.Warble(500, 1300, 280, 90, 22); S.Note(1500, 1700, 90);
      end;
    skWarning:
      begin
        S.Note(1000, 1000, 35); S.Note(750, 750, 35); S.Note(1000, 1000, 35);
        S.Note(750, 750, 35); S.Note(1000, 1000, 35); S.Note(750, 750, 35);
        S.Note(1000, 1000, 35); S.Note(750, 750, 35);
      end;
    skBackground:
      begin
        S.Level := 20;
        S.Note(523, 523, 70); S.Rest(25); S.Note(659, 659, 70); S.Rest(25);
        S.Note(784, 830, 150);
      end;
  end;
  S.Level := 28;
end;

{ ---------------- the chatter (TinyVoice) ---------------- }

function IsAsciiLetterOrDigit(C: Char): Boolean;
begin
  Result := CharInSet(C, ['A'..'Z', 'a'..'z', '0'..'9']);
end;

{ how long TinyVoice makes a character, in ms (0: not voiced) }
function CharMs(C: Char): Integer;
begin
  if Ord(C) >= 128 then Exit(0);
  case UpCase(C) of
    'A', 'O': Result := 64;
    'E', 'U': Result := 56;
    'I', 'Y': Result := 52;
    'S', 'Z', 'C', 'X': Result := 46;
    'F', 'H', 'V', 'J': Result := 30;
    'P', 'T', 'K', 'Q': Result := 20;
    'B', 'D', 'G': Result := 22;
    'M', 'N': Result := 40;
    'L', 'R', 'W': Result := 36;
    ' ': Result := 45;
    ',', '-': Result := 110;
    '.', '!', '?', ':': Result := 200;
    '0'..'9': Result := 72;
  else
    Result := 20;
  end;
end;

{ the start of Text that fits in MaxMs, cut at a word when it can be }
function ChatterCut(const Text: string; MaxMs: Integer): string;
var
  I, Ms, LastSpace: Integer;
begin
  Result := Text;
  if MaxMs <= 0 then Exit;
  Ms := 0;
  LastSpace := 0;
  for I := 1 to Length(Text) do
  begin
    if Text[I] = ' ' then LastSpace := I;
    Inc(Ms, CharMs(Text[I]));
    if Ms > MaxMs then
    begin
      if LastSpace > 1 then Result := Copy(Text, 1, LastSpace - 1)
      else Result := Copy(Text, 1, I - 1);
      Break;
    end;
  end;
  { no pause to end on }
  while (Result <> '') and not IsAsciiLetterOrDigit(Result[Length(Result)]) do
    SetLength(Result, Length(Result) - 1);
end;

procedure Chatter(S: TSynth; const Answer: string);
var
  I, Freq: Integer;
begin
  S.Shift := 115;
  S.Level := 28;
  for I := 1 to Length(Answer) do
  begin
    if (I = 1) or (Answer[I-1] = ' ') then
      S.Shift := 115 - 30 * (I-1) div (Length(Answer)+1);
    if Ord(Answer[I]) >= 128 then Continue;
    case UpCase(Answer[I]) of
      'A': S.Buzz(730, 1090, 64);
      'E': S.Buzz(530, 1840, 56);
      'I','Y': S.Buzz(300, 2290, 52);
      'O': S.Buzz(570, 840, 64);
      'U': S.Buzz(320, 870, 56);
      'S','Z','C','X': S.Hiss(46);
      'F','H','V','J': S.Hiss(30);
      'P','T','K','Q': begin S.Tone(3200, 2); S.Tone(0, 18) end;
      'B','D','G': begin S.Buzz(180, 260, 12); S.Tone(0, 10) end;
      'M','N': S.Buzz(210, 300, 40);
      'L','R','W': S.Buzz(400, 1100, 36);
      ' ': S.Tone(0, 45);
      ',','-': S.Tone(0, 110);
      '.','!','?',':': S.Tone(0, 200);
      '0'..'9':
        begin
          Freq := Ord(Answer[I]) - Ord('0');
          S.Buzz(420 + Freq*60, 900 + Freq*90, 70);
        end;
    else
      S.Tone(0, 20);
    end;
  end;
end;

procedure RenderChatter(const Text: string; MaxMs: Integer; Wave: TStream);
var
  S: TSynth;
begin
  S := TSynth.Create;
  try
    if MaxMs > 0 then S.Limit := (MaxMs + 50) * (SoundRate div 1000);
    Chatter(S, ChatterCut(Text, MaxMs));
    S.WriteWav(Wave);
  finally
    S.Free;
  end;
end;

procedure RenderSound(Kind: TSoundKind; const Text: string; Style: TSoundStyle;
  Wave: TStream);
var
  S: TSynth;
  Say: string;
  Start: Integer;
begin
  S := TSynth.Create;
  try
    Earcon(S, Kind);
    if Style = ssDroid then
    begin
      Say := ChatterCut(Copy(Text, 1, SoundMaxText), SoundChatterMs);
      if Say <> '' then
      begin
        S.Rest(110);
        Start := S.Count;
        S.Limit := Start + (SoundChatterMs + 50) * (SoundRate div 1000);
        Chatter(S, Say);
      end;
    end;
    S.WriteWav(Wave);
  finally
    S.Free;
  end;
end;

{ ---------------- what a reply means ---------------- }

function StartsWithStr(const S, Prefix: string): Boolean;
begin
  Result := (Length(S) >= Length(Prefix)) and (Copy(S, 1, Length(Prefix)) = Prefix);
end;

function SplitLines(const Text: string): TStringList;
begin
  Result := TStringList.Create;
  Result.Text := StringReplace(Text, #13#10, #10, [rfReplaceAll]);
end;

function SoundFinalAnswer(const Text: string; out ToolFailed: Boolean): string;
var
  L: TStringList;
  I, Last: Integer;
  T: string;
begin
  ToolFailed := False;
  L := SplitLines(Text);
  try
    Last := -1;
    for I := 0 to L.Count - 1 do
    begin
      T := TrimLeft(L[I]);
      if StartsWithStr(T, SND_CALL) or StartsWithStr(T, SND_RESULT) or StartsWithStr(T, SND_ERR) then
      begin
        Last := I;
        if StartsWithStr(T, SND_ERR) or
           (StartsWithStr(T, SND_RESULT) and StartsWithStr(TrimLeft(Copy(T, Length(SND_RESULT) + 1, MaxInt)), SND_ERR)) then
          ToolFailed := True;
      end;
    end;
    Result := '';
    for I := Last + 1 to L.Count - 1 do
      Result := Result + L[I] + #10;
    Result := Trim(Result);
  finally
    L.Free;
  end;
end;

{ the answer without fenced code blocks and inline code }
function WithoutCode(const Answer: string): string;
var
  L: TStringList;
  I, P, Q: Integer;
  T, Line: string;
  Fence: Boolean;
begin
  Result := '';
  Fence := False;
  L := SplitLines(Answer);
  try
    for I := 0 to L.Count - 1 do
    begin
      T := Trim(L[I]);
      if StartsWithStr(T, '```') or StartsWithStr(T, '~~~') then
      begin
        Fence := not Fence;
        Continue;
      end;
      if Fence then Continue;
      Line := L[I];
      { `code` spans }
      repeat
        P := Pos('`', Line);
        if P = 0 then Break;
        Q := Pos('`', Copy(Line, P + 1, MaxInt));
        if Q = 0 then Break;
        Line := Copy(Line, 1, P - 1) + ' ' + Copy(Line, P + Q + 1, MaxInt);
      until False;
      Result := Result + Line + #10;
    end;
  finally
    L.Free;
  end;
end;

type
  TWords = array of string;
  TSentences = array of TWords;

function IsWordChar(C: Char): Boolean;
begin
  Result := CharInSet(C, ['a'..'z', '0'..'9', '''']);
end;

(* The answer as sentences of lower-case words. A sentence ends at . ! or ?
   before a space or the end, and at every line's end. *)
function Sentences(const Answer: string): TSentences;
var
  S, W: string;
  I, N: Integer;
  Cur: TWords;
  Res: TSentences;

  procedure EndWord;
  begin
    while (W <> '') and (W[1] = '''') do Delete(W, 1, 1);
    while (W <> '') and (W[Length(W)] = '''') do SetLength(W, Length(W) - 1);
    if W <> '' then
    begin
      SetLength(Cur, Length(Cur) + 1);
      Cur[High(Cur)] := W;
    end;
    W := '';
  end;

  procedure EndSentence;
  begin
    EndWord;
    if Length(Cur) > 0 then
    begin
      SetLength(Res, Length(Res) + 1);
      Res[High(Res)] := Cur;
      Cur := nil;
    end;
  end;

begin
  Res := nil;
  Cur := nil;
  W := '';
  S := LowerCase(StringReplace(WithoutCode(Answer), SND_RSQUO, '''', [rfReplaceAll]));
  N := Length(S);
  for I := 1 to N do
  begin
    if IsWordChar(S[I]) then
      W := W + S[I]
    else if (S[I] = #10) or
            (CharInSet(S[I], ['.', '!', '?']) and ((I = N) or CharInSet(S[I + 1], [' ', #9, #10, #13]))) then
      EndSentence
    else
      EndWord;
  end;
  EndSentence;
  Result := Res;
end;

(* The cue table. Stage says when a cue is looked at; the stages run in
   order and the first that finds a cue decides:
     1 lead      the first word(s) of the reply: "Yes,", "No.", "Warning:"
     2 error     anywhere in the first or last sentence
     3 question  (no words: the answer ends with "?")
     4 warning   anywhere in the first or last sentence
     5 first     the first sentence; the earliest cue wins; a cue with
                 MaxPos only counts within the first MaxPos words
     6 last      the last sentence, likewise
   A cue of kind error, warning, done or yes after a negation ("no errors",
   "without any warnings", "didn't fail") does not count; a lead "no"
   before a problem word ("No errors found") is good news: done. *)
type
  TSoundCue = record
    Phrase: string;
    Kind:   TSoundKind;
    Stage:  Integer;
    MaxPos: Integer;   { 0 = anywhere }
  end;

const
  SoundCues: array[0..91] of TSoundCue = (
    { 1: lead }
    (Phrase: 'yes'; Kind: skYes; Stage: 1; MaxPos: 1),
    (Phrase: 'yep'; Kind: skYes; Stage: 1; MaxPos: 1),
    (Phrase: 'yeah'; Kind: skYes; Stage: 1; MaxPos: 1),
    (Phrase: 'yup'; Kind: skYes; Stage: 1; MaxPos: 1),
    (Phrase: 'sure'; Kind: skYes; Stage: 1; MaxPos: 1),
    (Phrase: 'correct'; Kind: skYes; Stage: 1; MaxPos: 1),
    (Phrase: 'absolutely'; Kind: skYes; Stage: 1; MaxPos: 1),
    (Phrase: 'indeed'; Kind: skYes; Stage: 1; MaxPos: 1),
    (Phrase: 'ok'; Kind: skYes; Stage: 1; MaxPos: 1),
    (Phrase: 'okay'; Kind: skYes; Stage: 1; MaxPos: 1),
    (Phrase: 'all good'; Kind: skYes; Stage: 1; MaxPos: 1),
    (Phrase: 'no'; Kind: skNo; Stage: 1; MaxPos: 1),
    (Phrase: 'nope'; Kind: skNo; Stage: 1; MaxPos: 1),
    (Phrase: 'nah'; Kind: skNo; Stage: 1; MaxPos: 1),
    (Phrase: 'warning'; Kind: skWarning; Stage: 1; MaxPos: 1),
    (Phrase: 'careful'; Kind: skWarning; Stage: 1; MaxPos: 1),
    (Phrase: 'caution'; Kind: skWarning; Stage: 1; MaxPos: 1),
    (Phrase: 'heads up'; Kind: skWarning; Stage: 1; MaxPos: 1),
    { 2: error }
    (Phrase: 'error'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'errors'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'failed'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'fail'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'fails'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'failing'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'failure'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'failures'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'couldn''t'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'couldnt'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'could not'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'cannot'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'can''t'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'cant'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'unable'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'exception'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'crash'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'crashed'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'crashes'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'broken'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'fatal'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'did not work'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'didn''t work'; Kind: skError; Stage: 2; MaxPos: 0),
    (Phrase: 'doesn''t work'; Kind: skError; Stage: 2; MaxPos: 0),
    { 4: warning }
    (Phrase: 'warning'; Kind: skWarning; Stage: 4; MaxPos: 0),
    (Phrase: 'warnings'; Kind: skWarning; Stage: 4; MaxPos: 0),
    (Phrase: 'careful'; Kind: skWarning; Stage: 4; MaxPos: 0),
    (Phrase: 'caution'; Kind: skWarning; Stage: 4; MaxPos: 0),
    (Phrase: 'beware'; Kind: skWarning; Stage: 4; MaxPos: 0),
    (Phrase: 'note that'; Kind: skWarning; Stage: 4; MaxPos: 0),
    (Phrase: 'be aware'; Kind: skWarning; Stage: 4; MaxPos: 0),
    (Phrase: 'keep in mind'; Kind: skWarning; Stage: 4; MaxPos: 0),
    (Phrase: 'however'; Kind: skWarning; Stage: 4; MaxPos: 0),
    { 5: the first sentence -- a refusal near its start, or good news }
    (Phrase: 'not'; Kind: skNo; Stage: 5; MaxPos: 5),
    (Phrase: 'don''t'; Kind: skNo; Stage: 5; MaxPos: 5),
    (Phrase: 'dont'; Kind: skNo; Stage: 5; MaxPos: 5),
    (Phrase: 'won''t'; Kind: skNo; Stage: 5; MaxPos: 5),
    (Phrase: 'isn''t'; Kind: skNo; Stage: 5; MaxPos: 5),
    (Phrase: 'isnt'; Kind: skNo; Stage: 5; MaxPos: 5),
    (Phrase: 'doesn''t'; Kind: skNo; Stage: 5; MaxPos: 5),
    (Phrase: 'doesnt'; Kind: skNo; Stage: 5; MaxPos: 5),
    (Phrase: 'aren''t'; Kind: skNo; Stage: 5; MaxPos: 5),
    (Phrase: 'wasn''t'; Kind: skNo; Stage: 5; MaxPos: 5),
    (Phrase: 'never'; Kind: skNo; Stage: 5; MaxPos: 5),
    (Phrase: 'denied'; Kind: skNo; Stage: 5; MaxPos: 0),
    (Phrase: 'refused'; Kind: skNo; Stage: 5; MaxPos: 0),
    (Phrase: 'declined'; Kind: skNo; Stage: 5; MaxPos: 0),
    (Phrase: 'yes'; Kind: skYes; Stage: 5; MaxPos: 0),
    (Phrase: 'done'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'finished'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'complete'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'completed'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'success'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'successful'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'successfully'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'succeeded'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'passed'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'passes'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'fixed'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'resolved'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'all set'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'ready'; Kind: skDone; Stage: 5; MaxPos: 0),
    (Phrase: 'works'; Kind: skDone; Stage: 5; MaxPos: 0),
    { 6: the last sentence -- good news }
    (Phrase: 'yes'; Kind: skYes; Stage: 6; MaxPos: 0),
    (Phrase: 'done'; Kind: skDone; Stage: 6; MaxPos: 0),
    (Phrase: 'finished'; Kind: skDone; Stage: 6; MaxPos: 0),
    (Phrase: 'complete'; Kind: skDone; Stage: 6; MaxPos: 0),
    (Phrase: 'completed'; Kind: skDone; Stage: 6; MaxPos: 0),
    (Phrase: 'success'; Kind: skDone; Stage: 6; MaxPos: 0),
    (Phrase: 'succeeded'; Kind: skDone; Stage: 6; MaxPos: 0),
    (Phrase: 'passed'; Kind: skDone; Stage: 6; MaxPos: 0),
    (Phrase: 'fixed'; Kind: skDone; Stage: 6; MaxPos: 0),
    (Phrase: 'all set'; Kind: skDone; Stage: 6; MaxPos: 0),
    (Phrase: 'ready'; Kind: skDone; Stage: 6; MaxPos: 0)
  );

  { what makes the cue after it not count ("no errors", "didn't fail") }
  Negations: array[0..14] of string = ('no', 'without', 'zero', '0', 'never',
    'none', 'not', 'didn''t', 'don''t', 'isn''t', 'wasn''t', 'aren''t',
    'won''t', 'doesn''t', 'nothing');
  { what a lead "no" is good news before: "No errors", "No problem" }
  Problems: array[0..11] of string = ('error', 'errors', 'issue', 'issues',
    'problem', 'problems', 'warning', 'warnings', 'failure', 'failures',
    'worries', 'changes');

function InList(const W: string; const L: array of string): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(L) do
    if L[I] = W then Exit(True);
  Result := False;
end;

function PhraseAt(const Words: TWords; At: Integer; const Phrase: TWords): Boolean;
var
  I: Integer;
begin
  Result := False;
  if At + Length(Phrase) > Length(Words) then Exit;
  for I := 0 to High(Phrase) do
    if Words[At + I] <> Phrase[I] then Exit;
  Result := True;
end;

function SplitPhrase(const P: string): TWords;
var
  L: TStringList;
  I: Integer;
begin
  Result := nil;
  L := TStringList.Create;
  try
    L.Delimiter := ' ';
    L.StrictDelimiter := True;
    L.DelimitedText := P;
    SetLength(Result, L.Count);
    for I := 0 to L.Count - 1 do Result[I] := L[I];
  finally
    L.Free;
  end;
end;

function Negated(const Words: TWords; At: Integer): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := At - 1 downto At - 3 do
    if (I >= 0) and InList(Words[I], Negations) then Exit(True);
end;

(* The earliest cue of Stage in Words; Pos is where it starts. *)
function FindCue(const Words: TWords; Stage: Integer; out Kind: TSoundKind;
  out At: Integer): Boolean;
var
  C, I: Integer;
  Ph: TWords;
begin
  Result := False;
  Kind := skDone;
  At := MaxInt;
  for C := 0 to High(SoundCues) do
  begin
    if SoundCues[C].Stage <> Stage then Continue;
    Ph := SplitPhrase(SoundCues[C].Phrase);
    for I := 0 to High(Words) do
    begin
      if I >= At then Break;
      if (SoundCues[C].MaxPos > 0) and (I >= SoundCues[C].MaxPos) then Break;
      if not PhraseAt(Words, I, Ph) then Continue;
      if (SoundCues[C].Kind <> skNo) and Negated(Words, I) then Continue;
      Kind := SoundCues[C].Kind;
      At := I;
      Result := True;
      Break;
    end;
  end;
end;

function EndsWithQuestion(const Answer: string): Boolean;
var
  S: string;
  N: Integer;
begin
  S := Trim(WithoutCode(Answer));
  N := Length(S);
  while (N > 0) and CharInSet(S[N], [' ', #9, #10, #13, '*', '_', '"', '''', ')', ']']) do Dec(N);
  Result := (N > 0) and (S[N] = '?');
end;

function ScanReplyWords(const Answer: string): TSoundKind;
var
  Sn: TSentences;
  First, Last: TWords;
  K: TSoundKind;
  At: Integer;
begin
  Result := skDone;
  Sn := Sentences(Answer);
  if Length(Sn) = 0 then Exit;
  First := Sn[0];
  Last := Sn[High(Sn)];
  { 1: lead }
  if FindCue(First, 1, K, At) then
  begin
    { "No errors", "No problem": good news }
    if (K = skNo) and (Length(First) > 1) and InList(First[1], Problems) then
      Exit(skDone);
    Exit(K);
  end;
  { 2: error }
  if FindCue(First, 2, K, At) or FindCue(Last, 2, K, At) then Exit(K);
  { 3: question }
  if EndsWithQuestion(Answer) then Exit(skQuestion);
  { 4: warning }
  if FindCue(First, 4, K, At) or FindCue(Last, 4, K, At) then Exit(K);
  { 5, 6: the first sentence, then the last }
  if FindCue(First, 5, K, At) then Exit(K);
  if FindCue(Last, 6, K, At) then Exit(K);
end;

function ClassifyReply(const Text: string; const Signals: TSoundSignals): TSoundKind;
var
  Answer: string;
  ToolFailed: Boolean;
begin
  if Signals.Failed then Exit(skError);
  if Signals.Asking then Exit(skQuestion);
  if Signals.Background then Exit(skBackground);
  Answer := SoundFinalAnswer(Text, ToolFailed);
  if Signals.ToolFailed or ToolFailed then Exit(skWarning);
  Result := ScanReplyWords(Answer);
end;

function ClassifyReply(const Text: string): TSoundKind;
var
  Sg: TSoundSignals;
begin
  Sg := Default(TSoundSignals);
  Result := ClassifyReply(Text, Sg);
end;

function SoundSayText(const Answer: string; MaxChars: Integer): string;
var
  S: string;
  I: Integer;
  C: Char;
  Space: Boolean;
begin
  S := WithoutCode(Answer);
  Result := '';
  Space := False;
  for I := 1 to Length(S) do
  begin
    C := S[I];
    if (C = #10) or (C = #13) then
    begin
      { a line's end is a pause, unless it had one }
      if (Result <> '') and not CharInSet(Result[Length(Result)], ['.', '!', '?', ':', ',']) then
        Result := Result + '.';
      Space := True;
      Continue;
    end;
    if CharInSet(C, ['#', '*', '_', '`', '>', '|', '[', ']', '(', ')', '~', '<', '{', '}', '=', '+', #9, ' ']) then
    begin
      Space := True;
      Continue;
    end;
    if Space and (Result <> '') then Result := Result + ' ';
    Space := False;
    Result := Result + C;
    if (MaxChars > 0) and (Length(Result) >= MaxChars) then Break;
  end;
  Result := Trim(Result);
end;

end.
