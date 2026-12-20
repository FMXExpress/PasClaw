(*
  PasClaw.ComputerUse.Act - computer use as it is done AT the machine with
  the screen: the hard floors, the pause when the person takes over, the
  person's say-so, and the action itself.

  The screen_* tools (PasClaw.Tools.ComputerUse) can work two screens:

    the gateway's own   the tool calls CUPerform here, in pasclaw.exe,
                        against this machine's TScreenBackend, and the
                        question goes to PasClaw's usual permission ask;
    a client's          a connected PasClaw Studio that offers its
                        computer gets the request over the desktop event
                        feed and calls CUPerformJSON here, in Studio,
                        against ITS machine's backend, asking the person
                        sitting at it (PasClaw.Desktop.Computer has the
                        round trip).

  Either way it is this code that decides and acts, so the rules are the
  same wherever the screen is. The gateway still checks what it can before
  it sends anything (the chords, the text, what the call says it types
  into: CUCheckChords, CUCheckText, LooksLikeCredentialPrompt), so a
  request that would be refused never leaves it; the computer that acts
  checks all of it again, with what only it can see (the focused window,
  the window under the pointer, the lock screen).

  Depends on nothing but the screen interface and the JSON and Base64
  helpers, so Studio links it as it is.
*)
unit PasClaw.ComputerUse.Act;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes,
  PasClaw.Platform.Screen;

const
  { between the chords of one screen_key call }
  KeyChordSettleMs = 120;
  CUMaxTypeChars   = 2000;
  CUMaxChords      = 8;
  CUDefaultQuietMs = 3000;

