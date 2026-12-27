unit PasClaw.Client.Overlay;
(*
  The agent on the screen it works: what the person sees while PasClaw uses
  this computer, drawn with Win32 alone (no FireMonkey), so Studio and the
  FMX Desktop share it as they share the strip (PasClaw.Client.ComputerStrip,
  which owns one of these).

    the pointer  the agent's own, in the accent: a small layered window
                 that never takes the keyboard or a click (WS_EX_LAYERED,
                 TRANSPARENT, TOPMOST, TOOLWINDOW, NOACTIVATE). It glides to
                 the point the agent is about to act at, shortly before the
                 action (PasClaw.ComputerUse.Overlay's CUGlideMs: at most a
                 quarter of a second, a jump when Windows' animations are
                 off); it pulses softly while the turn waits on the model,
                 is grey while the person has the mouse, red when stopped.
    the marks    screen_point's boxes, circles, arrows and labels, and the
                 preview of a click while its question is up: a second
                 layered window the size of the whole desktop, shown only
                 while there are marks, every pixel of it click-through.
    out of the   both, the strip and Studio's mini bar are kept out of
    screenshots  PasClaw's own screenshots: SetWindowDisplayAffinity with
                 WDA_EXCLUDEFROMCAPTURE (Windows 10 2004, build 19041, and
                 later). Older Windows draws such a window BLACK in a
                 capture instead of leaving it out, so there it is not set
                 and the windows are hidden for the moment of a capture
                 (HideOwnForCapture).
    the person   a low-level mouse hook, only while computer use is active:
                 the person's own movement and buttons, told from PasClaw's
                 injected ones by the event's flags (CUMouseIsPersons). It
                 feeds the corner stop (the pointer pushed into a corner of
                 any monitor and held, TCUCornerWatch) and the pause shown
                 on the pointer (TCUInputQuiet).

  Every method is for the main thread (the windows and the hook belong to
  it). Elsewhere than Windows the class does nothing.
*)

interface

uses
  System.SysUtils, System.Classes,
  PasClaw.Platform.Screen,
  PasClaw.ComputerUse.Overlay;

