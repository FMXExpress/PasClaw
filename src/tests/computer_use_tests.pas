program computer_use_tests;
(*
  The computer-use tools (PasClaw.Tools.ComputerUse): screen_capture,
  screen_windows, screen_move, screen_click, screen_scroll, screen_type,
  screen_key.

  With no argument, everything that needs no screen, against a stand-in
  TScreenBackend that records what it was told to do:

    - the config block is off by default and round-trips;
    - off, no screen_* tool is registered; on, only the two that look;
      with control, all seven;
    - read-only refuses every tool that acts, and still captures;
    - each hard floor refuses: the closing / quitting chords, typing into
      a password or sign-in prompt, a locked screen, PasClaw's own
      windows -- with a permissions "allow" rule in force, to show that
      nothing lifts them;
    - the pause when the person takes over, and the resume after the
      quiet period;
    - every action asks the operator through the tool loop's own
      permission question, and is refused with nobody to ask;
    - image coordinates are converted to screen pixels;
    - a screenshot reaches the model as an image in the Anthropic and the
      OpenAI request, and nothing outside the captures directory can.

  Each refusal's test fails if the check it tests is taken out; that was
  verified by taking each out in turn (the commit that added this lists them).

  With --x11, the same tools against the REAL Linux backend on the X
  display in $DISPLAY (make test-computer-use starts an Xvfb for it):
  a capture's size, a click's pointer position, typing into an xterm and
  reading back what arrived, a refused chord, a real takeover.

  With --env <case>, one check of the real backend that needs the
  process environment arranged by the caller: wayland, locked, notool.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  SysUtils, Classes,
  PasClaw.Utils,
  PasClaw.Logger,
  PasClaw.Config,
  PasClaw.Permissions,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Anthropic,
  PasClaw.Providers.OpenAI,
  PasClaw.Providers.ToolImage,
  PasClaw.Agent.Mode,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop,
  PasClaw.Platform,
  PasClaw.Platform.Screen,
  PasClaw.Tools.ComputerUse,
  PasClaw.ComputerUse.Act;   { IsOwnWindowTitle, STUDIO_MINI_BAR_TITLE }

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure CheckEqInt(Got, Want: Integer; const Msg: string);
begin
  if Got <> Want then Fail_(Format('%s (got %d, want %d)', [Msg, Got, Want]));
end;

procedure CheckHas(const Hay, Needle, Msg: string);
begin
  if Pos(Needle, Hay) = 0 then Fail_(Msg + ' -- expected "' + Needle + '" in: ' + Hay);
end;

procedure CheckHasNot(const Hay, Needle, Msg: string);
begin
  if Pos(Needle, Hay) > 0 then Fail_(Msg + ' -- did not expect "' + Needle + '" in: ' + Hay);
end;

{ ---- the stand-in screen ---- }

type
  TFakeScreen = class(TScreenBackend)
  public
    W, H: Integer;
    Pointer: TScreenPoint;
    IsLocked: TScreenTri;
    Focus: string;
    Under: string;
    AltTabTo: string;        { the window alt+tab gives the keyboard to; '' none }
    KeysLog: string;         { every chord pressed, in order }
    Password: TScreenTri;
    Unavailable: string;
    { what it was told to do }
    Captures, Moves, Clicks, Scrolls, Types, Keys, Raises: Integer;
    LastClick: TScreenPoint;
    LastButton, LastCount: Integer;
    LastTyped, LastKeys: string;
    LastRegion: TScreenRect;
    LastOutW, LastOutH: Integer;
    constructor Create;
    function Name: string; override;
    function Available(out Why: string): Boolean; override;
    function ScreenSize(out AW, AH: Integer; out Err: string): Boolean; override;
    function PointerPos(out P: TScreenPoint; out Err: string): Boolean; override;
    function Locked: TScreenTri; override;
    function FocusTitle: string; override;
    function TitleUnderPointer: string; override;
    function FocusIsPassword: TScreenTri; override;
    function Capture(const Region: TScreenRect; OutW, OutH: Integer;
      const OutFile: string; out Err: string): Boolean; override;
    function MoveTo(X, Y: Integer; out Err: string): Boolean; override;
    function Click(X, Y, Button, Count: Integer; out Err: string): Boolean; override;
    function Scroll(X, Y, DX, DY: Integer; out Err: string): Boolean; override;
    function TypeText(const Text: string; out Err: string): Boolean; override;
    function PressKeys(const Chords: TScreenChordArray; out Err: string): Boolean; override;
    function ListWindows(out Wins: TScreenWindowArray; out Err: string): Boolean; override;
    function RaiseWindow(const Id: string; out Err: string): Boolean; override;
    function Acted: Integer;
  end;

constructor TFakeScreen.Create;
begin
  inherited Create;
  W := 1000; H := 500;
  Pointer.X := 10; Pointer.Y := 10;
  IsLocked := stNo;
  Password := stUnknown;
end;

function TFakeScreen.Name: string; begin Result := 'fake'; end;

function TFakeScreen.Available(out Why: string): Boolean;
begin
  Why := Unavailable;
  Result := Unavailable = '';
end;

function TFakeScreen.ScreenSize(out AW, AH: Integer; out Err: string): Boolean;
begin
  AW := W; AH := H; Err := ''; Result := True;
end;

function TFakeScreen.PointerPos(out P: TScreenPoint; out Err: string): Boolean;
begin
  P := Pointer; Err := ''; Result := True;
end;

function TFakeScreen.Locked: TScreenTri; begin Result := IsLocked; end;
function TFakeScreen.FocusTitle: string; begin Result := Focus; end;
function TFakeScreen.TitleUnderPointer: string; begin Result := Under; end;
function TFakeScreen.FocusIsPassword: TScreenTri; begin Result := Password; end;

function TFakeScreen.Capture(const Region: TScreenRect; OutW, OutH: Integer;
  const OutFile: string; out Err: string): Boolean;
var
  PW, PH: Integer;
  RGB, Png: TBytes;
  F: TFileStream;
begin
  Err := '';
  Inc(Captures);
  LastRegion := Region;
  LastOutW := OutW; LastOutH := OutH;
  if Region.W > 0 then begin PW := Region.W; PH := Region.H; end
  else begin PW := W; PH := H; end;
  if OutW > 0 then begin PW := OutW; PH := OutH; end;
  SetLength(RGB, PW * PH * 3);
  FillChar(RGB[0], Length(RGB), 200);
  Png := EncodePng(RGB, PW, PH);
  F := TFileStream.Create(OutFile, fmCreate);
  try
    F.WriteBuffer(Png[0], Length(Png));
  finally
    F.Free;
  end;
  Result := True;
end;

function TFakeScreen.MoveTo(X, Y: Integer; out Err: string): Boolean;
begin
  Err := ''; Inc(Moves); Pointer.X := X; Pointer.Y := Y; Result := True;
end;

function TFakeScreen.Click(X, Y, Button, Count: Integer; out Err: string): Boolean;
begin
  Err := ''; Inc(Clicks);
  Pointer.X := X; Pointer.Y := Y;
  LastClick := Pointer; LastButton := Button; LastCount := Count;
  Result := True;
end;

function TFakeScreen.Scroll(X, Y, DX, DY: Integer; out Err: string): Boolean;
begin
  Err := ''; Inc(Scrolls); Pointer.X := X; Pointer.Y := Y; Result := True;
end;

function TFakeScreen.TypeText(const Text: string; out Err: string): Boolean;
begin
  Err := ''; Inc(Types); LastTyped := Text; Result := True;
end;

function TFakeScreen.PressKeys(const Chords: TScreenChordArray; out Err: string): Boolean;
var
  i: Integer;
begin
  Err := ''; Inc(Keys);
  LastKeys := '';
  for i := 0 to High(Chords) do
  begin
    if i > 0 then LastKeys := LastKeys + ' ';
    LastKeys := LastKeys + ChordText(Chords[i]);
    if KeysLog <> '' then KeysLog := KeysLog + ' ';
    KeysLog := KeysLog + ChordText(Chords[i]);
    if (ChordText(Chords[i]) = 'alt+tab') and (AltTabTo <> '') then Focus := AltTabTo;
  end;
  Result := True;
end;

function TFakeScreen.ListWindows(out Wins: TScreenWindowArray; out Err: string): Boolean;
begin
  Err := '';
  SetLength(Wins, 1);
  Wins[0].Id := '4242';
  Wins[0].Title := 'Notes';
  Wins[0].Rect.X := 5; Wins[0].Rect.Y := 6; Wins[0].Rect.W := 300; Wins[0].Rect.H := 200;
  Result := True;
end;

function TFakeScreen.RaiseWindow(const Id: string; out Err: string): Boolean;
begin
  Err := ''; Inc(Raises); Result := True;
end;

{ everything that moved the pointer or pressed a key }
function TFakeScreen.Acted: Integer;
begin
  Result := Moves + Clicks + Scrolls + Types + Keys + Raises;
end;

{ ---- an operator who answers the permission question ---- }

type
  TFakeAsker = class
  public
    Answer: TAskAnswer;
    Asked: Integer;
    LastTool, LastReason: string;
    { the person moves the mouse to answer }
    Screen: TFakeScreen;
    MoveTo: TScreenPoint;
    MovesMouse: Boolean;
    function Ask(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
  end;

function TFakeAsker.Ask(const ToolName, ArgsJSON, Resource, Reason: string): TAskAnswer;
begin
  Inc(Asked);
  LastTool := ToolName;
  LastReason := Reason;
  if MovesMouse and (Screen <> nil) then Screen.Pointer := MoveTo;
  Result := Answer;
end;

{ ---- a tool loop to dispatch through ---- }

const
  QuietMs = 600;

var
  AppCfg: TConfig = nil;
  Reg: TToolRegistry = nil;
  LoopCfg: TToolLoopConfig;
  Disp: IToolDispatcher;
  Asker: TFakeAsker = nil;

procedure Allow(const Tools: array of string);
var
  Rules: TPermRuleArray;
  i: Integer;
begin
  SetLength(Rules, Length(Tools));
  for i := 0 to High(Tools) do
  begin
    Rules[i].Tool := Tools[i];
    Rules[i].Resource := '';
    Rules[i].Effect := peAllow;
    Rules[i].Source := 'config';
  end;
  SetPermissionRules(Rules);
end;

procedure NoRules;
var
  Rules: TPermRuleArray;
begin
  SetLength(Rules, 0);
  SetPermissionRules(Rules);
end;

{ (Re)build the registry and dispatcher from AppCfg, as the gateway does
  at start. WithAsker wires the operator; without, there is nobody. }
procedure Setup(Enabled, Control, WithAsker: Boolean);
begin
  Disp := nil;
  FreeAndNil(Reg);
  AppCfg.ComputerUse.Enabled := Enabled;
  AppCfg.ComputerUse.Control := Control;
  AppCfg.ComputerUse.QuietMs := QuietMs;
  Reg := TToolRegistry.Create;
  RegisterComputerUseTools(Reg, AppCfg.ComputerUse);
  LoopCfg := Default(TToolLoopConfig);
  LoopCfg.Registry := Reg;
  LoopCfg.Mode := pmBuild;
  LoopCfg.Model := 'fake';
  LoopCfg.MaxIterations := 1;
  LoopCfg.SteeringKey := 'sess-cu';
  LoopCfg.ActiveConfig := AppCfg;
  if WithAsker then LoopCfg.OnAsk := Asker.Ask;
  Disp := MakeLoopDispatcher(LoopCfg);
  ForgetSessionAllows('sess-cu');
  ResetComputerUseState;
end;

function Call(const Tool, Args: string): string;
var
  Err: string;
begin
  Result := Disp.DispatchTool(Tool, Args, Err);
  if Err <> '' then Result := 'ERROR: ' + Err;
end;

function LogText: string;
var
  L: TStringList;
begin
  L := LogBufferSnapshot;
  try
    Result := L.Text;
  finally
    L.Free;
  end;
end;

{ Let the quiet period pass: the first look at the pointer starts one. }
procedure Settle;
begin
  Call('screen_capture', '{}');
  Sleep(QuietMs + 80);
end;

function Has(const Name: string): Boolean;
var
  T: TTool;
begin
  Result := Reg.Find(Name, T);
end;

{ ---- the tests ---- }

procedure TestConfig;
var
  A, B: TConfig;
begin
  A := TConfig.Create;
  B := TConfig.Create;
  try
    Check(not A.ComputerUse.Enabled, 'computer_use.enabled is off by default');
    Check(not A.ComputerUse.Control, 'computer_use.control is off by default');
    CheckHasNot(A.ToJSON, 'computer_use', 'an untouched config does not write the block');
    A.ComputerUse.Enabled := True;
    A.ComputerUse.QuietMs := 1234;
    B.FromJSON(A.ToJSON);
    Check(B.ComputerUse.Enabled, 'enabled round-trips');
    Check(not B.ComputerUse.Control, 'enabled alone does not turn control on');
    CheckEqInt(B.ComputerUse.QuietMs, 1234, 'quiet_ms round-trips');
    B.FromJSON('{"computer_use":{"control":true}}');
    Check(B.ComputerUse.Control, 'control read');
  finally
    A.Free;
    B.Free;
  end;
  WriteLn('  ok: config: off by default, read-only unless control, round trip');
end;

procedure TestRegistration;
begin
  Setup(False, False, False);
  Check(not Has('screen_capture'), 'off: screen_capture is not registered');
  Check(not Has('screen_windows'), 'off: screen_windows is not registered');
  Check(not Has('screen_click'), 'off: screen_click is not registered');
  Check(not Has('screen_type'), 'off: screen_type is not registered');
  Check(not Has('screen_key'), 'off: screen_key is not registered');
  CheckEqInt(Length(Reg.ToProviderDefs), 0, 'off: nothing at all is offered');
  { control without enabled is still off }
  Setup(False, True, False);
  CheckEqInt(Length(Reg.ToProviderDefs), 0, 'control without enabled: nothing is offered');

  Setup(True, False, False);
  Check(Has('screen_capture'), 'read-only: screen_capture');
  Check(Has('screen_windows'), 'read-only: screen_windows');
  Check(not Has('screen_click'), 'read-only: no screen_click');
  Check(not Has('screen_move'), 'read-only: no screen_move');
  Check(not Has('screen_scroll'), 'read-only: no screen_scroll');
  Check(not Has('screen_type'), 'read-only: no screen_type');
  Check(not Has('screen_key'), 'read-only: no screen_key');
  CheckEqInt(Length(Reg.ToProviderDefs), 2, 'read-only: two tools offered');

  Setup(True, True, False);
  CheckEqInt(Length(Reg.ToProviderDefs), 7, 'control: seven tools offered');
  WriteLn('  ok: tools absent when disabled; two when read-only; seven with control');
end;

procedure TestOffAtCallTime(S: TFakeScreen);
var
  R: string;
begin
  { registered while on, then the operator turns it off: the next call is refused }
  Setup(True, True, False);
  Allow(['screen_*']);
  AppCfg.ComputerUse.Enabled := False;
  R := Call('screen_capture', '{}');
  CheckHas(R, 'computer use is off', 'off at call time: capture refused');
  CheckEqInt(S.Captures, 0, 'off at call time: nothing captured');
  R := Call('screen_click', '{"x":5,"y":5}');
  CheckHas(R, 'computer use is off', 'off at call time: click refused');
  CheckEqInt(S.Acted, 0, 'off at call time: nothing done');
  NoRules;
  WriteLn('  ok: turned off while running: every call is refused');
end;

procedure TestReadOnly(S: TFakeScreen);
var
  R: string;
begin
  { read-only: capture and the list work }
  Setup(True, False, False);
  Allow(['screen_*']);
  R := Call('screen_capture', '{}');
  CheckHas(R, 'Image size: 1000x500', 'read-only: capture gives the image size');
  CheckEqInt(S.Captures, 1, 'read-only: one capture');
  R := Call('screen_windows', '{}');
  CheckHas(R, 'id 4242', 'read-only: the window list');
  CheckHas(R, '"Notes"', 'read-only: the window title');
  { raising is control }
  R := Call('screen_windows', '{"raise":"4242"}');
  CheckHas(R, 'read-only', 'read-only: raise refused');
  CheckEqInt(S.Raises, 0, 'read-only: nothing raised');

  { the acting tools, were they registered (config changed since start),
    refuse at call time }
  Setup(True, True, False);
  Allow(['screen_*']);
  AppCfg.ComputerUse.Control := False;
  Settle;
  R := Call('screen_click', '{"x":5,"y":5}');
  CheckHas(R, 'read-only', 'read-only: click refused');
  R := Call('screen_move', '{"x":5,"y":5}');
  CheckHas(R, 'read-only', 'read-only: move refused');
  R := Call('screen_scroll', '{"x":5,"y":5}');
  CheckHas(R, 'read-only', 'read-only: scroll refused');
  R := Call('screen_type', '{"text":"hi"}');
  CheckHas(R, 'read-only', 'read-only: type refused');
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'read-only', 'read-only: key refused');
  CheckEqInt(S.Acted, 0, 'read-only: nothing was done');
  NoRules;
  WriteLn('  ok: read-only gives capture and the window list, refuses everything that acts');
end;

procedure TestChordParsing;
var
  C: TScreenChordArray;
  Err, Why: string;

  procedure Floor(const Keys: string);
  begin
    Check(ParseKeyChords(Keys, C, Err), 'parses: ' + Keys + ' (' + Err + ')');
    Check(ChordIsHardFloor(C[High(C)], Why), 'hard floor: ' + Keys);
  end;

  procedure Fine(const Keys, Want: string);
  begin
    Check(ParseKeyChords(Keys, C, Err), 'parses: ' + Keys + ' (' + Err + ')');
    Check(not ChordIsHardFloor(C[0], Why), 'not a floor: ' + Keys);
    if ChordText(C[0]) <> Want then Fail_('chord "' + Keys + '" read as ' + ChordText(C[0]));
  end;

begin
  Floor('alt+f4');
  Floor('Alt+F4');
  Floor('ctrl+w');
  Floor('ctrl+q');
  Floor('cmd+q');
  Floor('cmd+w');
  Floor('command+q');
  Floor('super+w');
  Floor('win+q');
  Floor('Control_L+w');
  Floor('CTRL+W');
  Floor('control+shift+w');
  Floor('ctrl+shift+q');
  Floor('alt+shift+f4');
  Floor('ctrl+f4');
  Floor('ctrl+alt+delete');
  Floor('ctrl+alt+del');
  Floor('ctrl+alt+backspace');
  Floor('ctrl+alt+f2');
  Floor('super+l');
  Floor('ctrl+a ctrl+w');
  Fine('ctrl+s', 'ctrl+s');
  Fine('ctrl+c', 'ctrl+c');
  Fine('alt+tab', 'alt+tab');
  Fine('Return', 'enter');
  Fine('esc', 'escape');
  Fine('shift+F10', 'shift+f10');
  Fine('f4', 'f4');
  Fine('w', 'w');
  Fine('ctrl+shift+t', 'ctrl+shift+t');
  Fine('Page_Down', 'pagedown');
  Check(not ParseKeyChords('ctrl+0x77', C, Err), 'a raw keysym is not a key');
  Check(not ParseKeyChords('ctrl+XF86Close', C, Err), 'an unknown key name is refused');
  Check(not ParseKeyChords('ctrl', C, Err), 'a lone modifier is refused');
  Check(not ParseKeyChords('', C, Err), 'no keys is refused');
  Check(not ParseKeyChords('a b c d e f g h i', C, Err), 'more than eight presses is refused');
  WriteLn('  ok: key chords: the closing and quitting ones are floors under every spelling');
end;

procedure TestKeyFloor(S: TFakeScreen);
const
  Floors: array[0..9] of string = ('alt+f4', 'ctrl+w', 'ctrl+q', 'cmd+q', 'cmd+w',
    'Control_L+W', 'ctrl+shift+w', 'ctrl+alt+delete', 'ctrl+alt+f1', 'ctrl+s ctrl+w');
var
  i: Integer;
  R: string;
begin
  { an "allow" rule, and an operator who says yes to everything: still refused }
  Asker.Answer := aaAllowSession;
  Setup(True, True, True);
  Allow(['screen_*']);
  Settle;
  for i := Low(Floors) to High(Floors) do
  begin
    R := Call('screen_key', '{"keys":"' + Floors[i] + '"}');
    CheckHas(R, 'Refused', 'key floor: ' + Floors[i]);
    CheckHas(R, 'no setting or permission changes that', 'key floor says it is final: ' + Floors[i]);
  end;
  CheckEqInt(S.Keys, 0, 'key floor: no key was pressed');
  R := Call('screen_key', '{"keys":"ctrl+s"}');
  CheckHas(R, 'Pressed ctrl+s', 'an ordinary chord is pressed');
  CheckEqInt(S.Keys, 1, 'one key press');
  if S.LastKeys <> 'ctrl+s' then Fail_('pressed ' + S.LastKeys);
  NoRules;
  WriteLn('  ok: hard floor: closing / quitting chords refused, allow rule or not');
end;

procedure TestCredentialFloor(S: TFakeScreen);
var
  R: string;
begin
  Check(LooksLikeCredentialPrompt('Authentication Required'), 'authentication');
  Check(LooksLikeCredentialPrompt('[sudo] password for me'), 'sudo password');
  Check(LooksLikeCredentialPrompt('Sign in - Example'), 'sign in');
  Check(LooksLikeCredentialPrompt('Unlock Keyring'), 'keyring');
  Check(LooksLikeCredentialPrompt('the password field'), 'password field');
  Check(not LooksLikeCredentialPrompt('Footprint library - Editor'), '"footprint" is not "otp"');
  Check(not LooksLikeCredentialPrompt('Secretary of State - Browser'), '"secretary" is not "secret"');
  Check(not LooksLikeCredentialPrompt('the search box'), 'a search box is fine');
  Check(not LooksLikeCredentialPrompt(''), 'nothing is fine');

  Setup(True, True, False);
  Allow(['screen_*']);
  Settle;

  S.Focus := 'Authentication Required';
  R := Call('screen_type', '{"text":"hunter2"}');
  CheckHas(R, 'Refused', 'typing into a password prompt window is refused');
  CheckHas(R, 'password or sign-in prompt', 'and says why');
  CheckEqInt(S.Types, 0, 'nothing typed into the prompt');

  S.Focus := 'Document 1 - Editor';
  R := Call('screen_type', '{"text":"hunter2","into":"the password field"}');
  CheckHas(R, 'Refused', 'typing into what the call calls a password field is refused');
  CheckEqInt(S.Types, 0, 'nothing typed');

  S.Password := stYes;
  R := Call('screen_type', '{"text":"hunter2","into":"a box"}');
  CheckHas(R, 'Refused', 'typing into a password box is refused');
  CheckHas(R, 'password box', 'and says why');
  CheckEqInt(S.Types, 0, 'nothing typed');
  S.Password := stUnknown;

  R := Call('screen_type', '{"text":"hello","into":"the search box"}');
  CheckHas(R, 'Typed 5 character', 'ordinary typing goes through');
  CheckEqInt(S.Types, 1, 'typed once');
  if S.LastTyped <> 'hello' then Fail_('typed "' + S.LastTyped + '"');

  R := Call('screen_type', '{"text":"a\u0017b"}');
  CheckHas(R, 'control character', 'a control character is not text');
  CheckEqInt(S.Types, 1, 'nothing more typed');
  S.Focus := '';
  NoRules;
  WriteLn('  ok: hard floor: no typing into a password or sign-in prompt');
end;

procedure TestLockedFloor(S: TFakeScreen);
var
  R: string;
begin
  Setup(True, True, False);
  Allow(['screen_*']);
  Settle;
  S.Captures := 0;
  S.IsLocked := stYes;
  R := Call('screen_capture', '{}');
  CheckHas(R, 'the screen is locked', 'locked: capture refused');
  CheckEqInt(S.Captures, 0, 'locked: nothing captured');
  R := Call('screen_windows', '{}');
  CheckHas(R, 'the screen is locked', 'locked: window list refused');
  R := Call('screen_click', '{"x":5,"y":5}');
  CheckHas(R, 'the screen is locked', 'locked: click refused');
  R := Call('screen_type', '{"text":"x"}');
  CheckHas(R, 'the screen is locked', 'locked: type refused');
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'the screen is locked', 'locked: key refused');
  R := Call('screen_move', '{"x":5,"y":5}');
  CheckHas(R, 'the screen is locked', 'locked: move refused');
  R := Call('screen_scroll', '{"x":5,"y":5}');
  CheckHas(R, 'the screen is locked', 'locked: scroll refused');
  CheckEqInt(S.Acted, 0, 'locked: nothing done');
  S.IsLocked := stNo;
  R := Call('screen_click', '{"x":5,"y":5}');
  CheckHas(R, 'Clicked', 'unlocked: the click goes through');
  NoRules;
  WriteLn('  ok: hard floor: nothing captured or done while the screen is locked');
