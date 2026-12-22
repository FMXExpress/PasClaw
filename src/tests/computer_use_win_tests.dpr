program computer_use_win_tests;
(*
  The computer-use tools (PasClaw.Tools.ComputerUse) against the REAL
  Windows backend (PasClaw.Platform.Screen's Win32 half): the Windows
  counterpart of `computer_use_tests --x11`.

  Built with Delphi for Win64 (src/tests/computer_use_win_tests.dproj).
  `make test-computer-use-win` runs it under Wine on an Xvfb when wine and
  the built exe are there (src/tests/computer_use_win_test.sh); it runs as
  it is on a Windows desktop too. The windows it works are ANOTHER
  PROCESS's -- this exe started again with --windows -- because a window
  of the process that runs the tools is one of "PasClaw's own", which the
  agent never touches:

    cu-target-win        an edit control to type into
    cu-scroll-win        an edit control with 200 lines, to scroll
    cu-pass-win          a classic password box (ES_PASSWORD), with a
                         title that does not say so
    PasclawStudio.dpr - cu-editor
                         another program's window whose TITLE says
                         PasclawStudio: not PasClaw's, and worked like any
    cu-red-win           solid red, to check the colours of a screenshot;
                         it flickers for a moment when asked, for screen_wait

  and, for the own-window rule:

    cu-own-process-win   a window of THIS process, with a title that says
                         nothing: refused, by the process
    PasClaw - Google Chrome
                         a window of a copy of this exe named chrome.exe:
                         a browser on a PasClaw page, refused by its title
    Chat                 a window of a copy named pasclawhelper.exe:
                         another PasClaw program, refused by its name

  and checks, through the tools as the agent calls them: a capture of the
  screen's size whose pixels are the right colours; the window list; a
  click that moves the real pointer and puts the keyboard in the edit
  control; typed text (with non-ASCII characters and a line break) read
  back from the control; a chord with shift on an extended key; the wheel
  in both directions; a window brought to the front; the hard floors
  (alt+f4 and ctrl+w refused with the window still open, typing into the
  password box, PasClaw's own window); a scaled and a region capture; and
  a takeover: another process (this exe started again with --move) moves
  the pointer and the agent pauses, then resumes after the quiet period;
  the deadzone (a 1-pixel nudge by that process does not pause, 40 pixels
  do); raise reporting the real foreground window; a capture of one
  window and a move through it; screen_do (raise, type, key, capture) in
  one call; a key with "window"; screen_wait on a window that is still,
  that flickers, and that comes to rest; the own-window rule by process;
  and screen_read where UI Automation answers (it prints what it read).

  CU_EXPECT_W / CU_EXPECT_H, when set, are the screen size to expect.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$APPTYPE CONSOLE}

uses
  {$IFDEF FPC}
  Windows, zstream,
  {$ELSE}
  Winapi.Windows, Winapi.Messages, System.ZLib,
  {$ENDIF}
  SysUtils, Classes,
  PasClaw.Utils,
  PasClaw.Logger,
  PasClaw.Config,
  PasClaw.Permissions,
  PasClaw.Agent.Mode,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop,
  PasClaw.Providers.ToolImage,
  PasClaw.Platform.Screen,
  PasClaw.ComputerUse.Act,     { CUIsOwnWindow }
  PasClaw.Tools.ComputerUse;

const
  QuietMs = 600;

  { where the windows go (outer rectangles, screen pixels) }
  TargetX = 40;   TargetY = 50;   TargetW = 520; TargetH = 260;
  ScrollX = 600;  ScrollY = 50;   ScrollW = 400; ScrollH = 260;
  PassX   = 600;  PassY   = 360;  PassW   = 400; PassH   = 120;
  OwnX    = 40;   OwnY    = 420;  OwnW    = 520; OwnH    = 200;
  RedX    = 1040; RedY    = 50;   RedW    = 200; RedH    = 200;
  EdX     = 600;  EdY     = 500;  EdW     = 300; EdH     = 140;
  ChromeX = 920;  ChromeY = 500;  ChromeW = 300; ChromeH = 140;
  HelpX   = 920;  HelpY   = 650;  HelpW   = 300; HelpH   = 120;
  EditorTitle = 'PasclawStudio.dpr - cu-editor';
  OwnTitle    = 'cu-own-process-win';

procedure EndChildren; forward;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  EndChildren;      { the processes this test started do not outlive it }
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

{ ---- the windows, on a thread of their own ---- }

var
  GTargetWin, GTargetEdit, GScrollWin, GScrollEdit, GPassWin, GPassEdit,
  GOwnWin, GOwnEdit, GRedWin, GEdWin, GEdEdit, GChromeWin, GHelpWin: HWND;
  { the red window's flicker (the --windows process) }
  GRedBlue: Boolean = False;
  GRedTicks: Integer = 0;
  GUiThreadId: Cardinal = 0;
  GUiReady: Boolean = False;
  GUiError: string = '';

{ ---- what the keyboard sends, as a low-level hook sees it ---- }

type
  TCUKbdLL = record          { KBDLLHOOKSTRUCT }
    vkCode, scanCode, flags, time: Cardinal;
    dwExtraInfo: NativeUInt;
  end;
  PCUKbdLL = ^TCUKbdLL;
  TKeySeen = record
    VK, Scan, Flags: Cardinal;
    Up: Boolean;
  end;

var
  GKeys: array[0..255] of TKeySeen;
  GKeyCount: Integer = 0;
  GHook: HHOOK = 0;

function KbdHook(Code: Integer; WP: WPARAM; LP: LPARAM): LRESULT; stdcall;
var
  K: PCUKbdLL;
begin
  if (Code = HC_ACTION) and (GKeyCount <= High(GKeys)) then
  begin
    K := PCUKbdLL(LP);
    GKeys[GKeyCount].VK := K^.vkCode;
    GKeys[GKeyCount].Scan := K^.scanCode;
    GKeys[GKeyCount].Flags := K^.flags;
    GKeys[GKeyCount].Up := (WP = WM_KEYUP) or (WP = WM_SYSKEYUP);
    Inc(GKeyCount);
  end;
  Result := CallNextHookEx(GHook, Code, WP, LP);
end;

{ The first key-down of VK the hook saw; False when there was none. }
function KeySeen(VK: Cardinal; out K: TKeySeen): Boolean;
var
  i: Integer;
begin
  for i := 0 to GKeyCount - 1 do
    if (GKeys[i].VK = VK) and not GKeys[i].Up then
    begin
      K := GKeys[i];
      Exit(True);
    end;
  Result := False;
end;

const
  WM_CU_FOCUS = WM_APP + 1;   { WP: the child to focus. From the main thread: a
                                window's focus is set by the thread it belongs to }
  WM_CU_FLICKER = WM_APP + 2; { the red window: change colour a few times, then rest }
  FlickerTimer = 7;
  FlickerTicks = 10;
  FlickerMs = 150;

function TestWndProc(Wnd: HWND; Msg: UINT; WP: WPARAM; LP: LPARAM): LRESULT; stdcall;
var
  R: TRect;
  Br: HBRUSH;
  Child: HWND;
begin
  if Msg = WM_CU_FOCUS then
  begin
    SetForegroundWindow(Wnd);
    SetFocus(HWND(WP));
    Exit(0);
  end;
  { as an application does: a window brought to the front hands the
    keyboard to its edit control }
  if Msg = WM_SETFOCUS then
  begin
    Child := FindWindowExW(Wnd, 0, 'EDIT', nil);
    if Child <> 0 then SetFocus(Child);
    Exit(0);
  end;
  if (Wnd = GRedWin) and (GRedWin <> 0) then
    case Msg of
      WM_CU_FLICKER:
        begin
          GRedTicks := FlickerTicks;
          SetTimer(Wnd, FlickerTimer, FlickerMs, nil);
          Exit(0);
        end;
      WM_TIMER:
        begin
          Dec(GRedTicks);
          GRedBlue := (GRedTicks > 0) and not GRedBlue;
          if GRedTicks <= 0 then KillTimer(Wnd, FlickerTimer);
          InvalidateRect(Wnd, nil, True);
          Exit(0);
        end;
      WM_ERASEBKGND:
        begin
          GetClientRect(Wnd, R);
          if GRedBlue then Br := CreateSolidBrush($00FF0000) else Br := CreateSolidBrush($000000FF);
          FillRect(HDC(WP), R, Br);
          DeleteObject(Br);
          Exit(1);
        end;
    end;
  { WM_CLOSE goes to DefWindowProc, which destroys the window: a chord
    that closes would be seen }
  Result := DefWindowProcW(Wnd, Msg, WP, LP);
end;

function MakeTop(const ClassName, Title: UnicodeString; X, Y, W, H: Integer): HWND;
begin
  Result := CreateWindowExW(0, PWideChar(ClassName), PWideChar(Title),
    WS_OVERLAPPEDWINDOW or WS_VISIBLE, X, Y, W, H, 0, 0, HInstance, nil);
end;

function MakeEdit(Parent: HWND; Style: Cardinal): HWND;
var
  R: TRect;
begin
  GetClientRect(Parent, R);
  Result := CreateWindowExW(0, 'EDIT', '',
    WS_CHILD or WS_VISIBLE or WS_BORDER or Style,
    0, 0, R.Right - R.Left, R.Bottom - R.Top, Parent, 0, HInstance, nil);
end;

function RegisterTestClasses: Boolean;
var
  WC: TWndClassW;
begin
  FillChar(WC, SizeOf(WC), 0);
  WC.lpfnWndProc := @TestWndProc;
  WC.hInstance := HInstance;
  WC.hbrBackground := GetStockObject(WHITE_BRUSH);
  WC.lpszClassName := 'CUTestWin';
  WC.hCursor := LoadCursor(0, IDC_ARROW);
  Result := RegisterClassW(WC) <> 0;
  if not Result then Exit;
  WC.hbrBackground := CreateSolidBrush($000000FF);   { COLORREF is 00BBGGRR: pure red }
  WC.lpszClassName := 'CUTestRed';
  RegisterClassW(WC);
end;

procedure PumpMessages;
var
  M: TMsg;
begin
  while GetMessageW(M, 0, 0, 0) do
  begin
    TranslateMessage(M);
    DispatchMessageW(M);
  end;
end;

(* --windows: the windows the agent works, as another application's. Runs
   until the test that started it ends it. *)
procedure RunWindows;
var
  Lines: UnicodeString;
  i: Integer;
begin
  if not RegisterTestClasses then Halt(3);
  GTargetWin := MakeTop('CUTestWin', 'cu-target-win', TargetX, TargetY, TargetW, TargetH);
  GTargetEdit := MakeEdit(GTargetWin, ES_MULTILINE or ES_AUTOVSCROLL or ES_WANTRETURN);
  GScrollWin := MakeTop('CUTestWin', 'cu-scroll-win', ScrollX, ScrollY, ScrollW, ScrollH);
  GScrollEdit := MakeEdit(GScrollWin, ES_MULTILINE or ES_AUTOVSCROLL or WS_VSCROLL);
  Lines := '';
  for i := 1 to 200 do Lines := Lines + 'line ' + UnicodeString(IntToStr(i)) + #13#10;
  SendMessageW(GScrollEdit, WM_SETTEXT, 0, LPARAM(PWideChar(Lines)));
  GPassWin := MakeTop('CUTestWin', 'cu-pass-win', PassX, PassY, PassW, PassH);
  GPassEdit := MakeEdit(GPassWin, ES_PASSWORD or ES_AUTOHSCROLL);
  GEdWin := MakeTop('CUTestWin', EditorTitle, EdX, EdY, EdW, EdH);
  GEdEdit := MakeEdit(GEdWin, ES_MULTILINE or ES_WANTRETURN);
  GRedWin := MakeTop('CUTestRed', 'cu-red-win', RedX, RedY, RedW, RedH);
  if (GTargetEdit = 0) or (GScrollEdit = 0) or (GPassEdit = 0) or (GEdEdit = 0) or (GRedWin = 0) then
    Halt(4);
  PumpMessages;
end;

{ --one <title> <x> <y> <w> <h>: one window with an edit control. }
procedure RunOne(const Title: string; X, Y, W, H: Integer);
var
  Wnd: HWND;
begin
  if not RegisterTestClasses then Halt(3);
  Wnd := MakeTop('CUTestWin', UnicodeString(Title), X, Y, W, H);
  if (Wnd = 0) or (MakeEdit(Wnd, ES_MULTILINE or ES_WANTRETURN) = 0) then Halt(4);
  PumpMessages;
end;

(* In the test itself: the keyboard hook, which needs a thread that reads
   its messages, and one window of THIS process -- the process that runs
   the tools, so a window the agent must not touch whatever it is called. *)
procedure UiThreadProc;
begin
  if not RegisterTestClasses then
  begin
    GUiError := 'RegisterClassW failed';
    GUiReady := True;
    Exit;
  end;
  GOwnWin := MakeTop('CUTestWin', OwnTitle, OwnX, OwnY, OwnW, OwnH);
  GOwnEdit := MakeEdit(GOwnWin, ES_MULTILINE or ES_WANTRETURN);
  if GOwnEdit = 0 then
    GUiError := 'could not create the test''s own window (error ' + IntToStr(GetLastError) + ')';
  GHook := SetWindowsHookExW(13 { WH_KEYBOARD_LL }, @KbdHook, HInstance, 0);
  GUiThreadId := GetCurrentThreadId;
  GUiReady := True;
  PumpMessages;
end;

function UiThreadMain(P: Pointer): Integer;
begin
  UiThreadProc;
  Result := 0;
end;

{ ---- the other processes ---- }

var
  GChildren: array[0..3] of THandle;
  GChildCount: Integer = 0;
  GCopies: array[0..1] of string;
  GCopyCount: Integer = 0;

procedure StartChild(const Exe, Args: string);
var
  SI: TStartupInfoW;
  PI: TProcessInformation;
  Cmd: UnicodeString;
begin
  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  FillChar(PI, SizeOf(PI), 0);
  Cmd := '"' + UnicodeString(Exe) + '" ' + UnicodeString(Args);
  UniqueString(Cmd);
  if not CreateProcessW(nil, PWideChar(Cmd), nil, nil, False, 0, nil, nil, SI, PI) then
    Fail_('could not start ' + Exe + ' (error ' + IntToStr(GetLastError) + ')');
  CloseHandle(PI.hThread);
  GChildren[GChildCount] := PI.hProcess;
  Inc(GChildCount);
end;

{ This exe under another name, beside it: the same program as far as it
  goes, another one as far as Windows says. }
function CopyAs(const Name: string): string;
begin
  Result := ExtractFilePath(ParamStr(0)) + Name;
  if not CopyFileW(PWideChar(UnicodeString(ParamStr(0))), PWideChar(UnicodeString(Result)), False) then
    Fail_('could not copy the test exe to ' + Result + ' (error ' + IntToStr(GetLastError) + ')');
  GCopies[GCopyCount] := Result;
  Inc(GCopyCount);
end;

{ Only what this test started. }
procedure EndChildren;
var
  i: Integer;
begin
  for i := 0 to GChildCount - 1 do
  begin
    TerminateProcess(GChildren[i], 0);
    WaitForSingleObject(GChildren[i], 5000);
    CloseHandle(GChildren[i]);
  end;
  GChildCount := 0;
  for i := 0 to GCopyCount - 1 do
    SysUtils.DeleteFile(GCopies[i]);
  GCopyCount := 0;
end;

function WaitWindow(const Title: string): HWND;
var
  i: Integer;
begin
  Result := 0;
  for i := 1 to 800 do
  begin
    Result := FindWindowW(nil, PWideChar(UnicodeString(Title)));
    if (Result <> 0) and IsWindowVisible(Result) then Exit;
    Sleep(50);
  end;
  Fail_('the window "' + Title + '" did not come up');
end;

function EditOf(Wnd: HWND): HWND;
var
  i: Integer;
begin
  Result := 0;
  for i := 1 to 100 do
  begin
    Result := FindWindowExW(Wnd, 0, 'EDIT', nil);
    if Result <> 0 then Exit;
    Sleep(50);
  end;
  Fail_('a test window has no edit control');
end;

function EditText(Edit: HWND): string;
var
  Buf: array[0..8191] of WideChar;
  {$IFDEF FPC}
  Res: PtrUInt;
  {$ELSE}
  Res: DWORD_PTR;
  {$ENDIF}
  W: UnicodeString;
begin
  Result := '';
  Res := 0;
  if SendMessageTimeoutW(Edit, WM_GETTEXT, 8192, LPARAM(@Buf[0]), SMTO_ABORTIFHUNG, 3000, @Res) = 0 then
    Exit;
  SetString(W, PWideChar(@Buf[0]), Integer(Res));
  {$IFDEF FPC}
  Result := UTF8Encode(W);
  {$ELSE}
  Result := W;
  {$ENDIF}
end;

function FirstVisibleLine(Edit: HWND): Integer;
{$IFDEF FPC}
var Res: PtrUInt;
{$ELSE}
var Res: DWORD_PTR;
{$ENDIF}
begin
  Res := 0;
  SendMessageTimeoutW(Edit, EM_GETFIRSTVISIBLELINE, 0, 0, SMTO_ABORTIFHUNG, 3000, @Res);
  Result := Integer(Res);
end;

{ Let the window thread work through what the input queue holds. }
procedure Settle(Ms: Integer = 250);
begin
  Sleep(Ms);
end;

{ ---- a tool loop to dispatch through, as computer_use_tests has ---- }

var
  AppCfg: TConfig = nil;
  Reg: TToolRegistry = nil;
  LoopCfg: TToolLoopConfig;
  Disp: IToolDispatcher;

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

procedure Setup;
begin
  Disp := nil;
  FreeAndNil(Reg);
  AppCfg.ComputerUse.Enabled := True;
  AppCfg.ComputerUse.Control := True;
  AppCfg.ComputerUse.QuietMs := QuietMs;
  Reg := TToolRegistry.Create;
  RegisterComputerUseTools(Reg, AppCfg.ComputerUse);
  LoopCfg := Default(TToolLoopConfig);
  LoopCfg.Registry := Reg;
  LoopCfg.Mode := pmBuild;
  LoopCfg.Model := 'fake';
  LoopCfg.MaxIterations := 1;
  LoopCfg.SteeringKey := 'sess-cu-win';
  LoopCfg.ActiveConfig := AppCfg;
  Disp := MakeLoopDispatcher(LoopCfg);
  ForgetSessionAllows('sess-cu-win');
  ResetComputerUseState;
end;

function Call(const Tool, Args: string): string;
var
  Err: string;
begin
  Result := Disp.DispatchTool(Tool, Args, Err);
  if Err <> '' then Result := 'ERROR: ' + Err;
end;

{ The screen pixel a tool's result names: "... screen pixel (x, y)". }
function ResultPoint(const R: string; out X, Y: Integer): Boolean;
var
  P, C, E: Integer;
  S: string;
begin
  Result := False;
  P := Pos('screen pixel (', R);
  if P = 0 then Exit;
  S := Copy(R, P + Length('screen pixel ('), 40);
  C := Pos(',', S);
  E := Pos(')', S);
  if (C = 0) or (E < C) then Exit;
  Result := TryStrToInt(Trim(Copy(S, 1, C - 1)), X) and
            TryStrToInt(Trim(Copy(S, C + 1, E - C - 1)), Y);
end;

{ ---- reading a screenshot's pixels back ---- }

function BE32(const B: TBytes; At: Integer): Cardinal;
begin
  Result := (Cardinal(B[At]) shl 24) or (Cardinal(B[At + 1]) shl 16) or
            (Cardinal(B[At + 2]) shl 8) or Cardinal(B[At + 3]);
end;

(* The red, green and blue of pixel (X, Y) of a PNG the backend wrote.
   Only what EncodePng writes is read: 8-bit RGB, filter 0 on every row. *)
function PngPixel(const FileName: string; X, Y: Integer; out R, G, Bl: Integer): Boolean;
var
  F: TFileStream;
  Data, Raw: TBytes;
  IDat, Inflated: TMemoryStream;
  {$IFDEF FPC}
  Z: TDecompressionStream;
  {$ELSE}
  Z: TZDecompressionStream;
  {$ENDIF}
  At, Len, W, H, Row: Integer;
  Tag: string;
  Buf: array[0..65535] of Byte;
  N: Integer;
begin
  Result := False;
  R := -1; G := -1; Bl := -1;
  F := TFileStream.Create(FileName, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Data, F.Size);
    if F.Size > 0 then F.ReadBuffer(Data[0], F.Size);
  finally
    F.Free;
  end;
  W := 0; H := 0;
  IDat := TMemoryStream.Create;
  Inflated := TMemoryStream.Create;
  try
    At := 8;
    while At + 8 <= Length(Data) do
    begin
      Len := Integer(BE32(Data, At));
      Tag := Chr(Data[At + 4]) + Chr(Data[At + 5]) + Chr(Data[At + 6]) + Chr(Data[At + 7]);
      if Tag = 'IHDR' then
      begin
        W := Integer(BE32(Data, At + 8));
        H := Integer(BE32(Data, At + 12));
        if (Data[At + 16] <> 8) or (Data[At + 17] <> 2) then Exit;
      end
      else if Tag = 'IDAT' then
        IDat.WriteBuffer(Data[At + 8], Len)
      else if Tag = 'IEND' then
        Break;
      At := At + 12 + Len;
    end;
    if (W <= 0) or (X < 0) or (Y < 0) or (X >= W) or (Y >= H) then Exit;
    IDat.Position := 0;
    {$IFDEF FPC}
    Z := TDecompressionStream.Create(IDat);
    {$ELSE}
    Z := TZDecompressionStream.Create(IDat);
    {$ENDIF}
    try
      repeat
        N := Z.Read(Buf[0], SizeOf(Buf));
        if N > 0 then Inflated.WriteBuffer(Buf[0], N);
      until N <= 0;
    finally
      Z.Free;
    end;
    Row := W * 3 + 1;
    if Inflated.Size < Int64(Row) * H then Exit;
    SetLength(Raw, Inflated.Size);
    Inflated.Position := 0;
    Inflated.ReadBuffer(Raw[0], Inflated.Size);
    if Raw[Y * Row] <> 0 then Exit;
    R := Raw[Y * Row + 1 + X * 3];
    G := Raw[Y * Row + 1 + X * 3 + 1];
    Bl := Raw[Y * Row + 1 + X * 3 + 2];
    Result := True;
  finally
    Inflated.Free;
    IDat.Free;
  end;
end;

{ ---- another program moves the pointer: this exe, run with --move ---- }

procedure MoveFromAnotherProcess(X, Y: Integer);
var
  SI: TStartupInfoW;
  PI: TProcessInformation;
  Cmd: UnicodeString;
begin
  FillChar(SI, SizeOf(SI), 0);
  SI.cb := SizeOf(SI);
  FillChar(PI, SizeOf(PI), 0);
  Cmd := '"' + UnicodeString(ParamStr(0)) + '" --move ' +
         UnicodeString(IntToStr(X)) + ' ' + UnicodeString(IntToStr(Y));
  UniqueString(Cmd);
  Check(CreateProcessW(nil, PWideChar(Cmd), nil, nil, False, 0, nil, nil, SI, PI),
    'could not start the second process (error ' + IntToStr(GetLastError) + ')');
  WaitForSingleObject(PI.hProcess, 15000);
  CloseHandle(PI.hThread);
  CloseHandle(PI.hProcess);
end;

{ ---- the run ---- }

function FindWin(const Wins: TScreenWindowArray; const Title: string; out W: TScreenWindow): Boolean;
var
  i: Integer;
begin
  for i := 0 to High(Wins) do
    if Wins[i].Title = Title then
    begin
      W := Wins[i];
      Exit(True);
    end;
  Result := False;
end;

procedure RunWin;
var
  B: TScreenBackend;
  Why, R, Err, Path, Txt, ExpW, ExpH: string;
  SW, SH, W, H, X, Y, PR, PG, PB, L0, L1, i: Integer;
  P: TScreenPoint;
  Wins: TScreenWindowArray;
  Win: TScreenWindow;
  Tid: Cardinal;
  CX, CY: Integer;
  K: TKeySeen;
  Org: TPoint;
  Sel: Cardinal;
  Fg: TScreenWindow;
  TargetId, ScrollId, RedId: string;
begin
  { the windows first: another application on the screen }
  StartChild(ParamStr(0), '--windows');
  GTargetWin := WaitWindow('cu-target-win');   GTargetEdit := EditOf(GTargetWin);
  GScrollWin := WaitWindow('cu-scroll-win');   GScrollEdit := EditOf(GScrollWin);
  GPassWin   := WaitWindow('cu-pass-win');     GPassEdit   := EditOf(GPassWin);
  GEdWin     := WaitWindow(EditorTitle);       GEdEdit     := EditOf(GEdWin);
  GRedWin    := WaitWindow('cu-red-win');
  { the same program under two other names, for the own-window rule }
  StartChild(CopyAs('chrome.exe'), Format('--one "PasClaw - Google Chrome" %d %d %d %d',
    [ChromeX, ChromeY, ChromeW, ChromeH]));
  StartChild(CopyAs('pasclawhelper.exe'), Format('--one "cu-helper-chat" %d %d %d %d',
    [HelpX, HelpY, HelpW, HelpH]));
  GChromeWin := WaitWindow('PasClaw - Google Chrome');
  GHelpWin := WaitWindow('cu-helper-chat');
  { and, in this process: the keyboard hook and one window of its own }
  BeginThread(nil, 0, UiThreadMain, nil, 0, Tid);
  for i := 1 to 100 do
  begin
    if GUiReady then Break;
    Sleep(50);
  end;
  Check(GUiReady, 'the test''s own window came up');
  Check(GUiError = '', GUiError);
  TargetId := IntToStr(NativeUInt(GTargetWin));
  ScrollId := IntToStr(NativeUInt(GScrollWin));
  RedId := IntToStr(NativeUInt(GRedWin));
  Settle(500);

  B := ScreenBackend;
  Check(B.Name = 'win32', 'the real backend is Win32 (got ' + B.Name + ')');
  Check(B.Available(Why), 'the backend is available: ' + Why);
  Check(B.ScreenSize(SW, SH, Err), 'screen size: ' + Err);
  ExpW := GetEnvironmentVariable('CU_EXPECT_W');
  ExpH := GetEnvironmentVariable('CU_EXPECT_H');
  if ExpW <> '' then CheckEqInt(SW, StrToIntDef(ExpW, -1), 'the screen''s width');
  if ExpH <> '' then CheckEqInt(SH, StrToIntDef(ExpH, -1), 'the screen''s height');
  Check((SW >= RedX + RedW) and (SH >= HelpY + HelpH), 'the screen is big enough for the test windows');
  WriteLn('  ok: win: the screen is ', SW, 'x', SH);
  Check(B.Locked = stNo, 'win: the session is not locked (OpenInputDesktop)');
  WriteLn('  ok: win: the session reads as not locked');

  AppCfg := TConfig.Create;
  try
    Setup;
    Allow(['screen_*']);

    { capture: a PNG of the screen's size, with the right colours }
    R := Call('screen_capture', '{}');
    CheckHas(R, Format('Image size: %dx%d', [SW, SH]), 'win: the capture is the screen''s size');
    Path := ToolImageMarkerPath(R);
    Check(PngSize(Path, W, H) and (W = SW) and (H = SH), 'win: the file is a PNG of the screen''s size');
    Check(PngPixel(Path, RedX + RedW div 2, RedY + RedH div 2, PR, PG, PB), 'win: the PNG can be read back');
    Check((PR > 200) and (PG < 40) and (PB < 40),
      Format('win: the red window is red in the screenshot (got r=%d g=%d b=%d)', [PR, PG, PB]));
    Check(PngPixel(Path, TargetX + 100, TargetY + 100, PR, PG, PB), 'win: the PNG can be read back');
    Check((PR > 200) and (PG > 200) and (PB > 200),
      Format('win: the edit control is white in the screenshot (got r=%d g=%d b=%d)', [PR, PG, PB]));
    WriteLn('  ok: win: screen_capture wrote a ', SW, 'x', SH, ' PNG; the red window reads red, the edit control white');

    { the window list }
    Check(B.ListWindows(Wins, Err), 'win: list windows: ' + Err);
    Check(FindWin(Wins, 'cu-target-win', Win), 'win: the target window is in the list');
    CheckEqInt(Win.Rect.X, TargetX, 'win: the target window''s x');
    CheckEqInt(Win.Rect.Y, TargetY, 'win: the target window''s y');
    CheckEqInt(Win.Rect.W, TargetW, 'win: the target window''s width');
    CheckEqInt(Win.Rect.H, TargetH, 'win: the target window''s height');
    CheckEqInt(StrToIntDef(Win.Id, 0), Integer(NativeUInt(GTargetWin)), 'win: its id is its HWND');
    R := Call('screen_windows', '{}');
    CheckHas(R, '"cu-target-win"', 'win: screen_windows lists the target window');
    CheckHas(R, '"cu-pass-win"', 'win: and the password window');
    WriteLn('  ok: win: screen_windows lists the test windows with their rectangles');

    { the first action waits out the quiet period }
    CX := TargetX + 150; CY := TargetY + 120;
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [CX, CY]));
    CheckHas(R, 'Not done', 'win: nothing is done until the pointer has been still');
    Sleep(QuietMs + 80);

    { click: the real pointer goes there, and the edit control gets the keyboard }
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [CX, CY]));
    CheckHas(R, 'Clicked the left button', 'win: click: ' + R);
    Settle;
    Check(B.PointerPos(P, Err), 'win: pointer: ' + Err);
    CheckEqInt(P.X, CX, 'win: the pointer''s x after the click');
    CheckEqInt(P.Y, CY, 'win: the pointer''s y after the click');
    Check(B.FocusTitle = 'cu-target-win', 'win: the clicked window has the keyboard (focus title "' + B.FocusTitle + '")');
    Check(B.TitleUnderPointer = 'cu-target-win', 'win: the window under the pointer ("' + B.TitleUnderPointer + '")');
    Check(B.FocusIsPassword = stNo, 'win: an ordinary edit control is not a password box');
    WriteLn('  ok: win: screen_click moved the real pointer to (', P.X, ', ', P.Y, ') and focused the edit control');

    { type, with a line break and characters outside ASCII }
    R := Call('screen_type', '{"text":"-hello computer use 42\nsecond line caf\u00e9 \u2713"}');
    CheckHas(R, 'Typed', 'win: type: ' + R);
    CheckHas(R, '"cu-target-win"', 'win: the result names the window with the keyboard');
    Settle(400);
    Txt := EditText(GTargetEdit);
    Check(Txt = '-hello computer use 42'#13#10'second line caf' + #$E9 + ' ' + #$2713,
      'win: what was typed arrived in the edit control: "' + Txt + '"');
    WriteLn('  ok: win: screen_type reached the edit control, line break and non-ASCII included');

    { keys: shift+home selects back to the start of the line; typing replaces it }
    GKeyCount := 0;
    R := Call('screen_key', '{"keys":"shift+home"}');
    CheckHas(R, 'Pressed shift+home', 'win: key: ' + R);
    Settle;
    if GHook = 0 then
      WriteLn('  note: win: no low-level keyboard hook (SetWindowsHookEx failed); key flags not checked')
    else
    begin
      { as a keyboard sends them: home is an extended key with its scan
        code (without the flag Windows reads the keypad's 7, and shift+home
        on the keypad does not select); shift is not extended }
      Check(KeySeen($24, K), 'win: the hook saw home go down');
      Check((K.Flags and 1) <> 0, Format('win: home carries the extended flag (flags $%x)', [K.Flags]));
      CheckEqInt(K.Scan, $47, 'win: home''s scan code');
      Check(KeySeen($10, K) or KeySeen($A0, K), 'win: the hook saw shift go down');
      Check((K.Flags and 1) = 0, Format('win: shift is not extended (flags $%x)', [K.Flags]));
      CheckEqInt(K.Scan, $2A, 'win: shift''s scan code');
      WriteLn('  ok: win: home went out as an extended key with scan code $47, shift with $2A');
    end;
    R := Call('screen_type', '{"text":"X"}');
    Settle(400);
    Txt := EditText(GTargetEdit);
    Check(Txt = '-hello computer use 42'#13#10'X',
      'win: shift+home selected the line and typing replaced it: "' + Txt + '"');
    R := Call('screen_key', '{"keys":"backspace left left end"}');
    CheckHas(R, 'Pressed backspace left left end', 'win: a key sequence: ' + R);
    R := Call('screen_type', '{"text":"Y"}');
    Settle(400);
    Txt := EditText(GTargetEdit);
    { backspace takes the X; left goes back over the line break to the end
      of the first line, left once more before its "2", end to its end }
    Check(Txt = '-hello computer use 42Y'#13#10,
      'win: backspace, the arrows and end: "' + Txt + '"');
    WriteLn('  ok: win: screen_key: shift+home, backspace, the arrows and end did what they do');

    { a double click on a word of the first line selects the word }
    Org.X := 0; Org.Y := 0;
    ClientToScreen(GTargetEdit, Org);
    R := Call('screen_click', Format('{"x":%d,"y":%d,"double":true}', [Org.X + 30, Org.Y + 8]));
    CheckHas(R, 'Double-clicked the left button', 'win: double click: ' + R);
    Settle;
    Sel := Cardinal(SendMessageW(GTargetEdit, EM_GETSEL, 0, 0));
    Check((Sel shr 16) > (Sel and $FFFF),
      Format('win: the double click selected a word (selection %d..%d)', [Sel and $FFFF, Sel shr 16]));
    R := Call('screen_key', '{"keys":"end"}');
    WriteLn(Format('  ok: win: a double click selected characters %d..%d', [Sel and $FFFF, Sel shr 16]));

    { a character outside the BMP goes out as its two UTF-16 halves }
    R := Call('screen_type', '{"text":"\ud83d\ude00"}');
    CheckHas(R, 'Typed', 'win: type an emoji: ' + R);
    Settle(400);
    Txt := EditText(GTargetEdit);
    Check(Txt = '-hello computer use 42Y' + #$D83D#$DE00 + #13#10,
      'win: the emoji arrived whole: "' + Txt + '"');
    WriteLn('  ok: win: a character outside the BMP (an emoji) arrived whole');

    { hard floor, on the real thing: the window is still open after it }
    R := Call('screen_key', '{"keys":"alt+f4"}');
    CheckHas(R, 'Refused', 'win: alt+f4 refused');
    R := Call('screen_key', '{"keys":"ctrl+w"}');
    CheckHas(R, 'Refused', 'win: ctrl+w refused');
    Settle(400);
    Check(IsWindow(GTargetWin) and IsWindowVisible(GTargetWin), 'win: the target window is still open');
    WriteLn('  ok: win: alt+f4 and ctrl+w refused; the window is still open');

    { the wheel: down moves the text up, up brings it back }
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [ScrollX + 150, ScrollY + 120]));
    CheckHas(R, 'Clicked', 'win: click into the scroll window: ' + R);
    Settle;
    L0 := FirstVisibleLine(GScrollEdit);
    R := Call('screen_scroll', Format('{"x":%d,"y":%d,"direction":"down","amount":3}', [ScrollX + 150, ScrollY + 120]));
    CheckHas(R, 'Scrolled down 3', 'win: scroll: ' + R);
    Settle(400);
    L1 := FirstVisibleLine(GScrollEdit);
    Check(L1 > L0, Format('win: scrolling down moved the text (first visible line %d, then %d)', [L0, L1]));
    R := Call('screen_scroll', Format('{"x":%d,"y":%d,"direction":"up","amount":3}', [ScrollX + 150, ScrollY + 120]));
    Settle(400);
    CheckEqInt(FirstVisibleLine(GScrollEdit), L0, 'win: scrolling up brought it back');
    WriteLn(Format('  ok: win: screen_scroll down moved the first visible line from %d to %d; up brought it back', [L0, L1]));

    { the password box: typing is refused, though its title does not say so }
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [PassX + 100, PassY + 50]));
    CheckHas(R, 'Clicked', 'win: click into the password box: ' + R);
    Settle;
    Check(B.FocusIsPassword = stYes, 'win: the focused control reads as a password box');
    R := Call('screen_type', '{"text":"hunter2"}');
    CheckHas(R, 'password box', 'win: typing into the password box is refused: ' + R);
    Settle;
    Check(EditText(GPassEdit) = '', 'win: nothing arrived in the password box');
    WriteLn('  ok: win: typing into an ES_PASSWORD box is refused, and nothing arrived');

    { bring a window to the front }
    R := Call('screen_windows', '{"raise":"' + ScrollId + '"}');
    CheckHas(R, 'it has the keyboard', 'win: raise says it arrived: ' + R);
    CheckHas(R, 'The foreground window is ' + ScrollId + ' "cu-scroll-win"',
      'win: raise names the real foreground window (GetForegroundWindow): ' + R);
    CheckHasNot(R, 'Take a screenshot', 'win: raise does not ask for a screenshot to check');
    Check(GetForegroundWindow = GScrollWin, 'win: the raised window is in front');
    Check(B.FocusTitle = 'cu-scroll-win', 'win: and has the keyboard');
    Check(B.Foreground(Fg) and (Fg.Id = ScrollId) and (Fg.Rect.W > 0), 'win: the backend names it too');
    Check(B.IsForeground(ScrollId) = stYes, 'win: IsForeground says yes for it');
    Check(B.IsForeground(TargetId) = stNo, 'win: and no for another');
    WriteLn('  ok: win: raise brought cu-scroll-win to the front and reported it: ', Copy(R, 1, 120));

    (* PasClaw's own windows, by the PROCESS that made them.
       1. a window of this process -- the one running the tools -- whose
          title says nothing: refused. *)
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [OwnX + 150, OwnY + 100]));
    CheckHas(R, 'PasClaw''s own windows', 'win: a click on this process''s own window is refused, whatever its title: ' + R);
    SendMessageW(GOwnWin, WM_CU_FOCUS, WPARAM(GOwnEdit), 0);
    Settle;
    Check(B.FocusTitle = OwnTitle, 'win: the test''s own window has the keyboard ("' + B.FocusTitle + '")');
    Check(B.FocusProc.Known and B.FocusProc.Own, 'win: and is known to be this process''s');
    R := Call('screen_type', '{"text":"should not arrive"}');
    CheckHas(R, 'PasClaw''s own windows', 'win: typing into it is refused: ' + R);
    R := Call('screen_key', '{"keys":"enter"}');
    CheckHas(R, 'PasClaw''s own windows', 'win: a key into it is refused: ' + R);
    Settle;
    Check(EditText(GOwnEdit) = '', 'win: nothing arrived in this process''s own window');
    WriteLn('  ok: win: own-window rule: a window of this process ("', OwnTitle, '") is refused by its process');
    { 2. another program's window whose TITLE says PasclawStudio: not ours }
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [EdX + 120, EdY + 80]));
    CheckHas(R, 'Clicked', 'win: a click in another program''s window titled "' + EditorTitle + '" goes through: ' + R);
    Settle;
    Check(B.FocusTitle = EditorTitle, 'win: it has the keyboard ("' + B.FocusTitle + '")');
    Check(B.FocusProc.Known and (not B.FocusProc.Own), 'win: and is known to be another process''s');
    Check(not CUIsOwnWindow(B.FocusProc, B.FocusTitle), 'win: so it is not one of PasClaw''s own');
    R := Call('screen_type', '{"text":"edited"}');
    CheckHas(R, 'Typed 6 character', 'win: typing into it goes through: ' + R);
    Settle(400);
    Check(EditText(GEdEdit) = 'edited', 'win: and arrived: "' + EditText(GEdEdit) + '"');
    WriteLn('  ok: win: own-window rule: "', EditorTitle, '" (program "', B.FocusProc.Exe,
      '") was clicked and typed into');
    { 3. a browser on a PasClaw page: by its title, as before }
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [ChromeX + 120, ChromeY + 80]));
    CheckHas(R, 'PasClaw''s own windows', 'win: a click on a browser''s PasClaw page is still refused: ' + R);
    Settle;
    { 4. another PasClaw program: by its name }
    R := Call('screen_click', Format('{"x":%d,"y":%d}', [HelpX + 120, HelpY + 70]));
    CheckHas(R, 'PasClaw''s own windows', 'win: a click on another PasClaw program''s window is refused: ' + R);
    Settle;
    WriteLn('  ok: win: own-window rule: chrome.exe titled "PasClaw - Google Chrome" and pasclawhelper.exe are still refused');
    Check(GChromeWin <> GHelpWin, 'win: two windows');

    { a window's own picture, and a move through it }
    R := Call('screen_capture', '{"window":"' + RedId + '"}');
    CheckHas(R, 'window ' + RedId, 'win: a window capture names the window: ' + R);
    Path := ToolImageMarkerPath(R);
    Check(PngSize(Path, W, H) and (Abs(W - RedW) <= 16) and (Abs(H - RedH) <= 16),
      Format('win: the PNG is the window''s size (%dx%d)', [W, H]));
    Check(PngPixel(Path, W div 2, H div 2, PR, PG, PB) and (PR > 200) and (PG < 40) and (PB < 40),
      Format('win: and shows the red window (r=%d g=%d b=%d)', [PR, PG, PB]));
    CheckHas(R, 'Mapping: image pixel (ix, iy) is screen pixel (', 'win: the result states the mapping');
    Check(B.WindowInfo(RedId, Win, Err), 'win: window info: ' + Err);
    R := Call('screen_move', '{"x":10,"y":12}');
    Check(ResultPoint(R, X, Y) and (X = Win.Rect.X + 10) and (Y = Win.Rect.Y + 12),
      'win: a move through the window''s picture: ' + R);
    Check(B.PointerPos(P, Err) and (P.X = Win.Rect.X + 10) and (P.Y = Win.Rect.Y + 12), 'win: the pointer is there');
    WriteLn(Format('  ok: win: a %dx%d capture of window %s, and a move through it lands at (%d, %d)',
      [W, H, RedId, X, Y]));

    { one call: raise the edit window, type, a key, one picture of it }
    R := Call('screen_capture', '{}');
    R := Call('screen_do', '{"actions":[{"do":"raise","window":"' + TargetId + '"},' +
      '{"do":"type","text":"B1"},{"do":"key","keys":"end"},' +
      '{"do":"capture","window":"' + TargetId + '"}]}');
    CheckHas(R, 'All 4 steps done', 'win: the batch ran: ' + R);
    CheckHas(R, 'The foreground window is ' + TargetId + ' "cu-target-win"', 'win: and says which window is in front');
    Check(PngSize(ToolImageMarkerPath(R), W, H) and (Abs(W - TargetW) <= 16) and (Abs(H - TargetH) <= 16),
      Format('win: its one picture is the target window''s (%dx%d)', [W, H]));
    Settle(400);
    Txt := EditText(GTargetEdit);
    Check(Pos('B1', Txt) > 0, 'win: what the batch typed arrived in the window it raised: "' + Txt + '"');
    Check(GetForegroundWindow = GTargetWin, 'win: which is in front');
    WriteLn('  ok: win: screen_do: raise + type + key + capture in one call; "B1" arrived, one ', W, 'x', H, ' picture');
    { keys for a window: brought to the front in the same call }
    R := Call('screen_key', '{"keys":"end","window":"' + ScrollId + '"}');
    CheckHas(R, 'Pressed end', 'win: a key for a window: ' + R);
    Check(GetForegroundWindow = GScrollWin, 'win: the window the key was for is in front');
    WriteLn('  ok: win: screen_key with "window" raised cu-scroll-win first');

    { waiting, here: a still window; one that flickers and comes to rest }
    R := Call('screen_wait', '{"window":"' + RedId + '","stable_ms":400,"timeout_ms":8000}');
    CheckHas(R, 'did not change at all', 'win: a still window is still: ' + R);
    PostMessageW(GRedWin, WM_CU_FLICKER, 0, 0);
    R := Call('screen_wait', '{"window":"' + RedId + '","until":"change","timeout_ms":8000}');
    CheckHas(R, 'changed', 'win: a flicker is a change: ' + R);
    CheckHasNot(R, 'the limit', 'win: seen before the limit');
    R := Call('screen_wait', '{"window":"' + RedId + '","stable_ms":700,"timeout_ms":10000}');
    CheckHas(R, 'stopped changing', 'win: and it comes to rest: ' + R);
    CheckHasNot(R, 'the limit', 'win: before the limit');
    WriteLn('  ok: win: screen_wait: ', R);
    { the flicker has its ticks to finish (a busy machine paints late): the
      window must be red again before the next screenshot looks at it }
    Settle(FlickerTicks * FlickerMs + 800);

    { a window's controls as text (UI Automation), where there is such a thing }
    SendMessageW(GPassEdit, WM_SETTEXT, 0, LPARAM(PWideChar(UnicodeString('hunter2'))));
    R := Call('screen_read', '{"window":"' + TargetId + '"}');
    if Pos('ERROR:', R) = 1 then
      WriteLn('  note: win: screen_read is not usable here: ', R)
    else
    begin
      CheckHas(R, 'The controls of window ' + TargetId, 'win: screen_read: ' + R);
      WriteLn('  ok: win: screen_read (UI Automation) of cu-target-win:');
      WriteLn(R);
      R := Call('screen_read', '{"window":"' + IntToStr(NativeUInt(GPassWin)) + '"}');
      CheckHasNot(R, 'hunter2', 'win: a password box''s value is never read: ' + R);
      WriteLn('  ok: win: screen_read of the password window does not give its value:');
      WriteLn(R);
    end;
    SendMessageW(GPassEdit, WM_SETTEXT, 0, LPARAM(PWideChar(UnicodeString(''))));

    { a scaled capture, and a move through it }
    AppCfg.ComputerUse.MaxImageEdge := SW div 2;
    R := Call('screen_capture', '{}');
    CheckHas(R, Format('Image size: %dx%d', [SW div 2, (SH * (SW div 2)) div SW]), 'win: scaled capture');
    Check(PngSize(ToolImageMarkerPath(R), W, H) and (W = SW div 2), 'win: a scaled PNG');
    Check(PngPixel(ToolImageMarkerPath(R), (RedX + RedW div 2) div 2, (RedY + RedH div 2) div 2, PR, PG, PB) and
      (PR > 200) and (PG < 40) and (PB < 40),
      Format('win: the red window is red in the scaled screenshot (r=%d g=%d b=%d)', [PR, PG, PB]));
    R := Call('screen_move', '{"x":200,"y":150}');
    CheckHas(R, 'Pointer moved', 'win: scaled move: ' + R);
    Check(ResultPoint(R, X, Y), 'win: the move names its screen pixel: ' + R);
    Check(Abs(X - 400) <= 1, 'win: scaled move x is about 400: ' + R);
    Check(B.PointerPos(P, Err), 'win: pointer');
    CheckEqInt(P.X, X, 'win: scaled move x');
    CheckEqInt(P.Y, Y, 'win: scaled move y');
    AppCfg.ComputerUse.MaxImageEdge := 1568;
    WriteLn(Format('  ok: win: a capture scaled to %d wide, and a move through it lands at (%d, %d)', [W, X, Y]));

    { a region: the red window alone }
    R := Call('screen_capture', Format('{"x":%d,"y":%d,"width":100,"height":80}', [RedX + 20, RedY + 40]));
    CheckHas(R, 'Image size: 100x80', 'win: region capture');
    Path := ToolImageMarkerPath(R);
    Check(PngSize(Path, W, H) and (W = 100) and (H = 80), 'win: a 100x80 PNG');
    Check(PngPixel(Path, 50, 40, PR, PG, PB) and (PR > 200) and (PG < 40) and (PB < 40),
      Format('win: the region is the red window (r=%d g=%d b=%d)', [PR, PG, PB]));
    R := Call('screen_move', '{"x":10,"y":10}');
    Check(ResultPoint(R, X, Y) and (X = RedX + 30) and (Y = RedY + 50), 'win: a move through the region: ' + R);
    WriteLn('  ok: win: a 100x80 region capture of the red window, and a move through it at (', X, ', ', Y, ')');

    { a real takeover: another process moves the pointer }
    R := Call('screen_capture', '{}');
    R := Call('screen_move', '{"x":300,"y":700}');
    CheckHas(R, 'Pointer moved', 'win: the agent moves: ' + R);
    MoveFromAnotherProcess(333, 722);
    Check(B.PointerPos(P, Err) and (P.X = 333) and (P.Y = 722),
      Format('win: the other process moved the pointer (it is at %d, %d)', [P.X, P.Y]));
    R := Call('screen_move', '{"x":310,"y":710}');
    CheckHas(R, 'the person took over', 'win: takeover: ' + R);
    CheckHas(R, '(333, 722)', 'win: takeover says where the pointer went');
    Check(B.PointerPos(P, Err), 'win: pointer');
    CheckEqInt(P.X, 333, 'win: the pointer was left where the person put it');
    R := Call('screen_move', '{"x":310,"y":710}');
    CheckHas(R, 'Not done', 'win: still paused');
    Sleep(QuietMs + 80);
    R := Call('screen_move', '{"x":310,"y":710}');
    CheckHas(R, 'Pointer moved', 'win: resumed: ' + R);
    Check(B.PointerPos(P, Err), 'win: pointer');
    CheckEqInt(P.X, 310, 'win: resumed move x');
    WriteLn('  ok: win: a pointer move by another process pauses the agent; it resumes after the quiet period');

    { the deadzone: one pixel is a tremble, forty are a hand }
    MoveFromAnotherProcess(311, 710);
    Check(B.PointerPos(P, Err) and (P.X = 311), 'win: the other process nudged the pointer by one pixel');
    R := Call('screen_move', '{"x":320,"y":720}');
    CheckHas(R, 'Pointer moved', 'win: a 1-pixel nudge does not pause the agent: ' + R);
    MoveFromAnotherProcess(360, 720);
    R := Call('screen_move', '{"x":330,"y":730}');
    CheckHas(R, 'the person took over', 'win: a 40-pixel move does: ' + R);
    CheckHas(R, '(320, 720)', 'win: from where the agent left it');
    Sleep(QuietMs + 80);
    Check(B.PersonInputNow <> stYes, 'win: no key or button reads as held down');
    WriteLn('  ok: win: a 1-pixel nudge is not a takeover; a 40-pixel move is');

    NoRules;
  finally
    Disp := nil;
    FreeAndNil(Reg);
    AppCfg.Free;
  end;
  if GUiThreadId <> 0 then PostThreadMessageW(GUiThreadId, WM_QUIT, 0, 0);
  EndChildren;
  WriteLn('computer_use_win_tests: all passed');
end;

begin
  if (ParamCount >= 3) and (ParamStr(1) = '--move') then
  begin
    SetCursorPos(StrToIntDef(ParamStr(2), 0), StrToIntDef(ParamStr(3), 0));
    Halt(0);
  end;
  if (ParamCount >= 1) and (ParamStr(1) = '--windows') then
  begin
    RunWindows;
    Halt(0);
  end;
  if (ParamCount >= 6) and (ParamStr(1) = '--one') then
  begin
    RunOne(ParamStr(2), StrToIntDef(ParamStr(3), 0), StrToIntDef(ParamStr(4), 0),
      StrToIntDef(ParamStr(5), 300), StrToIntDef(ParamStr(6), 140));
    Halt(0);
  end;
  try
    RunWin;
  except
    on E: Exception do
    begin
      WriteLn('FAIL: exception ' + E.ClassName + ': ' + E.Message);
      EndChildren;
      Halt(1);
    end;
  end;
end.
