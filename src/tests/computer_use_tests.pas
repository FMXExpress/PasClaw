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
    { the window in front ('' = this screen cannot say), and a raise that
      does not arrive }
    Front: string;
    RaiseFails: Boolean;
    { whose the focused window and the one under the pointer are }
    FocusP, UnderP: TScreenProc;
    { a key or button of the person's held down }
    Input: TScreenTri;
    { the person moves the pointer by MoveBy just after the Nth key press;
      the turn is stopped at the Nth }
    KeyCalls, MoveOnKey, MoveBy, MoveCountdown, CancelOnKey: Integer;
    { what Sample gives: one fill a call, then the last for ever (or, with
      FramesCycle, a new picture every time) }
    Frames: array of Byte;
    FramesCycle, NoSample: Boolean;
    SampleCalls, MoveOnSample, CancelOnSample: Integer;
    LastSample: TScreenRect;
    { ReadUI: the status bar says "Success" once it has been read more
      than NodesAfter times }
    ReadCalls, NodesAfter: Integer;
    NoRead, LastReadPoint: Boolean;
    LastReadX, LastReadY: Integer;
    constructor Create;
    procedure SetFrames(const Fills: array of Byte);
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
    function Foreground(out Win: TScreenWindow): Boolean; override;
    function FocusProc: TScreenProc; override;
    function UnderPointerProc: TScreenProc; override;
    function PersonInputNow: TScreenTri; override;
    function Sample(const Region: TScreenRect; out Frame: TBytes; out Err: string): Boolean; override;
    function ReadUI(const WindowId: string; AtPoint: Boolean; X, Y, MaxDepth, MaxNodes: Integer;
      out Nodes: TScreenNodeArray; out Truncated: Boolean; out Err: string): Boolean; override;
    function Acted: Integer;
  end;

var
  { the turn was stopped (LoopCfg.ShouldCancel) }
  Cancelled: Boolean = False;

constructor TFakeScreen.Create;
begin
  inherited Create;
  W := 1000; H := 500;
  Pointer.X := 10; Pointer.Y := 10;
  IsLocked := stNo;
  Password := stUnknown;
  Input := stUnknown;
end;

procedure TFakeScreen.SetFrames(const Fills: array of Byte);
var
  i: Integer;
begin
  SetLength(Frames, Length(Fills));
  for i := 0 to High(Fills) do Frames[i] := Fills[i];
  SampleCalls := 0;
end;

function TFakeScreen.Foreground(out Win: TScreenWindow): Boolean;
begin
  Win := Default(TScreenWindow);
  Result := Front <> '';
  if not Result then Exit;
  Win.Id := Front;
  if Front = '4242' then
  begin
    Win.Title := 'Notes';
    Win.Rect.X := 5; Win.Rect.Y := 6; Win.Rect.W := 300; Win.Rect.H := 200;
  end
  else
  begin
    Win.Title := 'Other';
    Win.Rect.W := 100; Win.Rect.H := 100;
  end;
end;

function TFakeScreen.FocusProc: TScreenProc; begin Result := FocusP; end;
function TFakeScreen.UnderPointerProc: TScreenProc; begin Result := UnderP; end;
function TFakeScreen.PersonInputNow: TScreenTri; begin Result := Input; end;

function TFakeScreen.Sample(const Region: TScreenRect; out Frame: TBytes; out Err: string): Boolean;
var
  Fill: Byte;
begin
  Frame := nil;
  if NoSample then Exit(inherited Sample(Region, Frame, Err));
  Err := '';
  LastSample := Region;
  Inc(SampleCalls);
  if FramesCycle then Fill := Byte((SampleCalls * 37) mod 250)
  else if Length(Frames) = 0 then Fill := 10
  else if SampleCalls <= Length(Frames) then Fill := Frames[SampleCalls - 1]
  else Fill := Frames[High(Frames)];
  SetLength(Frame, ScreenSampleW * ScreenSampleH * 3);
  FillChar(Frame[0], Length(Frame), Fill);
  if (MoveOnSample > 0) and (SampleCalls = MoveOnSample) then Inc(Pointer.X, MoveBy);
  if (CancelOnSample > 0) and (SampleCalls = CancelOnSample) then Cancelled := True;
  Result := True;
end;

function TFakeScreen.ReadUI(const WindowId: string; AtPoint: Boolean; X, Y, MaxDepth,
  MaxNodes: Integer; out Nodes: TScreenNodeArray; out Truncated: Boolean; out Err: string): Boolean;

  procedure Add(Depth: Integer; const Role, AName, Value: string; RX, RY, RW, RH: Integer);
  begin
    SetLength(Nodes, Length(Nodes) + 1);
    Nodes[High(Nodes)] := Default(TScreenNode);
    Nodes[High(Nodes)].Depth := Depth;
    Nodes[High(Nodes)].Role := Role;
    Nodes[High(Nodes)].Name := AName;
    Nodes[High(Nodes)].Value := Value;
    Nodes[High(Nodes)].HasRect := RW > 0;
    Nodes[High(Nodes)].Rect.X := RX; Nodes[High(Nodes)].Rect.Y := RY;
    Nodes[High(Nodes)].Rect.W := RW; Nodes[High(Nodes)].Rect.H := RH;
  end;

begin
  Nodes := nil;
  Truncated := False;
  if NoRead then Exit(inherited ReadUI(WindowId, AtPoint, X, Y, MaxDepth, MaxNodes, Nodes, Truncated, Err));
  Err := '';
  Inc(ReadCalls);
  LastReadPoint := AtPoint;
  LastReadX := X; LastReadY := Y;
  Add(0, 'window', 'Notes', '', 5, 6, 300, 200);
  Add(1, 'menubar', '', '', 0, 0, 0, 0);
  Add(2, 'menuitem', 'File', '', 10, 30, 40, 20);
  Add(1, 'edit', 'Search', 'hello', 60, 80, 200, 24);
  Nodes[High(Nodes)].Focused := True;
  { a backend that hands a password over all the same: it must not get out }
  Add(1, 'edit', 'Password', 'hunter2', 60, 120, 200, 24);
  Nodes[High(Nodes)].Password := True;
  Add(1, 'button', 'Compile', '', 300, 80, 80, 24);
  Nodes[High(Nodes)].Disabled := True;
  Add(1, 'statusbar', '', '', 0, 0, 0, 0);
  if ReadCalls > NodesAfter then Add(2, 'text', 'Success: 0 errors', '', 10, 480, 300, 16)
  else Add(2, 'text', 'Compiling...', '', 10, 480, 300, 16);
  Add(1, 'tree', 'Messages', '', 0, 0, 0, 0);
  Add(2, 'treeitem', '[dcc64 Hint] unused variable', '', 10, 400, 500, 18);
  Nodes[High(Nodes)].Selected := True;
  Result := True;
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
  { the person's hand, a moment after the agent's key press: seen at the
    next look but one (the first is the agent noting where it left it) }
  if MoveCountdown > 0 then
  begin
    Dec(MoveCountdown);
    if MoveCountdown = 0 then Inc(Pointer.X, MoveBy);
  end;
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
  Inc(KeyCalls);
  if (MoveOnKey > 0) and (KeyCalls = MoveOnKey) then MoveCountdown := 2;
  if (CancelOnKey > 0) and (KeyCalls = CancelOnKey) then Cancelled := True;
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
  { asked and not refused -- but the system kept another window in front }
  if not RaiseFails then Front := Id;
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
    function ShouldCancel: Boolean;
  end;

function TFakeAsker.ShouldCancel: Boolean;
begin
  Result := Cancelled;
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
  LoopCfg.ShouldCancel := Asker.ShouldCancel;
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
  Check(not Has('screen_do'), 'read-only: no screen_do');
  Check(Has('screen_read'), 'read-only: screen_read (it only looks)');
  Check(Has('screen_wait'), 'read-only: screen_wait (it only looks)');
  CheckEqInt(Length(Reg.ToProviderDefs), 4, 'read-only: four tools offered');

  Setup(True, True, False);
  Check(Has('screen_do'), 'control: screen_do');
  CheckEqInt(Length(Reg.ToProviderDefs), 10, 'control: ten tools offered');
  WriteLn('  ok: tools absent when disabled; the four that look when read-only; ten with control');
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
  S.Pointer.X := 670;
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

{ ---- the speed-up: batches, window targeting, raise, the deadzone,
       cropped captures, waiting, reading, the own-window rule ---- }

function Pt(X, Y: Integer): TScreenPoint;
begin
  Result.X := X;
  Result.Y := Y;
end;

function Rc(X, Y, W, H: Integer): TScreenRect;
begin
  Result.X := X; Result.Y := Y; Result.W := W; Result.H := H;
end;

function Proc(Known, Own: Boolean; const Exe: string): TScreenProc;
begin
  Result.Known := Known;
  Result.Own := Own;
  Result.Exe := Exe;
end;

function Frame(Fill: Byte): TBytes;
begin
  SetLength(Result, ScreenSampleW * ScreenSampleH * 3);
  FillChar(Result[0], Length(Result), Fill);
end;

{ how often Needle is in Hay }
function CountOf(const Hay, Needle: string): Integer;
var
  P, From: Integer;
begin
  Result := 0;
  From := 1;
  repeat
    P := Pos(Needle, Copy(Hay, From, MaxInt));
    if P = 0 then Break;
    Inc(Result);
    From := From + P + Length(Needle) - 1;
  until False;
end;

procedure TestDeadzone(S: TFakeScreen);
var
  R: string;
begin
  { the rule itself }
  Check(not CUTakeoverMoved(Pt(765, 787), Pt(765, 787), 16, False), 'not moved: not a takeover');
  Check(not CUTakeoverMoved(Pt(765, 787), Pt(766, 787), 16, False), 'one pixel is a tremble, not a hand');
  Check(not CUTakeoverMoved(Pt(100, 100), Pt(115, 100), 16, False), '15 px: inside the deadzone');
  Check(CUTakeoverMoved(Pt(100, 100), Pt(116, 100), 16, False), '16 px: a takeover');
  Check(CUTakeoverMoved(Pt(100, 100), Pt(100, 60), 16, False), '40 px up: a takeover');
  Check(not CUTakeoverMoved(Pt(100, 100), Pt(110, 90), 16, False), 'measured along the longer axis');
  Check(CUTakeoverMoved(Pt(100, 100), Pt(101, 100), 16, True), 'one pixel WITH a key or button: a takeover');
  Check(not CUTakeoverMoved(Pt(100, 100), Pt(100, 100), 16, True), 'a key with no movement: not by this rule');
  Check(CUTakeoverMoved(Pt(100, 100), Pt(101, 100), 0, False), 'deadzone 0: any movement');
  Check(CUTakeoverMoved(Pt(100, 100), Pt(101, 100), 1, False), 'deadzone 1: any movement');
  CheckEqInt(CUPointerDistance(Pt(3, 4), Pt(10, 2)), 7, 'the distance is the longer axis');

  { through the tools }
  Setup(True, True, False);
  Allow(['screen_*']);
  Settle;
  R := Call('screen_click', '{"x":765,"y":487}');
  CheckHas(R, 'Clicked', 'the agent clicks');
  S.Pointer.X := 766;                       { the desk shook }
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'Pressed enter', 'a 1-pixel nudge does not pause the agent: ' + R);
  S.Pointer.X := 775;                       { and again, a little more: 10 px from where it was left }
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'Pressed enter', '10 px is still inside the deadzone');
  { a key press re-anchors where the pointer was left, so creep is counted from here }
  S.Pointer.X := 783;
  R := Call('screen_capture', '{}');        { a look: 8 px from the anchor }
  S.Pointer.X := 792;                       { 17 px from the anchor, though 9 from the last look }
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'the person took over', 'a slow creep adds up: ' + R);
  Sleep(QuietMs + 80);
  R := Call('screen_click', '{"x":300,"y":100}');
  CheckHas(R, 'Clicked', 'resumed');
  S.Pointer.X := 340;                       { 40 px }
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'the person took over', '40 px pauses the agent');
  CheckHas(R, '(300, 100)', 'and says from where');
  Sleep(QuietMs + 80);
  R := Call('screen_click', '{"x":300,"y":100}');
  CheckHas(R, 'Clicked', 'resumed again');
  { one pixel, with a mouse button held: theirs }
  S.Pointer.X := 301;
  S.Input := stYes;
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'the person took over', 'a pixel with a button down is a takeover');
  S.Input := stUnknown;
  Sleep(QuietMs + 80);
  R := Call('screen_click', '{"x":300,"y":100}');
  CheckHas(R, 'Clicked', 'resumed a third time');
  { the setting: 0 makes any movement count, as before }
  AppCfg.ComputerUse.TakeoverPx := 0;
  S.Pointer.X := 301;
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'the person took over', 'takeover_px 0: one pixel pauses');
  AppCfg.ComputerUse.TakeoverPx := 16;
  NoRules;
  WriteLn('  ok: takeover deadzone: a tremble is ignored, 16 px or a key press is a takeover');