end;

procedure TestOwnWindowFloor(S: TFakeScreen);
var
  R: string;
begin
  Setup(True, True, False);
  Allow(['screen_*']);
  Settle;
  S.Under := 'PasClaw - Mozilla Firefox';
  R := Call('screen_click', '{"x":50,"y":50}');
  CheckHas(R, 'PasClaw''s own windows', 'a click on PasClaw''s window is refused');
  CheckEqInt(S.Clicks, 0, 'no click landed on PasClaw''s window');
  { Studio's mini bar floats over the screen being worked: it is PasClaw's
    window too }
  Check(IsOwnWindowTitle(STUDIO_MINI_BAR_TITLE), 'the mini bar''s title is PasClaw''s own');
  S.Under := STUDIO_MINI_BAR_TITLE;
  R := Call('screen_click', '{"x":50,"y":50}');
  CheckHas(R, 'PasClaw''s own windows', 'a click on the mini bar is refused');
  CheckEqInt(S.Clicks, 0, 'no click landed on the mini bar');
  S.Under := '';
  S.Focus := STUDIO_MINI_BAR_TITLE;
  R := Call('screen_type', '{"text":"yes"}');
  CheckHas(R, 'PasClaw''s own windows', 'typing into the mini bar is refused');
  S.Focus := 'PasClaw Desktop';
  R := Call('screen_type', '{"text":"yes"}');
  CheckHas(R, 'PasClaw''s own windows', 'typing into PasClaw''s window is refused');
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'PasClaw''s own windows', 'a key into PasClaw''s window is refused');
  CheckEqInt(S.Types + S.Keys, 0, 'nothing typed or pressed there');
  S.Focus := 'Notes';
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'Pressed enter', 'another window is fine');
  { a chord that moves the keyboard into PasClaw's window: what follows
    it in the same call is not pressed }
  S.KeysLog := '';
  S.AltTabTo := 'PasClaw Desktop';
  R := Call('screen_key', '{"keys":"alt+tab enter"}');
  CheckHas(R, 'Pressed alt+tab, then stopped', 'the call says how far it got');
  CheckHas(R, 'PasClaw''s own windows', 'and why it stopped');
  Check(S.KeysLog = 'alt+tab', 'enter was not pressed into PasClaw''s window: ' + S.KeysLog);
  S.AltTabTo := '';
  S.Focus := 'Notes';
  S.KeysLog := '';
  R := Call('screen_key', '{"keys":"ctrl+a ctrl+c"}');
  Check(S.KeysLog = 'ctrl+a ctrl+c', 'several chords elsewhere are all pressed, in order: ' + S.KeysLog);
  S.Focus := '';
  NoRules;
  WriteLn('  ok: hard floor: no clicking, typing or keys in PasClaw''s own windows');