type
  TCUVerb = (cvCapture, cvWindows, cvRaise, cvMove, cvClick, cvScroll,
             cvType, cvKey);

  (* One thing to do, with every point already in SCREEN pixels of the
     machine that does it (the tools convert from the model's image pixels
     before this). *)
  TCURequest = record
    Verb: TCUVerb;
    Tool: string;            { the screen_* tool asking, for logs and the ask }
    ArgsJSON: string;        { the model's own arguments; the gateway's ask uses them }
    X, Y: Integer;           { move, click, scroll }
    Button: Integer;         { 1 left, 2 middle, 3 right }
    Count: Integer;          { 1, or 2 for a double click }
    DX, DY: Integer;         { scroll notches: DY > 0 down, DX > 0 right }
    HasRegion: Boolean;      { capture: a region rather than the whole screen }
    Region: TScreenRect;
    MaxEdge: Integer;        { capture: scale a longer side down to this; 0 never }
    QuietMs: Integer;        { the quiet period after the person moves the pointer }
    Text, Into: string;      { type }
    Keys: string;            { key: the chords as text, "ctrl+a ctrl+c" }
    WindowId: string;        { raise }
  end;

  TCUOutcome = record
    Done: Boolean;           { it was done; else Refusal or Err says why }
    Refusal: string;         { a refusal, as the tool's result }
    Err: string;             { an error, as the tool's error }
    ScrW, ScrH: Integer;     { capture: the screen's size }
    ImgW, ImgH: Integer;     { capture: the picture's size }
    ImageFile: string;       { capture: where the PNG is }
    HavePointer: Boolean;    { capture: where the pointer was, in screen pixels }
    Pointer: TScreenPoint;
    Wins: TScreenWindowArray;{ windows }
    Title: string;           { type: the window that had the keyboard }
  end;

  (* The person's say-so, asked where the screen is: the gateway's own
     permission question, or Studio's own on its computer. *)
  TCUAsker = class
  public
    (* What: "click the left button at (412, 300)", "take a screenshot of
       your whole screen". True = go ahead. Asked: a person was (or may
       have been) asked just now, so had a hand on the mouse. *)
    function Allow(const Req: TCURequest; const What: string;
      out Asked: Boolean; out Refusal: string): Boolean; virtual; abstract;
    (* Was the person asked about this call before it got here (the
       gateway's "ask" rule)? Then the pointer moved because they
       answered, and only its coming to rest is waited for. *)
    function AskedBefore(const Req: TCURequest): Boolean; virtual;
    (* Keys are being sent to the screen right now (On), or no longer.
       Called around the injection itself only -- not around the question
       or the wait before it -- so a client that ignores its own keyboard
       while the agent types (Studio's Esc-Esc stop) listens again for as
       long as the person is being asked. *)
    procedure Injecting(On: Boolean); virtual;
  end;

  { Told about every action done and every one refused. }
  TCULogProc = procedure(Warn: Boolean; const Line: string);

var
  CULog: TCULogProc = nil;

{ ---- the hard floors, pure: both ends check them ---- }

(* "ctrl+s", or a few presses separated by spaces ("ctrl+a ctrl+c"), as
   chords of known keys. False with Err for anything else: an unknown key
   name is refused, never passed on for the platform to make sense of. *)
function ParseKeyChords(const S: string; out Chords: TScreenChordArray;
  out Err: string): Boolean;

{ Is this chord one the agent never presses? Why says what it would do. }
function ChordIsHardFloor(const C: TScreenChord; out Why: string): Boolean;

{ The chord as text: "ctrl+shift+s". }
function ChordText(const C: TScreenChord): string;
function ChordsText(const Chords: TScreenChordArray): string;

{ Does this text (a window title, a description of what is being typed
  into) read like a password or sign-in prompt? }
function LooksLikeCredentialPrompt(const S: string): Boolean;

(* Is a window with this title one of PasClaw's own -- the web UI, the
   desktop, Studio, Studio's mini bar, Studio's "PasClaw is using this
   computer" strip -- where the agent's own questions are answered? *)
function IsOwnWindowTitle(const Title: string): Boolean;

const
  { The title of Studio's mini bar (studio/PasclawMini.pas), which floats
    over the screen the agent may be working: IsOwnWindowTitle answers
    True for it, so the agent cannot click, type or press keys in it. }
  STUDIO_MINI_BAR_TITLE = 'PasClaw mini bar';

(* True with the refusal when one of Chords is a hard floor. Tool names
   the tool for the log. *)
function CUCheckChords(const Tool: string; const Chords: TScreenChordArray;
  out Msg: string): Boolean;

{ screen_type's text: '' when it may be typed, else the error. }
function CUCheckText(const Text: string): string;

{ ---- doing it ---- }

(* Do Req on B. The floors, the pause on takeover, Asker, then the action,
   in the order the tools have always taken them. OutFile: where a capture
   writes its PNG. *)
function CUPerform(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  const OutFile: string): TCUOutcome;

{ Forget where the pointer was left. For tests, and for a new connection. }
procedure CUResetTakeover;

{ ---- on the wire: the request and its answer as JSON ---- }

function CUVerbName(V: TCUVerb): string;
function CUVerbOf(const S: string; out V: TCUVerb): Boolean;

(* Req as the "args" of a computer_request: screen pixels and the
   settings that decide on the far side (quiet_ms, max_edge). *)
function CURequestToJSON(const Req: TCURequest): string;
function CURequestFromJSON(const Verb, Tool, ArgsJSON: string;
  out Req: TCURequest; out Err: string): Boolean;

(* The outcome as the answer a client POSTs: {"ok":true,...}, with a
   capture's picture inline as Base64 ("image"). *)
function CUOutcomeToJSON(const O: TCUOutcome): string;
(* An answer back into an outcome. A picture is written to ImageFile
   (it must be a PNG, at most MaxBytes); False with Err when the answer
   cannot be read. *)
function CUOutcomeFromJSON(const Body, ImageFile: string; MaxBytes: Integer;
  out O: TCUOutcome; out Err: string): Boolean;

(* A client's whole job for one computer_request: read it, CUPerform it
   (a capture goes to TempFile, which is read back into the answer and
   deleted), and give back the answer to POST. *)
function CUPerformJSON(B: TScreenBackend; const Verb, Tool, ArgsJSON: string;
  Asker: TCUAsker; const TempFile: string): string;

implementation

uses
  SyncObjs, DateUtils,
  PasClaw.JSON,
  PasClaw.Crypto.HMAC;    { BytesToBase64 / Base64ToBytes }

function TCUAsker.AskedBefore(const Req: TCURequest): Boolean;
begin
  Result := False;
end;

procedure TCUAsker.Injecting(On: Boolean);
begin
end;

procedure Log(Warn: Boolean; const Line: string);
begin
  if Assigned(CULog) then
    try
      CULog(Warn, Line);
    except
    end;
end;

procedure Refused(const ToolName, Why: string);
begin
  Log(True, 'computer_use: ' + ToolName + ' refused: ' + Why);
end;

(* ======================================================================
   THE HARD FLOORS. DELIBERATELY NOT CONFIGURABLE.

   Everything in this section is refused whatever config.json, a
   permissions rule, "allow for this session" or the operator's own yes
   says. There is no setting for it and none should be added: a floor
   that a setting lifts is a default, and the point of these is that an
   agent that has been talked into something, or has simply misread the
   screen, still cannot do them.

     1. Key chords that close or quit things, or take the session away
        (HardFloorChords, and ctrl+alt+<function key>, which switches to
        another console on Linux).
     2. Typing into what looks like a password or sign-in prompt
        (CredentialFloor).
     3. Capturing or acting while the session is locked (LockedFloor).
     4. Clicking, typing or pressing keys in PasClaw's own windows
        (OwnWindowFloor) -- where the agent's own permission questions
        are answered and its own settings are changed. On a computer that
        Studio offers, that includes Studio itself and its strip.

   To change what is refused, change this code and its tests
   (src/tests/computer_use_tests.pas), in a commit that says why.
   ====================================================================== *)

type
  TFloorChord = record
    Mods: TScreenMods;
    Key:  string;
    Why:  string;
  end;

const
  { A chord is refused when it has the key and AT LEAST these modifiers:
    ctrl+shift+w closes a window just as ctrl+w closes a tab. }
  HardFloorChords: array[0..8] of TFloorChord = (
    (Mods: [smAlt];           Key: 'f4';        Why: 'closes the window'),
    (Mods: [smCtrl];          Key: 'f4';        Why: 'closes the tab or document'),
    (Mods: [smCtrl];          Key: 'w';         Why: 'closes the tab or window'),
    (Mods: [smCtrl];          Key: 'q';         Why: 'quits the application'),
    (Mods: [smSuper];         Key: 'q';         Why: 'quits the application'),
    (Mods: [smSuper];         Key: 'w';         Why: 'closes the window'),
    (Mods: [smCtrl, smAlt];   Key: 'delete';    Why: 'opens the system''s security screen or restarts the machine'),
    (Mods: [smCtrl, smAlt];   Key: 'backspace'; Why: 'kills the X session'),
    (Mods: [smSuper];         Key: 'l';         Why: 'locks the screen'));

function IsFunctionKey(const Key: string): Boolean;
begin
  Result := (Length(Key) >= 2) and (Key[1] = 'f') and
            (StrToIntDef(Copy(Key, 2, MaxInt), 0) >= 1);
end;

function ChordIsHardFloor(const C: TScreenChord; out Why: string): Boolean;
var
  i: Integer;
begin
  Why := '';
  for i := Low(HardFloorChords) to High(HardFloorChords) do
    if (C.Key = HardFloorChords[i].Key) and
       (HardFloorChords[i].Mods * C.Mods = HardFloorChords[i].Mods) then
    begin
      Why := HardFloorChords[i].Why;
      Exit(True);
    end;
  if ([smCtrl, smAlt] * C.Mods = [smCtrl, smAlt]) and IsFunctionKey(C.Key) then
  begin
    Why := 'switches to another console';
    Exit(True);
  end;
  Result := False;
end;

(* Words that mark a password or sign-in prompt. Matched as whole words,
   so "footprint" is not "otp"; "authenticat" is a prefix (authenticate,
   authentication). Deliberately broad: a window titled "Login" is
   refused even when the box in it is the user name, because the next
   box is the password. *)
function LooksLikeCredentialPrompt(const S: string): Boolean;
const
  Words: array[0..17] of string = (
    'password', 'passwords', 'passwd', 'passphrase', 'passcode', 'pinentry',
    'keyring', 'sudo', 'credential', 'credentials', 'login', 'signin',
    'unlock', 'otp', '2fa', 'cvv', 'cvc', 'secret');
var
  L, W, Prev: string;
  i: Integer;

  function Hit(const Word, Before: string): Boolean;
  var
    j: Integer;
  begin
    for j := Low(Words) to High(Words) do
      if Word = Words[j] then Exit(True);
    if Copy(Word, 1, 11) = 'authenticat' then Exit(True);
    { "sign in", "log in", "pass word" }
    Result := ((Word = 'in') and ((Before = 'sign') or (Before = 'log'))) or
              ((Word = 'word') and (Before = 'pass'));
  end;

begin
  Result := False;
  L := LowerCase(S);
  W := '';
  Prev := '';
  for i := 1 to Length(L) + 1 do
  begin
    if (i <= Length(L)) and CharInSet(L[i], ['a'..'z', '0'..'9']) then
    begin
      W := W + L[i];
      Continue;
    end;
    if W <> '' then
    begin
      if Hit(W, Prev) then Exit(True);
      Prev := W;
      W := '';
    end;
  end;
end;

function IsOwnWindowTitle(const Title: string): Boolean;
begin
  Result := Pos('pasclaw', LowerCase(Title)) > 0;
end;

function CUCheckChords(const Tool: string; const Chords: TScreenChordArray;
  out Msg: string): Boolean;
var
  i: Integer;
  Why: string;
begin
  Msg := '';
  Result := False;
  for i := 0 to High(Chords) do
    if ChordIsHardFloor(Chords[i], Why) then
    begin
      Msg := 'Refused: ' + ChordText(Chords[i]) + ' ' + Why + '. The agent never ' +
             'presses it, and no setting or permission changes that. If it really ' +
             'is wanted, the person presses it.';
      Refused(Tool, ChordText(Chords[i]) + ' is a hard floor');
      Exit(True);
    end;
end;

function CUCheckText(const Text: string): string;
var
  i: Integer;
begin
  Result := '';
  if Text = '' then
    Exit('screen_type needs "text": what to type.');
  if Length(Text) > CUMaxTypeChars then
    Exit(Format('screen_type: at most %d characters in one call.', [CUMaxTypeChars]));
  { control characters are key presses in disguise (a ^W, an escape):
    only the line break and the tab are text }
  for i := 1 to Length(Text) do
    if (Text[i] < ' ') and not CharInSet(Text[i], [#9, #10, #13]) then
      Exit('screen_type: the text has a control character; use screen_key for keys.');
end;

{ HARD FLOOR 3: nothing is captured and nothing is done while the session
  is locked. (Where the platform cannot tell, it is taken as not locked.) }
function LockedFloor(const ToolName: string; B: TScreenBackend; out Msg: string): Boolean;
begin
  Msg := '';
  Result := B.Locked = stYes;
  if Result then
  begin
    Msg := 'Refused: the screen is locked. The agent never captures or acts on a ' +
           'locked screen, and no setting changes that.';
    Refused(ToolName, 'the screen is locked');
  end;
end;

{ HARD FLOOR 2: no typing into a password or sign-in prompt. }
function CredentialFloor(const ToolName: string; B: TScreenBackend; const Into: string;
  out Msg: string): Boolean;
var
  Title: string;
begin
  Msg := '';
  Result := True;
  Title := B.FocusTitle;
  if B.FocusIsPassword = stYes then
    Msg := 'the focused control is a password box'
  else if LooksLikeCredentialPrompt(Title) then
    Msg := 'the focused window ("' + Title + '") looks like a password or sign-in prompt'
  else if LooksLikeCredentialPrompt(Into) then
    Msg := 'the call says it is typing into "' + Into + '", a password or sign-in field'
  else
    Exit(False);
  Refused(ToolName, Msg);
  Msg := 'Refused: ' + Msg + '. The agent never types passwords or other secrets, ' +
         'and no setting or permission changes that. Ask the person to type it.';
end;

(* HARD FLOOR 4: PasClaw's own windows. The permission question is
   answered in PasClaw's web UI, desktop or Studio, quite possibly on this
   very screen; an agent that could click there could answer its own
   questions, or switch its own limits off in Settings. A window is taken
   for PasClaw's by its title, which every PasClaw page and window
   carries. True = refused. *)
function OwnWindowFloor(const ToolName, Title: string; out Msg: string): Boolean;
begin
  Msg := '';
  Result := IsOwnWindowTitle(Title);
  if Result then
  begin
    Msg := 'Refused: that is one of PasClaw''s own windows ("' + Title + '"). The agent ' +
           'never clicks, types or presses keys there -- it is where the person answers ' +
           'the agent''s questions -- and no setting or permission changes that. If the ' +
           'keyboard is in PasClaw''s window because the person has just answered a ' +
           'question there, click the window you mean first; "allow for this session" ' +
           'stops the questions from taking the keyboard away.';
    Refused(ToolName, 'the target is a PasClaw window ("' + Title + '")');
  end;
end;

{ The window the keyboard goes to: the focused one, or, where nothing
  says which that is (X with no window manager), the one under the
  pointer. }
function KeyboardWindowTitle(B: TScreenBackend): string;
begin
  Result := B.FocusTitle;
  if Result = '' then Result := B.TitleUnderPointer;
end;

{ ---- keys ---- }

function ChordText(const C: TScreenChord): string;
begin
  Result := '';
  if smCtrl  in C.Mods then Result := Result + 'ctrl+';
  if smAlt   in C.Mods then Result := Result + 'alt+';
  if smShift in C.Mods then Result := Result + 'shift+';
  if smSuper in C.Mods then Result := Result + 'super+';
  Result := Result + C.Key;
end;

function ChordsText(const Chords: TScreenChordArray): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(Chords) do
  begin
    if i > 0 then Result := Result + ' ';
    Result := Result + ChordText(Chords[i]);
  end;
end;

{ A token as the model wrote it, to a modifier. }
function TokenMod(const T: string; out M: TScreenMod): Boolean;
begin
  Result := True;
  if (T = 'ctrl') or (T = 'control') or (T = 'ctl') then M := smCtrl
  else if (T = 'alt') or (T = 'option') or (T = 'opt') or (T = 'meta') then M := smAlt
  else if T = 'shift' then M := smShift
  else if (T = 'super') or (T = 'cmd') or (T = 'command') or (T = 'win') or
          (T = 'windows') or (T = 'hyper') then M := smSuper
  else Result := False;
end;

{ A token as the model wrote it, to a key name ScreenKeyKnown accepts;
  '' when it is none. }
function TokenKey(const T: string): string;
const
  Alias: array[0..33] of array[0..1] of string = (
    ('return', 'enter'), ('esc', 'escape'), ('del', 'delete'), ('ins', 'insert'),
    ('pgup', 'pageup'), ('page_up', 'pageup'), ('prior', 'pageup'),
    ('pgdn', 'pagedown'), ('pgdown', 'pagedown'), ('page_down', 'pagedown'), ('next', 'pagedown'),
    ('bksp', 'backspace'), ('back', 'backspace'), ('spacebar', 'space'),
    ('arrowup', 'up'), ('arrowdown', 'down'), ('arrowleft', 'left'), ('arrowright', 'right'),
    ('-', 'minus'), ('=', 'equal'), (',', 'comma'), ('.', 'period'), ('/', 'slash'),
    ('\', 'backslash'), (';', 'semicolon'), ('''', 'apostrophe'), ('`', 'grave'),
    ('[', 'bracketleft'), (']', 'bracketright'), ('print', 'printscreen'),
    ('prtsc', 'printscreen'), ('dot', 'period'), ('kp_enter', 'enter'), ('linefeed', 'enter'));
var
  i: Integer;
begin
  for i := Low(Alias) to High(Alias) do
    if T = Alias[i][0] then Exit(Alias[i][1]);
  if ScreenKeyKnown(T) then Result := T else Result := '';
end;

function ParseOneChord(const S: string; out C: TScreenChord; out Err: string): Boolean;
var
  Parts: TStringList;
  i: Integer;
  T, K: string;
  M: TScreenMod;
begin
  Result := False;
  Err := '';
  C.Mods := [];
  C.Key := '';
  Parts := TStringList.Create;
  try
    Parts.Delimiter := '+';
    Parts.StrictDelimiter := True;
    Parts.DelimitedText := S;
    for i := 0 to Parts.Count - 1 do
    begin
      T := LowerCase(Trim(Parts[i]));
      { Control_L, Alt_R, Super_L: the X names for the left and right keys }
      if (Length(T) > 2) and ((Copy(T, Length(T) - 1, 2) = '_l') or
                               (Copy(T, Length(T) - 1, 2) = '_r')) then
        T := Copy(T, 1, Length(T) - 2);
      if T = '' then
      begin
        Err := 'bad key "' + S + '": an empty part (for the plus key write shift+equal)';
        Exit;
      end;
      if i < Parts.Count - 1 then
      begin
        if not TokenMod(T, M) then
        begin
          Err := 'bad key "' + S + '": "' + Parts[i] + '" is not a modifier (ctrl, alt, shift, super)';
          Exit;
        end;
        Include(C.Mods, M);
      end
      else
      begin
        K := TokenKey(T);
        if K = '' then
        begin
          if TokenMod(T, M) then
            Err := 'bad key "' + S + '": it ends in a modifier; name the key to press with it'
          else
            Err := 'unknown key "' + Parts[i] + '" in "' + S + '". Keys: a-z, 0-9, f1-f24, ' +
                   ScreenKeyNames + '.';
          Exit;
        end;
        C.Key := K;
      end;
    end;
  finally
    Parts.Free;
  end;
  Result := C.Key <> '';
  if (not Result) and (Err = '') then Err := 'bad key "' + S + '"';
end;

function ParseKeyChords(const S: string; out Chords: TScreenChordArray;
  out Err: string): Boolean;
var
  Words: TStringList;
  i, N: Integer;
  C: TScreenChord;
begin
  Result := False;
  Err := '';
  Chords := nil;
  Words := TStringList.Create;
  try
    Words.Delimiter := ' ';
    Words.StrictDelimiter := True;
    Words.DelimitedText := StringReplace(StringReplace(Trim(S), #9, ' ', [rfReplaceAll]),
                                         #10, ' ', [rfReplaceAll]);
    N := 0;
    for i := 0 to Words.Count - 1 do
    begin
      if Trim(Words[i]) = '' then Continue;
      if N >= CUMaxChords then
      begin
        Err := Format('too many key presses in one call (at most %d)', [CUMaxChords]);
        Exit;
      end;
      if not ParseOneChord(Trim(Words[i]), C, Err) then Exit;
      SetLength(Chords, N + 1);
      Chords[N] := C;
      Inc(N);
    end;
    if N = 0 then
    begin
      Err := 'screen_key needs "keys": a key or chord such as "enter" or "ctrl+s".';
      Exit;
    end;
  finally
    Words.Free;
  end;
  Result := True;
end;

{ ---- the pause when the person takes over ---- }

var
  GLock: TCriticalSection = nil;
  { the pointer, as last seen }
  GHavePointer: Boolean = False;
  GPointer: TScreenPoint;
  GQuietUntil: Int64 = 0;         { NowMs before which nothing is done }

function NowMs: Int64;
begin
  Result := MilliSecondsBetween(Now, EncodeDate(2020, 1, 1));
end;

procedure CUResetTakeover;
begin
  GLock.Enter;
  try
    GHavePointer := False;
    GQuietUntil := 0;
  finally
    GLock.Leave;
  end;
end;

function SamePoint(const A, B: TScreenPoint): Boolean;
begin
  Result := (A.X = B.X) and (A.Y = B.Y);
end;

(* Look where the pointer is. If it is not where it was last seen -- the
   agent's own last action, or the last look -- the person moved it:
   remember the new place and start the quiet period. The first look ever
   starts one too, since nothing is known about what came before.
   Moved says whether this look found it moved. Under GLock. *)
function ObservePointer(B: TScreenBackend; QuietMs: Integer; out Moved: Boolean;
  out From, Cur: TScreenPoint; out Err: string): Boolean;
begin
  Moved := False;
  From := GPointer;
  if not B.PointerPos(Cur, Err) then Exit(False);
  if not GHavePointer then
  begin
    GHavePointer := True;
    GPointer := Cur;
    From := Cur;
    GQuietUntil := NowMs + QuietMs;
  end
  else if not SamePoint(Cur, GPointer) then
  begin
    Moved := True;
    GPointer := Cur;
    GQuietUntil := NowMs + QuietMs;
  end;
  Result := True;
end;

(* True = go ahead. False with Refusal when the person has the pointer: it
   moved since the agent's last action, or it moved a moment ago and has
   not yet been still for the quiet period. Under GLock. *)
function TakeoverAllows(B: TScreenBackend; QuietMs: Integer; out Refusal: string): Boolean;
var
  Moved: Boolean;
  From, Cur: TScreenPoint;
  Err: string;
  Left: Int64;
begin
  Refusal := '';
  if not ObservePointer(B, QuietMs, Moved, From, Cur, Err) then
  begin
    Refusal := 'Not done: could not read the pointer''s position (' + Err + '), so ' +
               'there is no telling whether the person is using the computer.';
    Exit(False);
  end;
  if Moved then
  begin
    Refusal := Format('Not done: the person took over. The pointer moved from (%d, %d) ' +
      'to (%d, %d) since the agent last acted or looked, so someone is using the ' +
      'computer. Nothing is done until the pointer has been still for %d ms. Take a ' +
      'new screenshot before trying again: the screen may have changed.',
      [From.X, From.Y, Cur.X, Cur.Y, QuietMs]);
    Exit(False);
  end;
  Left := GQuietUntil - NowMs;
  if Left > 0 then
  begin
    Refusal := Format('Not done: waiting for the person to be finished. The pointer ' +
      'has to stay still for another %d ms before the agent acts. Take a new ' +
      'screenshot before trying again: the screen may have changed.', [Left]);
    Exit(False);
  end;
  Result := True;
end;

(* After the person has just answered the permission question -- which
   they did with this mouse and keyboard, so the pointer has of course
   moved -- their yes is the hand-back. All that is waited for is the
   pointer coming to rest, so the action does not land under a hand still
   on the mouse. False when it never rests within the quiet period. Under
   GLock. *)
function SettledAfterAnswer(B: TScreenBackend; QuietMs: Integer; out Refusal: string): Boolean;
const
  StepMs = 150;
var
  A, C: TScreenPoint;
  Err: string;
  Deadline: Int64;
begin
  Refusal := '';
  Deadline := NowMs + QuietMs + StepMs;
  repeat
    if not B.PointerPos(A, Err) then Break;
    Sleep(StepMs);
    if not B.PointerPos(C, Err) then Break;
    if SamePoint(A, C) then
    begin
      GHavePointer := True;
      GPointer := C;
      GQuietUntil := 0;
      Exit(True);
    end;
  until NowMs > Deadline;
  if Err <> '' then
    Refusal := 'Not done: could not read the pointer''s position (' + Err + ').'
  else
    Refusal := 'Not done: the person is still moving the pointer. Try again when ' +
               'they have finished.';
  Result := False;
end;

{ After an action of the agent's own: where it left the pointer. }
procedure RememberPointer(B: TScreenBackend);
var
  P: TScreenPoint;
  Err: string;
begin
  if B.PointerPos(P, Err) then
  begin
    GHavePointer := True;
    GPointer := P;
  end;
end;

(* Everything an ACTION (anything that moves the pointer or presses a key)
   passes after its own floors: the locked floor, the pause on takeover,
   the person. True = do it now. Under GLock. *)
function ActionAllows(B: TScreenBackend; const Req: TCURequest; const What: string;
  Asker: TCUAsker; out Msg: string): Boolean;
var
  Asked: Boolean;
begin
  Result := False;
  if LockedFloor(Req.Tool, B, Msg) then Exit;
  (* The pause comes before the question when the question is ours to
     ask, so a person who is busy is not interrupted to be asked about
     something that would not be done anyway. When they were asked before
     the call got here, the pointer has moved because of the answer, and
     only its coming to rest is waited for. *)
  if not Asker.AskedBefore(Req) then
    if not TakeoverAllows(B, Req.QuietMs, Msg) then
    begin
      Refused(Req.Tool, 'the person has the pointer');
      Exit;
    end;
  if not Asker.Allow(Req, What, Asked, Msg) then
  begin
    Refused(Req.Tool, 'the operator did not allow it');
    Exit;
  end;
  if Asked and not SettledAfterAnswer(B, Req.QuietMs, Msg) then
  begin
    Refused(Req.Tool, 'the pointer did not come to rest after the answer');
    Exit;
  end;
  { the lock screen may have come up while the question waited }
  if LockedFloor(Req.Tool, B, Msg) then Exit;
  Result := True;
end;

{ A short, one-line form of text for a question or a log line. }
function Shown(const S: string; Max: Integer): string;
begin
  Result := StringReplace(StringReplace(S, #13, '', [rfReplaceAll]), #10, '\n', [rfReplaceAll]);
  if Length(Result) > Max then Result := Copy(Result, 1, Max) + '...';
end;

function ButtonName(Button: Integer): string;
begin
  case Button of
    2: Result := 'middle';
    3: Result := 'right';
  else
    Result := 'left';
  end;
end;

{ ---- each verb ---- }

(* A point to act on must be on the screen. The tools have already checked
   it against the last screenshot when there was one; this is the check
   for when there was not, and the far side's own. *)
function OnScreen(B: TScreenBackend; X, Y: Integer; out Err: string): Boolean;
var
  W, H: Integer;
begin
  if not B.ScreenSize(W, H, Err) then Exit(False);
  Result := (X >= 0) and (Y >= 0) and (X < W) and (Y < H);
  if not Result then
    Err := Format('(%d, %d) is outside the screen, which is %dx%d pixels.', [X, Y, W, H]);
end;

procedure DoCapture(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  const OutFile: string; var O: TCUOutcome);
var
  Region: TScreenRect;
  SrcW, SrcH, OutW, OutH, Longest: Integer;
  What, Err: string;
  Asked, Moved: Boolean;
  From, Cur: TScreenPoint;
begin
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  if not B.ScreenSize(O.ScrW, O.ScrH, O.Err) then Exit;
  Region := Req.Region;
  if Req.HasRegion then
  begin
    if (Region.X < 0) or (Region.Y < 0) or (Region.W < 1) or (Region.H < 1) or
       (Region.X + Region.W > O.ScrW) or (Region.Y + Region.H > O.ScrH) then
    begin
      O.Err := Format('the region x=%d y=%d width=%d height=%d does not fit the screen, ' +
        'which is %dx%d pixels. A region is given in SCREEN pixels.',
        [Region.X, Region.Y, Region.W, Region.H, O.ScrW, O.ScrH]);
      Exit;
    end;
    SrcW := Region.W;
    SrcH := Region.H;
    What := Format('the region %dx%d at (%d, %d) of your screen', [SrcW, SrcH, Region.X, Region.Y]);
  end
  else
  begin
    Region.X := 0; Region.Y := 0; Region.W := 0; Region.H := 0;
    SrcW := O.ScrW;
    SrcH := O.ScrH;
    What := 'your whole screen';
  end;
  if not Asker.Allow(Req, What, Asked, O.Refusal) then
  begin
    Refused(Req.Tool, 'the operator did not allow it');
    Exit;
  end;
  O.Refusal := '';
  { the lock screen may have come up while the question waited }
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;

  { scale a large picture down to the longest side asked for }
  OutW := 0;
  OutH := 0;
  if SrcW > SrcH then Longest := SrcW else Longest := SrcH;
  if (Req.MaxEdge > 0) and (Longest > Req.MaxEdge) then
  begin
    OutW := (SrcW * Req.MaxEdge) div Longest;
    OutH := (SrcH * Req.MaxEdge) div Longest;
    if OutW < 1 then OutW := 1;
    if OutH < 1 then OutH := 1;
  end;
  if not B.Capture(Region, OutW, OutH, OutFile, O.Err) then Exit;
  if not PngSize(OutFile, O.ImgW, O.ImgH) then
  begin
    O.Err := 'the screenshot program did not write a PNG at ' + OutFile;
    Exit;
  end;
  O.ImageFile := OutFile;
  { a look at the pointer too: if the person moved it, the quiet period
    starts now rather than at the agent's next action }
  O.HavePointer := ObservePointer(B, Req.QuietMs, Moved, From, Cur, Err);
  if O.HavePointer then O.Pointer := Cur;
  O.Done := True;
end;

procedure DoWindows(B: TScreenBackend; const Req: TCURequest; var O: TCUOutcome);
begin
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  if not B.ListWindows(O.Wins, O.Err) then Exit;
  O.Done := True;
end;

procedure DoRaise(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  var O: TCUOutcome);
begin
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  if not ActionAllows(B, Req, 'bring window ' + Req.WindowId + ' to the front',
       Asker, O.Refusal) then Exit;
  O.Refusal := '';
  if not B.RaiseWindow(Req.WindowId, O.Err) then Exit;
  RememberPointer(B);
  O.Done := True;
end;

procedure DoMove(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  var O: TCUOutcome);
begin
  if not OnScreen(B, Req.X, Req.Y, O.Err) then Exit;
  if not ActionAllows(B, Req, Format('move the pointer to (%d, %d)', [Req.X, Req.Y]),
       Asker, O.Refusal) then Exit;
  O.Refusal := '';
  if not B.MoveTo(Req.X, Req.Y, O.Err) then Exit;
  RememberPointer(B);
  O.Done := True;
end;

procedure DoClick(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  var O: TCUOutcome);
var
  What: string;
begin
  if not OnScreen(B, Req.X, Req.Y, O.Err) then Exit;
  if Req.Count = 2 then What := 'double-click' else What := 'click';
  What := Format('%s the %s button at (%d, %d)', [What, ButtonName(Req.Button), Req.X, Req.Y]);
  if not ActionAllows(B, Req, What, Asker, O.Refusal) then Exit;
  O.Refusal := '';
  { go there first, and look at what is under the pointer before pressing }
  if not B.MoveTo(Req.X, Req.Y, O.Err) then Exit;
  RememberPointer(B);
  if OwnWindowFloor(Req.Tool, B.TitleUnderPointer, O.Refusal) then Exit;
  if not B.Click(Req.X, Req.Y, Req.Button, Req.Count, O.Err) then Exit;
  RememberPointer(B);
  O.Done := True;
end;

procedure DoScroll(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  var O: TCUOutcome);
var
  Dir: string;
  Amount: Integer;
begin
  if not OnScreen(B, Req.X, Req.Y, O.Err) then Exit;
  if Req.DY > 0 then begin Dir := 'down'; Amount := Req.DY; end
  else if Req.DY < 0 then begin Dir := 'up'; Amount := -Req.DY; end
  else if Req.DX > 0 then begin Dir := 'right'; Amount := Req.DX; end
  else begin Dir := 'left'; Amount := -Req.DX; end;
  if not ActionAllows(B, Req, Format('scroll %s %d notch(es) at (%d, %d)',
       [Dir, Amount, Req.X, Req.Y]), Asker, O.Refusal) then Exit;
  O.Refusal := '';
  if not B.Scroll(Req.X, Req.Y, Req.DX, Req.DY, O.Err) then Exit;
  RememberPointer(B);
  O.Done := True;
end;

procedure DoType(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  var O: TCUOutcome);
begin
  O.Err := CUCheckText(Req.Text);
  if O.Err <> '' then Exit;
  if CredentialFloor(Req.Tool, B, Req.Into, O.Refusal) then Exit;
  if not ActionAllows(B, Req, 'type "' + Shown(Req.Text, 200) +
       '" into whatever has the keyboard', Asker, O.Refusal) then Exit;
  O.Refusal := '';
  { the window with the keyboard may have changed while the question
    waited -- to PasClaw's own, if the answer was given on this screen }
  if CredentialFloor(Req.Tool, B, Req.Into, O.Refusal) then Exit;
  O.Title := KeyboardWindowTitle(B);
  if OwnWindowFloor(Req.Tool, O.Title, O.Refusal) then Exit;
  Asker.Injecting(True);
  try
    if not B.TypeText(Req.Text, O.Err) then Exit;
  finally
    Asker.Injecting(False);
  end;
  RememberPointer(B);
  O.Done := True;
end;

procedure DoKey(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  var O: TCUOutcome);
var
  Chords, One: TScreenChordArray;
  Done, Floor: string;
  I: Integer;
begin
  if not ParseKeyChords(Req.Keys, Chords, O.Err) then Exit;
  if CUCheckChords(Req.Tool, Chords, O.Refusal) then Exit;
  if not ActionAllows(B, Req, 'press ' + ChordsText(Chords), Asker, O.Refusal) then Exit;
  O.Refusal := '';
  (* One chord at a time, and the window with the keyboard looked at
     before each: a chord can move the keyboard (alt+tab), and the next
     one must not then land in PasClaw's own window. *)
  Done := '';
  SetLength(One, 1);
  for I := 0 to High(Chords) do
  begin
    if I > 0 then Sleep(KeyChordSettleMs);     { let a focus change land }
    if OwnWindowFloor(Req.Tool, KeyboardWindowTitle(B), Floor) then
    begin
      RememberPointer(B);
      if Done = '' then O.Refusal := Floor
      else O.Refusal := 'Pressed ' + Done + ', then stopped: ' + Floor;
      if Done <> '' then
        Log(False, 'computer_use: screen_key ' + Done + ', then stopped at PasClaw''s own window');
      Exit;
    end;
    One[0] := Chords[I];
    Asker.Injecting(True);
    try
      if not B.PressKeys(One, O.Err) then Exit;
    finally
      Asker.Injecting(False);
    end;
    if Done <> '' then Done := Done + ' ';
    Done := Done + ChordsText(One);
  end;
  RememberPointer(B);
  O.Done := True;
end;

function CUPerform(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  const OutFile: string): TCUOutcome;
begin
  Result := Default(TCUOutcome);
  GLock.Enter;
  try
    case Req.Verb of
      cvCapture: DoCapture(B, Req, Asker, OutFile, Result);
      cvWindows: DoWindows(B, Req, Result);
      cvRaise:   DoRaise(B, Req, Asker, Result);
      cvMove:    DoMove(B, Req, Asker, Result);
      cvClick:   DoClick(B, Req, Asker, Result);
      cvScroll:  DoScroll(B, Req, Asker, Result);
      cvType:    DoType(B, Req, Asker, Result);
      cvKey:     DoKey(B, Req, Asker, Result);
    end;
  finally
    GLock.Leave;
  end;
  if Result.Done then
  begin
    Result.Refusal := '';
    Result.Err := '';
  end
  else if Result.Err <> '' then
    Result.Refusal := '';
end;

{ ---- on the wire ---- }

const
  VerbNames: array[TCUVerb] of string = (
    'capture', 'windows', 'raise', 'move', 'click', 'scroll', 'type', 'key');

function CUVerbName(V: TCUVerb): string;
begin
  Result := VerbNames[V];
end;

function CUVerbOf(const S: string; out V: TCUVerb): Boolean;
var
  I: TCUVerb;
begin
  for I := Low(TCUVerb) to High(TCUVerb) do
    if VerbNames[I] = S then
    begin
      V := I;
      Exit(True);
    end;
  V := cvCapture;
  Result := False;
end;

function CURequestToJSON(const Req: TCURequest): string;
var
  O, R: TJsonObject;
begin
  O := TJsonObject.Create;
  try
    O.PutInt('quiet_ms', Req.QuietMs);
    case Req.Verb of
      cvCapture:
        begin
          O.PutInt('max_edge', Req.MaxEdge);
          if Req.HasRegion then
          begin
            R := TJsonObject.Create;
            R.PutInt('x', Req.Region.X);
            R.PutInt('y', Req.Region.Y);
            R.PutInt('width', Req.Region.W);
            R.PutInt('height', Req.Region.H);
            O.PutObject('region', R);
          end;
        end;
      cvRaise:  O.PutStr('window', Req.WindowId);
      cvMove:
        begin
          O.PutInt('x', Req.X);
          O.PutInt('y', Req.Y);
        end;
      cvClick:
        begin
          O.PutInt('x', Req.X);
          O.PutInt('y', Req.Y);
          O.PutInt('button', Req.Button);
          O.PutInt('count', Req.Count);
        end;
      cvScroll:
        begin
          O.PutInt('x', Req.X);
          O.PutInt('y', Req.Y);
          O.PutInt('dx', Req.DX);
          O.PutInt('dy', Req.DY);
        end;
      cvType:
        begin
          O.PutStr('text', Req.Text);
          O.PutStr('into', Req.Into);
        end;
      cvKey: O.PutStr('keys', Req.Keys);
    end;
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function CURequestFromJSON(const Verb, Tool, ArgsJSON: string;
  out Req: TCURequest; out Err: string): Boolean;
var
  O, R: TJsonObject;
begin
  Result := False;
  Err := '';
  Req := Default(TCURequest);
  if not CUVerbOf(Verb, Req.Verb) then
  begin
    Err := 'this computer does not know how to "' + Verb + '"';
    Exit;
  end;
  Req.Tool := Tool;
  if Req.Tool = '' then Req.Tool := 'screen_' + Verb;
  O := nil;
  try
    O := TJsonObject.Parse(ArgsJSON);
  except
    O := nil;
  end;
  if O = nil then
  begin
    Err := 'the request''s arguments were not readable';
    Exit;
  end;
  try
    Req.QuietMs := Integer(O.GetInt('quiet_ms', CUDefaultQuietMs));
    if (Req.QuietMs < 0) or (Req.QuietMs > 60000) then Req.QuietMs := CUDefaultQuietMs;
    Req.MaxEdge := Integer(O.GetInt('max_edge', 0));
    Req.X := Integer(O.GetInt('x', 0));
    Req.Y := Integer(O.GetInt('y', 0));
    Req.Button := Integer(O.GetInt('button', 1));
    if (Req.Button < 1) or (Req.Button > 3) then Req.Button := 1;
    Req.Count := Integer(O.GetInt('count', 1));
    if Req.Count <> 2 then Req.Count := 1;
    Req.DX := Integer(O.GetInt('dx', 0));
    Req.DY := Integer(O.GetInt('dy', 0));
    if Req.Verb = cvScroll then
    begin
      if (Req.DX = 0) and (Req.DY = 0) then Req.DY := 3;
      if (Abs(Req.DX) > 30) or (Abs(Req.DY) > 30) then
      begin
        Err := 'a scroll is 1 to 30 wheel notches';
        Exit;
      end;
    end;
    Req.Text := O.GetStr('text', '');
    Req.Into := O.GetStr('into', '');
    Req.Keys := O.GetStr('keys', '');
    Req.WindowId := O.GetStr('window', '');
    R := O.ChildObject('region');
    if R <> nil then
      try
        Req.HasRegion := True;
        Req.Region.X := Integer(R.GetInt('x', 0));
        Req.Region.Y := Integer(R.GetInt('y', 0));
        Req.Region.W := Integer(R.GetInt('width', 0));
        Req.Region.H := Integer(R.GetInt('height', 0));
      finally
        R.Free;
      end;
  finally
    O.Free;
  end;
  Result := True;
end;

function FileBytes(const FileName: string): TBytes;
var
  F: TFileStream;
begin
  Result := nil;
  F := TFileStream.Create(FileName, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, F.Size);
    if F.Size > 0 then F.ReadBuffer(Result[0], F.Size);
  finally
    F.Free;
  end;
end;

function CUOutcomeToJSON(const O: TCUOutcome): string;
var
  J, P, W: TJsonObject;
  A: TJsonArray;
  i: Integer;
begin
  J := TJsonObject.Create;
  try
    J.PutBool('ok', O.Done);
    if not O.Done then
    begin
      if O.Err <> '' then J.PutStr('error', O.Err)
      else J.PutStr('refusal', O.Refusal);
    end
    else
    begin
      if O.ImageFile <> '' then
      begin
        J.PutInt('screen_w', O.ScrW);
        J.PutInt('screen_h', O.ScrH);
        J.PutInt('image_w', O.ImgW);
        J.PutInt('image_h', O.ImgH);
        J.PutStr('image', BytesToBase64(FileBytes(O.ImageFile)));
        if O.HavePointer then
        begin
          P := TJsonObject.Create;
          P.PutInt('x', O.Pointer.X);
          P.PutInt('y', O.Pointer.Y);
          J.PutObject('pointer', P);
        end;
      end;
      if Length(O.Wins) > 0 then
      begin
        A := TJsonArray.Create;
        for i := 0 to High(O.Wins) do
        begin
          W := TJsonObject.Create;
          W.PutStr('id', O.Wins[i].Id);
          W.PutStr('title', O.Wins[i].Title);
          W.PutInt('x', O.Wins[i].Rect.X);
          W.PutInt('y', O.Wins[i].Rect.Y);
          W.PutInt('width', O.Wins[i].Rect.W);
          W.PutInt('height', O.Wins[i].Rect.H);
          A.AddObject(W);
        end;
        J.PutArray('windows', A);
      end;
      if O.Title <> '' then J.PutStr('title', O.Title);
    end;
    Result := J.ToJSON;
  finally
    J.Free;
  end;
end;

function CUOutcomeFromJSON(const Body, ImageFile: string; MaxBytes: Integer;
  out O: TCUOutcome; out Err: string): Boolean;
var
  J, P, W: TJsonObject;
  A: TJsonArray;
  i: Integer;
  Img: string;
  Bytes: TBytes;
  F: TFileStream;
begin
  Result := False;
  Err := '';
  O := Default(TCUOutcome);
  J := nil;
  try
    J := TJsonObject.Parse(Body);
  except
    J := nil;
  end;
  if J = nil then
  begin
    Err := 'the computer''s answer was not readable';
    Exit;
  end;
  try
    O.Done := J.GetBool('ok', False);
    if not O.Done then
    begin
      O.Err := J.GetStr('error', '');
      O.Refusal := J.GetStr('refusal', '');
      if (O.Err = '') and (O.Refusal = '') then O.Err := 'the computer could not do that';
      Exit(True);
    end;
    O.ScrW := Integer(J.GetInt('screen_w', 0));
    O.ScrH := Integer(J.GetInt('screen_h', 0));
    O.Title := J.GetStr('title', '');
    P := J.ChildObject('pointer');
    if P <> nil then
      try
        O.HavePointer := True;
        O.Pointer.X := Integer(P.GetInt('x', 0));
        O.Pointer.Y := Integer(P.GetInt('y', 0));
      finally
        P.Free;
      end;
    A := J.ChildArray('windows');
    if A <> nil then
      try
        SetLength(O.Wins, A.Count);
        for i := 0 to A.Count - 1 do
        begin
          W := A.ItemObject(i);
          if W = nil then Continue;
          try
            O.Wins[i].Id := W.GetStr('id', '');
            O.Wins[i].Title := W.GetStr('title', '');
            O.Wins[i].Rect.X := Integer(W.GetInt('x', 0));
            O.Wins[i].Rect.Y := Integer(W.GetInt('y', 0));
            O.Wins[i].Rect.W := Integer(W.GetInt('width', 0));
            O.Wins[i].Rect.H := Integer(W.GetInt('height', 0));
          finally
            W.Free;
          end;
        end;
      finally
        A.Free;
      end;
    Img := J.GetStr('image', '');
    if Img <> '' then
    begin
      { Base64 is 4 characters for 3 bytes: refuse before decoding }
      if (MaxBytes > 0) and (Int64(Length(Img)) > (Int64(MaxBytes) * 4) div 3 + 4) then
      begin
        Err := Format('the computer sent a picture of over %d bytes', [MaxBytes]);
        Exit;
      end;
      try
        Bytes := Base64ToBytes(Img);
      except
        Bytes := nil;
      end;
      if Length(Bytes) = 0 then
      begin
        Err := 'the computer''s picture was not readable';
        Exit;
      end;
      F := TFileStream.Create(ImageFile, fmCreate);
      try
        F.WriteBuffer(Bytes[0], Length(Bytes));
      finally
        F.Free;
      end;
      if not PngSize(ImageFile, O.ImgW, O.ImgH) then
      begin
        SysUtils.DeleteFile(ImageFile);
        Err := 'the computer''s picture is not a PNG';
        Exit;
      end;
      O.ImageFile := ImageFile;
    end;
  finally
    J.Free;
  end;
  Result := True;
end;

function CUPerformJSON(B: TScreenBackend; const Verb, Tool, ArgsJSON: string;
  Asker: TCUAsker; const TempFile: string): string;
var
  Req: TCURequest;
  O: TCUOutcome;
  Err, Why: string;
begin
  O := Default(TCUOutcome);
  if not CURequestFromJSON(Verb, Tool, ArgsJSON, Req, Err) then
    O.Err := Err
  else if not B.Available(Why) then
    O.Err := Why
  else
    O := CUPerform(B, Req, Asker, TempFile);
  try
    Result := CUOutcomeToJSON(O);
  except
    on E: Exception do
    begin
      O := Default(TCUOutcome);
      O.Err := 'the picture could not be read back: ' + E.Message;
      Result := CUOutcomeToJSON(O);
    end;
  end;
  if (TempFile <> '') and FileExists(TempFile) then
    SysUtils.DeleteFile(TempFile);
end;

initialization
  GLock := TCriticalSection.Create;

finalization
  FreeAndNil(GLock);

end.