type
  TComputerOverlay = class
  private
    FPtrWnd, FMarkWnd: THandle;
    FPtrSize: Integer;
    FPos, FFrom, FTo: TScreenPoint;
    FHavePos: Boolean;
    FGlideStart: Cardinal;
    FGlideMs: Integer;
    FLook: TCUPointerLook;
    FAlpha: Integer;
    FPtrShown: Boolean;
    FCache: array[TCUPointerLook] of TBytes;
    FMarks: TCUAnnotations;
    FMarksShown: Boolean;
    FOrigin: TScreenPoint;          { the virtual desktop's top-left }
    FBanner: string;
    FBannerUntil: Cardinal;
    FBannerRed: Boolean;
    FActive, FBusy, FAsking, FStopped: Boolean;
    FCorner: TCUCornerWatch;
    FQuiet: TCUInputQuiet;
    FMons: TCUScreenRects;
    FMonsAt: Cardinal;
    FSeenMove: Cardinal;
    FSeenButton: Cardinal;
    FSeenKey: Cardinal;
    FFont: THandle;
    FOnCorner: TProc;
    procedure Make;
    procedure PlacePointer;
    procedure PaintPointer;
    procedure PaintMarks;
    procedure ShowMarksWindow;
    procedure Hook(On: Boolean);
    function NowMs: Int64;
  public
    ShowPointer: Boolean;
    CornerStop: Boolean;
    constructor Create;
    destructor Destroy; override;
    (* What computer use is doing, from the strip: Active, it shows (a
       request is served, or was a moment ago); Busy, one is being served;
       Asking, its question is up; Stopped, Esc Esc or the corner. *)
    procedure SetState(Active, Busy, Asking, Stopped: Boolean);
    { the person's quiet time and deadzone (from the gateway's settings) }
    procedure SetQuiet(QuietMs, MovePx: Integer);
    { The agent is about to act at X, Y: glide there over Ms (0: jump).
      Its marks go: they were for before this. }
    procedure Glide(X, Y, Ms: Integer);
    procedure ShowMarks(const M: TCUMarkArray; Secs: Integer);
    procedure ClearMarks;
    { the preview of a question's click; nil takes it away }
    procedure Preview(const M: TCUMarkArray);
    { "Stopped", on the overlay, for a moment }
    procedure Stopped(const Why: string);
    (* A few times a second (the strip's timer). KeyTick: when the person
       last pressed a key, as the strip's keyboard hook saw it (0: none). *)
    procedure Tick(KeyTick: Cardinal);
    { the pointer pushed into a corner and held: stop }
    property OnCorner: TProc read FOnCorner write FOnCorner;
    { when the person last pressed a mouse button (GetTickCount; 0 none) }
    function PersonButtonTick: Cardinal;
  end;

{ Can a window be kept out of screenshots on this Windows (build 19041+)? }
function CUCaptureExclusion: Boolean;
(* One of PasClaw's own windows that floats over the screen the agent
   works (the overlay, the strip, the mini bar): kept out of screenshots
   where Windows can, and listed for HideOwnForCapture where it cannot.
   On False it is taken off the list. *)
procedure CURegisterOwnWindow(Wnd: THandle; On: Boolean);
(* Where exclusion is not there: hide the listed windows for a capture
   (Hide), and put back the ones hidden (not Hide). Main thread. *)
procedure CUHideOwnForCapture(Hide: Boolean);
{ Windows' "show animations" (SPI_GETCLIENTAREAANIMATION); True elsewhere. }
function CUAnimationsOn: Boolean;

implementation

{$IFDEF MSWINDOWS}
uses
  System.Types, System.Math, Winapi.Windows, Winapi.Messages;

const
  PTR_CLASS = 'PasClawAgentPointer';
  MARK_CLASS = 'PasClawAgentMarks';
  TIMER_GLIDE = 1;
  KEY_COLOR = $00FF00FF;          { BGR magenta: the marks window's see-through }
  ACCENT = $00DD662A;             { BGR of #2A66DD }
  AMBER = $000B9EF5;              { BGR of #F59E0B: a preview, "about to" }
  RED = $002626DC;                { BGR of #DC2626 }
  WHITE = $00FFFFFF;
  INK = $00201A16;
  WDA_EXCLUDEFROMCAPTURE = $11;
  SPI_GETCLIENTAREAANIMATION = $1042;
  LWA_COLORKEY_ = $1;
  ULW_ALPHA_ = $2;
  AC_SRC_OVER_ = 0;
  AC_SRC_ALPHA_ = 1;
  WH_MOUSE_LL_ = 14;

type
  TOvBlend = packed record
    Op, Flags, ConstAlpha, Format: Byte;
  end;
  TOvMouseHook = record
    pt: TPoint;
    mouseData: DWORD;
    flags: DWORD;
    time: DWORD;
    dwExtraInfo: ULONG_PTR;
  end;
  POvMouseHook = ^TOvMouseHook;
  TOvVersion = record
    Size, Major, Minor, Build, PlatformId: DWORD;
    CSD: array[0..127] of WideChar;
  end;
  TSetAffinity = function(Wnd: HWND; Affinity: DWORD): BOOL; stdcall;
  TRtlGetVersion = function(var V: TOvVersion): Integer; stdcall;

function OvUpdateLayeredWindow(Wnd: HWND; hdcDst: HDC; pptDst, psize: Pointer;
  hdcSrc: HDC; pptSrc: Pointer; crKey: COLORREF; pblend: Pointer;
  dwFlags: DWORD): BOOL; stdcall; external user32 name 'UpdateLayeredWindow';
function OvSetLayeredWindowAttributes(Wnd: HWND; crKey: COLORREF; bAlpha: Byte;
  dwFlags: DWORD): BOOL; stdcall; external user32 name 'SetLayeredWindowAttributes';
function OvEnumDisplayMonitors(DC: HDC; lprcClip: Pointer; lpfnEnum: Pointer;
  dwData: LPARAM): BOOL; stdcall; external user32 name 'EnumDisplayMonitors';

var
  GClassDone: Boolean = False;
  GExclusion: Integer = -1;       { -1 not looked yet, 0 no, 1 yes }
  GOwn: array of HWND;
  GHidden: array of HWND;
  { the mouse hook, while an overlay is active (there is one) }
  GMouseHook: HHOOK = 0;
  GMovePt: TPoint;
  GMoveTick: Cardinal = 0;
  GLastMovePersons: Boolean = False;
  GButtonTick: Cardinal = 0;
  GTickLast: Cardinal = 0;
  GTickHigh: Int64 = 0;

function CUCaptureExclusion: Boolean;
var
  Get: TRtlGetVersion;
  V: TOvVersion;
begin
  if GExclusion < 0 then
  begin
    GExclusion := 0;
    @Get := GetProcAddress(GetModuleHandle('ntdll.dll'), 'RtlGetVersion');
    if Assigned(Get) then
    begin
      FillChar(V, SizeOf(V), 0);
      V.Size := SizeOf(V);
      if (Get(V) = 0) and ((V.Major > 10) or ((V.Major = 10) and (V.Build >= 19041))) and
         (GetProcAddress(GetModuleHandle(user32), 'SetWindowDisplayAffinity') <> nil) then
        GExclusion := 1;
    end;
  end;
  Result := GExclusion = 1;
end;

procedure CURegisterOwnWindow(Wnd: THandle; On: Boolean);
var
  I, N: Integer;
  SetAff: TSetAffinity;
begin
  if Wnd = 0 then Exit;
  N := 0;
  for I := 0 to High(GOwn) do
    if GOwn[I] <> HWND(Wnd) then
    begin
      GOwn[N] := GOwn[I];
      Inc(N);
    end;
  SetLength(GOwn, N);
  if not On then Exit;
  SetLength(GOwn, N + 1);
  GOwn[N] := HWND(Wnd);
  if CUCaptureExclusion then
  begin
    @SetAff := GetProcAddress(GetModuleHandle(user32), 'SetWindowDisplayAffinity');
    if Assigned(SetAff) then SetAff(HWND(Wnd), WDA_EXCLUDEFROMCAPTURE);
  end;
end;

procedure CUHideOwnForCapture(Hide: Boolean);
var
  I: Integer;
begin
  if Hide then
  begin
    SetLength(GHidden, 0);
    for I := 0 to High(GOwn) do
      if IsWindow(GOwn[I]) and IsWindowVisible(GOwn[I]) then
      begin
        ShowWindow(GOwn[I], SW_HIDE);
        SetLength(GHidden, Length(GHidden) + 1);
        GHidden[High(GHidden)] := GOwn[I];
      end;
  end
  else
  begin
    for I := 0 to High(GHidden) do
      if IsWindow(GHidden[I]) then
        ShowWindow(GHidden[I], SW_SHOWNOACTIVATE);
    SetLength(GHidden, 0);
  end;
end;

function CUAnimationsOn: Boolean;
var
  On: BOOL;
begin
  On := True;
  if not SystemParametersInfo(SPI_GETCLIENTAREAANIMATION, 0, @On, 0) then
    On := True;
  Result := On;
end;

function OvMouseProc(Code: Integer; WParam: WPARAM; LParam: LPARAM): LRESULT; stdcall;
var
  M: POvMouseHook;
  Persons: Boolean;
begin
  (* Notes and passes on; nothing is decided here, where the whole
     system's mouse waits. *)
  if Code = HC_ACTION then
  begin
    M := POvMouseHook(LParam);
    Persons := CUMouseIsPersons(M.flags);
    case UINT(WParam) of
      WM_MOUSEMOVE:
        begin
          GLastMovePersons := Persons;
          if Persons then
          begin
            GMovePt := M.pt;
            GMoveTick := GetTickCount;
          end;
        end;
      WM_LBUTTONDOWN, WM_RBUTTONDOWN, WM_MBUTTONDOWN,
      $020B { WM_XBUTTONDOWN }, WM_MOUSEWHEEL, $020E { WM_MOUSEHWHEEL }:
        if Persons then GButtonTick := GetTickCount;
    end;
  end;
  Result := CallNextHookEx(GMouseHook, Code, WParam, LParam);
end;

function MonEnum(Mon: THandle; DC: HDC; R: Pointer; Data: LPARAM): BOOL; stdcall;
var
  L: ^TCUScreenRects;
  Rc: TRect;
begin
  L := Pointer(Data);
  Rc := PRect(R)^;
  SetLength(L^, Length(L^) + 1);
  L^[High(L^)].X := Rc.Left;
  L^[High(L^)].Y := Rc.Top;
  L^[High(L^)].W := Rc.Right - Rc.Left;
  L^[High(L^)].H := Rc.Bottom - Rc.Top;
  Result := True;
end;

function OverlayWndProc(Wnd: HWND; Msg: UINT; WParam: WPARAM; LParam: LPARAM): LRESULT; stdcall;
var
  O: TComputerOverlay;
  PS: TPaintStruct;
begin
  O := TComputerOverlay(GetWindowLongPtr(Wnd, GWLP_USERDATA));
  case Msg of
    WM_MOUSEACTIVATE:
      Exit(MA_NOACTIVATE);
    WM_NCHITTEST:
      Exit(HTTRANSPARENT);
    WM_ERASEBKGND:
      Exit(1);
    WM_PAINT:
      if (O <> nil) and (HWND(O.FMarkWnd) = Wnd) then
      begin
        O.PaintMarks;
        Exit(0);
      end
      else
      begin
        BeginPaint(Wnd, PS);
        EndPaint(Wnd, PS);
        Exit(0);
      end;
    WM_TIMER:
      if (O <> nil) and (WParam = TIMER_GLIDE) then
      begin
        O.PlacePointer;
        Exit(0);
      end;
  end;
  Result := DefWindowProc(Wnd, Msg, WParam, LParam);
end;

{ ---- TComputerOverlay ---- }

constructor TComputerOverlay.Create;
begin
  inherited Create;
  ShowPointer := True;
  CornerStop := True;
  FPtrSize := 32;
  FAlpha := 255;
  FMarks := TCUAnnotations.Create;
  FCorner := TCUCornerWatch.Create;
  FQuiet := TCUInputQuiet.Create;
  FFont := CreateFont(-14, 0, 0, 0, FW_SEMIBOLD, 0, 0, 0, DEFAULT_CHARSET,
    OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, DEFAULT_QUALITY, DEFAULT_PITCH, 'Segoe UI');
  Make;
end;

destructor TComputerOverlay.Destroy;
begin
  Hook(False);
  if FPtrWnd <> 0 then
  begin
    KillTimer(HWND(FPtrWnd), TIMER_GLIDE);
    CURegisterOwnWindow(FPtrWnd, False);
    SetWindowLongPtr(HWND(FPtrWnd), GWLP_USERDATA, 0);
    DestroyWindow(HWND(FPtrWnd));
  end;
  if FMarkWnd <> 0 then
  begin
    CURegisterOwnWindow(FMarkWnd, False);
    SetWindowLongPtr(HWND(FMarkWnd), GWLP_USERDATA, 0);
    DestroyWindow(HWND(FMarkWnd));
  end;
  DeleteObject(FFont);
  FQuiet.Free;
  FCorner.Free;
  FMarks.Free;
  inherited Destroy;
end;

procedure TComputerOverlay.Make;
const
  EX = WS_EX_LAYERED or WS_EX_TRANSPARENT or WS_EX_TOPMOST or WS_EX_TOOLWINDOW or
       WS_EX_NOACTIVATE;
var
  WC: TWndClassEx;
  DC: HDC;
begin
  if not GClassDone then
  begin
    FillChar(WC, SizeOf(WC), 0);
    WC.cbSize := SizeOf(WC);
    WC.lpfnWndProc := @OverlayWndProc;
    WC.hInstance := HInstance;
    WC.lpszClassName := PTR_CLASS;
    Winapi.Windows.RegisterClassEx(WC);
    WC.lpszClassName := MARK_CLASS;
    Winapi.Windows.RegisterClassEx(WC);
    GClassDone := True;
  end;
  { the pointer at the screen's own scale }
  DC := GetDC(0);
  if DC <> 0 then
  begin
    FPtrSize := MulDiv(32, GetDeviceCaps(DC, LOGPIXELSX), 96);
    ReleaseDC(0, DC);
  end;
  if FPtrSize < 24 then FPtrSize := 24;
  { no title: not one of the windows screen_windows lists }
  FPtrWnd := CreateWindowEx(EX, PTR_CLASS, '', WS_POPUP, 0, 0, FPtrSize, FPtrSize,
    0, 0, HInstance, nil);
  FMarkWnd := CreateWindowEx(EX, MARK_CLASS, '', WS_POPUP, 0, 0, 10, 10,
    0, 0, HInstance, nil);
  if FPtrWnd <> 0 then
  begin
    SetWindowLongPtr(HWND(FPtrWnd), GWLP_USERDATA, LONG_PTR(Self));
    CURegisterOwnWindow(FPtrWnd, True);
  end;
  if FMarkWnd <> 0 then
  begin
    SetWindowLongPtr(HWND(FMarkWnd), GWLP_USERDATA, LONG_PTR(Self));
    OvSetLayeredWindowAttributes(HWND(FMarkWnd), KEY_COLOR, 255, LWA_COLORKEY_);
    CURegisterOwnWindow(FMarkWnd, True);
  end;
end;

(* GetTickCount carried past its wrap at 49.7 days: GetTickCount64 is not
   in Windows XP's kernel32, which the Win32 build still loads on. Main
   thread only (the timer's), so the two words need no lock. *)
function TComputerOverlay.NowMs: Int64;
var
  T: Cardinal;
begin
  T := GetTickCount;
  if T < GTickLast then Inc(GTickHigh);
  GTickLast := T;
  Result := (GTickHigh shl 32) or Int64(T);
end;

function TComputerOverlay.PersonButtonTick: Cardinal;
begin
  Result := GButtonTick;
end;

procedure TComputerOverlay.Hook(On: Boolean);
begin
  if On and (GMouseHook = 0) then
  begin
    GLastMovePersons := False;
    GMouseHook := SetWindowsHookEx(WH_MOUSE_LL_, @OvMouseProc, HInstance, 0);
  end
  else if (not On) and (GMouseHook <> 0) then
  begin
    UnhookWindowsHookEx(GMouseHook);
    GMouseHook := 0;
  end;
end;

procedure TComputerOverlay.SetQuiet(QuietMs, MovePx: Integer);
begin
  FQuiet.QuietMs := QuietMs;
  FQuiet.MovePx := MovePx;
end;

procedure TComputerOverlay.SetState(Active, Busy, Asking, Stopped: Boolean);
var
  P: TPoint;
begin
  if Active and not FActive then
  begin
    FCorner.Reset;
    { where the agent's pointer starts: where the real one is }
    if (not FHavePos) and GetCursorPos(P) then
    begin
      FPos.X := P.X;
      FPos.Y := P.Y;
      FTo := FPos;
      FHavePos := True;
      FQuiet.AgentAt(FPos);
    end;
  end;
  FActive := Active;
  FBusy := Busy;
  FAsking := Asking;
  FStopped := Stopped;
  Hook(FActive);
  if not FActive then
  begin
    FMarks.Clear;
    FBanner := '';
    FHavePos := False;
    ShowMarksWindow;
  end;
  PlacePointer;
end;

procedure TComputerOverlay.Glide(X, Y, Ms: Integer);
begin
  FMarks.ClearAgent;
  ShowMarksWindow;
  if not FHavePos then
  begin
    FPos.X := X;
    FPos.Y := Y;
    FHavePos := True;
  end;
  FFrom := FPos;
  FTo.X := X;
  FTo.Y := Y;
  FGlideMs := Ms;
  FGlideStart := GetTickCount;
  { the person's movement is measured from where the agent puts it }
  FQuiet.AgentAt(FTo);
  if (Ms > 0) and (FPtrWnd <> 0) then
    SetTimer(HWND(FPtrWnd), TIMER_GLIDE, 15, nil);
  PlacePointer;
end;

procedure TComputerOverlay.ShowMarks(const M: TCUMarkArray; Secs: Integer);
begin
  FMarks.Show(M, Secs, NowMs);
  ShowMarksWindow;
end;

procedure TComputerOverlay.ClearMarks;
begin
  FMarks.ClearAgent;
  ShowMarksWindow;
end;

procedure TComputerOverlay.Preview(const M: TCUMarkArray);
var
  P: TScreenPoint;
begin
  FMarks.Preview(M);
  ShowMarksWindow;
  { the agent's pointer on the spot the click would land }
  if Length(M) > 0 then
  begin
    P.X := M[0].X;
    P.Y := M[0].Y;
    Glide(P.X, P.Y, CUGlideMs(FPos, P, CUAnimationsOn));
  end;
end;

procedure TComputerOverlay.Stopped(const Why: string);
begin
  FBanner := 'Stopped';
  if Why <> '' then FBanner := FBanner + ': ' + Why;
  FBannerRed := True;
  FBannerUntil := GetTickCount + CUStoppedShowMs;
  FMarks.Clear;
  ShowMarksWindow;
  PlacePointer;
end;

procedure TComputerOverlay.ShowMarksWindow;
var
  X, Y, W, H: Integer;
  Want: Boolean;
begin
  if FMarkWnd = 0 then Exit;
  Want := FActive and ((FMarks.Count > 0) or (FBanner <> ''));
  if Want then
  begin
    X := GetSystemMetrics(SM_XVIRTUALSCREEN);
    Y := GetSystemMetrics(SM_YVIRTUALSCREEN);
    W := GetSystemMetrics(SM_CXVIRTUALSCREEN);
    H := GetSystemMetrics(SM_CYVIRTUALSCREEN);
    FOrigin.X := X;
    FOrigin.Y := Y;
    SetWindowPos(HWND(FMarkWnd), HWND_TOPMOST, X, Y, W, H,
      SWP_NOACTIVATE or SWP_SHOWWINDOW);
    InvalidateRect(HWND(FMarkWnd), nil, False);
    FMarksShown := True;
  end
  else if FMarksShown then
  begin
    ShowWindow(HWND(FMarkWnd), SW_HIDE);
    FMarksShown := False;
  end;
end;

procedure TComputerOverlay.PaintPointer;
var
  BI: TBitmapInfo;
  Bits: Pointer;
  DIB: HBITMAP;
  ScreenDC, MemDC: HDC;
  Old: HGDIOBJ;
  Size: TSize;
  Src, Dst: TPoint;
  Blend: TOvBlend;
begin
  if FPtrWnd = 0 then Exit;
  if Length(FCache[FLook]) = 0 then
    CURenderPointer(FPtrSize, FLook, 255, FCache[FLook]);
  FillChar(BI, SizeOf(BI), 0);
  BI.bmiHeader.biSize := SizeOf(TBitmapInfoHeader);
  BI.bmiHeader.biWidth := FPtrSize;
  BI.bmiHeader.biHeight := -FPtrSize;      { top-down, as the picture is }
  BI.bmiHeader.biPlanes := 1;
  BI.bmiHeader.biBitCount := 32;
  BI.bmiHeader.biCompression := BI_RGB;
  ScreenDC := GetDC(0);
  MemDC := CreateCompatibleDC(ScreenDC);
  Bits := nil;
  DIB := CreateDIBSection(MemDC, BI, DIB_RGB_COLORS, Bits, 0, 0);
  if (DIB <> 0) and (Bits <> nil) then
  begin
    Move(FCache[FLook][0], Bits^, Length(FCache[FLook]));
    Old := SelectObject(MemDC, DIB);
    Size.cx := FPtrSize;
    Size.cy := FPtrSize;
    Src.X := 0;
    Src.Y := 0;
    { the tip is the picture's pixel (1, 1): the window sits so the tip is
      on the point, and the point's own pixel is a clear one of it }
    Dst.X := FPos.X - 1;
    Dst.Y := FPos.Y - 1;
    Blend.Op := AC_SRC_OVER_;
    Blend.Flags := 0;
    Blend.ConstAlpha := Byte(FAlpha);
    Blend.Format := AC_SRC_ALPHA_;
    OvUpdateLayeredWindow(HWND(FPtrWnd), ScreenDC, @Dst, @Size, MemDC, @Src, 0,
      @Blend, ULW_ALPHA_);
    SelectObject(MemDC, Old);
    DeleteObject(DIB);
  end;
  DeleteDC(MemDC);
  ReleaseDC(0, ScreenDC);
end;

procedure TComputerOverlay.PlacePointer;
var
  Elapsed: Integer;
  Want: Boolean;
  Look: TCUPointerLook;
  Alpha: Integer;
begin
  if FPtrWnd = 0 then Exit;
  if FGlideMs > 0 then
  begin
    Elapsed := Integer(GetTickCount - FGlideStart);
    FPos := CUGlideAt(FFrom, FTo, Elapsed, FGlideMs);
    if Elapsed >= FGlideMs then
    begin
      FGlideMs := 0;
      KillTimer(HWND(FPtrWnd), TIMER_GLIDE);
    end;
  end
  else if FHavePos then
    FPos := FTo;
  Want := FActive and ShowPointer and FHavePos;
  if not Want then
  begin
    if FPtrShown then ShowWindow(HWND(FPtrWnd), SW_HIDE);
    FPtrShown := False;
    Exit;
  end;
  if FStopped or (FBannerRed and (FBanner <> '')) then Look := plStopped
  else if FQuiet.Paused(NowMs) then Look := plPaused
  else if FBusy or FAsking or (FGlideMs > 0) then Look := plAct
  else Look := plThink;
  if Look = plThink then Alpha := CUThinkAlpha(NowMs, CUAnimationsOn)
  else Alpha := 255;
  FLook := Look;
  FAlpha := Alpha;
  PaintPointer;
  if not FPtrShown then
  begin
    SetWindowPos(HWND(FPtrWnd), HWND_TOPMOST, 0, 0, 0, 0,
      SWP_NOMOVE or SWP_NOSIZE or SWP_NOACTIVATE or SWP_SHOWWINDOW);
    FPtrShown := True;
  end;
end;

procedure TComputerOverlay.Tick(KeyTick: Cardinal);
var
  Cur: TPoint;
  P: TScreenPoint;
  Persons: Boolean;
  T: Cardinal;
begin
  if not FActive then Exit;
  T := GetTickCount;
  { marks that have run out, and a banner }
  if FMarks.Expire(NowMs) then ShowMarksWindow;
  if (FBanner <> '') and (Integer(T - FBannerUntil) >= 0) then
  begin
    FBanner := '';
    FBannerRed := False;
    ShowMarksWindow;
  end;
  { the person: their movement past the deadzone, a button, a key }
  if (GMouseHook <> 0) and (GMoveTick <> FSeenMove) then
  begin
    FSeenMove := GMoveTick;
    P.X := GMovePt.X;
    P.Y := GMovePt.Y;
    FQuiet.Moved(P, NowMs);
  end;
  if (GButtonTick <> 0) and (GButtonTick <> FSeenButton) then
  begin
    FSeenButton := GButtonTick;
    FQuiet.Pressed(NowMs);
  end;
  if (KeyTick <> 0) and (KeyTick <> FSeenKey) then
  begin
    FSeenKey := KeyTick;
    FQuiet.Pressed(NowMs);
  end;
  (* The corner stop: the pointer where the PERSON last put it (the hook
     saw their move, and nothing of PasClaw's since), in a corner the
     pointer cannot go past, held. Without the hook there is no telling
     whose the pointer is, and no corner stop. *)
  if CornerStop and (GMouseHook <> 0) and GetCursorPos(Cur) then
  begin
    if (Length(FMons) = 0) or (Integer(T - FMonsAt) >= 1000) then
    begin
      SetLength(FMons, 0);
      OvEnumDisplayMonitors(0, nil, @MonEnum, LPARAM(@FMons));
      FMonsAt := T;
    end;
    Persons := GLastMovePersons and (Abs(Cur.X - GMovePt.X) <= 2) and
               (Abs(Cur.Y - GMovePt.Y) <= 2);
    P.X := Cur.X;
    P.Y := Cur.Y;
    if FCorner.Feed(P, Persons, FMons, NowMs) and Assigned(FOnCorner) then
      FOnCorner();
  end;
  if FGlideMs = 0 then PlacePointer;
end;

procedure TComputerOverlay.PaintMarks;
var
  PS: TPaintStruct;
  DC: HDC;
  R: TRect;
  Br: HBRUSH;
  M: TCUMarkArray;
  I: Integer;

  function SX(X: Integer): Integer;
  begin
    Result := X - FOrigin.X;
  end;

  function SY(Y: Integer): Integer;
  begin
    Result := Y - FOrigin.Y;
  end;

  (* A short text on a rounded tag: Fill behind, Ink for the words. The
     words are on the tag's own colour, never on the see-through one. *)
  procedure Tag(X, Y: Integer; const Text: string; Fill, Ink: COLORREF);
  var
    TR: TRect;
    B: HBRUSH;
    Pn: HPEN;
    OldB, OldP: HGDIOBJ;
  begin
    if Text = '' then Exit;
    TR := Rect(0, 0, 520, 0);
    SelectObject(DC, FFont);
    DrawText(DC, PChar(Text), -1, TR, DT_CALCRECT or DT_SINGLELINE or DT_NOPREFIX);
    OffsetRect(TR, X + 10, Y + 5);
    B := CreateSolidBrush(Fill);
    Pn := CreatePen(PS_SOLID, 1, Fill);
    OldB := SelectObject(DC, B);
    OldP := SelectObject(DC, Pn);
    RoundRect(DC, TR.Left - 10, TR.Top - 5, TR.Right + 10, TR.Bottom + 5, 10, 10);
    SelectObject(DC, OldB);
    SelectObject(DC, OldP);
    DeleteObject(B);
    DeleteObject(Pn);
    SetBkMode(DC, TRANSPARENT);
    SetTextColor(DC, Ink);
    DrawText(DC, PChar(Text), -1, TR, DT_SINGLELINE or DT_NOPREFIX or DT_END_ELLIPSIS);
  end;

  procedure Outline(const Mk: TCUMark; Color: COLORREF);
  var
    Pn: HPEN;
    OldP, OldB: HGDIOBJ;
    Tail: TScreenPoint;
    Scr: TScreenRect;
    A, L, HW: Double;
    Head: array[0..2] of TPoint;
    B: HBRUSH;
    TX, TY: Integer;
  begin
    Pn := CreatePen(PS_SOLID, 4, Color);
    OldP := SelectObject(DC, Pn);
    OldB := SelectObject(DC, GetStockObject(NULL_BRUSH));
    case Mk.Kind of
      mkBox:
        begin
          RoundRect(DC, SX(Mk.X) - 4, SY(Mk.Y) - 4, SX(Mk.X + Mk.W) + 4, SY(Mk.Y + Mk.H) + 4, 12, 12);
          Tag(SX(Mk.X) - 4, SY(Mk.Y + Mk.H) + 10, Mk.Text, Color, WHITE);
        end;
      mkCircle:
        begin
          Ellipse(DC, SX(Mk.X) - 8, SY(Mk.Y) - 8, SX(Mk.X + Mk.W) + 8, SY(Mk.Y + Mk.H) + 8);
          Tag(SX(Mk.X), SY(Mk.Y + Mk.H) + 14, Mk.Text, Color, WHITE);
        end;
      mkArrow:
        begin
          Scr.X := FOrigin.X;
          Scr.Y := FOrigin.Y;
          Scr.W := GetSystemMetrics(SM_CXVIRTUALSCREEN);
          Scr.H := GetSystemMetrics(SM_CYVIRTUALSCREEN);
          Tail := CUArrowTail(Mk, Scr);
          A := ArcTan2(Mk.Y - Tail.Y, Mk.X - Tail.X);
          L := 18;
          HW := 0.45;
          { the shaft stops short of the point, where the head is }
          TX := Mk.X - Round(Cos(A) * L * 0.8);
          TY := Mk.Y - Round(Sin(A) * L * 0.8);
          MoveToEx(DC, SX(Tail.X), SY(Tail.Y), nil);
          LineTo(DC, SX(TX), SY(TY));
          Head[0] := Point(SX(Mk.X), SY(Mk.Y));
          Head[1] := Point(SX(Mk.X - Round(L * Cos(A - HW))), SY(Mk.Y - Round(L * Sin(A - HW))));
          Head[2] := Point(SX(Mk.X - Round(L * Cos(A + HW))), SY(Mk.Y - Round(L * Sin(A + HW))));
          B := CreateSolidBrush(Color);
          SelectObject(DC, B);
          Polygon(DC, Head, 3);
          SelectObject(DC, GetStockObject(NULL_BRUSH));
          DeleteObject(B);
          Tag(SX(Tail.X) - 10, SY(Tail.Y) + 8, Mk.Text, Color, WHITE);
        end;
      mkTarget:
        begin
          Ellipse(DC, SX(Mk.X) - 22, SY(Mk.Y) - 22, SX(Mk.X) + 22, SY(Mk.Y) + 22);
          SelectObject(DC, OldP);
          DeleteObject(Pn);
          Pn := CreatePen(PS_SOLID, 2, Color);
          SelectObject(DC, Pn);
          MoveToEx(DC, SX(Mk.X) - 30, SY(Mk.Y), nil);
          LineTo(DC, SX(Mk.X) - 12, SY(Mk.Y));
          MoveToEx(DC, SX(Mk.X) + 12, SY(Mk.Y), nil);
          LineTo(DC, SX(Mk.X) + 30, SY(Mk.Y));
          MoveToEx(DC, SX(Mk.X), SY(Mk.Y) - 30, nil);
          LineTo(DC, SX(Mk.X), SY(Mk.Y) - 12);
          MoveToEx(DC, SX(Mk.X), SY(Mk.Y) + 12, nil);
          LineTo(DC, SX(Mk.X), SY(Mk.Y) + 30);
          Tag(SX(Mk.X) + 30, SY(Mk.Y) + 16, Mk.Text, Color, INK);
        end;
      mkLabel:
        Tag(SX(Mk.X), SY(Mk.Y), Mk.Text, Color, WHITE);
    end;
    SelectObject(DC, OldB);
    SelectObject(DC, OldP);
    DeleteObject(Pn);
  end;

begin
  DC := BeginPaint(HWND(FMarkWnd), PS);
  try
    GetClientRect(HWND(FMarkWnd), R);
    Br := CreateSolidBrush(KEY_COLOR);
    FillRect(DC, R, Br);
    DeleteObject(Br);
    M := FMarks.Live;
    for I := 0 to High(M) do
      if M[I].Kind = mkTarget then Outline(M[I], AMBER)
      else Outline(M[I], ACCENT);
    if FBanner <> '' then
    begin
      if FHavePos then
        Tag(SX(FPos.X) + 24, SY(FPos.Y) + 24, FBanner, RED, WHITE)
      else
        Tag(40, 40, FBanner, RED, WHITE);
    end;
  finally
    EndPaint(HWND(FMarkWnd), PS);
  end;
end;

{$ELSE}

{ ---- not Windows: nothing to draw with ---- }

constructor TComputerOverlay.Create;
begin
  inherited Create;
  ShowPointer := True;
  CornerStop := True;
end;

destructor TComputerOverlay.Destroy;
begin
  inherited Destroy;
end;

procedure TComputerOverlay.Make; begin end;
procedure TComputerOverlay.PlacePointer; begin end;
procedure TComputerOverlay.PaintPointer; begin end;
procedure TComputerOverlay.PaintMarks; begin end;
procedure TComputerOverlay.ShowMarksWindow; begin end;
procedure TComputerOverlay.Hook(On: Boolean); begin end;
function TComputerOverlay.NowMs: Int64; begin Result := 0; end;
procedure TComputerOverlay.SetState(Active, Busy, Asking, Stopped: Boolean); begin end;
procedure TComputerOverlay.SetQuiet(QuietMs, MovePx: Integer); begin end;
procedure TComputerOverlay.Glide(X, Y, Ms: Integer); begin end;
procedure TComputerOverlay.ShowMarks(const M: TCUMarkArray; Secs: Integer); begin end;
procedure TComputerOverlay.ClearMarks; begin end;
procedure TComputerOverlay.Preview(const M: TCUMarkArray); begin end;
procedure TComputerOverlay.Stopped(const Why: string); begin end;
procedure TComputerOverlay.Tick(KeyTick: Cardinal); begin end;
function TComputerOverlay.PersonButtonTick: Cardinal; begin Result := 0; end;

function CUCaptureExclusion: Boolean;
begin
  Result := False;
end;

procedure CURegisterOwnWindow(Wnd: THandle; On: Boolean);
begin
end;

procedure CUHideOwnForCapture(Hide: Boolean);
begin
end;

function CUAnimationsOn: Boolean;
begin
  Result := True;
end;

{$ENDIF}

end.