end;

procedure TestTakeover(S: TFakeScreen);
var
  R: string;
begin
  { an "allow" rule: nobody is asked, so the pause is the only brake }
  Setup(True, True, False);
  Allow(['screen_*']);

  { the first action ever: nothing is known about the person, so wait }
  R := Call('screen_click', '{"x":100,"y":100}');
  CheckHas(R, 'Not done', 'first look: not done until the pointer has been still');
  CheckEqInt(S.Clicks, 0, 'first look: no click');
  Sleep(QuietMs + 80);
  R := Call('screen_click', '{"x":100,"y":100}');
  CheckHas(R, 'Clicked', 'after the quiet period the click is made');
  CheckEqInt(S.Clicks, 1, 'one click');

  { the agent's own action moved the pointer: that is not a takeover }
  R := Call('screen_click', '{"x":200,"y":120}');
  CheckHas(R, 'Clicked', 'the agent''s own move is not the person''s');
  CheckEqInt(S.Clicks, 2, 'two clicks');

  { the person moves the mouse }
  S.Pointer.X := 640; S.Pointer.Y := 333;
  R := Call('screen_click', '{"x":300,"y":100}');
  CheckHas(R, 'the person took over', 'takeover: the click is not made');
  CheckHas(R, '(200, 120)', 'takeover: says where the agent left the pointer');
  CheckHas(R, '(640, 333)', 'takeover: says where it is now');
  CheckEqInt(S.Clicks, 2, 'takeover: no click');
  R := Call('screen_type', '{"text":"x"}');
  CheckHas(R, 'Not done', 'still paused a moment later (typing)');
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'Not done', 'still paused a moment later (key)');
  CheckEqInt(S.Types + S.Keys, 0, 'paused: nothing typed or pressed');

  { they keep moving: the quiet period starts again }
  Sleep(QuietMs div 2);
  S.Pointer.X := 650;
  R := Call('screen_click', '{"x":300,"y":100}');
  CheckHas(R, 'the person took over', 'moved again: still theirs');
  Sleep(QuietMs div 2 + 40);
  R := Call('screen_click', '{"x":300,"y":100}');
  CheckHas(R, 'Not done', 'half a quiet period after the last move is not enough');
  CheckEqInt(S.Clicks, 2, 'paused: no click');

  { quiet long enough: the agent resumes }
  Sleep(QuietMs + 80);
  R := Call('screen_click', '{"x":300,"y":100}');
  CheckHas(R, 'Clicked', 'resumes after the quiet period');
  CheckEqInt(S.Clicks, 3, 'three clicks');

  { a screenshot is a look too: the move it sees starts the quiet period,
    so the action after it goes through once that has passed }
  S.Pointer.X := 11; S.Pointer.Y := 12;
  Call('screen_capture', '{}');
  R := Call('screen_click', '{"x":300,"y":100}');
  CheckHas(R, 'Not done', 'seen moved at the screenshot: paused');
  Sleep(QuietMs + 80);
  R := Call('screen_click', '{"x":300,"y":100}');
  CheckHas(R, 'Clicked', 'and resumed');
  NoRules;
  WriteLn('  ok: takeover: paused when the person moves the pointer, resumed after the quiet period');