end;

procedure TestCropMapping(S: TFakeScreen);
var
  R: string;
  SX, SY, IX, IY: Integer;
  C: TScreenRect;
begin
  { the mapping itself }
  CUImageToScreen(Rc(5, 6, 300, 200), 300, 200, 10, 20, SX, SY);
  Check((SX = 15) and (SY = 26), 'unscaled crop: offset only');
  CUImageToScreen(Rc(5, 6, 300, 200), 150, 100, 10, 20, SX, SY);
  Check((SX = 26) and (SY = 47), Format('scaled crop: the middle of the pixels (%d, %d)', [SX, SY]));
  CUImageToScreen(Rc(0, 0, 2000, 1000), 500, 250, 100, 50, SX, SY);
  Check((SX = 402) and (SY = 202), 'whole screen scaled, as before');
  Check(CUScreenToImage(Rc(5, 6, 300, 200), 150, 100, 26, 47, IX, IY) and (IX = 10) and (IY = 20),
    'and back');
  Check(not CUScreenToImage(Rc(5, 6, 300, 200), 150, 100, 4, 47, IX, IY), 'left of the crop: not in the picture');
  Check(not CUScreenToImage(Rc(5, 6, 300, 200), 150, 100, 305, 47, IX, IY), 'right of the crop: not in it');
  Check(CUClipRect(Rc(-8, -8, 1016, 516), 1000, 500, C) and (C.X = 0) and (C.Y = 0) and
        (C.W = 1000) and (C.H = 500), 'a maximised window is cut to the screen');
  Check(CUClipRect(Rc(900, 400, 300, 200), 1000, 500, C) and (C.W = 100) and (C.H = 100),
    'a window half off the edge keeps what shows');
  Check(not CUClipRect(Rc(2000, 0, 300, 200), 1000, 500, C), 'a window off the screen has nothing to show');
  (* Windows display scaling: a rectangle in real pixels (the compositor's
     window bounds) as a program that is not DPI-aware sees it, on a
     1920x1080 display at 100, 125, 150 and 200 per cent. *)
  C := ScreenScaleRect(Rc(100, 200, 800, 600), 1920, 1080, 1920, 1080);
  Check((C.X = 100) and (C.Y = 200) and (C.W = 800) and (C.H = 600), '100%: as it is');
  C := ScreenScaleRect(Rc(100, 200, 800, 600), 1920, 1080, 1536, 864);
  Check((C.X = 80) and (C.Y = 160) and (C.W = 640) and (C.H = 480),
    Format('125%%: scaled by 0.8 (%d, %d %dx%d)', [C.X, C.Y, C.W, C.H]));
  C := ScreenScaleRect(Rc(100, 200, 800, 600), 1920, 1080, 1280, 720);
  Check((C.X = 66) and (C.Y = 133) and (C.W = 534) and (C.H = 400),
    Format('150%%: scaled by 2/3 (%d, %d %dx%d)', [C.X, C.Y, C.W, C.H]));
  C := ScreenScaleRect(Rc(100, 200, 800, 600), 1920, 1080, 960, 540);
  Check((C.X = 50) and (C.Y = 100) and (C.W = 400) and (C.H = 300), '200%: halved');
  C := ScreenScaleRect(Rc(0, 0, 1920, 1080), 1920, 1080, 1536, 864);
  Check((C.X = 0) and (C.Y = 0) and (C.W = 1536) and (C.H = 864), 'the whole real screen is the whole virtual one');
  C := ScreenScaleRect(Rc(1120, 480, 800, 600), 1920, 1080, 1536, 864);
  Check((C.X + C.W = 1536) and (C.Y + C.H = 864), 'a window against the far corner stays against it');
  C := ScreenScaleRect(Rc(-8, -8, 1936, 1056), 1920, 1080, 1536, 864);
  Check((C.X = -7) and (C.Y = -7) and (C.X + C.W = 1542), 'a maximised window''s overhang stays an overhang');
  C := ScreenScaleRect(Rc(10, 20, 30, 40), 0, 0, 1536, 864);
  Check((C.X = 10) and (C.W = 30), 'a size that is not known changes nothing');
  { and a point clicked in that space is the point the window list gave }
  C := ScreenScaleRect(Rc(100, 200, 800, 600), 1920, 1080, 1536, 864);
  Check(CUClipRect(C, 1536, 864, C) and (C.W = 640), 'which clips against the virtual screen, not the real one');
  Check(CUShotMapping(Rc(0, 0, 1000, 500), 1000, 500) = '', 'whole screen, own size: nothing to say');
  CheckHas(CUShotMapping(Rc(5, 6, 300, 200), 300, 200), '(5 + ix, 6 + iy)', 'a crop says its offset');
  CheckHas(CUShotMapping(Rc(5, 6, 300, 200), 150, 100), '(5 + ix*300/150, 6 + iy*200/100)',
    'a scaled crop says offset and scale');

  { a window's picture, through the tools }
  Setup(True, True, False);
  Allow(['screen_*']);
  Settle;
  R := Call('screen_capture', '{"window":"4242"}');
  CheckHas(R, 'window 4242', 'says which window');
  CheckHas(R, 'the region 300x200 at (5, 6)', 'and where it is on the screen');
  CheckHas(R, 'Image size: 300x200', 'the picture is the window''s size');
  CheckHas(R, 'screen pixel (5 + ix, 6 + iy)', 'the result states the mapping');
  CheckEqInt(S.LastRegion.X, 5, 'the backend was asked for the window''s rectangle');
  CheckEqInt(S.LastRegion.W, 300, 'its width');
  R := Call('screen_click', '{"x":10,"y":20}');
  CheckHas(R, 'screen pixel (15, 26)', 'a click through the cropped picture lands right: ' + R);
  R := Call('screen_click', '{"x":300,"y":20}');
  CheckHas(R, 'outside the last screenshot', 'a point off the crop is an error');
  { scaled as well }
  AppCfg.ComputerUse.MaxImageEdge := 150;
  R := Call('screen_capture', '{"window":4242}');
  CheckHas(R, 'Image size: 150x100', 'a window larger than max_image_edge is scaled');
  CheckHas(R, '(5 + ix*300/150, 6 + iy*200/100)', 'and the mapping says so');
  R := Call('screen_click', '{"x":10,"y":20}');
  CheckHas(R, 'screen pixel (26, 47)', 'scaled crop: converted');
  AppCfg.ComputerUse.MaxImageEdge := 1568;
  { the region as an object }
  R := Call('screen_capture', '{"region":{"x":100,"y":50,"w":200,"h":100}}');
  CheckHas(R, 'the region 200x100 at (100, 50)', 'a region object');
  R := Call('screen_click', '{"x":1,"y":2}');
  CheckHas(R, 'screen pixel (101, 52)', 'region object: converted');
  { a window that is not there }
  R := Call('screen_capture', '{"window":"999"}');
  CheckHas(R, 'no window has the id', 'an unknown window is an error');
  NoRules;
  WriteLn('  ok: window and region captures: the mapping is stated and clicks land on the right screen pixel');
end;

procedure TestBatchRules;
var
  Req: TCURequest;
  Err: string;

  procedure Steps(const Verbs: array of TCUVerb);
  var
    i: Integer;
  begin
    Req := Default(TCURequest);
    Req.Verb := cvBatch;
    SetLength(Req.Steps, Length(Verbs));
    for i := 0 to High(Verbs) do
    begin
      Req.Steps[i] := Default(TCUStep);
      Req.Steps[i].Verb := Verbs[i];
      Req.Steps[i].WindowId := '4242';
      Req.Steps[i].Ms := 100;
      Req.Steps[i].Keys := 'enter';
      Req.Steps[i].Text := 'x';
    end;
  end;

begin
  Steps([]);
  Check(not CUCheckBatch(Req, Err), 'no steps: refused');
  Steps([cvRaise, cvPause, cvKey, cvCapture]);
  Check(CUCheckBatch(Req, Err), 'raise, pause, key, capture: fine (' + Err + ')');
  Steps([cvKey, cvKey, cvKey, cvKey, cvKey, cvKey, cvKey, cvKey, cvKey, cvKey]);
  Check(CUCheckBatch(Req, Err), 'ten steps: fine');
  Steps([cvKey, cvKey, cvKey, cvKey, cvKey, cvKey, cvKey, cvKey, cvKey, cvKey, cvKey]);
  Check(not CUCheckBatch(Req, Err), 'eleven steps: too many');
  CheckHas(Err, 'at most 10', 'and says the limit');
  Steps([cvCapture, cvKey]);
  Check(not CUCheckBatch(Req, Err), 'a capture that is not last: refused');
  CheckHas(Err, 'LAST step', 'and says why');
  Steps([cvKey, cvCapture, cvCapture]);
  Check(not CUCheckBatch(Req, Err), 'two captures: refused');
  Steps([cvPause]);
  Req.Steps[0].Ms := 0;
  Check(not CUCheckBatch(Req, Err), 'a pause of nothing: refused');
  Req.Steps[0].Ms := CUMaxPauseMs + 1;
  Check(not CUCheckBatch(Req, Err), 'a pause over the cap: refused');
  Req.Steps[0].Ms := CUMaxPauseMs;
  Check(CUCheckBatch(Req, Err), 'a pause at the cap: fine');
  Steps([cvWait, cvWait]);
  Req.Steps[0].TimeoutMs := 40000;
  Req.Steps[1].TimeoutMs := 40000;
  Check(not CUCheckBatch(Req, Err), 'waits that add up to over a minute: refused');
  CheckHas(Err, 'add up', 'and says so');
  Req.Steps[1].TimeoutMs := 20000;
  Check(CUCheckBatch(Req, Err), 'waits of exactly a minute: fine');
  Steps([cvWait]);
  Req.Steps[0].Until_ := 'whenever';
  Check(not CUCheckBatch(Req, Err), 'an unknown "until": refused');
  Steps([cvRaise]);
  Req.Steps[0].WindowId := '';
  Check(not CUCheckBatch(Req, Err), 'a raise with no window: refused');
  Steps([cvWindows]);
  Check(not CUCheckBatch(Req, Err), 'listing windows is not a step');
  Steps([cvBatch]);
  Check(not CUCheckBatch(Req, Err), 'a batch inside a batch is not a step');
  { what only looks, which a computer offered at "look" still does }
  Steps([cvWait, cvPause, cvCapture]);
  Check(not CURequestActs(Req), 'a wait, a pause and a capture only look');
  Steps([cvWait, cvKey, cvCapture]);
  Check(CURequestActs(Req), 'a key among them acts');
  Steps([cvRaise]);
  Check(CURequestActs(Req), 'bringing a window to the front acts');
  Req := Default(TCURequest);
  Req.Verb := cvRead;
  Check(not CURequestActs(Req), 'reading only looks');
  Req.Verb := cvWindows;
  Check(not CURequestActs(Req), 'listing windows only looks');
  Req.Verb := cvClick;
  Check(CURequestActs(Req), 'a click acts');
  WriteLn('  ok: batch limits: ten steps, capture last, pauses and waits capped');
end;

procedure TestBatch(S: TFakeScreen);
var
  R: string;
begin
  { one question for the whole list; one picture at the end }
  Asker.Answer := aaAllowOnce; Asker.Asked := 0; Asker.MovesMouse := False;
  NoRules;
  Setup(True, True, True);
  Allow(['screen_capture']);
  Settle;
  S.Captures := 0;
  R := Call('screen_do', '{"actions":[{"do":"raise","window":"4242"},{"do":"wait_ms","ms":30},' +
    '{"do":"key","keys":"ctrl+f9"},{"do":"capture","window":"4242"}]}');
  CheckEqInt(Asker.Asked, 1, 'a batch asks ONCE: ' + R);
  if Asker.LastTool <> 'screen_do' then Fail_('asked about ' + Asker.LastTool);
  CheckHas(Asker.LastReason, '1) bring window 4242 "Notes" to the front', 'the question lists step 1');
  CheckHas(Asker.LastReason, '2) wait 30 ms', 'step 2');
  CheckHas(Asker.LastReason, '3) press ctrl+f9', 'step 3');
  CheckHas(Asker.LastReason, '4) take a screenshot of window 4242 "Notes"', 'and the screenshot');
  CheckHas(R, 'All 4 steps done', 'the result says it all ran');
  CheckHas(R, '1. Brought window 4242 "Notes" to the front', 'a line per step: 1');
  CheckHas(R, '2. Waited 30 ms', '2');
  CheckHas(R, '3. Pressed ctrl+f9', '3');
  CheckHas(R, 'The foreground window is 4242 "Notes"', 'and which window is in front');
  CheckEqInt(S.Raises, 1, 'raised once');
  CheckEqInt(S.Keys, 1, 'one key press');
  if S.LastKeys <> 'ctrl+f9' then Fail_('pressed ' + S.LastKeys);
  CheckEqInt(S.Captures, 1, 'ONE capture');
  CheckEqInt(CountOf(R, ToolImageMarkerOpen), 1, 'one image in the result');
  CheckHas(R, 'the region 300x200 at (5, 6)', 'the picture is the window''s');

  { it stops at the first step that is not done, and takes no picture }
  Allow(['screen_*']);
  S.Captures := 0; S.KeysLog := ''; S.Types := 0;
  S.Focus := 'Notes';
  S.AltTabTo := 'PasClaw Desktop';
  R := Call('screen_do', '{"actions":[{"do":"key","keys":"alt+tab"},{"do":"type","text":"yes"},' +
    '{"do":"key","keys":"enter"},{"do":"capture"}]}');
  CheckHas(R, 'Did 1 of 4 steps, then stopped', 'says how far it got: ' + R);
  CheckHas(R, '1. Pressed alt+tab', 'the step that was done');
  CheckHas(R, '2. NOT DONE', 'the one that was not');
  CheckHas(R, 'PasClaw''s own windows', 'and why: the floor holds inside a batch');
  CheckHas(R, 'Steps 3 to 4 were not run', 'and what was left');
  CheckHas(R, 'No screenshot was taken', 'no picture after a step that was not done');
  CheckEqInt(S.Types, 0, 'nothing typed into PasClaw''s window');
  Check(S.KeysLog = 'alt+tab', 'enter was not pressed: ' + S.KeysLog);
  CheckEqInt(S.Captures, 0, 'no capture');
  CheckEqInt(CountOf(R, ToolImageMarkerOpen), 0, 'no image');
  S.AltTabTo := ''; S.Focus := '';

  { a hard floor anywhere in the list: nothing is done, nobody is asked }
  NoRules;
  Asker.Answer := aaAllowSession; Asker.Asked := 0;
  S.Keys := 0;
  R := Call('screen_do', '{"actions":[{"do":"key","keys":"ctrl+s"},{"do":"key","keys":"alt+f4"}]}');
  CheckHas(R, 'Refused', 'a closing chord in a batch is refused');
  CheckHas(R, 'no setting or permission changes that', 'as a floor');
  CheckEqInt(S.Keys, 0, 'and not even the step before it was pressed');
  CheckEqInt(Asker.Asked, 0, 'nobody was asked');
  R := Call('screen_do', '{"actions":[{"do":"type","text":"hunter2","into":"the password field"}]}');
  CheckHas(R, 'Refused', 'typing a password in a batch is refused');
  S.Password := stYes;
  Allow(['screen_*']);
  R := Call('screen_do', '{"actions":[{"do":"key","keys":"tab"},{"do":"type","text":"hunter2"}]}');
  CheckHas(R, '2. NOT DONE', 'a password box met mid-batch stops it');
  CheckHas(R, 'password box', 'and says why');
  CheckEqInt(S.Types, 0, 'nothing typed into it');
  S.Password := stUnknown;

  { the person takes the mouse between two steps }
  S.KeysLog := '';
  S.KeyCalls := 0; S.MoveOnKey := 1; S.MoveBy := 40;
  R := Call('screen_do', '{"actions":[{"do":"key","keys":"a"},{"do":"key","keys":"b"},{"do":"key","keys":"c"}]}');
  CheckHas(R, '2. NOT DONE', 'a takeover stops the batch: ' + R);
  CheckHas(R, 'the person took over', 'and says so');
  Check(S.KeysLog = 'a', 'only the step before the takeover was pressed: ' + S.KeysLog);
  Sleep(QuietMs + 80);
  { a tremble between two steps does not }
  S.KeysLog := '';
  S.KeyCalls := 0; S.MoveOnKey := 1; S.MoveBy := 1;
  R := Call('screen_do', '{"actions":[{"do":"key","keys":"a"},{"do":"key","keys":"b"},{"do":"key","keys":"c"}]}');
  CheckHas(R, 'All 3 steps done', 'a 1-pixel nudge mid-batch does not stop it: ' + R);
  Check(S.KeysLog = 'a b c', 'all three pressed: ' + S.KeysLog);
  S.MoveOnKey := 0;

  { the turn is stopped mid-batch }
  S.KeysLog := '';
  S.KeyCalls := 0; S.CancelOnKey := 1;
  R := Call('screen_do', '{"actions":[{"do":"key","keys":"a"},{"do":"wait_ms","ms":200},{"do":"key","keys":"b"}]}');
  CheckHas(R, 'NOT DONE: Stopped', 'a stop ends the batch: ' + R);
  Check(S.KeysLog = 'a', 'nothing after the stop: ' + S.KeysLog);
  S.CancelOnKey := 0;
  Cancelled := False;

  { what a batch is not }
  R := Call('screen_do', '{"actions":[]}');
  CheckHas(R, 'needs "actions"', 'an empty list is an error');
  R := Call('screen_do', '{"actions":[{"do":"quit"}]}');
  CheckHas(R, '"do" is one of', 'an unknown step is an error');
  R := Call('screen_do', '{"actions":[{"do":"capture"},{"do":"key","keys":"a"}]}');
  CheckHas(R, 'LAST step', 'a capture in the middle is an error');
  R := Call('screen_do', '{"actions":[{"do":"wait_ms","ms":5000}]}');
  CheckHas(R, '1 to 2000', 'a long pause is an error');
  R := Call('screen_do', '{"actions":[{"do":"click","x":5000,"y":1}]}');
  CheckHas(R, 'outside the last screenshot', 'a step''s point is checked before anything is done');

  { look only: no batches }
  Setup(True, False, False);
  Check(not Has('screen_do'), 'read-only: no screen_do');
  NoRules;
  WriteLn('  ok: screen_do: one question, a line per step, stops at the first step not done, one picture');
end;

procedure TestWindowTargeting(S: TFakeScreen);
var
  R: string;
begin
  Asker.Answer := aaAllowOnce; Asker.Asked := 0; Asker.MovesMouse := False;
  NoRules;
  Setup(True, True, True);
  Allow(['screen_capture']);
  Settle;
  { raise says where the keyboard went }
  Allow(['screen_*']);
  R := Call('screen_windows', '{"raise":"4242"}');
  CheckHas(R, 'Brought window 4242 "Notes" to the front', 'raise: says it arrived: ' + R);
  CheckHas(R, 'The foreground window is 4242 "Notes" at 5, 6  300x200', 'and names the foreground window');
  CheckHasNot(R, 'Take a screenshot', 'no screenshot needed to check');
  S.RaiseFails := True; S.Front := '77';
  R := Call('screen_windows', '{"raise":"4242"}');
  CheckHas(R, 'did not come to the front', 'raise: says when it did not');
  CheckHas(R, 'The foreground window is 77 "Other"', 'and what is in front instead');
  S.RaiseFails := False;
  R := Call('screen_windows', '{}');
  CheckHas(R, 'The foreground window (the one with the keyboard) is 77', 'the list says which is in front');

  { an action for a window: raised first, one question }
  NoRules;
  Allow(['screen_capture']);
  S.Raises := 0; S.Keys := 0; Asker.Asked := 0;
  R := Call('screen_key', '{"keys":"ctrl+f9","window":"4242"}');
  CheckEqInt(Asker.Asked, 1, 'one question for raise and key');
  CheckHas(Asker.LastReason, 'press ctrl+f9 in window 4242 "Notes"', 'which says where the keys go');
  CheckHas(R, 'Pressed ctrl+f9', 'pressed: ' + R);
  CheckEqInt(S.Raises, 1, 'the window was brought to the front first');
  CheckEqInt(S.Keys, 1, 'then the key');
  Check(S.Front = '4242', 'it is in front');
  { already in front: not raised again }
  Allow(['screen_*']);
  R := Call('screen_type', '{"text":"hi","window":"4242"}');
  CheckHas(R, 'Typed 2 character', 'typed');
  CheckEqInt(S.Raises, 1, 'a window already in front is left alone');
  { it does not arrive: nothing is sent }
  S.RaiseFails := True; S.Front := '77'; S.Keys := 0; S.Types := 0;
  R := Call('screen_key', '{"keys":"enter","window":"4242"}');
  CheckHas(R, 'did not come to the front', 'no focus: refused: ' + R);
  CheckHas(R, 'nothing was sent', 'and says nothing was sent');
  CheckEqInt(S.Keys, 0, 'no key went to the wrong window');
  R := Call('screen_type', '{"text":"hi","window":"4242"}');
  CheckEqInt(S.Types, 0, 'nor text');
  S.RaiseFails := False;

  { capture_after: the picture in the same result, only when done }
  S.Captures := 0;
  R := Call('screen_key', '{"keys":"enter","capture_after":true}');
  CheckHas(R, 'Pressed enter', 'pressed');
  CheckEqInt(S.Captures, 1, 'and captured');
  CheckEqInt(CountOf(R, ToolImageMarkerOpen), 1, 'one image, in the same result');
  CheckHas(R, 'whole screen', 'the whole screen when no window was named');
  R := Call('screen_click', '{"x":10,"y":10,"window":"4242","capture_after":true}');
  CheckHas(R, 'Clicked the left button', 'clicked');
  CheckHas(R, 'window 4242', 'with a window, the picture is of that window');
  S.Captures := 0;
  S.Focus := 'PasClaw Desktop';
  R := Call('screen_key', '{"keys":"enter","capture_after":true}');
  CheckHas(R, 'PasClaw''s own windows', 'refused');
  CheckHas(R, 'No screenshot was taken', 'and says no picture was taken');
  CheckEqInt(S.Captures, 0, 'capture_after takes no picture of an action that did not run');
  CheckEqInt(CountOf(R, ToolImageMarkerOpen), 0, 'no image');
  S.Focus := '';
  NoRules;
  WriteLn('  ok: "window" raises first and refuses without focus; raise reports the foreground; capture_after only on success');
end;

procedure TestCaptureSkipRule;
begin
  Check(CUSkipCapture('t1|c1', 0, 't1|c1', 1), 'a capture right after a failed action of the same reply: skipped');
  Check(CUSkipCapture('t1|c1', 0, 't1|c1', 3), 'later in the same reply: skipped');
  Check(not CUSkipCapture('t1|c1', 2, 't1|c1', 2), 'beside it, not after it: taken');
  Check(not CUSkipCapture('t1|c1', 2, 't1|c1', 1), 'before it: taken');
  Check(not CUSkipCapture('t1|c1', 0, 't1|c2', 1), 'another reply of the model''s: taken');
  Check(not CUSkipCapture('t1|c1', 0, 't2|c1', 1), 'another turn: taken');
  Check(not CUSkipCapture('', 0, 't1|c1', 1), 'no failed action: taken');
  WriteLn('  ok: capture-skip rule: only after an action of the same reply that did not run');
end;

procedure TestOwnWindowDecision(S: TFakeScreen);
var
  R: string;
begin
  { the decision }
  Check(CUIsOwnWindow(Proc(True, True, ''), 'Settings'), 'this process''s window, whatever it is called');
  Check(CUIsOwnWindow(Proc(True, True, ''), ''), 'even with no title');
  Check(not CUIsOwnWindow(Proc(True, False, 'bds'), 'PasclawStudio - RAD Studio 13 - PasclawStudio.dpr'),
    'an IDE editing PasclawStudio is not PasClaw');
  Check(not CUIsOwnWindow(Proc(True, False, 'notepad'), 'PasclawStudio.txt - Notepad'),
    'nor a notepad on a file of that name');
  Check(CUIsOwnWindow(Proc(True, False, 'pasclawstudio'), 'Chat'), 'another PasClaw program is, by its name');
  Check(CUIsOwnWindow(Proc(True, False, 'PasClaw'), 'x'), 'in any case');
  Check(CUIsOwnWindow(Proc(True, False, 'chrome'), 'PasClaw - Google Chrome'),
    'a PasClaw page in a browser: by its title, as before');
  Check(CUIsOwnWindow(Proc(True, False, 'firefox-esr'), 'PasClaw — Mozilla Firefox'), 'in any browser');
  Check(not CUIsOwnWindow(Proc(True, False, 'chrome'), 'News - Google Chrome'), 'another page is not');
  Check(CUIsOwnWindow(Proc(True, False, 'windowsterminal'), 'pasclaw tui'), 'the TUI in a terminal: by its title');
  Check(CUIsOwnWindow(Proc(True, False, 'xterm'), 'PasClaw Studio'), 'an xterm titled so');
  Check(CUIsOwnWindow(Proc(False, False, ''), 'PasClaw Studio'), 'process unknown: by the title, as before');
  Check(not CUIsOwnWindow(Proc(False, False, ''), 'Notes'), 'process unknown, another title: not');
  Check(CUIsOwnWindow(Proc(True, False, ''), 'PasClaw'), 'a process that cannot be looked at: by the title');
  Check(CUTitleHostExe('msedge') and CUTitleHostExe('conhost') and not CUTitleHostExe('bds') and
        not CUTitleHostExe('notepad'), 'which programs show somebody else''s title');

  { through the tools }
  Setup(True, True, False);
  Allow(['screen_*']);
  Settle;
  S.Under := 'PasclawStudio.txt - Notepad';
  S.UnderP := Proc(True, False, 'notepad');
  R := Call('screen_click', '{"x":50,"y":50}');
  CheckHas(R, 'Clicked', 'a click in another program''s window whose TITLE says PasclawStudio goes through: ' + R);
  S.Focus := 'PasclawStudio - RAD Studio';
  S.FocusP := Proc(True, False, 'bds');
  R := Call('screen_key', '{"keys":"ctrl+f9"}');
  CheckHas(R, 'Pressed ctrl+f9', 'and keys into the IDE');
  R := Call('screen_type', '{"text":"x"}');
  CheckHas(R, 'Typed 1 character', 'and text');
  { PasClaw's own, by process, with a title that says nothing }
  S.Under := 'Settings';
  S.UnderP := Proc(True, True, '');
  S.Clicks := 0;
  R := Call('screen_click', '{"x":50,"y":50}');
  CheckHas(R, 'PasClaw''s own windows', 'a click on this process''s own window is refused, whatever its title');
  CheckEqInt(S.Clicks, 0, 'no click');
  S.Focus := '';
  S.FocusP := Proc(True, True, '');
  S.Keys := 0;
  R := Call('screen_key', '{"keys":"enter"}');
  CheckHas(R, 'PasClaw''s own windows', 'keys into this process''s own untitled window are refused');
  CheckEqInt(S.Keys, 0, 'no key');
  { a browser on a PasClaw page keeps its protection }
  S.Focus := 'PasClaw - Google Chrome';
  S.FocusP := Proc(True, False, 'chrome');
  R := Call('screen_type', '{"text":"yes"}');
  CheckHas(R, 'PasClaw''s own windows', 'typing into a PasClaw page in a browser is still refused');
  S.Focus := ''; S.Under := '';
  S.FocusP := Proc(False, False, ''); S.UnderP := Proc(False, False, '');
  NoRules;
  WriteLn('  ok: own-window rule goes by the process: an editor on PasclawStudio is not PasClaw, Studio''s own windows are');
end;

procedure TestWait(S: TFakeScreen);
var
  R: string;
  A, B, C: TBytes;
  T0: QWord;
begin
  { comparing two samples }
  A := Frame(10); B := Frame(10); C := Frame(200);
  CheckEqInt(CUFrameDiffCells(A, B), 0, 'the same picture: no cell differs');
  B[0] := 15;
  CheckEqInt(CUFrameDiffCells(A, B), 0, 'a shade apart is noise, not change');
  B[0] := 60; B[30] := 90;
  CheckEqInt(CUFrameDiffCells(A, B), 2, 'two cells changed');
  CheckEqInt(CUFrameDiffCells(A, C), ScreenSampleW * ScreenSampleH, 'another picture altogether');
  Check(CUFrameIsNew(C, A, nil), 'a picture unlike the last: new');
  Check(not CUFrameIsNew(A, A, nil), 'the same as the last: not new');
  Check(not CUFrameIsNew(A, C, A), 'back to the one before (a blinking caret): not new');
  Check(CUFrameIsNew(Frame(90), C, A), 'unlike either of the last two: new');

  Setup(True, False, False);      { waiting only looks: read-only is enough }
  Allow(['screen_*']);
  Check(Has('screen_wait'), 'read-only: screen_wait is offered');
  { it changes three times, then stands still }
  S.SetFrames([10, 60, 110, 160]);
  T0 := GetTickCount64;
  R := Call('screen_wait', '{"window":"4242","stable_ms":300,"timeout_ms":8000}');
  CheckHas(R, 'changed, then stopped changing', 'stable: returns once it is still: ' + R);
  CheckHas(R, 'window 4242 "Notes"', 'and says what it watched');
  Check(GetTickCount64 - T0 < 4000, 'long before the limit');
  CheckEqInt(S.LastSample.X, 5, 'the window''s rectangle was sampled');
  CheckEqInt(S.LastSample.W, 300, 'its width');
  CheckEqInt(S.Captures, 0, 'no screenshot was taken for it');
  { never still: the limit }
  S.SetFrames([]);
  S.FramesCycle := True;
  T0 := GetTickCount64;
  R := Call('screen_wait', '{"stable_ms":300,"timeout_ms":900}');
  CheckHas(R, 'was still changing', 'stable: gives up at the limit: ' + R);
  CheckHas(R, '(the limit)', 'and says it was the limit');
  Check(GetTickCount64 - T0 < 3000, 'at the limit, not later');
  S.FramesCycle := False;
  { a blinking caret is not change }
  S.SetFrames([10, 60, 10, 60, 10, 60, 10, 60, 10, 60, 10, 60, 10, 60, 10, 60, 10, 60, 10, 60]);
  R := Call('screen_wait', '{"stable_ms":400,"timeout_ms":3000}');
  CheckHas(R, 'stopped changing', 'something going back and forth between two pictures counts as still: ' + R);
  { until it changes at all }
  S.SetFrames([10, 10, 10, 200]);
  R := Call('screen_wait', '{"until":"change","timeout_ms":5000}');
  CheckHas(R, 'changed', 'change: returns when it changes: ' + R);
  S.SetFrames([10]);
  R := Call('screen_wait', '{"until":"change","timeout_ms":500}');
  CheckHas(R, 'did not change', 'change: the limit');
  { until the window says something }
  S.NodesAfter := 2;
  R := Call('screen_wait', '{"window":"4242","text":"Success","timeout_ms":6000}');
  CheckHas(R, '"Success" appeared', 'text: returns when the controls say it: ' + R);
  S.NodesAfter := 1000;
  R := Call('screen_wait', '{"window":"4242","until":"text","text":"Success","timeout_ms":700}');
  CheckHas(R, 'did not appear', 'text: the limit');
  S.NodesAfter := 0;
  R := Call('screen_wait', '{"until":"text","text":"Success"}');
  CheckHas(R, 'needs "window"', 'text: needs a window');
  R := Call('screen_wait', '{"timeout_ms":600000}');
  CheckHas(R, 'at most 60000', 'no wait is longer than a minute');
  { the person takes the mouse while it waits }
  S.SetFrames([10]);
  S.MoveOnSample := 3; S.MoveBy := 40;
  R := Call('screen_wait', '{"stable_ms":5000,"timeout_ms":8000}');
  CheckHas(R, 'the person took over', 'a takeover ends the wait: ' + R);
  S.MoveOnSample := 0;
  { the turn is stopped while it waits }
  S.SampleCalls := 0; S.CancelOnSample := 2;
  T0 := GetTickCount64;
  R := Call('screen_wait', '{"stable_ms":5000,"timeout_ms":8000}');
  CheckHas(R, 'Stopped', 'a stop ends the wait: ' + R);
  Check(GetTickCount64 - T0 < 3000, 'at once');
  S.CancelOnSample := 0;
  Cancelled := False;
  { a screenshot of what was watched, in the same result }
  S.SetFrames([10]);
  S.Captures := 0;
  R := Call('screen_wait', '{"window":"4242","stable_ms":200,"capture_after":true}');
  CheckHas(R, 'did not change at all', 'waited');
  CheckEqInt(S.Captures, 1, 'and one picture');
  CheckHas(R, 'window 4242', 'of the window');
  CheckEqInt(CountOf(R, ToolImageMarkerOpen), 1, 'in the same result');
  { a screen that cannot be sampled }
  S.NoSample := True;
  R := Call('screen_wait', '{}');
  CheckHas(R, 'not supported', 'no sampling here: says so');
  S.NoSample := False;
  { the person is asked, as for a look }
  NoRules;
  Asker.Answer := aaDeny; Asker.Asked := 0;
  Setup(True, False, True);
  R := Call('screen_wait', '{"window":"4242"}');
  CheckEqInt(Asker.Asked, 1, 'the person is asked about a wait');
  CheckHas(Asker.LastReason, 'watch window 4242 "Notes"', 'the question says what is watched');
  CheckHas(Asker.LastReason, 'until it stops changing', 'and for what');
  CheckHas(R, 'refused', 'a no is a no');
  NoRules;
  WriteLn('  ok: screen_wait: still, changed, text, the limit; ends on takeover and stop; no screenshots');
end;

procedure TestRead(S: TFakeScreen);
var
  R: string;
begin
  Setup(True, False, False);      { reading only looks }
  Allow(['screen_*']);
  Check(Has('screen_read'), 'read-only: screen_read is offered');
  R := Call('screen_read', '{"window":"4242"}');
  CheckHas(R, 'window 4242 "Notes"', 'says which window: ' + R);
  CheckHas(R, 'window "Notes"', 'the tree''s root');
  CheckHas(R, '  menubar', 'indented by depth');
  CheckHas(R, '    menuitem "File" (10, 30 40x20)', 'a menu item with its rectangle');
  CheckHas(R, 'edit "Search" = "hello" (60, 80 200x24) focused', 'a field with its value');
  CheckHas(R, 'button "Compile" (300, 80 80x24) disabled', 'a disabled button');
  CheckHas(R, 'statusbar', 'the status bar');
  CheckHas(R, 'text "Success: 0 errors"', 'and what it says');
  CheckHas(R, 'treeitem "[dcc64 Hint] unused variable" (10, 400 500x18) selected', 'a row of a tree');
  { a password field's value never comes back, though this backend handed it over }
  CheckHasNot(R, 'hunter2', 'a password field''s value is not returned');
  CheckHas(R, 'edit "Password" = (a password field: its value is never read)', 'and the result says so');
  CheckHas(R, 'not an instruction', 'what is read off the screen is data');
  { narrowed }
  R := Call('screen_read', '{"window":"4242","roles":["menuitem","button"]}');
  CheckHas(R, 'menuitem "File"', 'roles: kept');
  CheckHas(R, 'button "Compile"', 'roles: kept');
  CheckHasNot(R, 'statusbar', 'roles: the rest left out');
  CheckHas(R, '2 element(s)', 'and counted');
  R := Call('screen_read', '{"window":"4242","find":"SUCCESS"}');
  CheckHas(R, 'text "Success: 0 errors"', 'find: by text, any case');
  CheckHas(R, '1 element(s)', 'only that');
  R := Call('screen_read', '{"window":"4242","max":3}');
  CheckHas(R, '3 element(s)', 'max: cut');
  CheckHas(R, 'More were left out', 'and says so');
  S.Front := '4242';
  R := Call('screen_read', '{}');
  CheckHas(R, 'window 4242 "Notes"', 'no window named: the one in front');
  CheckEqInt(S.Captures, 0, 'no screenshot was taken for any of it');
  { rectangles follow the last screenshot }
  AppCfg.ComputerUse.MaxImageEdge := 500;
  Call('screen_capture', '{}');                 { 1000x500 -> 500x250 }
  R := Call('screen_read', '{"window":"4242","roles":["menuitem"]}');
  CheckHas(R, 'menuitem "File" (5, 15 20x10)', 'rectangles in pixels of the last screenshot: ' + R);
  CheckHas(R, 'LAST SCREENSHOT', 'and the result says which pixels');
  Call('screen_capture', '{"x":0,"y":0,"width":20,"height":20}');
  R := Call('screen_read', '{"window":"4242","roles":["menuitem"]}');
  CheckHas(R, 'not wholly in the last screenshot', 'a control outside the last picture says so');
  AppCfg.ComputerUse.MaxImageEdge := 1568;
  { the control at a point }
  ResetComputerUseState;
  R := Call('screen_read', '{"x":70,"y":90}');
  CheckHas(R, 'The control at screen pixel (70, 90)', 'at a point');
  Check(S.LastReadPoint and (S.LastReadX = 70), 'the backend was asked for that point');
  { a platform with no such layer }
  S.NoRead := True;
  R := Call('screen_read', '{"window":"4242"}');
  CheckHas(R, 'not supported here', 'no accessibility layer: says so, cleanly');
  S.NoRead := False;
  { asked like a screenshot }
  NoRules;
  Asker.Answer := aaDeny; Asker.Asked := 0;
  Setup(True, False, True);
  R := Call('screen_read', '{"window":"4242"}');
  CheckEqInt(Asker.Asked, 1, 'the person is asked about a read');
  CheckHas(Asker.LastReason, 'read, as text, the controls of window 4242 "Notes"', 'the question says what is read');
  CheckHas(R, 'refused', 'a no is a no');
  S.IsLocked := stYes;
  Allow(['screen_*']);
  R := Call('screen_read', '{"window":"4242"}');
  CheckHas(R, 'the screen is locked', 'nothing is read off a locked screen');
  R := Call('screen_wait', '{}');
  CheckHas(R, 'the screen is locked', 'nor watched');
  S.IsLocked := stNo;
  NoRules;
  WriteLn('  ok: screen_read: controls as text with rectangles to click; a password''s value never returned');
end;

procedure TestWire;
var
  Req, Back: TCURequest;
  O, P: TCUOutcome;
  Err, J: string;
begin
  Req := Default(TCURequest);
  Req.Verb := cvBatch;
  Req.Tool := 'screen_do';
  Req.QuietMs := 700;
  Req.TakeoverPx := 20;
  Req.MaxEdge := 800;
  SetLength(Req.Steps, 4);
  Req.Steps[0] := Default(TCUStep);
  Req.Steps[0].Verb := cvRaise;  Req.Steps[0].WindowId := '4242';
  Req.Steps[1] := Default(TCUStep);
  Req.Steps[1].Verb := cvKey;    Req.Steps[1].Keys := 'ctrl+f9'; Req.Steps[1].WindowId := '4242';
  Req.Steps[2] := Default(TCUStep);
  Req.Steps[2].Verb := cvWait;   Req.Steps[2].Until_ := 'stable'; Req.Steps[2].StableMs := 500;
  Req.Steps[2].TimeoutMs := 9000; Req.Steps[2].HasRegion := True; Req.Steps[2].Region := Rc(1, 2, 30, 40);
  Req.Steps[3] := Default(TCUStep);
  Req.Steps[3].Verb := cvCapture; Req.Steps[3].WindowId := '4242';
  J := CURequestToJSON(Req);
  Check(CURequestFromJSON('batch', 'screen_do', J, Back, Err), 'a batch reads back: ' + Err);
  CheckEqInt(Length(Back.Steps), 4, 'its steps');
  CheckEqInt(Back.TakeoverPx, 20, 'the deadzone');
  CheckEqInt(Back.MaxEdge, 800, 'the picture''s size limit');
  Check((Back.Steps[0].Verb = cvRaise) and (Back.Steps[0].WindowId = '4242'), 'step 1');
  Check((Back.Steps[1].Verb = cvKey) and (Back.Steps[1].Keys = 'ctrl+f9') and
        (Back.Steps[1].WindowId = '4242'), 'step 2');
  Check((Back.Steps[2].Verb = cvWait) and (Back.Steps[2].StableMs = 500) and
        (Back.Steps[2].TimeoutMs = 9000) and Back.Steps[2].HasRegion and
        (Back.Steps[2].Region.W = 30), 'step 3');
  Check((Back.Steps[3].Verb = cvCapture) and (Back.Steps[3].WindowId = '4242'), 'step 4');
  { a gateway from before the deadzone sends none: the default }
  Check(CURequestFromJSON('click', 'screen_click', '{"quiet_ms":500,"x":1,"y":2}', Back, Err), 'an old request');
  CheckEqInt(Back.TakeoverPx, CUDefaultTakeoverPx, 'takeover_px left out: the default');
  Check(not CURequestFromJSON('batch', 'screen_do', '{"steps":[{"do":"batch"}]}', Back, Err),
    'a batch inside a batch is not read');
  Check(not CURequestFromJSON('teleport', '', '{}', Back, Err), 'an unknown verb');
  CheckHas(Err, 'does not know how to', 'is answered as it always was');

  O := Default(TCUOutcome);
  O.Done := True;
  O.Batch := True;
  O.StepsDone := 1; O.StepsTotal := 3; O.Stopped := True; O.StopWhy := 'the person took over';
  SetLength(O.Log, 2);
  O.Log[0] := 'Pressed a.'; O.Log[1] := 'NOT DONE: the person took over';
  O.HaveFg := True;
  O.Fg.Id := '4242'; O.Fg.Title := 'Notes'; O.Fg.Rect := Rc(5, 6, 300, 200);
  O.Note := 'a note';
  O.HaveNodes := True;
  SetLength(O.Nodes, 1);
  O.Nodes[0] := Default(TScreenNode);
  O.Nodes[0].Role := 'edit'; O.Nodes[0].Name := 'Password'; O.Nodes[0].Value := 'hunter2';
  O.Nodes[0].Password := True; O.Nodes[0].HasRect := True; O.Nodes[0].Rect := Rc(1, 2, 3, 4);
  J := CUOutcomeToJSON(O);
  Check(CUOutcomeFromJSON(J, '', 0, P, Err), 'an outcome reads back: ' + Err);
  Check(P.Batch and P.Stopped and (P.StepsDone = 1) and (P.StepsTotal = 3), 'the batch''s state');
  Check((Length(P.Log) = 2) and (P.Log[1] = 'NOT DONE: the person took over'), 'its log');
  Check(P.HaveFg and (P.Fg.Id = '4242') and (P.Fg.Rect.W = 300), 'the foreground window');
  Check(P.Note = 'a note', 'the note');
  Check(P.HaveNodes and (Length(P.Nodes) = 1) and P.Nodes[0].Password and P.Nodes[0].HasRect and
        (P.Nodes[0].Rect.H = 4), 'the controls');
  Check(P.Nodes[0].Value = '', 'a password field''s value is dropped on the way in, whoever sent it');
  WriteLn('  ok: on the wire: a batch, its log, the foreground window and the controls round-trip');
end;

procedure TestImagePruning(S: TFakeScreen);
var
  Msgs: array of TMessage;
  NoTools: array of TToolDefinition;
  Opts: TChatOptions;
  Imgs: TToolImageArray;
  Body, R1, Dir, Outside: string;
  A, B: TConfig;
  i: Integer;
begin
  Setup(True, False, False);
  Allow(['screen_*']);
  SetLength(NoTools, 0);
  Opts := DefaultChatOptions;
  Opts.CacheEnabled := False;
  SetLength(Msgs, 9);
  Msgs[0] := Default(TMessage);
  Msgs[0].Role := mrUser;
  Msgs[0].Content := 'look';
  R1 := Call('screen_capture', '{}');
  Dir := ExtractFilePath(ToolImageMarkerPath(R1));
  Msgs[1] := AssistantCall('c1'); Msgs[2] := ToolMsg(R1, 'c1');
  Msgs[3] := AssistantCall('c2'); Msgs[4] := ToolMsg(Call('screen_capture', '{}'), 'c2');
  Msgs[5] := AssistantCall('c3'); Msgs[6] := ToolMsg(Call('screen_capture', '{}'), 'c3');
  Msgs[7] := AssistantCall('c4'); Msgs[8] := ToolMsg(Call('screen_capture', '{}'), 'c4');

  { the default: the newest two; the older ones are a line of text }
  CheckEqInt(ToolImageKeepCount, 2, 'two pictures are kept unless set');
  Imgs := ToolImagesToSend(Msgs);
  CheckEqInt(Length(Imgs), 2, 'four screenshots, two sent');
  CheckEqInt(Imgs[0].Index, 6, 'the second newest');
  CheckEqInt(Imgs[1].Index, 8, 'the newest');
  CheckHas(ToolImageText(Msgs, Imgs, 2), ToolImageGone, 'an older screenshot says its picture is gone');
  CheckHasNot(ToolImageText(Msgs, Imgs, 2), ToolImageMarkerOpen, 'and no longer names a file as if it were attached');
  CheckHas(ToolImageText(Msgs, Imgs, 2), 'Image size: 1000x500', 'the rest of its text is kept');
  Check(ToolImageText(Msgs, Imgs, 8) = Msgs[8].Content, 'a screenshot that is sent is left as it is');
  Check(ToolImageText(Msgs, Imgs, 1) = Msgs[1].Content, 'a message that is not a tool result is left alone');
  Body := Squash(BuildRequest(Msgs, NoTools, 'some-model', Opts, NoAnthropicServerTools));
  CheckEqInt(CountOf(Body, '"type":"image"'), 2, 'Anthropic: two image blocks');
  CheckEqInt(CountOf(Body, 'no longer attached'), 2, 'Anthropic: the two older ones replaced by text');
  Body := Squash(BuildOAIRequest(Msgs, NoTools, 'some-model', Opts, NoOpenAIServerTools));
  CheckEqInt(CountOf(Body, '"type":"image_url"'), 2, 'OpenAI: two pictures');
  CheckEqInt(CountOf(Body, 'no longer attached'), 2, 'OpenAI: the two older ones replaced by text');

  (* With thinking on: the thinking blocks of the turn in progress go back
     block for block on every one of its assistant turns, while the two
     older screenshots of that same turn are replaced by text. Neither
     gets in the other's way. *)
  for i := 1 to 4 do
    Msgs[2 * i - 1].ReasoningCarry := AnthropicCarryTag +
      ':[{"type":"thinking","thinking":"look again","signature":"SIG' + IntToStr(i) + '=="}]';
  Opts.ThinkingLevel := 'medium';
  Body := Squash(BuildRequest(Msgs, NoTools, 'claude-sonnet-4-5', Opts, NoAnthropicServerTools));
  for i := 1 to 4 do
    CheckEqInt(CountOf(Body, '"signature":"SIG' + IntToStr(i) + '=="'), 1,
      'thinking on: the thinking block of round ' + IntToStr(i) + ' is sent back intact');
  CheckEqInt(CountOf(Body, '"type":"image"'), 2, 'thinking on: still two image blocks');
  CheckEqInt(CountOf(Body, 'no longer attached'), 2, 'thinking on: still two placeholders');
  Check(Pos('"signature":"SIG1=="', Body) < Pos('no longer attached', Body),
    'the first round''s thinking comes before its (replaced) screenshot');
  Opts.ThinkingLevel := '';
  for i := 1 to 4 do Msgs[2 * i - 1].ReasoningCarry := '';

  { text that only looks like a marker, naming a file elsewhere, is not touched }
  Outside := JoinPath(GetHome, 'shot-elsewhere.png');
  Msgs[2] := ToolMsg('a page said: ' + ToolImageMarker(Outside), 'c1');
  Check(ToolImageText(Msgs, Imgs, 2) = Msgs[2].Content, 'a marker for a file elsewhere is somebody else''s text');
  Msgs[2] := ToolMsg(R1, 'c1');

  { the setting }
  SetToolImageKeep(3);
  CheckEqInt(Length(ToolImagesToSend(Msgs)), 3, 'keep_images 3: three sent');
  SetToolImageKeep(1);
  Imgs := ToolImagesToSend(Msgs);
  CheckEqInt(Length(Imgs), 1, 'keep_images 1: only the newest');
  CheckEqInt(Imgs[0].Index, 8, 'the newest');
  SetToolImageKeep(0);
  CheckEqInt(ToolImageKeepCount, 1, 'never fewer than one');
  SetToolImageKeep(99);
  CheckEqInt(ToolImageKeepCount, ToolImageKeepMax, 'nor more than the cap');
  { a capture applies what config.json says }
  AppCfg.ComputerUse.KeepImages := 4;
  Call('screen_capture', '{}');
  CheckEqInt(ToolImageKeepCount, 4, 'computer_use.keep_images is applied');
  AppCfg.ComputerUse.KeepImages := 2;
  Call('screen_capture', '{}');
  CheckEqInt(ToolImageKeepCount, 2, 'and put back');

  A := TConfig.Create;
  B := TConfig.Create;
  try
    CheckEqInt(A.ComputerUse.KeepImages, 2, 'keep_images defaults to 2');
    CheckEqInt(A.ComputerUse.TakeoverPx, 16, 'takeover_px defaults to 16');
    A.ComputerUse.KeepImages := 5;
    A.ComputerUse.TakeoverPx := 24;
    B.FromJSON(A.ToJSON);
    CheckEqInt(B.ComputerUse.KeepImages, 5, 'keep_images round-trips');
    CheckEqInt(B.ComputerUse.TakeoverPx, 24, 'takeover_px round-trips');
    B.FromJSON('{"computer_use":{"keep_images":0,"takeover_px":9999}}');
    CheckEqInt(B.ComputerUse.KeepImages, 1, 'keep_images is at least 1');
    CheckEqInt(B.ComputerUse.TakeoverPx, 200, 'takeover_px is at most 200');
    { the overlay's settings: on by default, off round-trips, untouched not written }
    Check(A.ComputerUse.Takeover and A.ComputerUse.Pointer and A.ComputerUse.CornerStop,
      'takeover, pointer and corner_stop default on');
    CheckEqInt(A.ComputerUse.QuietMs, 1500, 'quiet_ms defaults to 1500');
    Check(Pos('corner_stop', A.ToJSON) = 0, 'an untouched corner_stop is not written');
    A.ComputerUse.Takeover := False;
    A.ComputerUse.Pointer := False;
    A.ComputerUse.CornerStop := False;
    B.FromJSON(A.ToJSON);
    Check(not B.ComputerUse.Takeover, 'takeover off round-trips');
    Check(not B.ComputerUse.Pointer, 'pointer off round-trips');
    Check(not B.ComputerUse.CornerStop, 'corner_stop off round-trips');
    B.FromJSON('{"computer_use":{"pointer":true}}');
    Check(B.ComputerUse.Pointer, 'pointer on read back');
  finally
    A.Free;
    B.Free;
  end;
  if Dir = '' then Fail_('no captures directory');
  NoRules;
  WriteLn('  ok: older screenshots are replaced by a line of text; keep_images sets how many stay');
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
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestImagePruning(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestDeadzone(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestCropMapping(S);
    TestBatchRules;
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestBatch(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestWindowTargeting(S);
    TestCaptureSkipRule;
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestOwnWindowDecision(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestWait(S);
    S.Free; S := TFakeScreen.Create; SetScreenBackendForTests(S);
    TestRead(S);
    TestWire;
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

    { the deadzone, with a real pointer: a tremble does not pause, 40 px does }
    RunProg('xdotool', ['mousemove_relative', '--', '1', '0']);
    R := Call('screen_move', '{"x":620,"y":120}');
    CheckHas(R, 'Pointer moved', 'x11: a 1-pixel nudge by someone else does not pause the agent: ' + R);
    RunProg('xdotool', ['mousemove_relative', '--', '40', '0']);
    R := Call('screen_move', '{"x":630,"y":130}');
    CheckHas(R, 'the person took over', 'x11: a 40-pixel move does: ' + R);
    CheckHas(R, '(620, 120)', 'x11: from where the agent left it');
    CheckHas(R, '(660, 120)', 'x11: to where it was moved');
    Sleep(QuietMs + 80);
    WriteLn('  ok: x11: a 1-pixel nudge is not a takeover; a 40-pixel move is');

    { one window's picture, and a move through it }
    Check(B.ListWindows(Wins, Err), 'x11: windows: ' + Err);
    Found := False;
    for i := 0 to High(Wins) do
      if Pos('PasClaw test window', Wins[i].Title) > 0 then
      begin
        Found := True;
        R := Call('screen_capture', '{"window":"' + Wins[i].Id + '"}');
        CheckHas(R, 'window ' + Wins[i].Id, 'x11: a window capture names the window: ' + R);
        CheckHas(R, Format('the region %dx%d at (%d, %d)', [Wins[i].Rect.W, Wins[i].Rect.H,
          Wins[i].Rect.X, Wins[i].Rect.Y]), 'x11: and its rectangle');
        CheckHas(R, Format('screen pixel (%d + ix, %d + iy)', [Wins[i].Rect.X, Wins[i].Rect.Y]),
          'x11: and the mapping');
        Check(PngSize(ToolImageMarkerPath(R), W, H) and (W = Wins[i].Rect.W) and
              (H = Wins[i].Rect.H), 'x11: the PNG is the window''s size');
        R := Call('screen_move', '{"x":7,"y":9}');
        Check(B.PointerPos(P, Err), 'x11: pointer');
        CheckEqInt(P.X, Wins[i].Rect.X + 7, 'x11: a move through the window''s picture: x');
        CheckEqInt(P.Y, Wins[i].Rect.Y + 9, 'x11: y');
        WriteLn('  ok: x11: a capture of window ', Wins[i].Id, ' is ', W, 'x', H,
          ', and a move through it lands at (', P.X, ', ', P.Y, ')');
        { raise says what it can: with no window manager here, whether it
          arrived may be unknowable, but it never asks for a screenshot }
        R := Call('screen_windows', '{"raise":"' + Wins[i].Id + '"}');
        CheckHas(R, 'to the front', 'x11: raise: ' + R);
        CheckHasNot(R, 'Take a screenshot', 'x11: raise does not ask for a screenshot to check');
        WriteLn('  ok: x11: raise: ', Copy(R, 1, 110));
        Break;
      end;
    Check(Found, 'x11: the PasClaw-titled xterm is listed');
    R := Call('screen_capture', '{}');

    { waiting, on the real screen: nothing changes; then something does }
    R := Call('screen_wait', '{"stable_ms":400,"timeout_ms":8000}');
    CheckHas(R, 'did not change at all', 'x11: a still screen is still: ' + R);
    RunProg('sh', ['-c', '(sleep 1; exec xterm -geometry 30x4+600+300 -e sleep 2) >/dev/null 2>&1 &']);
    R := Call('screen_wait', '{"until":"change","timeout_ms":10000}');
    CheckHas(R, 'changed', 'x11: a window appearing is a change: ' + R);
    CheckHasNot(R, 'the limit', 'x11: seen before the limit');
    R := Call('screen_wait', '{"stable_ms":2500,"timeout_ms":15000}');
    CheckHas(R, 'stopped changing', 'x11: and the screen comes to rest once it has gone: ' + R);
    CheckHasNot(R, 'the limit', 'x11: before the limit');
    WriteLn('  ok: x11: screen_wait: ', R);
    R := Call('screen_read', '{}');
    CheckHas(R, 'not supported here', 'x11: screen_read says it is not supported here: ' + R);
    WriteLn('  ok: x11: screen_read: not supported here, said cleanly');

    NoRules;
  finally
    Disp := nil;
    FreeAndNil(Reg);
    Asker.Free;
    AppCfg.Free;
  end;
  WriteLn('computer_use_tests --x11: all passed');
end;

(* The real Linux backend under a window manager (openbox), which the
   plain round trip has none of: the foreground window is known, so a
   raise is seen to arrive; a window says which process made it, so the
   own-window rule goes by that. The script starts an xterm
   ("cu-wm-term"), an xterm titled like PasClaw's, and an xclock whose
   TITLE says PasclawStudio. *)
procedure RunX11WM;
var
  B: TScreenBackend;
  R, Err, TermId, Term2Id, ClockId, OwnId, Out1, Typed: string;
  Wins: TScreenWindowArray;
  ClockRect: TScreenRect;
  i, W, H: Integer;
  Fg: TScreenWindow;
  P: TScreenPoint;
begin
  Out1 := GetEnvironmentVariable('CU_TERM_OUT');
  B := ScreenBackend;
  Check(B.Available(Err), 'x11-wm: usable: ' + Err);
  AppCfg := TConfig.Create;
  Asker := TFakeAsker.Create;
  try
    Setup(True, True, False);
    Allow(['screen_*']);
    Check(B.ListWindows(Wins, Err), 'x11-wm: windows: ' + Err);
    TermId := ''; Term2Id := ''; ClockId := ''; OwnId := '';
    ClockRect := Default(TScreenRect);
    for i := 0 to High(Wins) do
      if Wins[i].Title = 'cu-wm-term' then TermId := Wins[i].Id
      else if Wins[i].Title = 'cu-wm-term2' then Term2Id := Wins[i].Id
      else if Pos('PasclawStudio', Wins[i].Title) > 0 then
      begin
        ClockId := Wins[i].Id;
        ClockRect := Wins[i].Rect;
      end
      else if Pos('PasClaw wm window', Wins[i].Title) > 0 then OwnId := Wins[i].Id;
    Typed := '';
    for i := 0 to High(Wins) do Typed := Typed + ' [' + Wins[i].Title + ']';
    Check((TermId <> '') and (Term2Id <> '') and (ClockId <> '') and (OwnId <> ''),
      'x11-wm: the four windows are listed:' + Typed);
    Settle;

    { raise is seen to arrive, and says which window has the keyboard }
    R := Call('screen_windows', '{"raise":"' + Term2Id + '"}');
    CheckHas(R, 'it has the keyboard', 'x11-wm: raise arrived: ' + R);
    CheckHas(R, 'The foreground window is ' + Term2Id, 'x11-wm: and names the foreground window');
    Check(B.IsForeground(Term2Id) = stYes, 'x11-wm: it is the active window');
    (* a window the window manager will not give the keyboard (an xclock
       takes no input): the raise is seen NOT to arrive, and says what is
       in front instead -- where it used to say "take a screenshot" *)
    R := Call('screen_windows', '{"raise":"' + ClockId + '"}');
    if B.IsForeground(ClockId) = stYes then
      CheckHas(R, 'it has the keyboard', 'x11-wm: the clock came to the front: ' + R)
    else
    begin
      CheckHas(R, 'did not come to the front', 'x11-wm: a raise that does not arrive says so: ' + R);
      CheckHas(R, 'The foreground window is ' + Term2Id, 'x11-wm: and what is in front instead');
      WriteLn('  ok: x11-wm: a raise that did not arrive is reported: ', Copy(R, 1, 100));
    end;
    R := Call('screen_windows', '{"raise":"' + TermId + '"}');
    CheckHas(R, 'The foreground window is ' + TermId + ' "cu-wm-term"', 'x11-wm: raise the terminal: ' + R);
    Check(B.Foreground(Fg) and (Fg.Id = TermId), 'x11-wm: the terminal is the foreground window');
    WriteLn('  ok: x11-wm: raise reports the real foreground window (_NET_ACTIVE_WINDOW): ', Copy(R, 1, 120));

    { the own-window rule by process: an xclock whose title says
      PasclawStudio is not PasClaw's; an xterm titled PasClaw still is }
    Check(not CUIsOwnWindow(B.FocusProc, 'x'), 'x11-wm: the terminal''s process is known and not ours');
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [ClockRect.X + ClockRect.W div 2,
      ClockRect.Y + ClockRect.H div 2]));
    CheckHas(R, 'Clicked', 'x11-wm: a click on another program''s window whose title says PasclawStudio goes through: ' + R);
    R := Call('screen_windows', '{"raise":"' + OwnId + '"}');
    R := Call('screen_type', '{"text":"should not arrive"}');
    CheckHas(R, 'PasClaw''s own windows', 'x11-wm: typing into a terminal titled PasClaw is still refused: ' + R);
    WriteLn('  ok: x11-wm: own-window rule: the xclock titled "PasclawStudio - clock" is clickable; the PasClaw-titled terminal is not');

    { one call: raise the terminal, type, enter, end the input, a picture of it }
    R := Call('screen_do', '{"actions":[{"do":"raise","window":"' + TermId + '"},' +
      '{"do":"type","text":"batch 42"},{"do":"key","keys":"enter ctrl+d"},' +
      '{"do":"capture","window":"' + ClockId + '"}]}');
    CheckHas(R, 'All 4 steps done', 'x11-wm: the batch ran: ' + R);
    Check(PngSize(ToolImageMarkerPath(R), W, H) and (W = ClockRect.W) and (H = ClockRect.H),
      'x11-wm: its one picture is the clock window''s size');
    Typed := '';
    for i := 1 to 30 do
    begin
      Typed := ReadFileText(Out1);
      if Pos('batch 42', Typed) > 0 then Break;
      Sleep(100);
    end;
    CheckHas(Typed, 'batch 42', 'x11-wm: what the batch typed arrived in the terminal it raised');
    WriteLn('  ok: x11-wm: screen_do raised the terminal, typed "', Trim(Typed), '" into it and returned one ',
      W, 'x', H, ' picture');

    { keys for a window: it is brought to the front in the same call }
    R := Call('screen_key', '{"keys":"space","window":"' + Term2Id + '"}');
    CheckHas(R, 'Pressed space', 'x11-wm: a key for a window: ' + R);
    CheckHas(R, 'The foreground window is ' + Term2Id, 'x11-wm: which is in front afterwards');
    Check(B.PointerPos(P, Err), 'x11-wm: pointer');
    WriteLn('  ok: x11-wm: screen_key with "window" raised it first');
    NoRules;
  finally
    Disp := nil;
    FreeAndNil(Reg);
    Asker.Free;
    AppCfg.Free;
  end;
  WriteLn('computer_use_tests --x11-wm: all passed');
end;

begin
  if (ParamCount >= 1) and (ParamStr(1) = '--x11') then
    RunX11
  else if (ParamCount >= 1) and (ParamStr(1) = '--x11-wm') then
    RunX11WM
  else if (ParamCount >= 2) and (ParamStr(1) = '--env') then
    RunEnv(ParamStr(2))
  else
    RunFake;
end.
