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
  PasClaw.Platform.Screen,
  PasClaw.ComputerUse.Overlay;

const
  { between the chords of one screen_key call }
  KeyChordSettleMs = 120;
  CUMaxTypeChars   = 2000;
  CUMaxChords      = 8;
  (* After the person's input, how long it has to be quiet before the
     agent acts again ("computer_use": {"quiet_ms"}). It was 3000. *)
  CUDefaultQuietMs = 1500;
  (* The pointer has to be this many pixels from where the agent left it
     before that counts as the person taking over ("computer_use":
     {"takeover_px"}): a mouse on a desk trembles by a pixel or two. *)
  CUDefaultTakeoverPx = 16;
  CUMaxTakeoverPx     = 200;
  { a batch (screen_do, or an action with "window" / "capture_after") }
  CUMaxBatchSteps  = 10;
  CUMaxPauseMs     = 2000;     { one "wait_ms" step }
  CUBatchMaxMs     = 60000;    { all its waits together, and its whole run }
  { bringing a window to the front: how long it is given to arrive, and
    to settle once it has }
  CUWindowWaitMs   = 1500;
  CUWindowSettleMs = 150;
  { screen_wait }
  CUWaitDefaultMs   = 15000;
  CUWaitMaxMs       = 60000;
  CUStableDefaultMs = 800;
  CUStableMinMs     = 200;
  CUStableMaxMs     = 10000;
  { two samples of the screen: a cell differs when a colour of it does by
    more than this; "it changed" needs this many cells }
  CUSampleTolerance   = 10;
  CUSampleChangeCells = 3;
  { screen_read }
  CUReadDefaultDepth = 8;
  CUReadMaxDepth     = 16;
  CUReadDefaultNodes = 150;
  CUReadMaxNodes     = 400;
  CUReadHardNodes    = 1500;   { read before a filter picks from them }