end;

procedure TestAsk(S: TFakeScreen);
var
  R, Direct, Err: string;
begin
  { nobody to ask: refused }
  NoRules;
  Setup(True, True, False);
  R := Call('screen_capture', '{}');
  CheckHas(R, 'refused', 'no asker: capture refused');
  CheckEqInt(S.Captures, 0, 'no asker: nothing captured');
  Allow(['screen_capture']);
  Settle;
  R := Call('screen_click', '{"x":5,"y":5}');
  CheckHas(R, 'refused', 'no asker: click refused');
  CheckHas(R, 'no one', 'no asker: says nobody was there');
  CheckEqInt(S.Acted, 0, 'no asker: nothing done');

  { a call that never met the tool loop (PasClaw's MCP server calls the
    handler directly) has nobody to ask either, allow rule or not }
  Allow(['screen_*']);
  S.Captures := 0;
  SetActiveConfig(AppCfg);   { the dispatcher does this for its own calls }
  try
    Direct := Reg.RunTool('screen_click', '{"x":5,"y":5}', Err);
    CheckHas(Direct, 'nobody to ask', 'direct call: refused');
    Direct := Reg.RunTool('screen_capture', '{}', Err);
    CheckHas(Direct, 'nobody to ask', 'direct call: capture refused');
  finally
    SetActiveConfig(nil);
  end;
  CheckEqInt(S.Acted + S.Captures, 0, 'direct call: nothing done');
  NoRules;

  { the operator says no }
  Asker.Answer := aaDeny; Asker.Asked := 0; Asker.MovesMouse := False;
  Setup(True, True, True);
  Allow(['screen_capture']);
  Settle;
  R := Call('screen_click', '{"x":40,"y":30}');
  CheckEqInt(Asker.Asked, 1, 'the operator was asked about the click');
  if Asker.LastTool <> 'screen_click' then Fail_('asked about ' + Asker.LastTool);
  CheckHas(Asker.LastReason, 'click the left button at (40, 30)', 'the question says what and where');
  CheckHas(Asker.LastReason, 'REAL screen', 'the question says it is the real screen');
  CheckHas(R, 'refused', 'denied: refused');
  CheckEqInt(S.Acted, 0, 'denied: nothing done');

  { the operator says yes, once -- and moved the mouse to say it }
  Asker.Answer := aaAllowOnce; Asker.Asked := 0;
  Asker.Screen := S; Asker.MovesMouse := True;
  Asker.MoveTo.X := 900; Asker.MoveTo.Y := 400;
  R := Call('screen_click', '{"x":40,"y":30}');
  CheckEqInt(Asker.Asked, 1, 'asked');
  CheckHas(R, 'Clicked', 'allowed once: clicked, the answering hand is not a takeover');
  CheckEqInt(S.Clicks, 1, 'one click');
  CheckEqInt(S.LastClick.X, 40, 'at x');
  CheckEqInt(S.LastClick.Y, 30, 'at y');
  { both the refusal and the action are in the log }
  CheckHas(LogText, 'computer_use: screen_click refused: the operator did not allow it',
    'the refused click is logged');
  CheckHas(LogText, 'computer_use: screen_click left button x1 at screen (40, 30)',
    'the click is logged: what and where');
  Asker.MovesMouse := False;
  R := Call('screen_type', '{"text":"abc"}');
  CheckEqInt(Asker.Asked, 2, 'allow once: the next action asks again');
  CheckHas(Asker.LastReason, 'type "abc"', 'the question shows the text');
  R := Call('screen_key', '{"keys":"ctrl+s"}');
  CheckEqInt(Asker.Asked, 3, 'and the next');
  CheckHas(Asker.LastReason, 'press ctrl+s', 'the question names the chord');

  { a floor is refused without bothering the operator }
  Asker.Asked := 0;
  R := Call('screen_key', '{"keys":"alt+f4"}');
  CheckHas(R, 'Refused', 'floor: refused');
  CheckEqInt(Asker.Asked, 0, 'floor: the operator is not even asked');

  { allow for this session: asked once }
  Asker.Answer := aaAllowSession; Asker.Asked := 0;
  R := Call('screen_scroll', '{"x":40,"y":30,"direction":"down","amount":2}');
  CheckHas(R, 'Scrolled down 2', 'scrolled');
  R := Call('screen_scroll', '{"x":40,"y":30}');
  CheckEqInt(Asker.Asked, 1, 'allow for this session: not asked again');
  CheckEqInt(S.Scrolls, 2, 'two scrolls');

  { the screenshot asks too }
  NoRules;
  Asker.Answer := aaDeny; Asker.Asked := 0; S.Captures := 0;
  Setup(True, True, True);
  R := Call('screen_capture', '{}');
  CheckEqInt(Asker.Asked, 1, 'the operator is asked about a screenshot');
  CheckHas(Asker.LastReason, 'screenshot of your whole screen', 'the question says what is captured');
  CheckHas(R, 'refused', 'denied: no screenshot');
  CheckEqInt(S.Captures, 0, 'denied: nothing captured');
  Asker.Answer := aaAllowOnce;
  R := Call('screen_capture', '{}');
  CheckHas(R, 'Image size', 'allowed: a screenshot');
  CheckEqInt(S.Captures, 1, 'one capture');
  { the window list shows no screen content and is not asked about }
  Asker.Asked := 0;
  R := Call('screen_windows', '{}');
  CheckHas(R, 'id 4242', 'the list');
  CheckEqInt(Asker.Asked, 0, 'the window list does not ask');
  Asker.Screen := nil;
  WriteLn('  ok: every action asks the operator; refused with nobody to ask; a floor never asks');
