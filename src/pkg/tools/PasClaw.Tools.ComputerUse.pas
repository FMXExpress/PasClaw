(*
  PasClaw.Tools.ComputerUse - the agent sees and works the REAL computer.

  ui_tree / ui_click / ui_type (PasClaw.Desktop.Screen) only reach
  PasClaw's own desktop windows. These reach whatever is on the screen of
  the machine PasClaw runs on:

    screen_capture   a screenshot (the whole screen or a region), saved as
                     a PNG and handed to the model as an image
                     (PasClaw.Providers.ToolImage), with its pixel size
    screen_windows   the open windows: id, title, rectangle; with
                     "raise", bring one to the front
    screen_move      move the pointer
    screen_click     click (left / middle / right, single or double)
    screen_scroll    turn the wheel
    screen_type      type text into whatever has the keyboard
    screen_key       press a key or a chord ("ctrl+s"), or a few in a row

  Coordinates are pixels of the most recent screenshot, so the model
  points at what it was shown; a scaled or cropped screenshot is
  converted back to screen pixels here.

  What stands between the model and the machine, in the order a call
  meets it:

    1. The switch. "computer_use": {"enabled": false} is the default and
       then none of this is registered. Enabled alone is read-only
       (capture and the window list); "control": true adds the rest. Read
       again on every call, so turning it off stops a running agent.
    2. The hard floors (below). No setting lifts them.
    3. The pause when the person takes over: the pointer is not where the
       agent left it, so the action is not done, and nothing is done until
       the pointer has been still for a while.
    4. The operator's say-so, through the permission question PasClaw
       already asks (DispatchAskOperator: allow once, allow for this
       session, deny; a permissions rule answers in advance). With nobody
       to ask, the answer is no.

  Every action done, and every action refused, is logged.

  The machine itself is PasClaw.Platform.Screen. This unit never touches
  it except through that interface, so the rules above are the same on
  every platform and are tested against a stand-in screen.
*)
unit PasClaw.Tools.ComputerUse;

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
  PasClaw.Config,
  PasClaw.Platform.Screen,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry;

const
  CUToolCapture = 'screen_capture';
  CUToolWindows = 'screen_windows';
  CUToolMove    = 'screen_move';
  CUToolClick   = 'screen_click';
  CUToolScroll  = 'screen_scroll';
  CUToolType    = 'screen_type';
  CUToolKey     = 'screen_key';
  { between the chords of one screen_key call }
  KeyChordSettleMs = 120;

  CUCapturesDirName = 'screen-captures';   { under the PasClaw home }
  CUCapturesKept    = 12;                  { older screenshots are deleted }
  CUMaxTypeChars    = 2000;
  CUMaxChords       = 8;

(* Register the tools the config allows: none when computer_use.enabled is
   off; screen_capture and screen_windows when it is on; the five that
   act as well when computer_use.control is on too. *)
procedure RegisterComputerUseTools(R: TToolRegistry; const CU: TComputerUseConfig);

(* The switch flipped while PasClaw runs (Settings saved): the screen_*
   tools this registry has are taken back and the ones CU allows put in,
   so turning computer use on, or control on, needs no restart. Turning
   it off was already immediate (every call reads the setting again);
   this also takes the tools out of what the model is shown. *)
procedure ApplyComputerUseTools(R: TToolRegistry; const CU: TComputerUseConfig);

{ ---- the hard floors, public for their tests ---- }

(* "ctrl+s", or a few presses separated by spaces ("ctrl+a ctrl+c"), as
   chords of known keys. False with Err for anything else: an unknown key
   name is refused, never passed on for the platform to make sense of. *)
function ParseKeyChords(const S: string; out Chords: TScreenChordArray;
  out Err: string): Boolean;

{ Is this chord one the agent never presses? Why says what it would do. }
function ChordIsHardFloor(const C: TScreenChord; out Why: string): Boolean;

{ The chord as text: "ctrl+shift+s". }
function ChordText(const C: TScreenChord): string;

{ Does this text (a window title, a description of what is being typed
  into) read like a password or sign-in prompt? }
function LooksLikeCredentialPrompt(const S: string): Boolean;

{ Forget where the pointer was left and the last screenshot's geometry.
  For tests. }
procedure ResetComputerUseState;

var
  { For tests: when set, the conversation every call is taken to belong to. }
  ComputerUseTestSessionKey: string = '';

implementation

uses
  SyncObjs, DateUtils,
  PasClaw.JSON,
  PasClaw.Logger,
  PasClaw.Utils,                  { JoinPath }
  PasClaw.Permissions,            { Decide / ResourceOf / SessionAllowed }
  PasClaw.Tools.ToolLoop,         { DispatchAskOperator, CurrentDispatchSessionKey }
  PasClaw.Providers.ToolImage;    { the marker that makes a saved PNG an image for the model }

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
        are answered and its own settings are changed.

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

{ ---- settings ---- }

function Settings: TComputerUseConfig;
var
  C: TConfig;
begin
  C := LoadEffectiveConfig;
  try
    Result := C.ComputerUse;
  finally
    C.Free;
  end;
end;

{ ---- state: where the agent left the pointer, the last screenshot ---- }