type
  TCUVerb = (cvCapture, cvWindows, cvRaise, cvMove, cvClick, cvScroll,
             cvType, cvKey,
             cvPause,     { a batch's "wait_ms": do nothing for a moment }
             cvWait,      { wait, here, for the screen (screen_wait) }
             cvRead,      { a window's controls as text (screen_read) }
             cvBatch,     { several steps, one question (screen_do) }
             cvAnnotate); { marks on the screen, drawn by the client (screen_point) }

  (* One step of a batch: what one verb needs, and nothing about who asks
     or how the pause is set (the batch's own request carries that). *)
  TCUStep = record
    Verb: TCUVerb;
    X, Y, Button, Count, DX, DY: Integer;
    HasRegion: Boolean;
    Region: TScreenRect;
    Text, Into, Keys, WindowId: string;
    Ms: Integer;
    Until_: string;
    StableMs, TimeoutMs: Integer;
  end;
  TCUStepArray = array of TCUStep;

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
    (* raise: the window to bring to the front. click, scroll, type, key
       (in a batch): the window the action is FOR -- brought to the front
       first, and the action not done unless it got there. capture, wait,
       read: the window they are about. *)
    WindowId: string;
    TakeoverPx: Integer;     { the takeover deadzone, in pixels }
    Ms: Integer;             { pause }
    Until_: string;          { wait: "stable" (default), "change", "text" }
    StableMs, TimeoutMs: Integer;  { wait }
    HasPoint: Boolean;       { read: the control at X, Y rather than a window }
    Depth, MaxNodes: Integer;      { read }
    Roles, Find: string;     { read: only these roles ("button,menuitem"), only this text }
    Steps: TCUStepArray;     { batch }
    (* The pause when the person takes over is off ("computer_use":
       {"takeover": false}). Off-by-default fields, so a request made
       with Default() pauses, as before. *)
    NoTakeover: Boolean;
    (* For the client's overlay, read by it and not by this unit: its own
       pointer off ("pointer": false), the corner stop off ("corner_stop":
       false). *)
    NoPointer, NoCornerStop: Boolean;
    Marks: TCUMarkArray;     { annotate: what to draw }
    MarkSecs: Integer;       { annotate: for how long (0: the default) }
    MarkClear: Boolean;      { annotate: take what is drawn away first }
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
    HasShot: Boolean;        { capture: the screen rectangle the picture shows }
    Shot: TScreenRect;
    HaveFg: Boolean;         { after an action: the window with the keyboard }
    Fg: TScreenWindow;
    Note: string;            { what was done, in words (an action, a wait) }
    TimedOut: Boolean;       { wait: it ended at its limit }
    Batch: Boolean;          { a batch ran: Log has a line for each step }
    Log: array of string;
    StepsDone, StepsTotal: Integer;
    Stopped: Boolean;        { a batch that ended before its last step }
    StopWhy: string;
    HaveNodes: Boolean;      { read }
    Nodes: TScreenNodeArray;
    NodesTruncated: Boolean;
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
    (* Has the person told the agent to stop (Studio's Esc Esc, the turn
       cancelled)? Looked at between the steps of a batch and during a
       wait. Why is the refusal to give. *)
    function Stopped(out Why: string): Boolean; virtual;
    (* Did the person press a key in the last AgoMs milliseconds, as far
       as the host can tell (Studio's keyboard hook, which knows its own
       keys from the agent's)? With it, a pointer that moved at all is a
       takeover, deadzone or not. *)
    function PersonInputSince(AgoMs: Int64): Boolean; virtual;
    (* The agent is about to move the pointer to the screen pixel X, Y and
       act there (a move, a click, a scroll). A client draws its own
       pointer going there first, briefly (CUGlideMs). The stop is looked
       at again after it, before anything is pressed. *)
    procedure Aiming(const Req: TCURequest; X, Y: Integer); virtual;
    (* Every acting step (a raise, a move, a click, a scroll, typing,
       keys), alone or in a batch, once the person has said yes and before
       anything is sent to the screen: a client takes the agent's marks
       away here -- they were for the person, before this. *)
    procedure Acting(const Req: TCURequest); virtual;
    (* A screenshot is being taken (On), or is done. A client whose own
       windows cannot be kept out of screenshots any other way hides them
       for that moment. *)
    procedure Capturing(On: Boolean); virtual;
    (* screen_point: draw Req.Marks on this screen. False with Msg when
       there is nothing here to draw with (the gateway's own screen). *)
    function Annotate(const Req: TCURequest; out Msg: string): Boolean; virtual;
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

(* HARD FLOOR 4's decision. Is this window one of PasClaw's own?

     - a window of THIS process (Studio's main window, its mini bar, its
       strip; whatever the gateway process shows), or one such a window
       owns: yes, whatever its title;
     - a window of another PasClaw program (pasclaw, PasclawStudio,
       PasclawDesktop...: the program's file name starts with "pasclaw"):
       yes -- Studio beside a gateway that works its own screen is where
       that gateway's questions are answered;
     - a window of a browser or a terminal: by its title, as before. A
       PasClaw page is the browser's window and `pasclaw tui` the
       terminal's, and the title is all that says so;
     - a window of any other program: no, whatever its title. An editor
       with PasclawStudio.dpr open is not PasClaw;
     - a window whose process cannot be told: by its title, as before. *)
function CUIsOwnWindow(const P: TScreenProc; const Title: string): Boolean;

{ Is this program (TScreenProc.Exe) one whose window titles are somebody
  else's text: a browser (the page's title) or a terminal (the command)? }
function CUTitleHostExe(const Exe: string): Boolean;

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

{ ---- the rules as plain functions, so they can be tested as such ---- }

(* THE TAKEOVER RULE. The pointer was left at Last and is now at Cur: did
   the person take over? Not when it has not moved. Yes when it moved and
   a key or a mouse button of theirs was seen (PersonInput). Otherwise
   only when it moved DeadzonePx or more, measured along the axis it moved
   furthest on -- so the tremble of a mouse on a desk is not a takeover.
   A deadzone of 0 or 1 makes any movement one. *)
function CUTakeoverMoved(const Last, Cur: TScreenPoint; DeadzonePx: Integer;
  PersonInput: Boolean): Boolean;
function CUPointerDistance(const A, B: TScreenPoint): Integer;

(* A picture ImgW x ImgH of the screen rectangle Shot: the screen pixel
   image pixel (IX, IY) stands for (the middle of them, when the picture
   was scaled down), and back. CUScreenToImage is False for a screen pixel
   the picture does not show. *)
procedure CUImageToScreen(const Shot: TScreenRect; ImgW, ImgH, IX, IY: Integer;
  out SX, SY: Integer);
function CUScreenToImage(const Shot: TScreenRect; ImgW, ImgH, SX, SY: Integer;
  out IX, IY: Integer): Boolean;

{ R cut down to a screen ScrW x ScrH; False when nothing of it is on it. }
function CUClipRect(const R: TScreenRect; ScrW, ScrH: Integer; out C: TScreenRect): Boolean;

(* May this batch run? Its size, the order of its steps and its waits;
   not the floors, which each step meets as it is done. False with Err. *)
function CUCheckBatch(const Req: TCURequest; out Err: string): Boolean;

{ A request for one verb, as a step. }
function CUStepOf(const Req: TCURequest): TCUStep;

(* Does this request move the pointer or press a key -- or, a batch, does
   any step of it? What only looks (a capture, the window list, a wait, a
   read, a pause) does not, and is what a computer offered at "look" does. *)
function CURequestActs(const Req: TCURequest): Boolean;

(* Two samples of the screen (TScreenBackend.Sample): how many cells
   differ. And is Frame a picture not seen in the last two: something
   that goes back and forth between two pictures (a blinking caret) is
   not new each time. *)
function CUFrameDiffCells(const A, B: TBytes): Integer;
function CUFrameIsNew(const Frame, Prev, BeforePrev: TBytes): Boolean;

(* What the person sees while a question about Req is up: where each
   click, move or scroll would land and what it will do there, as marks
   (a batch's steps numbered). Nothing for what has no point. *)
function CUPreviewMarks(const Req: TCURequest): TCUMarkArray;

{ "4242 "Notes" at 5, 6  300x200": a window, for a result. }
function CUWindowText(const W: TScreenWindow): string;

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
  PasClaw.Utils,          { Utf8SafeTruncate }
  PasClaw.Crypto.HMAC;    { BytesToBase64 / Base64ToBytes }

function TCUAsker.AskedBefore(const Req: TCURequest): Boolean;
begin
  Result := False;
end;

procedure TCUAsker.Injecting(On: Boolean);
begin
end;

function TCUAsker.Stopped(out Why: string): Boolean;
begin
  Why := '';
  Result := False;
end;

function TCUAsker.PersonInputSince(AgoMs: Int64): Boolean;
begin
  Result := False;
end;

procedure TCUAsker.Aiming(const Req: TCURequest; X, Y: Integer);
begin
end;

procedure TCUAsker.Acting(const Req: TCURequest);
begin
end;

procedure TCUAsker.Capturing(On: Boolean);
begin
end;

function TCUAsker.Annotate(const Req: TCURequest; out Msg: string): Boolean;
begin
  Msg := 'Not available here: marks on the screen are drawn by the PasClaw Studio or ' +
         'Desktop that offers its computer, and this is the computer PasClaw itself runs ' +
         'on. Say where it is in words instead (the window, and what is near it).';
  Result := False;
end;

const
  VerbNames: array[TCUVerb] of string = (
    'capture', 'windows', 'raise', 'move', 'click', 'scroll', 'type', 'key',
    'pause', 'wait', 'read', 'batch', 'annotate');

function SamePoint(const A, B: TScreenPoint): Boolean;
begin
  Result := (A.X = B.X) and (A.Y = B.Y);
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

function CUTitleHostExe(const Exe: string): Boolean;
const
  { matched from the start of the name, so "chrome" is also
    "chrome_crashpad", "firefox" also "firefox-esr" }
  Hosts: array[0..37] of string = (
    { browsers }
    'chrome', 'chromium', 'msedge', 'firefox', 'brave', 'opera', 'vivaldi', 'iexplore',
    'safari', 'arc', 'waterfox', 'librewolf', 'zen', 'thorium', 'epiphany', 'falkon',
    'konqueror', 'webkit', 'electron',
    { terminals and what runs in them }
    'conhost', 'openconsole', 'windowsterminal', 'wt', 'cmd', 'powershell', 'pwsh',
    'mintty', 'alacritty', 'wezterm', 'kitty', 'xterm', 'konsole', 'gnome-terminal',
    'xfce4-terminal', 'tilix', 'terminator', 'urxvt', 'lxterminal');
var
  i: Integer;
  L: string;
begin
  L := LowerCase(Exe);
  for i := Low(Hosts) to High(Hosts) do
    if Copy(L, 1, Length(Hosts[i])) = Hosts[i] then Exit(True);
  Result := False;
end;

function CUIsOwnWindow(const P: TScreenProc; const Title: string): Boolean;
begin
  if P.Known then
  begin
    if P.Own then Exit(True);
    if P.Exe <> '' then
    begin
      if Copy(LowerCase(P.Exe), 1, 7) = 'pasclaw' then Exit(True);
      if not CUTitleHostExe(P.Exe) then Exit(False);
    end;
  end;
  Result := IsOwnWindowTitle(Title);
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
   questions, or switch its own limits off in Settings. Whose a window is
   goes by the process that made it where that can be told, and by its
   title where it cannot or where the title is all there is
   (CUIsOwnWindow). True = refused. *)
function OwnWindowFloor(const ToolName: string; const P: TScreenProc; const Title: string;
  out Msg: string): Boolean;
var
  Shown_: string;
begin
  Msg := '';
  Result := CUIsOwnWindow(P, Title);
  if Result then
  begin
    Shown_ := Title;
    if Shown_ = '' then Shown_ := '(no title)';
    Msg := 'Refused: that is one of PasClaw''s own windows ("' + Shown_ + '"). The agent ' +
           'never clicks, types or presses keys there -- it is where the person answers ' +
           'the agent''s questions -- and no setting or permission changes that. If the ' +
           'keyboard is in PasClaw''s window because the person has just answered a ' +
           'question there, click the window you mean first; "allow for this session" ' +
           'stops the questions from taking the keyboard away.';
    Refused(ToolName, 'the target is a PasClaw window ("' + Shown_ + '")');
  end;
end;

(* The floor for the window the keyboard goes to: the focused one, or,
   where nothing says which that is (X with no window manager), the one
   under the pointer. Title is that window's. True = refused. *)
function KeyboardFloor(const ToolName: string; B: TScreenBackend; out Title, Msg: string): Boolean;
var
  P: TScreenProc;
begin
  Title := B.FocusTitle;
  P := B.FocusProc;
  if (Title = '') and not P.Known then
  begin
    Title := B.TitleUnderPointer;
    P := B.UnderPointerProc;
  end;
  Result := OwnWindowFloor(ToolName, P, Title, Msg);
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
  GSeenMs: Int64 = 0;             { when the agent last acted or looked }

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
    GSeenMs := 0;
  finally
    GLock.Leave;
  end;
end;

function CUPointerDistance(const A, B: TScreenPoint): Integer;
begin
  Result := Abs(A.X - B.X);
  if Abs(A.Y - B.Y) > Result then Result := Abs(A.Y - B.Y);
end;

function CUTakeoverMoved(const Last, Cur: TScreenPoint; DeadzonePx: Integer;
  PersonInput: Boolean): Boolean;
var
  D: Integer;
begin
  D := CUPointerDistance(Last, Cur);
  if D = 0 then Exit(False);
  if PersonInput then Exit(True);
  Result := D >= DeadzonePx;
end;

function TakeoverPxOf(const Req: TCURequest): Integer;
begin
  Result := Req.TakeoverPx;
  if Result < 0 then Result := 0;
  if Result > CUMaxTakeoverPx then Result := CUMaxTakeoverPx;
end;

(* Did the person press a key or a button, as far as anything here can
   tell: one is held down now, or the host saw a key of theirs since the
   agent last acted or looked. *)
function PersonInput(B: TScreenBackend; Asker: TCUAsker): Boolean;
begin
  Result := B.PersonInputNow = stYes;
  if (not Result) and (Asker <> nil) and (GSeenMs > 0) then
    Result := Asker.PersonInputSince(NowMs - GSeenMs);
end;

(* Look where the pointer is. If it is not where it was last seen -- the
   agent's own last action, or the last look -- by more than the deadzone
   (CUTakeoverMoved), the person moved it: remember the new place and
   start the quiet period. A drift inside the deadzone leaves the place
   it is measured from where it was, so a slow creep still adds up. The
   first look ever starts a quiet period too, since nothing is known
   about what came before. Moved says whether this look found it moved.
   Under GLock. *)
function ObservePointer(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  out Moved: Boolean; out From, Cur: TScreenPoint; out Err: string): Boolean;
begin
  Moved := False;
  From := GPointer;
  if not B.PointerPos(Cur, Err) then Exit(False);
  if not GHavePointer then
  begin
    GHavePointer := True;
    GPointer := Cur;
    From := Cur;
    GQuietUntil := NowMs + Req.QuietMs;
  end
  else if (not SamePoint(Cur, GPointer)) and
          CUTakeoverMoved(GPointer, Cur, TakeoverPxOf(Req), PersonInput(B, Asker)) then
  begin
    Moved := True;
    GPointer := Cur;
    GQuietUntil := NowMs + Req.QuietMs;
  end;
  GSeenMs := NowMs;
  Result := True;
end;

function TookOverText(const From, Cur: TScreenPoint; QuietMs: Integer): string;
begin
  Result := CUTookOverNote(From, Cur, QuietMs);
end;

(* True = go ahead. False with Refusal when the person has the pointer: it
   moved since the agent's last action, or it moved a moment ago and has
   not yet been still for the quiet period. Under GLock. *)
function TakeoverAllows(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  out Refusal: string): Boolean;
var
  Moved: Boolean;
  From, Cur: TScreenPoint;
  Err: string;
  Left: Int64;
begin
  Refusal := '';
  if not ObservePointer(B, Req, Asker, Moved, From, Cur, Err) then
  begin
    Refusal := 'Not done: could not read the pointer''s position (' + Err + '), so ' +
               'there is no telling whether the person is using the computer.';
    Exit(False);
  end;
  if Moved then
  begin
    Refusal := TookOverText(From, Cur, Req.QuietMs);
    Exit(False);
  end;
  Left := GQuietUntil - NowMs;
  if Left > 0 then
  begin
    Refusal := CUStillQuietNote(Integer(Left));
    Exit(False);
  end;
  Result := True;
end;

(* After the person has just answered the permission question -- which
   they did with this mouse and keyboard, so the pointer has of course
   moved -- their yes is the hand-back. All that is waited for is the
   pointer coming to rest (within a couple of pixels: a mouse on a desk
   trembles), so the action does not land under a hand still on the
   mouse. False when it never rests within the quiet period. Under
   GLock. *)
function SettledAfterAnswer(B: TScreenBackend; QuietMs: Integer; out Refusal: string): Boolean;
const
  StepMs = 150;
  RestPx = 2;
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
    if CUPointerDistance(A, C) <= RestPx then
    begin
      GHavePointer := True;
      GPointer := C;
      GQuietUntil := 0;
      GSeenMs := NowMs;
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

{ After an action of the agent's own: where it left the pointer. Movement
  the agent caused is never taken for the person's. }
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
  GSeenMs := NowMs;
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
  if (not Req.NoTakeover) and not Asker.AskedBefore(Req) then
    if not TakeoverAllows(B, Req, Asker, Msg) then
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
  if Length(Result) > Max then Result := Utf8SafeTruncate(Result, Max) + '...';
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

{ ---- windows ---- }

function CUWindowText(const W: TScreenWindow): string;
begin
  Result := W.Id;
  if W.Title <> '' then Result := Result + ' "' + Shown(W.Title, 80) + '"';
  if (W.Rect.W > 0) and (W.Rect.H > 0) then
    Result := Result + Format(' at %d, %d  %dx%d', [W.Rect.X, W.Rect.Y, W.Rect.W, W.Rect.H]);
end;

{ "window 123 "Notes"": for a question or a result. }
function WinLabel(B: TScreenBackend; const Id: string): string;
var
  W: TScreenWindow;
  Err: string;
begin
  Result := 'window ' + Id;
  if B.WindowInfo(Id, W, Err) and (W.Title <> '') then
    Result := Result + ' "' + Shown(W.Title, 60) + '"';
end;

procedure NoteForeground(B: TScreenBackend; var O: TCUOutcome);
begin
  O.HaveFg := B.Foreground(O.Fg);
end;

function ForegroundSaid(B: TScreenBackend): string;
var
  W: TScreenWindow;
begin
  if B.Foreground(W) then Result := 'The foreground window is ' + CUWindowText(W) + '.'
  else Result := '';
end;

(* Bring window Id to the front and see that it got there. Arrived:
   stYes it has the keyboard; stNo it did not come (Why says what is in
   front instead); stUnknown this computer cannot say. False with Err
   when the window could not even be asked. *)
function BringToFront(B: TScreenBackend; const Id: string; out Arrived: TScreenTri;
  out Err: string): Boolean;
var
  Deadline: Int64;
begin
  Err := '';
  Arrived := B.IsForeground(Id);
  if Arrived = stYes then Exit(True);
  if not B.RaiseWindow(Id, Err) then Exit(False);
  Deadline := NowMs + CUWindowWaitMs;
  repeat
    Sleep(50);
    Arrived := B.IsForeground(Id);
  until (Arrived = stYes) or (NowMs > Deadline);
  { a moment for the window to take the keyboard and paint }
  Sleep(CUWindowSettleMs);
  if Arrived <> stYes then Arrived := B.IsForeground(Id);
  RememberPointer(B);
  Result := True;
end;

(* An action that names a window: that window is brought to the front
   first, and the action is not done unless it got there. True = go on. *)
function EnsureWindow(B: TScreenBackend; const Req: TCURequest; var O: TCUOutcome): Boolean;
var
  Arrived: TScreenTri;
begin
  if Req.WindowId = '' then Exit(True);
  if not BringToFront(B, Req.WindowId, Arrived, O.Err) then Exit(False);
  Result := Arrived <> stNo;
  if not Result then
  begin
    O.Refusal := 'Not done: ' + WinLabel(B, Req.WindowId) + ' did not come to the front, ' +
      'so nothing was sent to it. ' + ForegroundSaid(B);
    Refused(Req.Tool, 'window ' + Req.WindowId + ' did not come to the front');
  end;
end;

function InWindow(B: TScreenBackend; const Req: TCURequest): string;
begin
  if Req.WindowId = '' then Result := ''
  else Result := ' in ' + WinLabel(B, Req.WindowId);
end;

{ ---- each verb: what it would do (for the question), then doing it ---- }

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

function CUClipRect(const R: TScreenRect; ScrW, ScrH: Integer; out C: TScreenRect): Boolean;
var
  X2, Y2: Integer;
begin
  C.X := R.X;
  C.Y := R.Y;
  X2 := R.X + R.W;
  Y2 := R.Y + R.H;
  if C.X < 0 then C.X := 0;
  if C.Y < 0 then C.Y := 0;
  if X2 > ScrW then X2 := ScrW;
  if Y2 > ScrH then Y2 := ScrH;
  C.W := X2 - C.X;
  C.H := Y2 - C.Y;
  Result := (C.W > 0) and (C.H > 0);
  if not Result then
  begin
    C.W := 0;
    C.H := 0;
  end;
end;

procedure CUImageToScreen(const Shot: TScreenRect; ImgW, ImgH, IX, IY: Integer;
  out SX, SY: Integer);
begin
  { the middle of the screen pixels this image pixel stands for }
  SX := Shot.X + (IX * Shot.W + Shot.W div 2) div ImgW;
  SY := Shot.Y + (IY * Shot.H + Shot.H div 2) div ImgH;
end;

function CUScreenToImage(const Shot: TScreenRect; ImgW, ImgH, SX, SY: Integer;
  out IX, IY: Integer): Boolean;
begin
  IX := 0;
  IY := 0;
  Result := (Shot.W > 0) and (Shot.H > 0) and (SX >= Shot.X) and (SY >= Shot.Y) and
            (SX < Shot.X + Shot.W) and (SY < Shot.Y + Shot.H);
  if not Result then Exit;
  IX := ((SX - Shot.X) * ImgW) div Shot.W;
  IY := ((SY - Shot.Y) * ImgH) div Shot.H;
end;

(* The part of the screen a capture, a wait or a read is about: a window's
   rectangle (clipped to the screen), a region, or the whole screen
   (Region.W = 0). What names it for the question. False with O.Err. *)
function AreaOf(B: TScreenBackend; const Req: TCURequest; var O: TCUOutcome;
  out Region: TScreenRect; out What: string): Boolean;
var
  W: TScreenWindow;
begin
  Result := False;
  Region := Default(TScreenRect);
  What := 'your whole screen';
  if not B.ScreenSize(O.ScrW, O.ScrH, O.Err) then Exit;
  if Req.WindowId <> '' then
  begin
    if not B.WindowInfo(Req.WindowId, W, O.Err) then Exit;
    if not CUClipRect(W.Rect, O.ScrW, O.ScrH, Region) then
    begin
      O.Err := 'window ' + Req.WindowId + ' is not on the screen (minimised, or off its ' +
               'edge). Bring it to the front first.';
      Exit;
    end;
    What := Format('window %s "%s" (%dx%d at (%d, %d) of your screen)',
      [W.Id, Shown(W.Title, 60), Region.W, Region.H, Region.X, Region.Y]);
  end
  else if Req.HasRegion then
  begin
    Region := Req.Region;
    if (Region.X < 0) or (Region.Y < 0) or (Region.W < 1) or (Region.H < 1) or
       (Region.X + Region.W > O.ScrW) or (Region.Y + Region.H > O.ScrH) then
    begin
      O.Err := Format('the region x=%d y=%d width=%d height=%d does not fit the screen, ' +
        'which is %dx%d pixels. A region is given in SCREEN pixels.',
        [Region.X, Region.Y, Region.W, Region.H, O.ScrW, O.ScrH]);
      Exit;
    end;
    What := Format('the region %dx%d at (%d, %d) of your screen',
      [Region.W, Region.H, Region.X, Region.Y]);
  end;
  Result := True;
end;

{ The picture itself, once everything has said yes. }
procedure CaptureNow(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  const Region: TScreenRect; const OutFile: string; var O: TCUOutcome);
var
  SrcW, SrcH, OutW, OutH, Longest: Integer;
  Err: string;
  Moved: Boolean;
  From, Cur: TScreenPoint;
begin
  if Region.W > 0 then
  begin
    SrcW := Region.W;
    SrcH := Region.H;
    O.Shot := Region;
  end
  else
  begin
    SrcW := O.ScrW;
    SrcH := O.ScrH;
    O.Shot.X := 0; O.Shot.Y := 0; O.Shot.W := SrcW; O.Shot.H := SrcH;
  end;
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
  { PasClaw's own overlay is not screen content: kept out of the picture }
  if Asker <> nil then Asker.Capturing(True);
  try
    if not B.Capture(Region, OutW, OutH, OutFile, O.Err) then Exit;
  finally
    if Asker <> nil then Asker.Capturing(False);
  end;
  if not PngSize(OutFile, O.ImgW, O.ImgH) then
  begin
    O.Err := 'the screenshot program did not write a PNG at ' + OutFile;
    Exit;
  end;
  O.ImageFile := OutFile;
  O.HasShot := True;
  { a look at the pointer too: if the person moved it, the quiet period
    starts now rather than at the agent's next action }
  O.HavePointer := ObservePointer(B, Req, Asker, Moved, From, Cur, Err);
  if O.HavePointer then O.Pointer := Cur;
  O.Done := True;
end;

procedure DoCapture(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  const OutFile: string; var O: TCUOutcome);
var
  Region: TScreenRect;
  What: string;
  Asked: Boolean;
begin
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  if not AreaOf(B, Req, O, Region, What) then Exit;
  if not Asker.Allow(Req, What, Asked, O.Refusal) then
  begin
    Refused(Req.Tool, 'the operator did not allow it');
    Exit;
  end;
  O.Refusal := '';
  { the lock screen may have come up while the question waited }
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  CaptureNow(B, Req, Asker, Region, OutFile, O);
end;

procedure DoWindows(B: TScreenBackend; const Req: TCURequest; var O: TCUOutcome);
begin
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  if not B.ListWindows(O.Wins, O.Err) then Exit;
  NoteForeground(B, O);
  O.Done := True;
end;

(* What an acting step would do, in words for the question, and every
   check that needs nothing but the request and the screen's size: a
   point off the screen, a chord that is a hard floor, text that may not
   be typed, a call that says it types into a password field. False with
   O.Err or O.Refusal. *)
function StepWhat(B: TScreenBackend; const Req: TCURequest; var O: TCUOutcome;
  out What: string): Boolean;
var
  Chords: TScreenChordArray;
  Dir: string;
  Amount: Integer;
begin
  Result := False;
  What := '';
  case Req.Verb of
    cvRaise:
      What := 'bring ' + WinLabel(B, Req.WindowId) + ' to the front';
    cvMove:
      begin
        if not OnScreen(B, Req.X, Req.Y, O.Err) then Exit;
        What := Format('move the pointer to (%d, %d)', [Req.X, Req.Y]);
      end;
    cvClick:
      begin
        if not OnScreen(B, Req.X, Req.Y, O.Err) then Exit;
        if Req.Count = 2 then What := 'double-click' else What := 'click';
        What := Format('%s the %s button at (%d, %d)',
          [What, ButtonName(Req.Button), Req.X, Req.Y]) + InWindow(B, Req);
      end;
    cvScroll:
      begin
        if not OnScreen(B, Req.X, Req.Y, O.Err) then Exit;
        if Req.DY > 0 then begin Dir := 'down'; Amount := Req.DY; end
        else if Req.DY < 0 then begin Dir := 'up'; Amount := -Req.DY; end
        else if Req.DX > 0 then begin Dir := 'right'; Amount := Req.DX; end
        else begin Dir := 'left'; Amount := -Req.DX; end;
        What := Format('scroll %s %d notch(es) at (%d, %d)', [Dir, Amount, Req.X, Req.Y]) +
                InWindow(B, Req);
      end;
    cvType:
      begin
        O.Err := CUCheckText(Req.Text);
        if O.Err <> '' then Exit;
        if LooksLikeCredentialPrompt(Req.Into) then
        begin
          Refused(Req.Tool, 'the call says it is typing into "' + Req.Into +
            '", a password or sign-in field');
          O.Refusal := 'Refused: the call says it is typing into "' + Req.Into + '", a ' +
            'password or sign-in field. The agent never types passwords or other secrets, ' +
            'and no setting or permission changes that. Ask the person to type it.';
          Exit;
        end;
        if Req.WindowId <> '' then
          What := 'type "' + Shown(Req.Text, 200) + '" into ' + WinLabel(B, Req.WindowId)
        else
          What := 'type "' + Shown(Req.Text, 200) + '" into whatever has the keyboard';
      end;
    cvKey:
      begin
        if not ParseKeyChords(Req.Keys, Chords, O.Err) then Exit;
        if CUCheckChords(Req.Tool, Chords, O.Refusal) then Exit;
        What := 'press ' + ChordsText(Chords) + InWindow(B, Req);
      end;
    cvPause:
      What := Format('wait %d ms', [Req.Ms]);
  else
    O.Err := 'not something to do: ' + VerbNames[Req.Verb];
    Exit;
  end;
  Result := True;
end;

(* Esc Esc, the corner, the offer gone: looked at again right before any
   input goes to the screen -- after the glide (Aiming waits for it) and
   after the question -- so a stop that came in between is never followed
   by the action. True with O.Refusal when stopped. *)
function StopBeforeInput(Asker: TCUAsker; var O: TCUOutcome): Boolean;
var
  Why: string;
begin
  Result := Asker.Stopped(Why);
  if Result then O.Refusal := Why;
end;

(* An acting step, once the takeover pause and the person have said yes:
   the floors that need the screen as it is NOW, then the action. Sets
   O.Done and O.Note (what was done, in words). *)
procedure StepAct(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker; var O: TCUOutcome);
var
  Chords, One: TScreenChordArray;
  Done, Floor, Dir: string;
  I, Amount: Integer;
  Arrived: TScreenTri;
begin
  Asker.Acting(Req);
  if StopBeforeInput(Asker, O) then Exit;
  case Req.Verb of
    cvRaise:
      begin
        if not BringToFront(B, Req.WindowId, Arrived, O.Err) then Exit;
        NoteForeground(B, O);
        case Arrived of
          stYes:
            O.Note := 'Brought ' + WinLabel(B, Req.WindowId) + ' to the front: it has the keyboard.';
          stNo:
            begin
              O.Refusal := 'Not done: ' + WinLabel(B, Req.WindowId) + ' did not come to the ' +
                'front (the system kept another window there). ' + ForegroundSaid(B) +
                ' Click inside the window you want instead.';
              Refused(Req.Tool, 'window ' + Req.WindowId + ' did not come to the front');
              Exit;
            end;
        else
          O.Note := 'Asked ' + WinLabel(B, Req.WindowId) + ' to come to the front; this ' +
                    'computer cannot say which window is in front.';
        end;
      end;
    cvMove:
      begin
        Asker.Aiming(Req, Req.X, Req.Y);
        if StopBeforeInput(Asker, O) then Exit;
        if not B.MoveTo(Req.X, Req.Y, O.Err) then Exit;
        RememberPointer(B);
        O.Note := Format('Pointer moved to screen pixel (%d, %d).', [Req.X, Req.Y]);
      end;
    cvClick:
      begin
        if not EnsureWindow(B, Req, O) then Exit;
        { go there first, and look at what is under the pointer before pressing }
        Asker.Aiming(Req, Req.X, Req.Y);
        if StopBeforeInput(Asker, O) then Exit;
        if not B.MoveTo(Req.X, Req.Y, O.Err) then Exit;
        RememberPointer(B);
        if OwnWindowFloor(Req.Tool, B.UnderPointerProc, B.TitleUnderPointer, O.Refusal) then Exit;
        if StopBeforeInput(Asker, O) then Exit;
        if not B.Click(Req.X, Req.Y, Req.Button, Req.Count, O.Err) then Exit;
        RememberPointer(B);
        if Req.Count = 2 then Done := 'Double-clicked' else Done := 'Clicked';
        O.Note := Format('%s the %s button at screen pixel (%d, %d).',
          [Done, ButtonName(Req.Button), Req.X, Req.Y]);
      end;
    cvScroll:
      begin
        if not EnsureWindow(B, Req, O) then Exit;
        Asker.Aiming(Req, Req.X, Req.Y);
        if StopBeforeInput(Asker, O) then Exit;
        if not B.Scroll(Req.X, Req.Y, Req.DX, Req.DY, O.Err) then Exit;
        RememberPointer(B);
        if Req.DY > 0 then begin Dir := 'down'; Amount := Req.DY; end
        else if Req.DY < 0 then begin Dir := 'up'; Amount := -Req.DY; end
        else if Req.DX > 0 then begin Dir := 'right'; Amount := Req.DX; end
        else begin Dir := 'left'; Amount := -Req.DX; end;
        O.Note := Format('Scrolled %s %d notch(es) at screen pixel (%d, %d).',
          [Dir, Amount, Req.X, Req.Y]);
      end;
    cvType:
      begin
        if not EnsureWindow(B, Req, O) then Exit;
        { the window with the keyboard may have changed while the question
          waited -- to PasClaw's own, if the answer was given on this screen }
        if CredentialFloor(Req.Tool, B, Req.Into, O.Refusal) then Exit;
        if KeyboardFloor(Req.Tool, B, O.Title, O.Refusal) then Exit;
        if StopBeforeInput(Asker, O) then Exit;
        Asker.Injecting(True);
        try
          if not B.TypeText(Req.Text, O.Err) then Exit;
        finally
          Asker.Injecting(False);
        end;
        RememberPointer(B);
        O.Note := Format('Typed %d character(s).', [Length(Req.Text)]);
        if O.Title <> '' then
          O.Note := O.Note + ' The window with the keyboard was "' + Shown(O.Title, 80) + '".';
      end;
    cvKey:
      begin
        if not ParseKeyChords(Req.Keys, Chords, O.Err) then Exit;
        if CUCheckChords(Req.Tool, Chords, O.Refusal) then Exit;
        if not EnsureWindow(B, Req, O) then Exit;
        (* One chord at a time, and the window with the keyboard looked at
           before each: a chord can move the keyboard (alt+tab), and the next
           one must not then land in PasClaw's own window. *)
        Done := '';
        SetLength(One, 1);
        for I := 0 to High(Chords) do
        begin
          if I > 0 then Sleep(KeyChordSettleMs);     { let a focus change land }
          if KeyboardFloor(Req.Tool, B, O.Title, Floor) then
          begin
            RememberPointer(B);
            if Done = '' then O.Refusal := Floor
            else O.Refusal := 'Pressed ' + Done + ', then stopped: ' + Floor;
            if Done <> '' then
              Log(False, 'computer_use: screen_key ' + Done + ', then stopped at PasClaw''s own window');
            Exit;
          end;
          One[0] := Chords[I];
          if StopBeforeInput(Asker, O) then
          begin
            RememberPointer(B);
            if Done <> '' then O.Refusal := 'Pressed ' + Done + ', then stopped. ' + O.Refusal;
            Exit;
          end;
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
        O.Note := 'Pressed ' + Done + '.';
      end;
  else
    O.Err := 'not something to do: ' + VerbNames[Req.Verb];
    Exit;
  end;
  if Req.Verb <> cvRaise then NoteForeground(B, O);
  O.Done := True;
end;

{ One acting verb on its own: its checks, the pause, the question, the act. }
procedure DoAction(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker; var O: TCUOutcome);
var
  What: string;
begin
  if (Req.Verb = cvRaise) and LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  if not StepWhat(B, Req, O, What) then Exit;
  { before the person is asked: typing into what is a password prompt
    right now is refused without a question }
  if (Req.Verb = cvType) and (Req.WindowId = '') and
     CredentialFloor(Req.Tool, B, Req.Into, O.Refusal) then Exit;
  if not ActionAllows(B, Req, What, Asker, O.Refusal) then Exit;
  O.Refusal := '';
  StepAct(B, Req, Asker, O);
end;

{ ---- waiting, here, instead of the model looking again and again ---- }

function CUFrameDiffCells(const A, B: TBytes): Integer;
var
  i, N: Integer;
begin
  if Length(A) <> Length(B) then Exit(MaxInt);
  Result := 0;
  N := Length(A) div 3;
  for i := 0 to N - 1 do
    if (Abs(Integer(A[i * 3]) - Integer(B[i * 3])) > CUSampleTolerance) or
       (Abs(Integer(A[i * 3 + 1]) - Integer(B[i * 3 + 1])) > CUSampleTolerance) or
       (Abs(Integer(A[i * 3 + 2]) - Integer(B[i * 3 + 2])) > CUSampleTolerance) then
      Inc(Result);
end;

function CUFrameIsNew(const Frame, Prev, BeforePrev: TBytes): Boolean;
begin
  Result := (CUFrameDiffCells(Frame, Prev) > 0) and
            ((Length(BeforePrev) = 0) or (CUFrameDiffCells(Frame, BeforePrev) > 0));
end;

function NodesHaveText(const Nodes: TScreenNodeArray; const Text: string): Boolean;
var
  i: Integer;
  L: string;
begin
  L := LowerCase(Text);
  for i := 0 to High(Nodes) do
    if (Pos(L, LowerCase(Nodes[i].Name)) > 0) or (Pos(L, LowerCase(Nodes[i].Value)) > 0) then
      Exit(True);
  Result := False;
end;

(* Sleep Ms in short slices, looking at the stop and at the pointer. False
   with O.Refusal when the person stopped the agent or took the pointer. *)
function WatchfulSleep(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker; Ms: Integer;
  var O: TCUOutcome): Boolean;
var
  Until_: Int64;
  Why, Err: string;
  Moved: Boolean;
  From, Cur: TScreenPoint;
  Left: Int64;
begin
  Result := False;
  Until_ := NowMs + Ms;
  repeat
    if Asker.Stopped(Why) then
    begin
      O.Refusal := Why;
      Exit;
    end;
    if ObservePointer(B, Req, Asker, Moved, From, Cur, Err) and Moved and not Req.NoTakeover then
    begin
      O.Refusal := TookOverText(From, Cur, Req.QuietMs);
      Exit;
    end;
    Left := Until_ - NowMs;
    if Left > 50 then Left := 50;
    if Left > 0 then Sleep(Left);
  until NowMs >= Until_;
  Result := True;
end;

(* Watch Region until it has been still for StableMs ("stable"), until it
   changes at all ("change"), or until window WindowId's controls say Text
   ("text"); never longer than TimeoutMs. The picture is a small sample
   (TScreenBackend.Sample), compared here: nothing is sent anywhere. A
   blinking caret goes back and forth between two pictures, and is not
   taken for change (CUFrameIsNew). Sets O.Note; O.Done unless the person
   stopped the agent or took over. *)
procedure WaitNow(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  const Region: TScreenRect; const What: string; var O: TCUOutcome);
const
  StepMs = 200;
  TextEveryMs = 600;
var
  Prev, BeforePrev, Base, Frame: TBytes;
  Start, LastChange, LastText, T: Int64;
  Changes, Timeout, Stable: Integer;
  Mode, Err: string;
  Nodes: TScreenNodeArray;
  Trunc: Boolean;
begin
  Mode := Req.Until_;
  if Mode = '' then Mode := 'stable';
  Timeout := Req.TimeoutMs;
  if Timeout <= 0 then Timeout := CUWaitDefaultMs;
  if Timeout > CUWaitMaxMs then Timeout := CUWaitMaxMs;
  Stable := Req.StableMs;
  if Stable <= 0 then Stable := CUStableDefaultMs;
  if Stable < CUStableMinMs then Stable := CUStableMinMs;
  if Stable > CUStableMaxMs then Stable := CUStableMaxMs;
  Prev := nil;
  BeforePrev := nil;
  Changes := 0;
  Start := NowMs;
  LastChange := Start;
  LastText := 0;
  if Mode <> 'text' then
  begin
    if not B.Sample(Region, Prev, O.Err) then Exit;
    Base := Prev;
  end;
  repeat
    T := NowMs;
    if Mode = 'text' then
    begin
      if T - LastText >= TextEveryMs then
      begin
        LastText := T;
        if not B.ReadUI(Req.WindowId, False, 0, 0, CUReadMaxDepth, CUReadHardNodes, Nodes,
             Trunc, O.Err) then Exit;
        O.Err := '';
        if NodesHaveText(Nodes, Req.Text) then
        begin
          O.Note := Format('Waited %d ms: "%s" appeared in %s.',
            [T - Start, Shown(Req.Text, 80), What]);
          O.Done := True;
          Exit;
        end;
      end;
    end
    else
    begin
      if not B.Sample(Region, Frame, Err) then
      begin
        O.Err := Err;
        Exit;
      end;
      if Mode = 'change' then
      begin
        if CUFrameDiffCells(Frame, Base) >= CUSampleChangeCells then
        begin
          O.Note := Format('Waited %d ms: %s changed.', [T - Start, What]);
          O.Done := True;
          Exit;
        end;
      end
      else
      begin
        if CUFrameIsNew(Frame, Prev, BeforePrev) then
        begin
          Inc(Changes);
          LastChange := T;
        end;
        if CUFrameDiffCells(Frame, Prev) > 0 then
        begin
          BeforePrev := Prev;
          Prev := Frame;
        end;
        if T - LastChange >= Stable then
        begin
          if Changes = 0 then
            O.Note := Format('Waited %d ms: %s did not change at all in that time (still ' +
              'for %d ms).', [T - Start, What, Stable])
          else
            O.Note := Format('Waited %d ms: %s changed, then stopped changing (still for ' +
              '%d ms).', [T - Start, What, Stable]);
          O.Done := True;
          Exit;
        end;
      end;
    end;
    if T - Start >= Timeout then
    begin
      if Mode = 'text' then
        O.Note := Format('Waited %d ms (the limit): "%s" did not appear in %s.',
          [T - Start, Shown(Req.Text, 80), What])
      else if Mode = 'change' then
        O.Note := Format('Waited %d ms (the limit): %s did not change.', [T - Start, What])
      else
        O.Note := Format('Waited %d ms (the limit): %s was still changing.', [T - Start, What]);
      O.TimedOut := True;
      O.Done := True;
      Exit;
    end;
    if not WatchfulSleep(B, Req, Asker, StepMs, O) then Exit;
  until False;
end;

function WaitWhat(const Req: TCURequest; const Area: string): string;
var
  Limit: Integer;
begin
  Limit := Req.TimeoutMs;
  if (Limit <= 0) then Limit := CUWaitDefaultMs;
  if Limit > CUWaitMaxMs then Limit := CUWaitMaxMs;
  if Req.Until_ = 'text' then
    Result := Format('watch %s until it says "%s" (up to %d s)',
      [Area, Shown(Req.Text, 80), (Limit + 999) div 1000])
  else if Req.Until_ = 'change' then
    Result := Format('watch %s until it changes (up to %d s)', [Area, (Limit + 999) div 1000])
  else
    Result := Format('watch %s until it stops changing (up to %d s)',
      [Area, (Limit + 999) div 1000]);
end;

function WaitCheck(const Req: TCURequest; out Err: string): Boolean;
begin
  Err := '';
  if (Req.Until_ <> '') and (Req.Until_ <> 'stable') and (Req.Until_ <> 'change') and
     (Req.Until_ <> 'text') then
    Err := 'a wait is "until": "stable" (it stops changing), "change" (it changes at ' +
           'all) or "text" (a window''s controls say some text).'
  else if (Req.Until_ = 'text') and (Trim(Req.Text) = '') then
    Err := 'a wait until "text" needs "text": what to wait for.'
  else if (Req.Until_ = 'text') and (Req.WindowId = '') then
    Err := 'a wait until "text" needs "window": the window whose controls are read.';
  Result := Err = '';
end;

procedure DoWait(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker; var O: TCUOutcome);
var
  Region: TScreenRect;
  What, Err: string;
  Asked, Moved: Boolean;
  From, Cur: TScreenPoint;
begin
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  if not WaitCheck(Req, O.Err) then Exit;
  if not AreaOf(B, Req, O, Region, What) then Exit;
  if not Asker.Allow(Req, WaitWhat(Req, What), Asked, O.Refusal) then
  begin
    Refused(Req.Tool, 'the operator did not allow it');
    Exit;
  end;
  O.Refusal := '';
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  { they answered with this mouse: it is let come to rest. Then a look at
    the pointer, as a screenshot is one: what counts from here on is its
    moving WHILE the screen is watched }
  if Asked and not SettledAfterAnswer(B, Req.QuietMs, O.Refusal) then Exit;
  ObservePointer(B, Req, Asker, Moved, From, Cur, Err);
  WaitNow(B, Req, Asker, Region, What, O);
  if O.Done then NoteForeground(B, O);
end;

{ ---- reading a window's controls as text ---- }

function RoleWanted(const Roles, Role: string): Boolean;
begin
  Result := (Roles = '') or (Pos(',' + Role + ',', ',' + Roles + ',') > 0);
end;

procedure DoRead(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker; var O: TCUOutcome);
var
  What, Roles, Find, Id: string;
  Asked, Trunc: Boolean;
  All: TScreenNodeArray;
  Depth, Max, i, N: Integer;
  W: TScreenWindow;
begin
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  Id := Req.WindowId;
  if Req.HasPoint then
  begin
    if not OnScreen(B, Req.X, Req.Y, O.Err) then Exit;
    What := Format('read, as text, the control at (%d, %d) and what is inside it', [Req.X, Req.Y]);
  end
  else
  begin
    { no window named: the one with the keyboard, pinned now so that the
      question and the reading are about the same window }
    if (Id = '') and B.Foreground(W) then Id := W.Id;
    if Id <> '' then What := 'read, as text, the controls of ' + WinLabel(B, Id)
    else What := 'read, as text, the controls of the window with the keyboard';
  end;
  if not Asker.Allow(Req, What, Asked, O.Refusal) then
  begin
    Refused(Req.Tool, 'the operator did not allow it');
    Exit;
  end;
  O.Refusal := '';
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  Depth := Req.Depth;
  if Depth <= 0 then Depth := CUReadDefaultDepth;
  if Depth > CUReadMaxDepth then Depth := CUReadMaxDepth;
  Max := Req.MaxNodes;
  if Max <= 0 then Max := CUReadDefaultNodes;
  if Max > CUReadMaxNodes then Max := CUReadMaxNodes;
  if not B.ReadUI(Id, Req.HasPoint, Req.X, Req.Y, Depth, CUReadHardNodes, All, Trunc, O.Err) then Exit;
  Roles := LowerCase(StringReplace(Req.Roles, ' ', '', [rfReplaceAll]));
  Find := LowerCase(Req.Find);
  N := 0;
  SetLength(O.Nodes, 0);
  for i := 0 to High(All) do
  begin
    { HARD FLOOR 2, for reading: a password field's value is never
      returned, whatever the backend handed over }
    if All[i].Password then All[i].Value := '';
    if not RoleWanted(Roles, All[i].Role) then Continue;
    if (Find <> '') and (Pos(Find, LowerCase(All[i].Name)) = 0) and
       (Pos(Find, LowerCase(All[i].Value)) = 0) then Continue;
    if N >= Max then
    begin
      Trunc := True;
      Break;
    end;
    SetLength(O.Nodes, N + 1);
    O.Nodes[N] := All[i];
    Inc(N);
  end;
  O.NodesTruncated := Trunc;
  O.HaveNodes := True;
  if Id <> '' then B.WindowInfo(Id, O.Fg, What);
  O.HaveFg := O.Fg.Id <> '';
  O.Done := True;
end;

{ ---- several steps in one request ---- }

function StepToReq(const Batch: TCURequest; const S: TCUStep): TCURequest;
begin
  Result := Default(TCURequest);
  Result.Tool := Batch.Tool;
  Result.ArgsJSON := Batch.ArgsJSON;
  Result.QuietMs := Batch.QuietMs;
  Result.TakeoverPx := Batch.TakeoverPx;
  Result.MaxEdge := Batch.MaxEdge;
  Result.NoTakeover := Batch.NoTakeover;
  Result.NoPointer := Batch.NoPointer;
  Result.NoCornerStop := Batch.NoCornerStop;
  Result.Verb := S.Verb;
  Result.X := S.X;
  Result.Y := S.Y;
  Result.Button := S.Button;
  Result.Count := S.Count;
  Result.DX := S.DX;
  Result.DY := S.DY;
  Result.HasRegion := S.HasRegion;
  Result.Region := S.Region;
  Result.Text := S.Text;
  Result.Into := S.Into;
  Result.Keys := S.Keys;
  Result.WindowId := S.WindowId;
  Result.Ms := S.Ms;
  Result.Until_ := S.Until_;
  Result.StableMs := S.StableMs;
  Result.TimeoutMs := S.TimeoutMs;
end;

function CUStepOf(const Req: TCURequest): TCUStep;
begin
  Result := Default(TCUStep);
  Result.Verb := Req.Verb;
  Result.X := Req.X;
  Result.Y := Req.Y;
  Result.Button := Req.Button;
  Result.Count := Req.Count;
  Result.DX := Req.DX;
  Result.DY := Req.DY;
  Result.HasRegion := Req.HasRegion;
  Result.Region := Req.Region;
  Result.Text := Req.Text;
  Result.Into := Req.Into;
  Result.Keys := Req.Keys;
  Result.WindowId := Req.WindowId;
  Result.Ms := Req.Ms;
  Result.Until_ := Req.Until_;
  Result.StableMs := Req.StableMs;
  Result.TimeoutMs := Req.TimeoutMs;
end;

function CURequestActs(const Req: TCURequest): Boolean;
var
  i: Integer;
begin
  if Req.Verb <> cvBatch then
    Exit(not (Req.Verb in [cvCapture, cvWindows, cvWait, cvRead, cvPause, cvAnnotate]));
  Result := False;
  for i := 0 to High(Req.Steps) do
    if not (Req.Steps[i].Verb in [cvCapture, cvWait, cvPause]) then Exit(True);
end;

function CUCheckBatch(const Req: TCURequest; out Err: string): Boolean;
var
  i, Limit: Integer;
  Total: Int64;
begin
  Result := False;
  Err := '';
  if Length(Req.Steps) = 0 then
  begin
    Err := 'nothing to do: "actions" is a list of steps, e.g. [{"do":"raise","window":"123"},' +
           '{"do":"key","keys":"ctrl+s"},{"do":"capture"}].';
    Exit;
  end;
  if Length(Req.Steps) > CUMaxBatchSteps then
  begin
    Err := Format('too many steps in one call: %d (at most %d). Do the first few, look, ' +
                  'then the rest.', [Length(Req.Steps), CUMaxBatchSteps]);
    Exit;
  end;
  Total := 0;
  for i := 0 to High(Req.Steps) do
    case Req.Steps[i].Verb of
      cvRaise:
        if Trim(Req.Steps[i].WindowId) = '' then
        begin
          Err := Format('step %d: "raise" needs "window": an id screen_windows listed.', [i + 1]);
          Exit;
        end;
      cvMove, cvClick, cvScroll, cvType, cvKey: ;
      cvPause:
        begin
          if (Req.Steps[i].Ms < 1) or (Req.Steps[i].Ms > CUMaxPauseMs) then
          begin
            Err := Format('step %d: "wait_ms" is 1 to %d ms. To wait for the screen, use ' +
                          '{"do":"wait_idle"}.', [i + 1, CUMaxPauseMs]);
            Exit;
          end;
          Inc(Total, Req.Steps[i].Ms);
        end;
      cvWait:
        begin
          if not WaitCheck(StepToReq(Req, Req.Steps[i]), Err) then
          begin
            Err := Format('step %d: ', [i + 1]) + Err;
            Exit;
          end;
          Limit := Req.Steps[i].TimeoutMs;
          if Limit <= 0 then Limit := CUWaitDefaultMs;
          if Limit > CUWaitMaxMs then Limit := CUWaitMaxMs;
          Inc(Total, Limit);
        end;
      cvCapture:
        if i < High(Req.Steps) then
        begin
          Err := Format('step %d: "capture" is only the LAST step of a batch (one picture, ' +
                        'of how things ended up).', [i + 1]);
          Exit;
        end;
    else
      Err := Format('step %d: "%s" is not a step of a batch.',
        [i + 1, VerbNames[Req.Steps[i].Verb]]);
      Exit;
    end;
  if Total > CUBatchMaxMs then
  begin
    Err := Format('the waits in this batch add up to %d ms (at most %d). Split it.',
      [Total, CUBatchMaxMs]);
    Exit;
  end;
  Result := True;
end;

(* A batch: every step checked and put into words first, the person asked
   ONCE with the whole list, then one step after another -- each still
   under the floors, each after a look at the stop and at the pointer --
   until one is not done. What was done is O.Log: a line for each step
   that ran, and one ("NOT DONE: ...") for the step that did not. A final
   "capture" step is taken only when every step before it was done. *)
procedure DoBatch(B: TScreenBackend; const Req: TCURequest; Asker: TCUAsker;
  const OutFile: string; var O: TCUOutcome);
var
  N, i, Shown_: Integer;
  Steps: array of TCURequest;
  Whats: array of string;
  Regions: array of TScreenRect;
  Probe, SO: TCUOutcome;
  What, Why, Err, Area: string;
  Start: Int64;
  Moved, Acts: Boolean;
  From, Cur: TScreenPoint;

  procedure AddLog(const Line: string);
  begin
    SetLength(O.Log, Length(O.Log) + 1);
    O.Log[High(O.Log)] := Line;
  end;

  { the step that was not done; the ones after it are not run }
  procedure StopAt(const Reason: string);
  begin
    AddLog('NOT DONE: ' + Reason);
    O.Stopped := True;
    O.StopWhy := Reason;
  end;

begin
  if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
  if not CUCheckBatch(Req, O.Err) then Exit;
  N := Length(Req.Steps);
  SetLength(Steps, N);
  SetLength(Whats, N);
  SetLength(Regions, N);
  Acts := CURequestActs(Req);
  for i := 0 to N - 1 do
  begin
    Steps[i] := StepToReq(Req, Req.Steps[i]);
    Probe := Default(TCUOutcome);
    case Steps[i].Verb of
      cvCapture:
        begin
          if (Steps[i].WindowId = '') and not Steps[i].HasRegion then
            Whats[i] := 'take a screenshot of your whole screen and send it to the model'
          else if Steps[i].WindowId <> '' then
            Whats[i] := 'take a screenshot of ' + WinLabel(B, Steps[i].WindowId) +
                        ' and send it to the model'
          else
            Whats[i] := Format('take a screenshot of the region %dx%d at (%d, %d) and send ' +
              'it to the model', [Steps[i].Region.W, Steps[i].Region.H, Steps[i].Region.X,
              Steps[i].Region.Y]);
        end;
      cvWait:
        begin
          if Steps[i].WindowId <> '' then Area := WinLabel(B, Steps[i].WindowId)
          else if Steps[i].HasRegion then Area := 'a region of the screen'
          else Area := 'the screen';
          Whats[i] := WaitWhat(Steps[i], Area);
        end;
    else
      if not StepWhat(B, Steps[i], Probe, Whats[i]) then
      begin
        if Probe.Err <> '' then O.Err := Format('step %d: ', [i + 1]) + Probe.Err
        else O.Refusal := Probe.Refusal;
        Exit;
      end;
    end;
  end;
  if N = 1 then What := Whats[0]
  else
  begin
    What := Format('do these %d steps, one after another: ', [N]);
    for i := 0 to N - 1 do
    begin
      if i > 0 then What := What + '; ';
      What := What + Format('%d) %s', [i + 1, Whats[i]]);
    end;
  end;
  if Acts then
  begin
    if not ActionAllows(B, Req, What, Asker, O.Refusal) then Exit;
  end
  else
  begin
    { nothing in it moves the pointer or presses a key: asked like a look }
    if not Asker.Allow(Req, What, Moved, O.Refusal) then
    begin
      Refused(Req.Tool, 'the operator did not allow it');
      Exit;
    end;
    if LockedFloor(Req.Tool, B, O.Refusal) then Exit;
    if Moved and not SettledAfterAnswer(B, Req.QuietMs, O.Refusal) then Exit;
    ObservePointer(B, Req, Asker, Moved, From, Cur, Err);
  end;
  O.Refusal := '';
  O.Batch := True;
  O.StepsTotal := N;
  Start := NowMs;
  for i := 0 to N - 1 do
  begin
    { the person, between any two steps: Esc Esc, the lock screen, a hand
      on the mouse }
    if Asker.Stopped(Why) then
    begin
      StopAt(Why);
      Break;
    end;
    if LockedFloor(Req.Tool, B, Why) then
    begin
      StopAt(Why);
      Break;
    end;
    if NowMs - Start > CUBatchMaxMs then
    begin
      StopAt(Format('the batch has run for over %d s, its limit.', [CUBatchMaxMs div 1000]));
      Break;
    end;
    if (i > 0) and ObservePointer(B, Req, Asker, Moved, From, Cur, Err) and Moved and
       not Req.NoTakeover then
    begin
      Refused(Req.Tool, 'the person took the pointer during the batch');
      StopAt(Copy(TookOverText(From, Cur, Req.QuietMs), Length('Not done: ') + 1, MaxInt));
      Break;
    end;
    SO := Default(TCUOutcome);
    case Steps[i].Verb of
      cvPause:
        begin
          if WatchfulSleep(B, Steps[i], Asker, Steps[i].Ms, SO) then
          begin
            SO.Done := True;
            SO.Note := Format('Waited %d ms.', [Steps[i].Ms]);
          end;
        end;
      cvWait:
        begin
          SO.ScrW := 0;
          if AreaOf(B, Steps[i], SO, Regions[i], Area) then
            WaitNow(B, Steps[i], Asker, Regions[i], Area, SO);
        end;
      cvCapture:
        begin
          if AreaOf(B, Steps[i], SO, Regions[i], Area) then
            CaptureNow(B, Steps[i], Asker, Regions[i], OutFile, SO);
          if SO.Done then
          begin
            O.ScrW := SO.ScrW; O.ScrH := SO.ScrH;
            O.ImgW := SO.ImgW; O.ImgH := SO.ImgH;
            O.ImageFile := SO.ImageFile;
            O.HasShot := SO.HasShot; O.Shot := SO.Shot;
            O.HavePointer := SO.HavePointer; O.Pointer := SO.Pointer;
            SO.Note := 'Took the screenshot.';
          end;
        end;
    else
      StepAct(B, Steps[i], Asker, SO);
    end;
    if not SO.Done then
    begin
      if SO.Err <> '' then Why := SO.Err else Why := SO.Refusal;
      if Copy(Why, 1, 10) = 'Not done: ' then Why := Copy(Why, 11, MaxInt);
      StopAt(Why);
      Break;
    end;
    AddLog(SO.Note);
    Inc(O.StepsDone);
    if SO.Title <> '' then O.Title := SO.Title;
  end;
  Shown_ := O.StepsDone;
  Log(O.Stopped, Format('computer_use: %s batch: %d of %d step(s) done',
    [Req.Tool, Shown_, N]));
  NoteForeground(B, O);
  O.Done := True;
end;

(* screen_point: no question (nothing is done to any program: a mark is
   drawn over the screen, and goes), no takeover pause; the marks checked
   here as at the gateway. *)
procedure DoAnnotate(const Req: TCURequest; Asker: TCUAsker; var O: TCUOutcome);
var
  Msg: string;
begin
  if (not Req.MarkClear) and not CUCheckMarks(Req.Marks, Msg) then
  begin
    O.Err := 'screen_point: ' + Msg;
    Exit;
  end;
  if (Asker = nil) or not Asker.Annotate(Req, Msg) then
  begin
    if Msg = '' then Msg := 'Not done: there is nothing here to draw on the screen with.';
    O.Refusal := Msg;
    Exit;
  end;
  if Length(Req.Marks) = 0 then
    O.Note := 'Cleared the marks from the screen.'
  else
    O.Note := Format('Drew %d mark(s) on the screen for %d s. The person sees them; ' +
      'they are not in your screenshots, and they go at your next action.',
      [Length(Req.Marks), CUMarkSecs(Req.MarkSecs)]);
  O.Done := True;
end;

function PreviewOf(V: TCUVerb; X, Y, Button, Count, DX, DY: Integer;
  const Prefix: string; var M: TCUMarkArray): Boolean;
var
  Mk: TCUMark;
  What: string;
begin
  Result := False;
  case V of
    cvClick:
      begin
        if Count = 2 then What := 'Double-click'
        else if Button = 3 then What := 'Right-click'
        else if Button = 2 then What := 'Middle-click'
        else What := 'Click';
      end;
    cvMove: What := 'Move the pointer here';
    cvScroll:
      begin
        if DY > 0 then What := Format('Scroll down %d', [DY])
        else if DY < 0 then What := Format('Scroll up %d', [-DY])
        else if DX > 0 then What := Format('Scroll right %d', [DX])
        else What := Format('Scroll left %d', [-DX]);
      end;
  else
    Exit;
  end;
  Mk := Default(TCUMark);
  Mk.Kind := mkTarget;
  Mk.X := X;
  Mk.Y := Y;
  Mk.Text := Prefix + What;
  SetLength(M, Length(M) + 1);
  M[High(M)] := Mk;
  Result := True;
end;

function CUPreviewMarks(const Req: TCURequest): TCUMarkArray;
var
  I: Integer;
  S: TCUStep;
begin
  Result := nil;
  if Req.Verb <> cvBatch then
  begin
    PreviewOf(Req.Verb, Req.X, Req.Y, Req.Button, Req.Count, Req.DX, Req.DY, '', Result);
    Exit;
  end;
  for I := 0 to High(Req.Steps) do
  begin
    S := Req.Steps[I];
    PreviewOf(S.Verb, S.X, S.Y, S.Button, S.Count, S.DX, S.DY,
      Format('Step %d: ', [I + 1]), Result);
    if Length(Result) >= CUMaxMarks then Break;
  end;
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
      cvRaise, cvMove, cvClick, cvScroll, cvType, cvKey:
                 DoAction(B, Req, Asker, Result);
      cvWait:    DoWait(B, Req, Asker, Result);
      cvRead:    DoRead(B, Req, Asker, Result);
      cvBatch:   DoBatch(B, Req, Asker, OutFile, Result);
      cvAnnotate: DoAnnotate(Req, Asker, Result);
    else
      Result.Err := 'not something to do on its own: ' + VerbNames[Req.Verb];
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

procedure PutRegion(O: TJsonObject; const Key: string; const R: TScreenRect);
var
  J: TJsonObject;
begin
  J := TJsonObject.Create;
  J.PutInt('x', R.X);
  J.PutInt('y', R.Y);
  J.PutInt('width', R.W);
  J.PutInt('height', R.H);
  O.PutObject(Key, J);
end;

function GetRegion(O: TJsonObject; const Key: string; out R: TScreenRect): Boolean;
var
  J: TJsonObject;
begin
  R := Default(TScreenRect);
  J := O.ChildObject(Key);
  Result := J <> nil;
  if Result then
    try
      R.X := Integer(J.GetInt('x', 0));
      R.Y := Integer(J.GetInt('y', 0));
      R.W := Integer(J.GetInt('width', 0));
      R.H := Integer(J.GetInt('height', 0));
    finally
      J.Free;
    end;
end;

{ What one verb needs, into O: a request's own, or one step of a batch. }
procedure PutVerbFields(O: TJsonObject; const Req: TCURequest);
begin
  case Req.Verb of
    cvCapture:
      begin
        if Req.HasRegion then PutRegion(O, 'region', Req.Region);
        if Req.WindowId <> '' then O.PutStr('window', Req.WindowId);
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
        if Req.WindowId <> '' then O.PutStr('window', Req.WindowId);
      end;
    cvScroll:
      begin
        O.PutInt('x', Req.X);
        O.PutInt('y', Req.Y);
        O.PutInt('dx', Req.DX);
        O.PutInt('dy', Req.DY);
        if Req.WindowId <> '' then O.PutStr('window', Req.WindowId);
      end;
    cvType:
      begin
        O.PutStr('text', Req.Text);
        O.PutStr('into', Req.Into);
        if Req.WindowId <> '' then O.PutStr('window', Req.WindowId);
      end;
    cvKey:
      begin
        O.PutStr('keys', Req.Keys);
        if Req.WindowId <> '' then O.PutStr('window', Req.WindowId);
      end;
    cvPause: O.PutInt('ms', Req.Ms);
    cvAnnotate:
      begin
        O.PutRaw('marks', CUMarksToJSON(Req.Marks));
        if Req.MarkSecs > 0 then O.PutInt('seconds', Req.MarkSecs);
        if Req.MarkClear then O.PutBool('clear', True);
      end;
    cvWait:
      begin
        if Req.HasRegion then PutRegion(O, 'region', Req.Region);
        if Req.WindowId <> '' then O.PutStr('window', Req.WindowId);
        if Req.Until_ <> '' then O.PutStr('until', Req.Until_);
        if Req.Text <> '' then O.PutStr('text', Req.Text);
        if Req.StableMs > 0 then O.PutInt('stable_ms', Req.StableMs);
        if Req.TimeoutMs > 0 then O.PutInt('timeout_ms', Req.TimeoutMs);
      end;
    cvRead:
      begin
        if Req.WindowId <> '' then O.PutStr('window', Req.WindowId);
        if Req.HasPoint then
        begin
          O.PutInt('x', Req.X);
          O.PutInt('y', Req.Y);
        end;
        if Req.Depth > 0 then O.PutInt('depth', Req.Depth);
        if Req.MaxNodes > 0 then O.PutInt('max', Req.MaxNodes);
        if Req.Roles <> '' then O.PutStr('roles', Req.Roles);
        if Req.Find <> '' then O.PutStr('find', Req.Find);
      end;
  end;
end;

function GetVerbFields(O: TJsonObject; var Req: TCURequest; out Err: string): Boolean;
begin
  Result := False;
  Err := '';
  Req.X := Integer(O.GetInt('x', 0));
  Req.Y := Integer(O.GetInt('y', 0));
  Req.HasPoint := (Req.Verb = cvRead) and O.Has('x') and O.Has('y');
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
  Req.Ms := Integer(O.GetInt('ms', 0));
  Req.Until_ := O.GetStr('until', '');
  Req.StableMs := Integer(O.GetInt('stable_ms', 0));
  Req.TimeoutMs := Integer(O.GetInt('timeout_ms', 0));
  Req.Depth := Integer(O.GetInt('depth', 0));
  Req.MaxNodes := Integer(O.GetInt('max', 0));
  Req.Roles := O.GetStr('roles', '');
  Req.Find := O.GetStr('find', '');
  Req.HasRegion := GetRegion(O, 'region', Req.Region);
  if Req.Verb = cvAnnotate then
  begin
    if O.Has('marks') and not CUMarksFromJSON(O.GetRaw('marks', '[]'), Req.Marks, Err) then
      Exit;
    Req.MarkSecs := Integer(O.GetInt('seconds', 0));
    Req.MarkClear := O.GetBool('clear', False);
  end;
  Result := True;
end;

function CURequestToJSON(const Req: TCURequest): string;
var
  O, S: TJsonObject;
  A: TJsonArray;
  i: Integer;
  One: TCURequest;
begin
  O := TJsonObject.Create;
  try
    O.PutInt('quiet_ms', Req.QuietMs);
    O.PutInt('takeover_px', Req.TakeoverPx);
    O.PutBool('takeover', not Req.NoTakeover);
    O.PutBool('pointer', not Req.NoPointer);
    O.PutBool('corner_stop', not Req.NoCornerStop);
    if Req.Verb in [cvCapture, cvBatch] then O.PutInt('max_edge', Req.MaxEdge);
    if Req.Verb = cvBatch then
    begin
      A := TJsonArray.Create;
      for i := 0 to High(Req.Steps) do
      begin
        One := StepToReq(Req, Req.Steps[i]);
        S := TJsonObject.Create;
        S.PutStr('do', VerbNames[One.Verb]);
        PutVerbFields(S, One);
        A.AddObject(S);
      end;
      O.PutArray('steps', A);
    end
    else
      PutVerbFields(O, Req);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function CURequestFromJSON(const Verb, Tool, ArgsJSON: string;
  out Req: TCURequest; out Err: string): Boolean;
var
  O, S: TJsonObject;
  A: TJsonArray;
  One: TCURequest;
  i: Integer;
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
    { a gateway from before the deadzone does not send one: the default }
    Req.TakeoverPx := Integer(O.GetInt('takeover_px', CUDefaultTakeoverPx));
    if (Req.TakeoverPx < 0) or (Req.TakeoverPx > CUMaxTakeoverPx) then
      Req.TakeoverPx := CUDefaultTakeoverPx;
    Req.MaxEdge := Integer(O.GetInt('max_edge', 0));
    { a gateway from before these sends none of them: as they were }
    Req.NoTakeover := not O.GetBool('takeover', True);
    Req.NoPointer := not O.GetBool('pointer', True);
    Req.NoCornerStop := not O.GetBool('corner_stop', True);
    if Req.Verb = cvBatch then
    begin
      A := O.ChildArray('steps');
      if A = nil then
      begin
        Err := 'the batch has no steps';
        Exit;
      end;
      try
        { more than the limit is read no further: CUCheckBatch refuses it }
        for i := 0 to A.Count - 1 do
        begin
          if i > CUMaxBatchSteps then Break;
          S := A.ItemObject(i);
          if S = nil then
          begin
            Err := Format('step %d of the batch was not readable', [i + 1]);
            Exit;
          end;
          try
            One := Default(TCURequest);
            if (not CUVerbOf(S.GetStr('do', ''), One.Verb)) or (One.Verb in [cvBatch, cvAnnotate]) then
            begin
              Err := Format('this computer does not know how to "%s" (step %d of the batch)',
                [S.GetStr('do', ''), i + 1]);
              Exit;
            end;
            if not GetVerbFields(S, One, Err) then Exit;
            SetLength(Req.Steps, Length(Req.Steps) + 1);
            Req.Steps[High(Req.Steps)] := CUStepOf(One);
          finally
            S.Free;
          end;
        end;
      finally
        A.Free;
      end;
    end
    else if not GetVerbFields(O, Req, Err) then Exit;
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

function WindowJSON(const Win: TScreenWindow): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr('id', Win.Id);
  Result.PutStr('title', Win.Title);
  Result.PutInt('x', Win.Rect.X);
  Result.PutInt('y', Win.Rect.Y);
  Result.PutInt('width', Win.Rect.W);
  Result.PutInt('height', Win.Rect.H);
end;

procedure WindowFromJSON(W: TJsonObject; out Win: TScreenWindow);
begin
  Win := Default(TScreenWindow);
  Win.Id := W.GetStr('id', '');
  Win.Title := W.GetStr('title', '');
  Win.Rect.X := Integer(W.GetInt('x', 0));
  Win.Rect.Y := Integer(W.GetInt('y', 0));
  Win.Rect.W := Integer(W.GetInt('width', 0));
  Win.Rect.H := Integer(W.GetInt('height', 0));
end;

function CUOutcomeToJSON(const O: TCUOutcome): string;
var
  J, P, W: TJsonObject;
  A: TJsonArray;
  i: Integer;
  Flags: string;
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
        if O.HasShot then PutRegion(J, 'shot', O.Shot);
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
          W := WindowJSON(O.Wins[i]);
          A.AddObject(W);
        end;
        J.PutArray('windows', A);
      end;
      if O.Title <> '' then J.PutStr('title', O.Title);
      if O.HaveFg then
      begin
        W := WindowJSON(O.Fg);
        J.PutObject('foreground', W);
      end;
      if O.Note <> '' then J.PutStr('note', O.Note);
      if O.TimedOut then J.PutBool('timed_out', True);
      if O.Batch then
      begin
        J.PutBool('batch', True);
        J.PutInt('steps_done', O.StepsDone);
        J.PutInt('steps_total', O.StepsTotal);
        J.PutBool('stopped', O.Stopped);
        if O.StopWhy <> '' then J.PutStr('stop_why', O.StopWhy);
        A := TJsonArray.Create;
        for i := 0 to High(O.Log) do A.AddStr(O.Log[i]);
        J.PutArray('log', A);
      end;
      if O.HaveNodes then
      begin
        A := TJsonArray.Create;
        for i := 0 to High(O.Nodes) do
        begin
          W := TJsonObject.Create;
          W.PutInt('d', O.Nodes[i].Depth);
          W.PutStr('r', O.Nodes[i].Role);
          if O.Nodes[i].Name <> '' then W.PutStr('n', O.Nodes[i].Name);
          if O.Nodes[i].Value <> '' then W.PutStr('v', O.Nodes[i].Value);
          if O.Nodes[i].HasRect then
          begin
            W.PutInt('x', O.Nodes[i].Rect.X);
            W.PutInt('y', O.Nodes[i].Rect.Y);
            W.PutInt('w', O.Nodes[i].Rect.W);
            W.PutInt('h', O.Nodes[i].Rect.H);
          end;
          Flags := '';
          if O.Nodes[i].Disabled then Flags := Flags + 'd';
          if O.Nodes[i].Focused then Flags := Flags + 'f';
          if O.Nodes[i].Password then Flags := Flags + 'p';
          if O.Nodes[i].Checked then Flags := Flags + 'c';
          if O.Nodes[i].Selected then Flags := Flags + 's';
          if Flags <> '' then W.PutStr('f', Flags);
          A.AddObject(W);
        end;
        J.PutArray('nodes', A);
        J.PutBool('nodes_truncated', O.NodesTruncated);
      end;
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
  Img, Flags: string;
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
    O.Note := J.GetStr('note', '');
    O.TimedOut := J.GetBool('timed_out', False);
    O.HasShot := GetRegion(J, 'shot', O.Shot);
    P := J.ChildObject('pointer');
    if P <> nil then
      try
        O.HavePointer := True;
        O.Pointer.X := Integer(P.GetInt('x', 0));
        O.Pointer.Y := Integer(P.GetInt('y', 0));
      finally
        P.Free;
      end;
    P := J.ChildObject('foreground');
    if P <> nil then
      try
        O.HaveFg := True;
        WindowFromJSON(P, O.Fg);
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
            WindowFromJSON(W, O.Wins[i]);
          finally
            W.Free;
          end;
        end;
      finally
        A.Free;
      end;
    O.Batch := J.GetBool('batch', False);
    if O.Batch then
    begin
      O.StepsDone := Integer(J.GetInt('steps_done', 0));
      O.StepsTotal := Integer(J.GetInt('steps_total', 0));
      O.Stopped := J.GetBool('stopped', False);
      O.StopWhy := J.GetStr('stop_why', '');
      A := J.ChildArray('log');
      if A <> nil then
        try
          SetLength(O.Log, A.Count);
          for i := 0 to A.Count - 1 do O.Log[i] := A.ItemStr(i);
        finally
          A.Free;
        end;
    end;
    A := J.ChildArray('nodes');
    if A <> nil then
      try
        O.HaveNodes := True;
        O.NodesTruncated := J.GetBool('nodes_truncated', False);
        SetLength(O.Nodes, A.Count);
        for i := 0 to A.Count - 1 do
        begin
          O.Nodes[i] := Default(TScreenNode);
          W := A.ItemObject(i);
          if W = nil then Continue;
          try
            O.Nodes[i].Depth := Integer(W.GetInt('d', 0));
            O.Nodes[i].Role := W.GetStr('r', '');
            O.Nodes[i].Name := W.GetStr('n', '');
            O.Nodes[i].Value := W.GetStr('v', '');
            O.Nodes[i].HasRect := W.Has('w');
            O.Nodes[i].Rect.X := Integer(W.GetInt('x', 0));
            O.Nodes[i].Rect.Y := Integer(W.GetInt('y', 0));
            O.Nodes[i].Rect.W := Integer(W.GetInt('w', 0));
            O.Nodes[i].Rect.H := Integer(W.GetInt('h', 0));
            Flags := W.GetStr('f', '');
            O.Nodes[i].Disabled := Pos('d', Flags) > 0;
            O.Nodes[i].Focused := Pos('f', Flags) > 0;
            O.Nodes[i].Password := Pos('p', Flags) > 0;
            O.Nodes[i].Checked := Pos('c', Flags) > 0;
            O.Nodes[i].Selected := Pos('s', Flags) > 0;
            { said again on this side: a password field's value goes nowhere }
            if O.Nodes[i].Password then O.Nodes[i].Value := '';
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