end;

procedure TestCoordinates(S: TFakeScreen);
var
  R: string;
begin
  Setup(True, True, False);
  Allow(['screen_*']);
  AppCfg.ComputerUse.MaxImageEdge := 500;
  S.W := 2000; S.H := 1000;
  S.Pointer.X := 400; S.Pointer.Y := 200;

  { before any screenshot: screen pixels, bounded by the screen }
  Sleep(1);
  R := Call('screen_move', '{"x":2500,"y":10}');
  CheckHas(R, 'outside the screen', 'a point off the screen is an error');

  { a 2000x1000 screen scaled to 500x250: one image pixel is four screen pixels }
  R := Call('screen_capture', '{}');
  CheckHas(R, 'whole screen (2000x1000)', 'says the screen size');
  CheckHas(R, 'Image size: 500x250', 'says the image size');
  CheckHas(R, 'Scaled down', 'says it was scaled');
  CheckHas(R, 'The pointer is at (100, 50) in this image', 'the pointer, in image pixels');
  CheckEqInt(S.LastOutW, 500, 'asked the backend for 500 wide');
  CheckEqInt(S.LastOutH, 250, 'asked the backend for 250 high');
  Sleep(QuietMs + 80);
  R := Call('screen_click', '{"x":100,"y":50,"button":"right","double":true}');
  CheckHas(R, 'Double-clicked the right button at screen pixel (402, 202)', 'image -> screen');
  CheckEqInt(S.LastClick.X, 402, 'x converted');
  CheckEqInt(S.LastClick.Y, 202, 'y converted');
  CheckEqInt(S.LastButton, 3, 'right button');
  CheckEqInt(S.LastCount, 2, 'double');
  R := Call('screen_click', '{"x":500,"y":10}');
  CheckHas(R, 'outside the last screenshot', 'a point off the image is an error');

  { a region: the image's (0,0) is the region's corner }
  R := Call('screen_capture', '{"x":1000,"y":500,"width":200,"height":100}');
  CheckHas(R, 'region 200x100 at (1000, 500)', 'says the region');
  CheckHas(R, 'Image size: 200x100', 'a small region is not scaled');
  CheckEqInt(S.LastRegion.X, 1000, 'region x passed on');
  CheckEqInt(S.LastRegion.W, 200, 'region width passed on');
  R := Call('screen_click', '{"x":10,"y":20}');
  CheckHas(R, 'screen pixel (1010, 520)', 'region image -> screen');
  R := Call('screen_capture', '{"x":1900,"y":0,"width":200,"height":100}');
  CheckHas(R, 'does not fit the screen', 'a region off the screen is an error');

  { two conversations: each one's coordinates are pixels of its own last
    screenshot, whatever the other captured in between }
  ComputerUseTestSessionKey := 'chat-a';
  R := Call('screen_capture', '{"x":1000,"y":500,"width":200,"height":100}');
  ComputerUseTestSessionKey := 'chat-b';
  R := Call('screen_capture', '{}');
  ComputerUseTestSessionKey := 'chat-a';
  Sleep(QuietMs + 80);
  R := Call('screen_click', '{"x":10,"y":20}');
  CheckHas(R, 'screen pixel (1010, 520)', 'chat A clicks by its own region, not chat B''s whole screen');
  ComputerUseTestSessionKey := 'chat-b';
  Sleep(QuietMs + 80);
  R := Call('screen_click', '{"x":10,"y":20}');
  CheckHas(R, 'screen pixel (42, 82)', 'chat B clicks by its own whole-screen image');
  ComputerUseTestSessionKey := '';

  S.W := 1000; S.H := 500;
  AppCfg.ComputerUse.MaxImageEdge := 1568;
  NoRules;
  WriteLn('  ok: coordinates are pixels of the last screenshot, converted to screen pixels');