var
  GLock: TCriticalSection = nil;
  { the pointer, as last seen }
  GHavePointer: Boolean = False;
  GPointer: TScreenPoint;
  GQuietUntil: Int64 = 0;         { NowMs before which nothing is done }
  GShotSeq: Integer = 0;

(* The last screenshot of each conversation: image pixel -> screen pixel.
   Kept per conversation, because a model's coordinates are pixels of the
   image IT was given: with one shared geometry, another conversation's
   capture in between would send this one's click somewhere else. *)
type
  TShotGeometry = record
    Key: string;                  { the dispatch's session key; '' outside one }
    Origin: TScreenPoint;         { the screen pixel of the image's (0,0) }
    SrcW, SrcH: Integer;          { screen pixels it covers }
    W, H: Integer;                { the image's own size }
    Seq: Integer;                 { for letting the oldest go }
  end;
const
  MaxShotGeometries = 64;
var
  GShots: array of TShotGeometry;

function ShotKey: string;
begin
  Result := ComputerUseTestSessionKey;
  if Result = '' then Result := CurrentDispatchSessionKey;
end;

{ Under GLock. -1 when this conversation has taken no screenshot. }
function FindShot(const Key: string): Integer;
var
  I: Integer;
begin
  for I := 0 to High(GShots) do
    if GShots[I].Key = Key then Exit(I);
  Result := -1;
end;

{ Under GLock. }
procedure RememberShot(const G: TShotGeometry);
var
  I, Oldest: Integer;
begin
  I := FindShot(G.Key);
  if I < 0 then
  begin
    if Length(GShots) >= MaxShotGeometries then
    begin
      Oldest := 0;
      for I := 1 to High(GShots) do
        if GShots[I].Seq < GShots[Oldest].Seq then Oldest := I;
      I := Oldest;
    end
    else
    begin
      SetLength(GShots, Length(GShots) + 1);
      I := High(GShots);
    end;
  end;
  GShots[I] := G;
end;

function NowMs: Int64;
begin
  Result := MilliSecondsBetween(Now, EncodeDate(2020, 1, 1));
end;

procedure ResetComputerUseState;
begin
  GLock.Enter;
  try
    GHavePointer := False;
    GQuietUntil := 0;
    SetLength(GShots, 0);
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
   Moved says whether this look found it moved. Call with GLock held. *)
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

(* The pause on takeover. True = go ahead. False with Refusal when the
   person has the pointer: it moved since the agent's last action, or it
   moved a moment ago and has not yet been still for the quiet period.
   Call with GLock held. *)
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
   on the mouse. False when it never rests within the quiet period. Call
   with GLock held. *)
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

{ ---- arguments ---- }

function ParseArgs(const ArgsJSON: string): TJsonObject;
begin
  Result := nil;
  if Trim(ArgsJSON) <> '' then
    try
      Result := TJsonObject.Parse(ArgsJSON);
    except
      Result := nil;
    end;
  if Result = nil then Result := TJsonObject.Create;
end;

function ArgStr(const ArgsJSON, Key: string): string;
var
  O: TJsonObject;
begin
  O := ParseArgs(ArgsJSON);
  try
    Result := O.GetStr(Key, '');
  finally
    O.Free;
  end;
end;

function ArgInt(const ArgsJSON, Key: string; out V: Integer): Boolean;
var
  O: TJsonObject;
begin
  V := 0;
  O := ParseArgs(ArgsJSON);
  try
    Result := O.Has(Key);
    if Result then V := Integer(O.GetInt(Key, 0));
  finally
    O.Free;
  end;
end;

function ArgBool(const ArgsJSON, Key: string): Boolean;
var
  O: TJsonObject;
begin
  O := ParseArgs(ArgsJSON);
  try
    Result := O.GetBool(Key, False);
  finally
    O.Free;
  end;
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

{ ---- the gates every call passes, in order ---- }

procedure Refused(const ToolName, Why: string);
begin
  LogWarn('computer_use: %s refused: %s', [ToolName, Why]);
end;

(* The switch, then the machine. False with the tool's result in Msg. *)
function SwitchAllows(const ToolName: string; NeedControl: Boolean;
  out CU: TComputerUseConfig; out B: TScreenBackend; out Msg: string): Boolean;
var
  Why: string;
begin
  Result := False;
  B := nil;
  CU := Settings;
  if not CU.Enabled then
  begin
    Msg := 'Refused: computer use is off ("computer_use": {"enabled": false} in config.json). ' +
           'Only the operator can turn it on.';
    Refused(ToolName, 'computer_use.enabled is off');
    Exit;
  end;
  if NeedControl and not CU.Control then
  begin
    Msg := 'Refused: computer use is read-only here. Screenshots and the window list ' +
           'are allowed; moving the pointer, clicking, typing and pressing keys need ' +
           '"computer_use": {"control": true} in config.json, which only the operator can set.';
    Refused(ToolName, 'computer_use.control is off (read-only)');
    Exit;
  end;
  B := ScreenBackend;
  if not B.Available(Why) then
  begin
    Msg := Why;
    Refused(ToolName, Why);
    Exit;
  end;
  Result := True;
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

{ HARD FLOOR 1: chords that close or quit. }
function ChordFloor(const Chords: TScreenChordArray; out Msg: string): Boolean;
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
      Refused(CUToolKey, ChordText(Chords[i]) + ' is a hard floor');
      Exit(True);
    end;
end;

{ HARD FLOOR 2: no typing into a password or sign-in prompt. }
function CredentialFloor(B: TScreenBackend; const Into: string; out Msg: string): Boolean;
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
  Refused(CUToolType, Msg);
  Msg := 'Refused: ' + Msg + '. The agent never types passwords or other secrets, ' +
         'and no setting or permission changes that. Ask the person to type it.';
end;

(* HARD FLOOR 4: PasClaw's own windows. The permission question this unit
   asks is answered in PasClaw's web UI or desktop, quite possibly on this
   very screen; an agent that could click there could answer its own
   questions, or switch its own limits off in Settings. A window is taken
   for PasClaw's by its title, which every PasClaw page and window
   carries. True = refused. *)
function OwnWindowFloor(const ToolName, Title: string; out Msg: string): Boolean;
begin
  Msg := '';
  Result := Pos('pasclaw', LowerCase(Title)) > 0;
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

(* The operator's say-so, through the permission question PasClaw already
   asks. Asked is True when a person was (or may have been) asked just
   now, by the tool loop's gate (an "ask" rule) or here -- and so has had
   their hands on the mouse.

   Not asked: a permissions "allow" rule answered in advance, or this
   chat was allowed for the session.  "deny" never reaches the tool. *)
function OperatorAllows(const ToolName, ArgsJSON, Reason: string;
  out Asked: Boolean; out Msg: string): Boolean;
var
  Res: string;
  Eff: TPermEffect;
begin
  Msg := '';
  Asked := False;
  (* Only a call that came round the tool loop has someone to ask.
     PasClaw's MCP server calls a tool's handler directly; that is
     refused, not let through unasked. *)
  if not DispatchGatePassed then
  begin
    Msg := 'Refused: seeing or working the real screen needs the person''s say-so, ' +
           'and this call has nobody to ask.';
    Refused(ToolName, 'not dispatched by a tool loop, nobody to ask');
    Exit(False);
  end;
  Res := ResourceOf(ToolName, ArgsJSON);
  Eff := Decide(ToolName, Res).Effect;
  if Eff = peAllow then Exit(True);
  Asked := not SessionAllowed(CurrentDispatchSessionKey, ToolName, Res);
  if Eff = peAsk then Exit(True);   { the loop's gate asked, and was told yes }
  Result := DispatchAskOperator(ToolName, ArgsJSON, Reason, Msg);
  if not Result then Refused(ToolName, 'the operator did not allow it');
end;

const
  AskTail = ' Allow for this session to stop being asked in this chat; a ' +
            'permissions "allow" rule for the tool stops it for good.';

(* Everything an ACTION (anything that moves the pointer or presses a
   key) passes after the switch and the floors of its own: the locked
   floor, the pause on takeover, the operator. True = do it now. Call
   with GLock held. *)
function ActionAllows(const ToolName, ArgsJSON, What: string;
  const CU: TComputerUseConfig; B: TScreenBackend; out Msg: string): Boolean;
var
  Asked: Boolean;
  Eff: TPermEffect;
begin
  Result := False;
  if LockedFloor(ToolName, B, Msg) then Exit;
  (* The pause comes before the question when the question is ours to
     ask, so a person who is busy is not interrupted to be asked about
     something that would not be done anyway. When the loop's gate has
     already asked (an "ask" rule), the pointer has moved because of the
     answer, and only its coming to rest is waited for. *)
  Eff := Decide(ToolName, ResourceOf(ToolName, ArgsJSON)).Effect;
  if (Eff <> peAsk) or
     SessionAllowed(CurrentDispatchSessionKey, ToolName, ResourceOf(ToolName, ArgsJSON)) then
    if not TakeoverAllows(B, CU.QuietMs, Msg) then
    begin
      Refused(ToolName, 'the person has the pointer');
      Exit;
    end;
  if not OperatorAllows(ToolName, ArgsJSON,
       'An agent wants to ' + What + ' on your REAL screen (not a PasClaw window).' + AskTail,
       Asked, Msg) then Exit;
  if Asked and not SettledAfterAnswer(B, CU.QuietMs, Msg) then
  begin
    Refused(ToolName, 'the pointer did not come to rest after the answer');
    Exit;
  end;
  { the lock screen may have come up while the question waited }
  if LockedFloor(ToolName, B, Msg) then Exit;
  Result := True;
end;

{ ---- coordinates ---- }

(* A point the model gave, in pixels of the last screenshot, as a screen
   pixel. Before any screenshot the two are the same and the screen's
   size is the bound. *)
function ToScreen(B: TScreenBackend; IX, IY: Integer; out SX, SY: Integer;
  out Err: string): Boolean;
var
  W, H, At: Integer;
  G: TShotGeometry;
begin
  Err := '';
  SX := IX;
  SY := IY;
  { this conversation's own last screenshot, not whoever captured last }
  GLock.Enter;
  try
    At := FindShot(ShotKey);
    if At >= 0 then G := GShots[At];
  finally
    GLock.Leave;
  end;
  if At >= 0 then
  begin
    if (IX < 0) or (IY < 0) or (IX >= G.W) or (IY >= G.H) then
    begin
      Err := Format('(%d, %d) is outside the last screenshot, which is %dx%d pixels. ' +
        'Coordinates are pixels of the most recent screen_capture image, (0,0) top-left.',
        [IX, IY, G.W, G.H]);
      Exit(False);
    end;
    { the middle of the screen pixels this image pixel stands for }
    SX := G.Origin.X + (IX * G.SrcW + G.SrcW div 2) div G.W;
    SY := G.Origin.Y + (IY * G.SrcH + G.SrcH div 2) div G.H;
    Exit(True);
  end;
  if not B.ScreenSize(W, H, Err) then Exit(False);
  if (IX < 0) or (IY < 0) or (IX >= W) or (IY >= H) then
  begin
    Err := Format('(%d, %d) is outside the screen, which is %dx%d pixels.', [IX, IY, W, H]);
    Exit(False);
  end;
  Result := True;
end;

function PointArgs(const ToolName, ArgsJSON: string; out IX, IY: Integer;
  out Err: string): Boolean;
begin
  Err := '';
  Result := ArgInt(ArgsJSON, 'x', IX) and ArgInt(ArgsJSON, 'y', IY);
  if not Result then
    Err := ToolName + ' needs "x" and "y": a point in pixels of the last screenshot.';
end;

{ ---- screen_capture ---- }

function CapturesDir: string;
begin
  Result := JoinPath(GetHome, CUCapturesDirName);
end;

{ Keep the newest CUCapturesKept screenshots; delete the rest. }
procedure PruneCaptures(const Dir: string);
var
  SR: TSearchRec;
  Names: TStringList;
  i: Integer;
begin
  Names := TStringList.Create;
  try
    if FindFirst(JoinPath(Dir, 'shot-*.png'), faAnyFile, SR) = 0 then
    try
      repeat
        Names.Add(SR.Name);
      until FindNext(SR) <> 0;
    finally
      SysUtils.FindClose(SR);
    end;
    Names.Sort;   { the name starts with the time, so this is oldest first }
    for i := 0 to Names.Count - 1 - CUCapturesKept do
      SysUtils.DeleteFile(JoinPath(Dir, Names[i]));
  finally
    Names.Free;
  end;
end;

function Tool_Capture(const ArgsJSON: string; out ErrMsg: string): string;
var
  CU: TComputerUseConfig;
  B: TScreenBackend;
  Region: TScreenRect;
  ScrW, ScrH, SrcW, SrcH, OutW, OutH, ImgW, ImgH, Longest: Integer;
  HasRegion, Asked, Moved: Boolean;
  Dir, FileName, What, Err: string;
  From, Cur: TScreenPoint;
  HaveCur: Boolean;
  Geo: TShotGeometry;
begin
  Result := '';
  ErrMsg := '';
  if not SwitchAllows(CUToolCapture, False, CU, B, Result) then Exit;
  if LockedFloor(CUToolCapture, B, Result) then Exit;
  if not B.ScreenSize(ScrW, ScrH, ErrMsg) then Exit;

  HasRegion := ArgInt(ArgsJSON, 'width', Region.W) and ArgInt(ArgsJSON, 'height', Region.H);
  if HasRegion then
  begin
    ArgInt(ArgsJSON, 'x', Region.X);
    ArgInt(ArgsJSON, 'y', Region.Y);
    if (Region.X < 0) or (Region.Y < 0) or (Region.W < 1) or (Region.H < 1) or
       (Region.X + Region.W > ScrW) or (Region.Y + Region.H > ScrH) then
    begin
      ErrMsg := Format('the region x=%d y=%d width=%d height=%d does not fit the screen, ' +
        'which is %dx%d pixels. A region is given in SCREEN pixels.',
        [Region.X, Region.Y, Region.W, Region.H, ScrW, ScrH]);
      Exit;
    end;
    SrcW := Region.W;
    SrcH := Region.H;
    What := Format('the region %dx%d at (%d, %d) of your screen', [SrcW, SrcH, Region.X, Region.Y]);
  end
  else
  begin
    Region.X := 0; Region.Y := 0; Region.W := 0; Region.H := 0;
    SrcW := ScrW;
    SrcH := ScrH;
    What := 'your whole screen';
  end;

  if not OperatorAllows(CUToolCapture, ArgsJSON,
       'An agent wants to take a screenshot of ' + What + ' -- the real screen, ' +
       'with whatever is on it -- and send it to the model.' + AskTail, Asked, Result) then Exit;
  { the lock screen may have come up while the question waited }
  if LockedFloor(CUToolCapture, B, Result) then Exit;

  { scale a large picture down to the configured longest side }
  OutW := 0;
  OutH := 0;
  if SrcW > SrcH then Longest := SrcW else Longest := SrcH;
  if (CU.MaxImageEdge > 0) and (Longest > CU.MaxImageEdge) then
  begin
    OutW := (SrcW * CU.MaxImageEdge) div Longest;
    OutH := (SrcH * CU.MaxImageEdge) div Longest;
    if OutW < 1 then OutW := 1;
    if OutH < 1 then OutH := 1;
  end;

  Dir := CapturesDir;
  if not ForceDirectories(Dir) then
  begin
    ErrMsg := 'could not create ' + Dir;
    Exit;
  end;

  GLock.Enter;
  try
    Inc(GShotSeq);
    FileName := JoinPath(Dir, Format('shot-%s-%d.png',
      [FormatDateTime('yyyymmdd-hhnnss', Now), GShotSeq]));
    if not B.Capture(Region, OutW, OutH, FileName, ErrMsg) then Exit;
    if not PngSize(FileName, ImgW, ImgH) then
    begin
      ErrMsg := 'the screenshot program did not write a PNG at ' + FileName;
      Exit;
    end;
    Geo.Key := ShotKey;
    Geo.Origin.X := Region.X;
    Geo.Origin.Y := Region.Y;
    Geo.SrcW := SrcW;
    Geo.SrcH := SrcH;
    Geo.W := ImgW;
    Geo.H := ImgH;
    Geo.Seq := GShotSeq;
    RememberShot(Geo);
    { a look at the pointer too: if the person moved it, the quiet period
      starts now rather than at the agent's next action }
    HaveCur := ObservePointer(B, CU.QuietMs, Moved, From, Cur, Err);
    PruneCaptures(Dir);
  finally
    GLock.Leave;
  end;

  LogInfo('computer_use: screen_capture %s -> %dx%d image, %s',
    [What, ImgW, ImgH, FileName]);

  if HasRegion then
    Result := Format('Screenshot of the region %dx%d at (%d, %d) of the screen (the screen is %dx%d).',
      [SrcW, SrcH, Region.X, Region.Y, ScrW, ScrH])
  else
    Result := Format('Screenshot of the whole screen (%dx%d).', [ScrW, ScrH]);
  Result := Result + sLineBreak +
    Format('Image size: %dx%d pixels.', [ImgW, ImgH]);
  if (ImgW <> SrcW) or (ImgH <> SrcH) then
    Result := Result + ' Scaled down; the screen_* tools convert for you.';
  Result := Result + sLineBreak +
    'Coordinates for screen_click, screen_move and screen_scroll are pixels of THIS ' +
    'image: (0,0) is its top-left corner.';
  if HaveCur and (Cur.X >= Region.X) and (Cur.Y >= Region.Y) and
     (Cur.X < Region.X + SrcW) and (Cur.Y < Region.Y + SrcH) then
    Result := Result + sLineBreak + Format('The pointer is at (%d, %d) in this image.',
      [((Cur.X - Region.X) * ImgW) div SrcW, ((Cur.Y - Region.Y) * ImgH) div SrcH]);
  Result := Result + sLineBreak + 'Saved: ' + FileName;
  if CU.AttachImages then
  begin
    SetToolImageDir(Dir);
    Result := Result + sLineBreak + ToolImageMarker(FileName);
  end
  else
    Result := Result + sLineBreak + 'The picture is not attached (computer_use.attach_images ' +
              'is off): this result is all the model gets.';
end;

{ ---- screen_windows ---- }

function Tool_Windows(const ArgsJSON: string; out ErrMsg: string): string;
var
  CU: TComputerUseConfig;
  B: TScreenBackend;
  Wins: TScreenWindowArray;
  RaiseId: string;
  i: Integer;
  Lines: TStringList;
begin
  Result := '';
  ErrMsg := '';
  RaiseId := Trim(ArgStr(ArgsJSON, 'raise'));
  { bringing a window to the front changes the screen: that is control }
  if not SwitchAllows(CUToolWindows, RaiseId <> '', CU, B, Result) then Exit;
  if LockedFloor(CUToolWindows, B, Result) then Exit;

  if RaiseId <> '' then
  begin
    GLock.Enter;
    try
      if not ActionAllows(CUToolWindows, ArgsJSON,
           'bring window ' + RaiseId + ' to the front', CU, B, Result) then Exit;
      if not B.RaiseWindow(RaiseId, ErrMsg) then Exit;
      RememberPointer(B);
    finally
      GLock.Leave;
    end;
    LogInfo('computer_use: screen_windows raise id=%s', [RaiseId]);
    Result := 'Window ' + RaiseId + ' was asked to come to the front. Take a screenshot to see.';
    Exit;
  end;

  if not B.ListWindows(Wins, ErrMsg) then Exit;
  LogInfo('computer_use: screen_windows listed %d window(s)', [Length(Wins)]);
  if Length(Wins) = 0 then Exit('(no named windows are open)');
  Lines := TStringList.Create;
  try
    Lines.Add(Format('%d window(s). Rectangles are in SCREEN pixels: x, y, width x height.',
      [Length(Wins)]));
    for i := 0 to High(Wins) do
      Lines.Add(Format('id %s  at %d, %d  %dx%d  "%s"',
        [Wins[i].Id, Wins[i].Rect.X, Wins[i].Rect.Y, Wins[i].Rect.W, Wins[i].Rect.H,
         Wins[i].Title]));
    Result := TrimRight(Lines.Text);
  finally
    Lines.Free;
  end;
end;

{ ---- the tools that act ---- }

function Tool_Move(const ArgsJSON: string; out ErrMsg: string): string;
var
  CU: TComputerUseConfig;
  B: TScreenBackend;
  IX, IY, SX, SY: Integer;
begin
  Result := '';
  ErrMsg := '';
  if not SwitchAllows(CUToolMove, True, CU, B, Result) then Exit;
  if not PointArgs(CUToolMove, ArgsJSON, IX, IY, ErrMsg) then Exit;
  GLock.Enter;
  try
    if not ToScreen(B, IX, IY, SX, SY, ErrMsg) then Exit;
    if not ActionAllows(CUToolMove, ArgsJSON,
         Format('move the pointer to (%d, %d)', [SX, SY]), CU, B, Result) then Exit;
    if not B.MoveTo(SX, SY, ErrMsg) then Exit;
    RememberPointer(B);
  finally
    GLock.Leave;
  end;
  LogInfo('computer_use: screen_move to screen (%d, %d)', [SX, SY]);
  Result := Format('Pointer moved to screen pixel (%d, %d).', [SX, SY]);
end;

function Tool_Click(const ArgsJSON: string; out ErrMsg: string): string;
var
  CU: TComputerUseConfig;
  B: TScreenBackend;
  IX, IY, SX, SY, Button, Count: Integer;
  BName, What: string;
begin
  Result := '';
  ErrMsg := '';
  if not SwitchAllows(CUToolClick, True, CU, B, Result) then Exit;
  if not PointArgs(CUToolClick, ArgsJSON, IX, IY, ErrMsg) then Exit;
  BName := LowerCase(Trim(ArgStr(ArgsJSON, 'button')));
  if (BName = '') or (BName = 'left') then
  begin
    Button := 1; BName := 'left';
  end
  else if BName = 'middle' then Button := 2
  else if BName = 'right' then Button := 3
  else
  begin
    ErrMsg := 'screen_click: "button" is left, middle or right.';
    Exit;
  end;
  if ArgBool(ArgsJSON, 'double') then Count := 2 else Count := 1;
  GLock.Enter;
  try
    if not ToScreen(B, IX, IY, SX, SY, ErrMsg) then Exit;
    if Count = 2 then What := 'double-click' else What := 'click';
    What := Format('%s the %s button at (%d, %d)', [What, BName, SX, SY]);
    if not ActionAllows(CUToolClick, ArgsJSON, What, CU, B, Result) then Exit;
    { go there first, and look at what is under the pointer before pressing }
    if not B.MoveTo(SX, SY, ErrMsg) then Exit;
    RememberPointer(B);
    if OwnWindowFloor(CUToolClick, B.TitleUnderPointer, Result) then Exit;
    if not B.Click(SX, SY, Button, Count, ErrMsg) then Exit;
    RememberPointer(B);
  finally
    GLock.Leave;
  end;
  LogInfo('computer_use: screen_click %s button x%d at screen (%d, %d)', [BName, Count, SX, SY]);
  if Count = 2 then
    Result := Format('Double-clicked the %s button at screen pixel (%d, %d).', [BName, SX, SY])
  else
    Result := Format('Clicked the %s button at screen pixel (%d, %d).', [BName, SX, SY]);
  Result := Result + ' Take a screenshot to see what it did.';
end;

function Tool_Scroll(const ArgsJSON: string; out ErrMsg: string): string;
var
  CU: TComputerUseConfig;
  B: TScreenBackend;
  IX, IY, SX, SY, Amount, DX, DY: Integer;
  Dir: string;
begin
  Result := '';
  ErrMsg := '';
  if not SwitchAllows(CUToolScroll, True, CU, B, Result) then Exit;
  if not PointArgs(CUToolScroll, ArgsJSON, IX, IY, ErrMsg) then Exit;
  if not ArgInt(ArgsJSON, 'amount', Amount) then Amount := 3;
  if (Amount < 1) or (Amount > 30) then
  begin
    ErrMsg := 'screen_scroll: "amount" is 1 to 30 wheel notches.';
    Exit;
  end;
  Dir := LowerCase(Trim(ArgStr(ArgsJSON, 'direction')));
  DX := 0;
  DY := 0;
  if (Dir = '') or (Dir = 'down') then
  begin
    DY := Amount; Dir := 'down';
  end
  else if Dir = 'up' then DY := -Amount
  else if Dir = 'right' then DX := Amount
  else if Dir = 'left' then DX := -Amount
  else
  begin
    ErrMsg := 'screen_scroll: "direction" is up, down, left or right.';
    Exit;
  end;
  GLock.Enter;
  try
    if not ToScreen(B, IX, IY, SX, SY, ErrMsg) then Exit;
    if not ActionAllows(CUToolScroll, ArgsJSON,
         Format('scroll %s %d notch(es) at (%d, %d)', [Dir, Amount, SX, SY]), CU, B, Result) then Exit;
    if not B.Scroll(SX, SY, DX, DY, ErrMsg) then Exit;
    RememberPointer(B);
  finally
    GLock.Leave;
  end;
  LogInfo('computer_use: screen_scroll %s x%d at screen (%d, %d)', [Dir, Amount, SX, SY]);
  Result := Format('Scrolled %s %d notch(es) at screen pixel (%d, %d).', [Dir, Amount, SX, SY]);
end;

{ A short, one-line form of text for a question or a log line. }
function Shown(const S: string; Max: Integer): string;
begin
  Result := StringReplace(StringReplace(S, #13, '', [rfReplaceAll]), #10, '\n', [rfReplaceAll]);
  if Length(Result) > Max then Result := Copy(Result, 1, Max) + '...';
end;

function Tool_Type(const ArgsJSON: string; out ErrMsg: string): string;
var
  CU: TComputerUseConfig;
  B: TScreenBackend;
  Text, Into, Title: string;
  i: Integer;
begin
  Result := '';
  ErrMsg := '';
  if not SwitchAllows(CUToolType, True, CU, B, Result) then Exit;
  Text := ArgStr(ArgsJSON, 'text');
  Into := ArgStr(ArgsJSON, 'into');
  if Text = '' then
  begin
    ErrMsg := 'screen_type needs "text": what to type.';
    Exit;
  end;
  if Length(Text) > CUMaxTypeChars then
  begin
    ErrMsg := Format('screen_type: at most %d characters in one call.', [CUMaxTypeChars]);
    Exit;
  end;
  { control characters are key presses in disguise (a ^W, an escape):
    only the line break and the tab are text }
  for i := 1 to Length(Text) do
    if (Text[i] < ' ') and not CharInSet(Text[i], [#9, #10, #13]) then
    begin
      ErrMsg := 'screen_type: the text has a control character; use screen_key for keys.';
      Exit;
    end;
  GLock.Enter;
  try
    if CredentialFloor(B, Into, Result) then Exit;
    if not ActionAllows(CUToolType, ArgsJSON,
         'type "' + Shown(Text, 200) + '" into whatever has the keyboard', CU, B, Result) then Exit;
    { the window with the keyboard may have changed while the question
      waited -- to PasClaw's own, if the answer was given on this screen }
    if CredentialFloor(B, Into, Result) then Exit;
    Title := KeyboardWindowTitle(B);
    if OwnWindowFloor(CUToolType, Title, Result) then Exit;
    if not B.TypeText(Text, ErrMsg) then Exit;
    RememberPointer(B);
  finally
    GLock.Leave;
  end;
  { the text itself is not logged: what a person has typed for them can
    be private even when it is not a password }
  LogInfo('computer_use: screen_type %d character(s) into "%s"', [Length(Text), Shown(Title, 80)]);
  Result := Format('Typed %d character(s).', [Length(Text)]);
  if Title <> '' then Result := Result + ' The window with the keyboard was "' + Title + '".';
  Result := Result + ' Take a screenshot to see the result.';
end;

function Tool_Key(const ArgsJSON: string; out ErrMsg: string): string;
var
  CU: TComputerUseConfig;
  B: TScreenBackend;
  Chords, One: TScreenChordArray;
  Keys, Done, Floor: string;
  I: Integer;
begin
  Result := '';
  ErrMsg := '';
  if not SwitchAllows(CUToolKey, True, CU, B, Result) then Exit;
  Keys := ArgStr(ArgsJSON, 'keys');
  if Keys = '' then Keys := ArgStr(ArgsJSON, 'key');
  if not ParseKeyChords(Keys, Chords, ErrMsg) then Exit;
  if ChordFloor(Chords, Result) then Exit;
  GLock.Enter;
  try
    if not ActionAllows(CUToolKey, ArgsJSON, 'press ' + ChordsText(Chords), CU, B, Result) then Exit;
    (* One chord at a time, and the window with the keyboard looked at
       before each: a chord can move the keyboard (alt+tab), and the next
       one must not then land in PasClaw's own window. *)
    Done := '';
    SetLength(One, 1);
    for I := 0 to High(Chords) do
    begin
      if I > 0 then Sleep(KeyChordSettleMs);     { let a focus change land }
      if OwnWindowFloor(CUToolKey, KeyboardWindowTitle(B), Floor) then
      begin
        RememberPointer(B);
        if Done = '' then Result := Floor
        else Result := 'Pressed ' + Done + ', then stopped: ' + Floor;
        if Done <> '' then LogInfo('computer_use: screen_key %s, then stopped at PasClaw''s own window', [Done]);
        Exit;
      end;
      One[0] := Chords[I];
      if not B.PressKeys(One, ErrMsg) then Exit;
      if Done <> '' then Done := Done + ' ';
      Done := Done + ChordsText(One);
    end;
    RememberPointer(B);
  finally
    GLock.Leave;
  end;
  LogInfo('computer_use: screen_key %s', [ChordsText(Chords)]);
  Result := 'Pressed ' + ChordsText(Chords) + '. Take a screenshot to see the result.';
end;

{ ---- registration ---- }

procedure Add(R: TToolRegistry; const Name, Description, Schema: string;
  Handler: TToolHandler; Category: TToolCategory);
var
  T: TTool;
begin
  T := Default(TTool);
  T.Name := Name;
  T.Description := Description;
  T.Schema := Schema;
  T.Handler := Handler;
  T.IsCore := False;
  T.Category := Category;
  R.Register(T);
end;

type
  TCUOwned = class
    function Owned(const T: TTool): Boolean;
  end;

function TCUOwned.Owned(const T: TTool): Boolean;
begin
  Result := (T.Name = CUToolCapture) or (T.Name = CUToolWindows) or
    (T.Name = CUToolMove) or (T.Name = CUToolClick) or
    (T.Name = CUToolScroll) or (T.Name = CUToolType) or (T.Name = CUToolKey);
end;

procedure ApplyComputerUseTools(R: TToolRegistry; const CU: TComputerUseConfig);
var
  O: TCUOwned;
begin
  if R = nil then Exit;
  O := TCUOwned.Create;
  try
    R.UnregisterWhere(O.Owned);
  finally
    O.Free;
  end;
  RegisterComputerUseTools(R, CU);
end;

procedure RegisterComputerUseTools(R: TToolRegistry; const CU: TComputerUseConfig);
const
  Point =
    '"x":{"type":"integer","description":"Pixels from the left of the last screen_capture image."},' +
    '"y":{"type":"integer","description":"Pixels from the top of the last screen_capture image."}';
begin
  if (R = nil) or not CU.Enabled then Exit;

  Add(R, CUToolCapture,
    'Take a screenshot of the REAL screen of the computer PasClaw runs on (not a PasClaw ' +
    'window) and see it as an image. Returns the image''s pixel size; the other screen_* ' +
    'tools take coordinates in pixels of the most recent screenshot. With no arguments, ' +
    'the whole screen; with x, y, width, height (in screen pixels), that region. The ' +
    'person may be asked first. Refused while the screen is locked.',
    '{"type":"object","properties":{' +
    '"x":{"type":"integer","description":"Left edge of a region, in screen pixels."},' +
    '"y":{"type":"integer","description":"Top edge of a region, in screen pixels."},' +
    '"width":{"type":"integer","description":"Width of a region, in screen pixels."},' +
    '"height":{"type":"integer","description":"Height of a region, in screen pixels."}' +
    '}}',
    Tool_Capture, tcReadOnly);

  if CU.Control then
    Add(R, CUToolWindows,
      'List the open windows on the real screen: id, position, size and title, one per ' +
      'line (in screen pixels). With "raise" set to an id from the list, bring that ' +
      'window to the front instead (the person may be asked first).',
      '{"type":"object","properties":{' +
      '"raise":{"type":"string","description":"A window id from the list, to bring to the front."}' +
      '}}',
      Tool_Windows, tcMutating)
  else
    Add(R, CUToolWindows,
      'List the open windows on the real screen: id, position, size and title, one per ' +
      'line (in screen pixels).',
      '{"type":"object","properties":{}}',
      Tool_Windows, tcReadOnly);

  if not CU.Control then Exit;

  Add(R, CUToolMove,
    'Move the real mouse pointer to a point of the last screenshot. The person is asked ' +
    'first unless they allowed it; if they are using the computer the move is not made ' +
    'and the result says so.',
    '{"type":"object","properties":{' + Point + '},"required":["x","y"]}',
    Tool_Move, tcMutating);

  Add(R, CUToolClick,
    'Click the real mouse at a point of the last screenshot. Take a screenshot first, ' +
    'click, then take another to see what happened. The person is asked first unless ' +
    'they allowed it; if they are using the computer the click is not made and the ' +
    'result says so.',
    '{"type":"object","properties":{' + Point + ',' +
    '"button":{"type":"string","enum":["left","middle","right"],"description":"Default left."},' +
    '"double":{"type":"boolean","description":"True for a double click."}' +
    '},"required":["x","y"]}',
    Tool_Click, tcMutating);

  Add(R, CUToolScroll,
    'Turn the mouse wheel at a point of the last screenshot.',
    '{"type":"object","properties":{' + Point + ',' +
    '"direction":{"type":"string","enum":["up","down","left","right"],"description":"Default down."},' +
    '"amount":{"type":"integer","minimum":1,"maximum":30,"description":"Wheel notches (default 3)."}' +
    '},"required":["x","y"]}',
    Tool_Scroll, tcMutating);

  Add(R, CUToolType,
    'Type text on the real keyboard, into whatever window has the keyboard (click the ' +
    'field first). Never for passwords, PINs or other secrets: that is refused, and the ' +
    'person types those. For keys such as Enter or ctrl+s use screen_key.',
    '{"type":"object","properties":{' +
    '"text":{"type":"string","description":"The text to type. A line break presses Enter."},' +
    '"into":{"type":"string","description":"What you are typing into, e.g. \"the search box\"."}' +
    '},"required":["text"]}',
    Tool_Type, tcMutating);

  Add(R, CUToolKey,
    'Press a key or a chord on the real keyboard: "enter", "tab", "escape", "ctrl+s", ' +
    '"alt+tab", "shift+f10"; a few in a row separated by spaces ("ctrl+a ctrl+c"). ' +
    'Modifiers: ctrl, alt, shift, super (cmd / win). Chords that close or quit things ' +
    '(alt+f4, ctrl+w, ctrl+q, cmd+q, cmd+w and the like) are always refused.',
    '{"type":"object","properties":{' +
    '"keys":{"type":"string","description":"A key or chord, or several separated by spaces."}' +
    '},"required":["keys"]}',
    Tool_Key, tcMutating);
end;

initialization
  GLock := TCriticalSection.Create;

finalization
  FreeAndNil(GLock);

end.