end;

procedure TestUnavailable(S: TFakeScreen);
var
  R: string;
begin
  Setup(True, True, False);
  Allow(['screen_*']);
  S.Unavailable := 'Computer use is not supported yet on macOS.';
  R := Call('screen_capture', '{}');
  CheckHas(R, 'not supported yet on macOS', 'an unsupported platform says so');
  R := Call('screen_click', '{"x":1,"y":1}');
  CheckHas(R, 'not supported yet on macOS', 'for an action too');
  CheckEqInt(S.Acted + S.Captures, 0, 'and nothing is done');
  S.Unavailable := '';
  NoRules;
  WriteLn('  ok: an unsupported platform is a clear result, not an attempt');
end;

{ The JSON writer puts spaces round the colon; take them out to compare. }
function Squash(const Body: string): string;
begin
  Result := StringReplace(Body, '" : ', '":', [rfReplaceAll]);
end;

function ToolMsg(const Content, Id: string): TMessage;
begin
  Result := Default(TMessage);
  Result.Role := mrTool;
  Result.Content := Content;
  Result.ToolCallId := Id;
end;

function AssistantCall(const Id: string): TMessage;
begin
  Result := Default(TMessage);
  Result.Role := mrAssistant;
  SetLength(Result.ToolCalls, 1);
  Result.ToolCalls[0].Id := Id;
  Result.ToolCalls[0].Func.Name := 'screen_capture';
  Result.ToolCalls[0].Func.Arguments := '{}';
end;

procedure WritePng(const FileName: string);
var
  RGB, Png: TBytes;
  F: TFileStream;
begin
  SetLength(RGB, 4 * 4 * 3);
  FillChar(RGB[0], Length(RGB), 77);
  Png := EncodePng(RGB, 4, 4);
  F := TFileStream.Create(FileName, fmCreate);
  try
    F.WriteBuffer(Png[0], Length(Png));
  finally
    F.Free;
  end;
end;

procedure TestImageToModel(S: TFakeScreen);
var
  R, Path, Body, Outside, Dir: string;
  Msgs: array of TMessage;
  NoTools: array of TToolDefinition;
  Opts: TChatOptions;
  Imgs: TToolImageArray;
  W, H: Integer;
begin
  Setup(True, False, False);
  Allow(['screen_*']);
  SetToolImageDir('');
  R := Call('screen_capture', '{}');
  Path := ToolImageMarkerPath(R);
  Check(Path <> '', 'the capture''s result ends with the image marker');
  Check(FileExists(Path), 'and the file is there');
  Check(PngSize(Path, W, H) and (W = 1000) and (H = 500), 'a PNG of the size the result says');
  Dir := ExtractFilePath(Path);
  CheckHas(Dir, CUCapturesDirName, 'saved under the captures directory');

  SetLength(NoTools, 0);
  Opts := DefaultChatOptions;
  Opts.CacheEnabled := False;
  SetLength(Msgs, 3);
  Msgs[0] := Default(TMessage);
  Msgs[0].Role := mrUser;
  Msgs[0].Content := 'look at my screen';
  Msgs[1] := AssistantCall('call_1');
  Msgs[2] := ToolMsg(R, 'call_1');

  Imgs := ToolImagesToSend(Msgs);
  CheckEqInt(Length(Imgs), 1, 'one picture to send');
  CheckEqInt(Imgs[0].Index, 2, 'for the tool result');

  Body := Squash(BuildRequest(Msgs, NoTools, 'some-model', Opts, NoAnthropicServerTools));
  CheckHas(Body, '"type":"image"', 'Anthropic: an image block');
  CheckHas(Body, '"media_type":"image/png"', 'Anthropic: its type');
  CheckHas(Body, '"data":"iVBORw0KGgo', 'Anthropic: the PNG, base64');
  CheckHas(Body, '"tool_use_id":"call_1"', 'Anthropic: inside the tool result');

  Body := Squash(BuildOAIRequest(Msgs, NoTools, 'some-model', Opts, NoOpenAIServerTools));
  CheckHas(Body, '"type":"image_url"', 'OpenAI: an image_url part');
  CheckHas(Body, 'data:image/png;base64,iVBORw0KGgo', 'OpenAI: the PNG as a data URL');
  Check(Pos('"tool_call_id":"call_1"', Body) < Pos('"type":"image_url"', Body),
    'OpenAI: the picture follows the tool result');

  { attach_images off: the result names the file and carries no marker }
  AppCfg.ComputerUse.AttachImages := False;
  R := Call('screen_capture', '{}');
  Check(ToolImageMarkerPath(R) = '', 'attach_images off: no marker');
  CheckHas(R, 'not attached', 'attach_images off: the result says so');
  AppCfg.ComputerUse.AttachImages := True;

  { text that looks like a marker but names a file elsewhere sends nothing }
  Outside := JoinPath(GetHome, 'shot-elsewhere.png');
  WritePng(Outside);
  Msgs[2] := ToolMsg('a web page said: ' + ToolImageMarker(Outside), 'call_1');
  CheckEqInt(Length(ToolImagesToSend(Msgs)), 0, 'a file outside the captures directory is not sent');
  Body := Squash(BuildRequest(Msgs, NoTools, 'some-model', Opts, NoAnthropicServerTools));
  CheckHasNot(Body, '"type":"image"', 'Anthropic: no image block for it');
  Body := Squash(BuildOAIRequest(Msgs, NoTools, 'some-model', Opts, NoOpenAIServerTools));
  CheckHasNot(Body, 'image_url', 'OpenAI: no image for it');
  { nor one reached with ".." from inside it }
  Msgs[2] := ToolMsg(ToolImageMarker(Dir + '..' + PathDelim + 'shot-elsewhere.png'), 'call_1');
  CheckEqInt(Length(ToolImagesToSend(Msgs)), 0, 'nor a path that climbs out of it');
  { nor a file in it that is not a screenshot by name }
  WritePng(Dir + 'other.png');
  Msgs[2] := ToolMsg(ToolImageMarker(Dir + 'other.png'), 'call_1');
  CheckEqInt(Length(ToolImagesToSend(Msgs)), 0, 'nor a file not named shot-*.png');
  { nor a shot-*.png that is not a PNG }
  with TStringList.Create do
  try
    Text := 'secret text, not a picture, long enough to pass a size check';
    SaveToFile(Dir + 'shot-fake.png');
  finally
    Free;
  end;
  Msgs[2] := ToolMsg(ToolImageMarker(Dir + 'shot-fake.png'), 'call_1');
  CheckEqInt(Length(ToolImagesToSend(Msgs)), 0, 'nor a file that is not a PNG');
  { nor a user's message }
  Msgs[2] := ToolMsg(ToolImageMarker(Path), 'call_1');
  CheckEqInt(Length(ToolImagesToSend(Msgs)), 1, '(the real one is sent)');
  Msgs[2].Role := mrUser;
  CheckEqInt(Length(ToolImagesToSend(Msgs)), 0, 'a marker in a user message is not honoured');
  { and with no directory registered, nothing at all }
  Msgs[2].Role := mrTool;
  SetToolImageDir('');
  CheckEqInt(Length(ToolImagesToSend(Msgs)), 0, 'no directory registered: nothing is sent');
  SetToolImageDir(Dir);

  { only the most recent pictures are sent }
  SetLength(Msgs, 7);
  Msgs[1] := AssistantCall('c1'); Msgs[2] := ToolMsg(Call('screen_capture', '{}'), 'c1');
  Msgs[3] := AssistantCall('c2'); Msgs[4] := ToolMsg(Call('screen_capture', '{}'), 'c2');
  Msgs[5] := AssistantCall('c3'); Msgs[6] := ToolMsg(Call('screen_capture', '{}'), 'c3');
  Imgs := ToolImagesToSend(Msgs);
  CheckEqInt(Length(Imgs), ToolImageKeep, 'only the latest pictures are sent');
  CheckEqInt(Imgs[0].Index, 4, 'the second newest');
  CheckEqInt(Imgs[1].Index, 6, 'the newest');
  NoRules;
  WriteLn('  ok: a screenshot reaches the model as an image; nothing outside the captures directory can');
end;

procedure TestPng;
var
  RGB, Png: TBytes;
  F: TFileStream;
  Path: string;
  W, H: Integer;
begin
  SetLength(RGB, 3 * 2 * 3);
  FillChar(RGB[0], Length(RGB), 0);
  RGB[0] := 255;                       { (0,0) red }
  RGB[3 + 1] := 255;                   { (1,0) green }
  RGB[(1 * 3 + 2) * 3 + 2] := 255;     { (2,1) blue }
  Png := EncodePng(RGB, 3, 2);
  Check(Length(Png) > 40, 'EncodePng wrote something');
  Path := JoinPath(GetHome, 'png-test.png');
  F := TFileStream.Create(Path, fmCreate);
  try
    F.WriteBuffer(Png[0], Length(Png));
  finally
    F.Free;
  end;
  Check(PngSize(Path, W, H), 'PngSize reads it');
  CheckEqInt(W, 3, 'width');
  CheckEqInt(H, 2, 'height');
  Check(Length(EncodePng(RGB, 4, 2)) = 0, 'a buffer of the wrong size is refused');
  Check(not PngSize(JoinPath(GetHome, 'no-such.png'), W, H), 'a missing file is not a PNG');
  WriteLn('  ok: PNG writer and size reader (file kept at ' + Path + ')');
end;

procedure RunFake;
var
  S: TFakeScreen;
begin
  ForceDirectories(GetHome);
  AppCfg := TConfig.Create;
  Asker := TFakeAsker.Create;
  S := TFakeScreen.Create;
  SetScreenBackendForTests(S);
  try
    TestConfig;
    TestRegistration;
    TestPng;
    TestChordParsing;
    TestOffAtCallTime(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestReadOnly(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestKeyFloor(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestCredentialFloor(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestLockedFloor(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestOwnWindowFloor(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestTakeover(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestAsk(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestCoordinates(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestUnavailable(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestImageToModel(S);
  finally
    SetScreenBackendForTests(nil);
    Disp := nil;
    FreeAndNil(Reg);
    S.Free;
    Asker.Free;
    AppCfg.Free;
  end;
  WriteLn('computer_use_tests: all passed');
end;

{ ---- the real backend, with the environment arranged by the caller ---- }

procedure RunEnv(const Which: string);
var
  B: TScreenBackend;
  Why, R: string;
begin
  B := ScreenBackend;
  if Which = 'wayland' then
  begin
    Check(not B.Available(Why), 'a Wayland session is not available');
    CheckHas(Why, 'not supported yet on Wayland', 'and says so');
    WriteLn('  ok: Wayland: "' + Why + '"');
  end
  else if Which = 'notool' then
  begin
    Check(not B.Available(Why), 'without xdotool it is not available');
    CheckHas(Why, 'xdotool is not installed', 'and names the missing program');
    WriteLn('  ok: no xdotool: "' + Why + '"');
  end
  else if Which = 'nodisplay' then
  begin
    Check(not B.Available(Why), 'without DISPLAY it is not available');
    CheckHas(Why, 'DISPLAY is not set', 'and says so');
    WriteLn('  ok: no display: "' + Why + '"');
  end
  else if Which = 'locked' then
  begin
    { the caller put a stand-in loginctl on PATH that says LockedHint=yes }
    Check(B.Locked = stYes, 'loginctl''s LockedHint=yes is read as locked');
    AppCfg := TConfig.Create;
    Asker := TFakeAsker.Create;
    try
      Setup(True, True, False);
      Allow(['screen_*']);
      R := Call('screen_capture', '{}');
      CheckHas(R, 'the screen is locked', 'real backend, locked session: capture refused');
      R := Call('screen_key', '{"keys":"enter"}');
      CheckHas(R, 'the screen is locked', 'real backend, locked session: key refused');
    finally
      Disp := nil;
      FreeAndNil(Reg);
      Asker.Free;
      AppCfg.Free;
    end;
    WriteLn('  ok: a locked session (loginctl LockedHint=yes) is refused by the real backend');
  end
  else if Which = 'unlocked' then
  begin
    Check(B.Locked = stNo, 'loginctl''s LockedHint=no is read as not locked');
    WriteLn('  ok: an unlocked session (loginctl LockedHint=no) is read as not locked');
  end
  else
    Fail_('unknown --env case: ' + Which);
end;

{ ---- the real backend on a real X display ---- }

function RunProg(const Exe: string; const Args: array of string): string;
var
  L: TStringList;
  i: Integer;
begin
  L := TStringList.Create;
  try
    for i := 0 to High(Args) do L.Add(Args[i]);
    RunArgvCapture(Exe, L, '', Result, 15000);
  finally
    L.Free;
  end;
end;

function ReadFileText(const Path: string): string;
var
  L: TStringList;
begin
  Result := '';
  if not FileExists(Path) then Exit;
  L := TStringList.Create;
  try
    L.LoadFromFile(Path);
    Result := L.Text;
  finally
    L.Free;
  end;
end;

function FileBytes(const Path: string): Int64;
var
  F: TFileStream;
begin
  F := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
  try
    Result := F.Size;
  finally
    F.Free;
  end;
end;

procedure RunX11;
const
  { where the Makefile's script puts the two xterms: -geometry 60x12+40+50
    and +40+420 on a 1024x768 screen }
  TermX = 40;  TermY = 50;
  OwnX  = 40;  OwnY  = 420;
var
  B: TScreenBackend;
  Why, R, Err, Path1, Path2, Out1, Out2, Typed: string;
  W, H, i: Integer;
  P: TScreenPoint;
  Wins: TScreenWindowArray;
  Found: Boolean;
begin
  Out1 := GetEnvironmentVariable('CU_TERM_OUT');
  Out2 := GetEnvironmentVariable('CU_OWN_OUT');
  Check((Out1 <> '') and (Out2 <> ''), 'CU_TERM_OUT and CU_OWN_OUT name the xterms'' files');
  B := ScreenBackend;
  Check(B.Name = 'x11', 'the real backend is X11');
  Check(B.Available(Why), 'the X display is usable: ' + Why);
  Check(B.ScreenSize(W, H, Err), 'screen size: ' + Err);
  CheckEqInt(W, 1024, 'the Xvfb screen is 1024 wide');
  CheckEqInt(H, 768, 'and 768 high');
  WriteLn('  ok: x11: display ', GetEnvironmentVariable('DISPLAY'), ' is ', W, 'x', H);

  AppCfg := TConfig.Create;
  Asker := TFakeAsker.Create;
  try
    Setup(True, True, False);
    Allow(['screen_*']);

    { capture: a real PNG of the screen's size, handed over as an image }
    R := Call('screen_capture', '{}');
    CheckHas(R, 'Image size: 1024x768', 'x11: the capture is the screen''s size');
    Path1 := ToolImageMarkerPath(R);
    Check(PngSize(Path1, W, H) and (W = 1024) and (H = 768), 'x11: the file is a 1024x768 PNG');
    Check(FileBytes(Path1) > 500, 'x11: with something in it');
    WriteLn('  ok: x11: screen_capture wrote a 1024x768 PNG (', FileBytes(Path1), ' bytes)');

    { the window list has the xterm }
    Check(B.ListWindows(Wins, Err), 'x11: list windows: ' + Err);
    Found := False;
    for i := 0 to High(Wins) do
      if Wins[i].Title = 'cu-target-term' then
      begin
        Found := True;
        CheckEqInt(Wins[i].Rect.X, TermX, 'x11: the xterm''s x');
        CheckEqInt(Wins[i].Rect.Y, TermY, 'x11: the xterm''s y');
      end;
    Check(Found, 'x11: the xterm is in the window list');
    R := Call('screen_windows', '{}');
    CheckHas(R, '"cu-target-term"', 'x11: screen_windows lists the xterm');
    WriteLn('  ok: x11: screen_windows lists the xterm with its rectangle');

    { the first action waits out the quiet period }
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [TermX + 100, TermY + 60]));
    CheckHas(R, 'Not done', 'x11: nothing is done until the pointer has been still');
    Sleep(QuietMs + 80);

    { click: the real pointer goes where the click was made }
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [TermX + 100, TermY + 60]));
    CheckHas(R, 'Clicked the left button', 'x11: click: ' + R);
    Check(B.PointerPos(P, Err), 'x11: pointer: ' + Err);
    CheckEqInt(P.X, TermX + 100, 'x11: the pointer''s x after the click');
    CheckEqInt(P.Y, TermY + 60, 'x11: the pointer''s y after the click');
    WriteLn('  ok: x11: screen_click moved the real pointer to (', P.X, ', ', P.Y, ')');

    { type and press keys into the xterm, which runs `cat > file` }
    R := Call('screen_type', '{"text":"-hello computer use 42","into":"the terminal"}');
    CheckHas(R, 'Typed 22 character', 'x11: type: ' + R);
    R := Call('screen_key', '{"keys":"enter"}');
    CheckHas(R, 'Pressed enter', 'x11: key: ' + R);
    R := Call('screen_key', '{"keys":"ctrl+d"}');
    CheckHas(R, 'Pressed ctrl+d', 'x11: chord: ' + R);
    Typed := '';
    for i := 1 to 30 do
    begin
      Typed := ReadFileText(Out1);
      if Pos('hello', Typed) > 0 then Break;
      Sleep(100);
    end;
    CheckHas(Typed, '-hello computer use 42', 'x11: what was typed arrived in the xterm');
    WriteLn('  ok: x11: screen_type + screen_key reached the xterm: "', Trim(Typed), '"');

    { the screen changed: the xterm closed after ctrl+d }
    Sleep(400);
    R := Call('screen_capture', '{}');
    Path2 := ToolImageMarkerPath(R);
    Check(FileBytes(Path1) <> FileBytes(Path2), 'x11: the second capture differs from the first');
    WriteLn('  ok: x11: a second capture after the xterm closed differs (', FileBytes(Path2), ' bytes)');

    { a scaled capture, and a click through it }
    AppCfg.ComputerUse.MaxImageEdge := 512;
    R := Call('screen_capture', '{}');
    CheckHas(R, 'Image size: 512x384', 'x11: scaled capture');
    Check(PngSize(ToolImageMarkerPath(R), W, H) and (W = 512) and (H = 384), 'x11: a 512x384 PNG');
    R := Call('screen_move', '{"x":400,"y":300}');
    CheckHas(R, 'screen pixel (801, 601)', 'x11: scaled move: ' + R);
    Check(B.PointerPos(P, Err), 'x11: pointer');
    CheckEqInt(P.X, 801, 'x11: scaled move x');
    CheckEqInt(P.Y, 601, 'x11: scaled move y');
    AppCfg.ComputerUse.MaxImageEdge := 1568;
    WriteLn('  ok: x11: a capture scaled to 512x384, and a move through it lands at (801, 601)');

    { a region }
    R := Call('screen_capture', '{"x":100,"y":50,"width":300,"height":200}');
    CheckHas(R, 'Image size: 300x200', 'x11: region capture');
    Check(PngSize(ToolImageMarkerPath(R), W, H) and (W = 300) and (H = 200), 'x11: a 300x200 PNG');
    R := Call('screen_scroll', '{"x":10,"y":10,"direction":"down","amount":2}');
    CheckHas(R, 'screen pixel (110, 60)', 'x11: scroll through the region: ' + R);
    WriteLn('  ok: x11: a 300x200 region capture, and a scroll through it at (110, 60)');
    R := Call('screen_capture', '{}');

    { hard floor, on the real thing }
    R := Call('screen_key', '{"keys":"ctrl+w"}');
    CheckHas(R, 'Refused', 'x11: ctrl+w refused');
    R := Call('screen_key', '{"keys":"alt+f4"}');
    CheckHas(R, 'Refused', 'x11: alt+f4 refused');
    WriteLn('  ok: x11: ctrl+w and alt+f4 refused');

    { PasClaw's own window: the second xterm is titled like one }
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [OwnX + 100, OwnY + 60]));
    CheckHas(R, 'PasClaw''s own windows', 'x11: a click on a PasClaw-titled window is refused: ' + R);
    R := Call('screen_type', '{"text":"should not arrive"}');
    CheckHas(R, 'PasClaw''s own windows', 'x11: typing into it is refused: ' + R);
    R := Call('screen_key', '{"keys":"enter"}');
    CheckHas(R, 'PasClaw''s own windows', 'x11: a key into it is refused: ' + R);
    Sleep(300);
    Check(Pos('should', ReadFileText(Out2)) = 0, 'x11: nothing arrived in the PasClaw-titled xterm');
    WriteLn('  ok: x11: click, typing and keys refused on a window titled "PasClaw ..."');

    { a real takeover: something other than the agent moves the pointer }
    R := Call('screen_move', '{"x":600,"y":100}');
    CheckHas(R, 'Pointer moved', 'x11: the agent moves');
    RunProg('xdotool', ['mousemove', '333', '222']);
    R := Call('screen_move', '{"x":610,"y":110}');
    CheckHas(R, 'the person took over', 'x11: takeover: ' + R);
    CheckHas(R, '(333, 222)', 'x11: takeover says where the pointer went');
    Check(B.PointerPos(P, Err), 'x11: pointer');
    CheckEqInt(P.X, 333, 'x11: the pointer was left where the person put it');
    R := Call('screen_move', '{"x":610,"y":110}');
    CheckHas(R, 'Not done', 'x11: still paused');
    Sleep(QuietMs + 80);
    R := Call('screen_move', '{"x":610,"y":110}');
    CheckHas(R, 'Pointer moved', 'x11: resumed: ' + R);
    Check(B.PointerPos(P, Err), 'x11: pointer');
    CheckEqInt(P.X, 610, 'x11: resumed move x');
    WriteLn('  ok: x11: a real pointer move by someone else pauses the agent; it resumes after the quiet period');

    NoRules;
  finally
    Disp := nil;
    FreeAndNil(Reg);
    Asker.Free;
    AppCfg.Free;
  end;
  WriteLn('computer_use_tests --x11: all passed');
end;

begin
  if (ParamCount >= 1) and (ParamStr(1) = '--x11') then
    RunX11
  else if (ParamCount >= 2) and (ParamStr(1) = '--env') then
    RunEnv(ParamStr(2))
  else
    RunFake;
end.
