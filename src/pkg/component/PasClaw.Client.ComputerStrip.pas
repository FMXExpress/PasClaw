unit PasClaw.Client.ComputerStrip;
(*
  "Let PasClaw use this computer": a client (Studio, the FMX Desktop)
  offers the computer it runs on to the gateway's screen_* tools, so an
  agent whose PasClaw runs on another machine sees and works THIS one.

  The work is PasClaw.Client.Computer (the event feed, the requests, the
  floors and the takeover pause through PasClaw.ComputerUse.Act). This
  unit is what the person here sees, the same in every client: it is
  drawn with Win32 alone (no FireMonkey, no style book), so Studio and
  the Desktop share it as it is. It was studio/PasclawComputer.pas, which
  is now a name for it (TStudioComputer).

    the strip  a small always-on-top bar, red-bordered, at the bottom of
               the screen, shown while the agent is using the computer:
               "PasClaw is using this computer -- move the mouse to pause,
               Esc Esc to stop". It never takes the keyboard (it does not
               activate), so the window the agent types into keeps it.
               Its title says PasClaw, so the agent's own floor refuses a
               click or a key on it -- it cannot answer its own question.
    the ask    the question, in the strip: Allow once / Allow for this
               chat / Deny. Nobody answering in 120 s is a no.
    Esc Esc    Escape pressed twice within a second while the strip shows
               (and the agent is not typing itself): the turn using the
               computer gets nothing more from it, a question that is up
               is answered no -- one on its way to the strip is not drawn
               -- and OnStop lets the form stop its own chat.
               Seen by a low-level keyboard hook, installed only while the
               strip shows, so a quick double tap is not missed between
               two polls; the hook knows the person's keys from the
               agent's, so a press right after the agent typed counts.
               Polled with GetAsyncKeyState if the hook cannot be
               installed, and then a press while the agent types is not
               counted. Before the strip shows there is nothing here to
               hear a key: the form stops its own chat and says so with
               StopConversation, and the turn's requests are refused.

  Windows only for now: the strip is Win32, and so is the screen backend
  the clients have been tried with. Elsewhere Supported is False and the
  switch says so.

  Listen: the host's one event-feed connection, whatever the switch says
  (and on every operating system): with a listener set, the feed runs
  with the computer off too, offering nothing (PasClaw.Client.Computer).
  Studio hears the questions of background jobs on it.

  The overlay: the agent's own pointer, its marks (screen_point), the
  preview of a click while its question is up, and the corner stop -- the
  pointer pushed into a corner of any screen and held there stops the turn
  as Esc Esc does -- are PasClaw.Client.Overlay, which this owns and keeps
  in step with the strip. The strip and the overlay are kept out of
  PasClaw's own screenshots (CURegisterOwnWindow).

  Two clients on one computer (Studio and the Desktop, both with the
  switch on): each has its own strip and its own offer; the gateway uses
  the one that offered last (PasClaw.Desktop.Events' DesktopComputerClient)
  and falls back to the other when that one goes.
*)

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs,
  PasClaw.Platform.Screen,
  PasClaw.ComputerUse.Overlay,
  PasClaw.Client.Overlay,
  PasClaw.Client.Computer;

type
  TClientComputer = class(TComputerHost)
  private
    FAppName: string;
    FClient: TComputerClient;
    FStrip: TObject;
    FAskGone: TEvent;     { set once the question is off the screen }
    FUse, FControl: Boolean;
    FBaseURL, FToken: string;
    FOnState: TProc<string>;
    FOnStop: TProc<string>;
    FListening: Boolean;
    FOverlay: TComputerOverlay;   { main thread }
    FCapDone: TEvent;             { a capture's hiding, done }
    FStopReason: string;
    { the worker's own: where the agent's pointer was last sent }
    FAimFrom: TScreenPoint;
    FHaveAim: Boolean;
    FShowPointer: Boolean;
    procedure StripAnswer(Kind: TComputerAnswerKind);
    procedure StripEscEsc;
    procedure SyncOverlay;
    procedure TickOverlay;
    (* Esc Esc, the corner: the turn using this computer gets nothing more
       from it, "Stopped" on the strip and the overlay, OnStop. Main thread. *)
    procedure EmergencyStop(const Why: string);
  public
    { AppName: the program, for what it says of itself ("Studio") }
    constructor Create(const AAppName: string = 'Studio');
    destructor Destroy; override;
    { Off, look, or look and act, against this gateway. Main thread. }
    procedure Apply(const BaseURL, Token: string; Use, Control: Boolean);
    (* Every feed event, and the feed coming up or dropping, from the next
       Apply on: the feed then runs with the computer off, and where the
       computer cannot be offered at all. Called on the feed's thread: the
       host marshals. Set once, before Apply. *)
    procedure Listen(OnEvent: TComputerFeedEvent; OnLink: TComputerFeedLink);
    class function Supported: Boolean;
    { What is offered now: off, look, or look and act. }
    function Level: TComputerLevel;
    { Is the agent at work on this computer, or its question up? }
    function Showing: Boolean;
    { the connection's state, for Settings: called on the main thread }
    property OnState: TProc<string> read FOnState write FOnState;
    { Esc Esc, or the corner: the run that was stopped. Main thread. }
    property OnStop: TProc<string> read FOnStop write FOnStop;
    { how the last stop came ("Esc pressed twice", "the pointer pushed
      into a corner of the screen"), for the client to say }
    property StopReason: string read FStopReason;
    (* The form stopped its own chat on Conv (a session id), perhaps
       before the turn asked this computer for anything: the turn gets
       nothing from this computer, now or when its first request arrives,
       and no question (TComputerClient.StopConversation). TurnOver:
       that turn's stream has ended. TurnBegun: the form sends the
       conversation's next turn. Main thread. *)
    procedure StopConversation(const Conv: string);
    procedure TurnOver(const Conv: string);
    procedure TurnBegun(const Conv: string);
    procedure ShowAsk(const Question: string); override;
    procedure HideAsk; override;
    procedure Busy(Active: Boolean; const Doing: string); override;
    procedure State(const Text: string; Connected: Boolean); override;
    function PersonKeyAgeMs: Int64; override;
    procedure Options(ShowPointer, CornerStop: Boolean; QuietMs, TakeoverPx: Integer); override;
    function Aim(X, Y: Integer): Integer; override;
    procedure Capturing(On: Boolean); override;
    function Annotate(const Marks: TCUMarkArray; Secs: Integer; Clear: Boolean;
      out Msg: string): Boolean; override;
    procedure Preview(const Marks: TCUMarkArray); override;
  end;

const
  StopByEscEsc  = 'Esc pressed twice';
  StopByCorner  = 'the pointer was pushed into a corner of the screen';

implementation

{$IFDEF MSWINDOWS}
uses
  System.Types, Winapi.Windows, Winapi.Messages;

const
  STRIP_CLASS = 'PasClawComputerStrip';
  STRIP_W = 760;
  STRIP_H_WORK = 40;
  STRIP_H_ASK = 104;
  STRIP_H_ASK_MAX = 320;  { a batch's question lists its steps }
  ASK_FOOT = 46;          { the buttons' row, under the question }
  BORDER = 3;
  TIMER_ID = 1;
  LINGER_MS = 15000;     { the strip stays this long after the last request }
  WM_STRIP_ESC = WM_APP + 77;   { from the keyboard hook: Escape went down }

type
  TStripMode = (smHidden, smWorking, smAsking, smStopped);

  { the low-level keyboard hook's record (WinUser.h KBDLLHOOKSTRUCT) }
  TStripKbdHook = record
    vkCode: DWORD;
    scanCode: DWORD;
    flags: DWORD;
    time: DWORD;
    dwExtraInfo: ULONG_PTR;
  end;
  PStripKbdHook = ^TStripKbdHook;

  TComputerStrip = class
  private
    FWnd: HWND;
    FFont, FBold: HFONT;
    FMode: TStripMode;
    FQuestion: string;
    FDoing: string;
    FWhy: string;
    FBusy: Integer;
    FHideAt: Cardinal;
    FEscDown: Boolean;
    FLastEsc: Cardinal;
    FAskH: Integer;       { the strip's height while it asks: by the question's length }
    FButtons: array[0..2] of TRect;
    procedure Paint;
    procedure Place;
    procedure Tick;
    procedure EscPressed(Persons: Boolean);
    procedure Hook(On: Boolean);
    function WndProc(Msg: UINT; WParam: WPARAM; LParam: LPARAM): LRESULT;
  public
    OnAnswer: TProc<TComputerAnswerKind>;
    OnEscEsc: TProc;
    KeyboardBusy: TFunc<Boolean>;
    { the strip changed (shown, asking, stopped, hidden), and its timer }
    OnChange: TProc;
    OnTick: TProc;
    constructor Create;
    destructor Destroy; override;
    procedure Busy(Active: Boolean; const Doing: string);
    procedure Ask(const Question: string);
    procedure EndAsk;
    procedure Stopped(const Why: string);
  end;

function StripWndProc(Wnd: HWND; Msg: UINT; WParam: WPARAM;
  LParam: LPARAM): LRESULT; stdcall;
var
  S: TComputerStrip;
begin
  S := TComputerStrip(GetWindowLongPtr(Wnd, GWLP_USERDATA));
  if S <> nil then
    Result := S.WndProc(Msg, WParam, LParam)
  else
    Result := DefWindowProc(Wnd, Msg, WParam, LParam);
end;

var
  GClassDone: Boolean = False;
  { the keyboard hook, while a strip shows (there is one strip) }
  GHook: HHOOK = 0;
  GHookWnd: HWND = 0;
  GHookEscDown: Boolean = False;
  (* When the PERSON last pressed a key, as the hook saw it (GetTickCount;
     0 = not yet): a key the agent sent carries the "injected" flag and is
     not counted. Written by the hook, read by the worker thread
     (TClientComputer.PersonKeyAgeMs) for the takeover rule. *)
  GPersonKeyTick: Cardinal = 0;
  GPersonKeySeen: Boolean = False;

const
  LLKHF_INJECTED_ANY = $10 or $02;   { LLKHF_INJECTED, LLKHF_LOWER_IL_INJECTED }

function StripKeyProc(Code: Integer; WParam: WPARAM; LParam: LPARAM): LRESULT; stdcall;
var
  K: PStripKbdHook;
begin
  (* Only notes Escape and passes every key on: the work is done in the
     strip's window procedure, not here, where the whole system's keyboard
     waits. A key held down repeats its key-down: one press. *)
  if (Code = HC_ACTION) and (GHookWnd <> 0) then
  begin
    K := PStripKbdHook(LParam);
    if ((WParam = WM_KEYDOWN) or (WParam = WM_SYSKEYDOWN)) and
       ((K.flags and LLKHF_INJECTED_ANY) = 0) then
    begin
      GPersonKeyTick := GetTickCount;
      GPersonKeySeen := True;
    end;
    (* The person's Escape only. The agent's own (screen_key "esc", twice)
       must not stop the agent, and the hook can tell them apart -- which
       is why a press it reports is counted even while the agent types. *)
    if (K.vkCode = VK_ESCAPE) and ((K.flags and LLKHF_INJECTED_ANY) = 0) then
      case WParam of
        WM_KEYDOWN, WM_SYSKEYDOWN:
          begin
            if not GHookEscDown then
              PostMessage(GHookWnd, WM_STRIP_ESC, 0, 0);
            GHookEscDown := True;
          end;
        WM_KEYUP, WM_SYSKEYUP:
          GHookEscDown := False;
      end;
  end;
  Result := CallNextHookEx(GHook, Code, WParam, LParam);
end;

procedure TComputerStrip.Hook(On: Boolean);
begin
  if On and (GHook = 0) and (FWnd <> 0) then
  begin
    GHookWnd := FWnd;
    GHookEscDown := False;
    GPersonKeySeen := False;
    GHook := SetWindowsHookEx(WH_KEYBOARD_LL, @StripKeyProc, HInstance, 0);
    if GHook = 0 then GHookWnd := 0;
  end
  else if (not On) and (GHook <> 0) then
  begin
    UnhookWindowsHookEx(GHook);
    GHook := 0;
    GHookWnd := 0;
  end;
end;

constructor TComputerStrip.Create;
var
  WC: TWndClassEx;
begin
  inherited Create;
  if not GClassDone then
  begin
    FillChar(WC, SizeOf(WC), 0);
    WC.cbSize := SizeOf(WC);
    WC.lpfnWndProc := @StripWndProc;
    WC.hInstance := HInstance;
    WC.hCursor := LoadCursor(0, IDC_ARROW);
    WC.lpszClassName := STRIP_CLASS;
    Winapi.Windows.RegisterClassEx(WC);
    GClassDone := True;
  end;
  FFont := CreateFont(-15, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET,
    OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, DEFAULT_QUALITY, DEFAULT_PITCH,
    'Segoe UI');
  FBold := CreateFont(-15, 0, 0, 0, FW_BOLD, 0, 0, 0, DEFAULT_CHARSET,
    OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, DEFAULT_QUALITY, DEFAULT_PITCH,
    'Segoe UI');
  { never activated: the window the agent works keeps the keyboard }
  FWnd := CreateWindowEx(WS_EX_TOPMOST or WS_EX_TOOLWINDOW or WS_EX_NOACTIVATE,
    STRIP_CLASS, 'PasClaw is using this computer', WS_POPUP,
    0, 0, STRIP_W, STRIP_H_WORK, 0, 0, HInstance, nil);
  if FWnd <> 0 then
  begin
    SetWindowLongPtr(FWnd, GWLP_USERDATA, LONG_PTR(Self));
    SetTimer(FWnd, TIMER_ID, 50, nil);
    { not screen content: out of PasClaw's own screenshots }
    CURegisterOwnWindow(FWnd, True);
  end;
end;

destructor TComputerStrip.Destroy;
begin
  Hook(False);
  OnChange := nil;
  OnTick := nil;
  if FWnd <> 0 then
  begin
    CURegisterOwnWindow(FWnd, False);
    KillTimer(FWnd, TIMER_ID);
    SetWindowLongPtr(FWnd, GWLP_USERDATA, 0);
    DestroyWindow(FWnd);
  end;
  DeleteObject(FFont);
  DeleteObject(FBold);
  inherited Destroy;
end;

procedure TComputerStrip.Place;
var
  Work: TRect;
  H, X, Y: Integer;
  Title: string;
begin
  if FWnd = 0 then Exit;
  if FMode = smHidden then
  begin
    Hook(False);
    ShowWindow(FWnd, SW_HIDE);
    if Assigned(OnChange) then OnChange();
    Exit;
  end;
  Hook(True);
  if FMode = smAsking then
  begin
    H := FAskH;
    if H < STRIP_H_ASK then H := STRIP_H_ASK;
  end
  else
    H := STRIP_H_WORK;
  if not SystemParametersInfo(SPI_GETWORKAREA, 0, @Work, 0) then
    Work := Rect(0, 0, GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN));
  X := Work.Left + ((Work.Right - Work.Left) - STRIP_W) div 2;
  Y := Work.Bottom - H - 12;
  case FMode of
    smAsking: Title := 'PasClaw asks: ' + FQuestion;
    smStopped: Title := 'PasClaw stopped using this computer';
  else
    Title := 'PasClaw is using this computer';
  end;
  SetWindowText(FWnd, PChar(Title));
  SetWindowPos(FWnd, HWND_TOPMOST, X, Y, STRIP_W, H,
    SWP_NOACTIVATE or SWP_SHOWWINDOW);
  InvalidateRect(FWnd, nil, True);
  if Assigned(OnChange) then OnChange();
end;

procedure TComputerStrip.Busy(Active: Boolean; const Doing: string);
begin
  if Active then
  begin
    Inc(FBusy);
    FDoing := Doing;
    if FMode in [smHidden, smStopped] then FMode := smWorking;
  end
  else
  begin
    if FBusy > 0 then Dec(FBusy);
    if FBusy = 0 then FDoing := '';
    FHideAt := GetTickCount + LINGER_MS;
  end;
  Place;
end;

procedure TComputerStrip.Ask(const Question: string);
var
  DC: HDC;
  R: TRect;
  Old: HGDIOBJ;
begin
  FQuestion := Question;
  (* A batch's question lists every step: the strip grows to show all of
     it (up to STRIP_H_ASK_MAX; past that it ends in an ellipsis), so the
     person sees the whole sequence they are saying yes to. *)
  FAskH := STRIP_H_ASK;
  if FWnd <> 0 then
  begin
    DC := GetDC(FWnd);
    if DC <> 0 then
    begin
      Old := SelectObject(DC, FBold);
      R := Rect(0, 0, STRIP_W - 2 * BORDER - 24, 0);
      DrawText(DC, PChar(FQuestion), -1, R, DT_CALCRECT or DT_LEFT or DT_WORDBREAK);
      SelectObject(DC, Old);
      ReleaseDC(FWnd, DC);
      FAskH := (R.Bottom - R.Top) + 8 + ASK_FOOT + 2 * BORDER;
      if FAskH < STRIP_H_ASK then FAskH := STRIP_H_ASK;
      if FAskH > STRIP_H_ASK_MAX then FAskH := STRIP_H_ASK_MAX;
    end;
  end;
  FMode := smAsking;
  Place;
  { the question wants to be seen: a short beep, as a message box does }
  MessageBeep(MB_ICONQUESTION);
end;

procedure TComputerStrip.EndAsk;
begin
  if FMode = smAsking then
  begin
    FMode := smWorking;
    FHideAt := GetTickCount + LINGER_MS;
    Place;
    { painted now, not on the next idle: a screenshot follows at once }
    if FWnd <> 0 then UpdateWindow(FWnd);
  end;
end;

procedure TComputerStrip.Stopped(const Why: string);
begin
  FWhy := Why;
  FMode := smStopped;
  FHideAt := GetTickCount + 4000;
  Place;
end;

procedure TComputerStrip.EscPressed(Persons: Boolean);
var
  T: Cardinal;
begin
  (* Esc Esc: two presses within a second, the person's not the agent's.
     Persons: the hook saw it was not injected. A polled key state cannot
     say whose it was, so while the agent types it is not counted -- which
     used to be applied to the hook's presses too, and swallowed the
     person's first Esc whenever the agent had typed in the last moment. *)
  if FMode = smHidden then Exit;
  T := GetTickCount;
  if (not Persons) and Assigned(KeyboardBusy) and KeyboardBusy() then
    FLastEsc := 0
  else if (FLastEsc <> 0) and (T - FLastEsc < 1000) then
  begin
    FLastEsc := 0;
    if Assigned(OnEscEsc) then OnEscEsc();
  end
  else
    FLastEsc := T;
end;

procedure TComputerStrip.Tick;
var
  Down: Boolean;
  T: Cardinal;
begin
  if FMode = smHidden then Exit;
  if Assigned(OnTick) then OnTick();
  T := GetTickCount;
  { no hook (it could not be installed): poll the key }
  if GHook = 0 then
  begin
    Down := (GetAsyncKeyState(VK_ESCAPE) and $8000) <> 0;
    if Down and not FEscDown then EscPressed(False);
    FEscDown := Down;
  end;
  if (FMode <> smAsking) and (FBusy = 0) and (FHideAt <> 0) and
     (Integer(T - FHideAt) >= 0) then
  begin
    FMode := smHidden;
    FHideAt := 0;
    Place;
  end;
end;

procedure TComputerStrip.Paint;
const
  RED = $002626DC;      { BGR: 220, 38, 38 }
  DARK = $001E1E1E;
  BTN = $00403A36;
  BTN_OK = $00507A2E;
  CAPTIONS: array[0..2] of string = ('Allow once', 'Allow for this chat', 'Deny');
var
  PS: TPaintStruct;
  DC: HDC;
  R, Inner, TextR: TRect;
  Br: HBRUSH;
  I, BW, X: Integer;
  Line: string;
begin
  DC := BeginPaint(FWnd, PS);
  try
    GetClientRect(FWnd, R);
    Br := CreateSolidBrush(RED);
    FillRect(DC, R, Br);
    DeleteObject(Br);
    Inner := R;
    InflateRect(Inner, -BORDER, -BORDER);
    Br := CreateSolidBrush(DARK);
    FillRect(DC, Inner, Br);
    DeleteObject(Br);
    SetBkMode(DC, TRANSPARENT);
    SetTextColor(DC, $00FFFFFF);
    TextR := Inner;
    InflateRect(TextR, -12, 0);
    case FMode of
      smStopped:
        begin
          SelectObject(DC, FBold);
          Line := 'Stopped: PasClaw will not use this computer for the rest of that turn.';
          if FWhy <> '' then
            Line := 'Stopped (' + FWhy + '): PasClaw will not use this computer for the ' +
                    'rest of that turn.';
          DrawText(DC, PChar(Line), -1, TextR, DT_LEFT or DT_VCENTER or DT_SINGLELINE or DT_END_ELLIPSIS);
        end;
      smAsking:
        begin
          TextR.Top := Inner.Top + 8;
          TextR.Bottom := Inner.Bottom - ASK_FOOT;
          SelectObject(DC, FBold);
          DrawText(DC, PChar(FQuestion), -1, TextR, DT_LEFT or DT_WORDBREAK or DT_END_ELLIPSIS);
          SelectObject(DC, FFont);
          BW := 160;
          X := Inner.Right - 12 - 3 * BW - 2 * 8;
          for I := 0 to 2 do
          begin
            FButtons[I] := Rect(X, Inner.Bottom - 40, X + BW, Inner.Bottom - 10);
            if I = 0 then Br := CreateSolidBrush(BTN_OK) else Br := CreateSolidBrush(BTN);
            FillRect(DC, FButtons[I], Br);
            DeleteObject(Br);
            DrawText(DC, PChar(CAPTIONS[I]), -1, FButtons[I],
              DT_CENTER or DT_VCENTER or DT_SINGLELINE);
            Inc(X, BW + 8);
          end;
          TextR := Rect(Inner.Left + 12, Inner.Bottom - 40, Inner.Right - 3 * BW - 40, Inner.Bottom - 10);
          SetTextColor(DC, $00B0B0B0);
          Line := 'Esc Esc to stop';
          DrawText(DC, PChar(Line), -1, TextR, DT_LEFT or DT_VCENTER or DT_SINGLELINE);
        end;
    else
      SelectObject(DC, FBold);
      Line := 'PasClaw is using this computer';
      if FDoing <> '' then Line := Line + ' (' + FDoing + ')';
      Line := Line + '  --  move the mouse to pause, Esc Esc or a screen corner to stop';
      DrawText(DC, PChar(Line), -1, TextR, DT_LEFT or DT_VCENTER or DT_SINGLELINE or DT_END_ELLIPSIS);
    end;
  finally
    EndPaint(FWnd, PS);
  end;
end;

function TComputerStrip.WndProc(Msg: UINT; WParam: WPARAM; LParam: LPARAM): LRESULT;
var
  P: TPoint;
  I: Integer;
begin
  Result := 0;
  case Msg of
    WM_PAINT:
      Paint;
    WM_ERASEBKGND:
      Result := 1;
    WM_MOUSEACTIVATE:
      Result := MA_NOACTIVATE;
    WM_TIMER:
      if WParam = TIMER_ID then Tick;
    WM_STRIP_ESC:
      EscPressed(True);
    WM_LBUTTONUP:
      if FMode = smAsking then
      begin
        P.X := SmallInt(LParam and $FFFF);
        P.Y := SmallInt((LParam shr 16) and $FFFF);
        for I := 0 to 2 do
          if PtInRect(FButtons[I], P) then
          begin
            if Assigned(OnAnswer) then
              case I of
                0: OnAnswer(caOnce);
                1: OnAnswer(caSession);
              else
                OnAnswer(caDeny);
              end;
            Break;
          end;
      end;
  else
    Result := DefWindowProc(FWnd, Msg, WParam, LParam);
  end;
end;
{$ENDIF}

{ ---- TClientComputer ---- }

var
  { The live instance. A call queued to the main thread by one of the
    client's threads checks it before touching anything, so one that runs
    after the program freed this does nothing. Compared, never dereferenced. }
  GAlive: TClientComputer = nil;

constructor TClientComputer.Create(const AAppName: string);
begin
  inherited Create;
  FAppName := AAppName;
  if FAppName = '' then FAppName := 'Studio';
  FAskGone := TEvent.Create(nil, True, False, '');
  FCapDone := TEvent.Create(nil, True, False, '');
  FShowPointer := True;
  FClient := TComputerClient.Create(Self);
  GAlive := Self;
end;

destructor TClientComputer.Destroy;
begin
  GAlive := nil;
  FOnState := nil;
  FOnStop := nil;
  FreeAndNil(FClient);
  {$IFDEF MSWINDOWS}
  FreeAndNil(FStrip);
  {$ENDIF}
  FreeAndNil(FOverlay);
  FreeAndNil(FCapDone);
  FreeAndNil(FAskGone);
  inherited Destroy;
end;

class function TClientComputer.Supported: Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result := True;
  {$ELSE}
  Result := False;
  {$ENDIF}
end;

procedure TClientComputer.Apply(const BaseURL, Token: string; Use, Control: Boolean);
var
  Level: TComputerLevel;
begin
  if not Supported then
  begin
    State('Not supported on this operating system yet: only ' + FAppName +
      ' on Windows can let PasClaw use its computer.', False);
    { the feed is still the host's, offering nothing }
    if FListening and not ((BaseURL = FBaseURL) and (Token = FToken) and
      FClient.Running) then
    begin
      FBaseURL := BaseURL;
      FToken := Token;
      FClient.Start(BaseURL, Token, ThisComputerName, clOff);
    end;
    Exit;
  end;
  { the same again (a refresh with nothing changed): keep the connection --
    the feed's too, when it runs with the computer off }
  if (Use = FUse) and (Control = FControl) and (BaseURL = FBaseURL) and
     (Token = FToken) and ((FClient.Level <> clOff) or
     (FListening and FClient.Running)) then
    Exit;
  FUse := Use;
  FControl := Control;
  FBaseURL := BaseURL;
  FToken := Token;
  {$IFDEF MSWINDOWS}
  if FStrip = nil then
  begin
    FStrip := TComputerStrip.Create;
    TComputerStrip(FStrip).OnAnswer := StripAnswer;
    TComputerStrip(FStrip).OnEscEsc := StripEscEsc;
    TComputerStrip(FStrip).KeyboardBusy :=
      function: Boolean
      begin
        Result := (FClient <> nil) and FClient.AgentKeyboardBusy;
      end;
    FOverlay := TComputerOverlay.Create;
    FOverlay.OnCorner :=
      procedure
      begin
        EmergencyStop(StopByCorner);
      end;
    TComputerStrip(FStrip).OnChange := SyncOverlay;
    TComputerStrip(FStrip).OnTick := TickOverlay;
  end;
  {$ENDIF}
  if not Use then Level := clOff
  else if Control then Level := clAct
  else Level := clLook;
  FClient.Start(BaseURL, Token, ThisComputerName, Level);
end;

procedure TClientComputer.Listen(OnEvent: TComputerFeedEvent; OnLink: TComputerFeedLink);
begin
  FClient.OnFeedEvent := OnEvent;
  FClient.OnFeedLink := OnLink;
  FListening := Assigned(OnEvent) or Assigned(OnLink);
end;

function TClientComputer.Level: TComputerLevel;
begin
  if FClient <> nil then Result := FClient.Level else Result := clOff;
end;

function TClientComputer.Showing: Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result := (FStrip <> nil) and (TComputerStrip(FStrip).FMode <> smHidden);
  {$ELSE}
  Result := False;
  {$ENDIF}
end;

procedure TClientComputer.StripAnswer(Kind: TComputerAnswerKind);
begin
  if FClient <> nil then FClient.Answer(Kind);
end;

procedure TClientComputer.StripEscEsc;
begin
  EmergencyStop(StopByEscEsc);
end;

procedure TClientComputer.EmergencyStop(const Why: string);
var
  Conv: string;
begin
  if FClient = nil then Exit;
  (* the conversation of the stopped turn, so the form stops its own chat
     only when that is the turn this computer was serving *)
  Conv := FClient.CurrentConv;
  FClient.StopCurrentRun;
  FStopReason := Why;
  {$IFDEF MSWINDOWS}
  if FStrip <> nil then TComputerStrip(FStrip).Stopped(Why);
  {$ENDIF}
  if FOverlay <> nil then FOverlay.Stopped(Why);
  if Assigned(FOnStop) then FOnStop(Conv);
end;

{ the overlay follows the strip: shown with it, busy, asking, stopped }
procedure TClientComputer.SyncOverlay;
begin
  {$IFDEF MSWINDOWS}
  if (FOverlay = nil) or (FStrip = nil) then Exit;
  FOverlay.SetState(TComputerStrip(FStrip).FMode <> smHidden,
    TComputerStrip(FStrip).FBusy > 0, TComputerStrip(FStrip).FMode = smAsking,
    TComputerStrip(FStrip).FMode = smStopped);
  {$ENDIF}
end;

procedure TClientComputer.TickOverlay;
begin
  {$IFDEF MSWINDOWS}
  if FOverlay = nil then Exit;
  SyncOverlay;
  if GPersonKeySeen then FOverlay.Tick(GPersonKeyTick) else FOverlay.Tick(0);
  {$ENDIF}
end;

procedure TClientComputer.Options(ShowPointer, CornerStop: Boolean; QuietMs,
  TakeoverPx: Integer);
var
  SP, CS: Boolean;
  Q, Px: Integer;
begin
  FShowPointer := ShowPointer;
  SP := ShowPointer;
  CS := CornerStop;
  Q := QuietMs;
  Px := TakeoverPx;
  TThread.Queue(nil,
    procedure
    begin
      if (GAlive = Self) and (FOverlay <> nil) then
      begin
        FOverlay.ShowPointer := SP;
        FOverlay.CornerStop := CS;
        FOverlay.SetQuiet(Q, Px);
      end;
    end);
end;

(* Worker thread. Where the agent's pointer goes, and for how long: the
   wait is the glide's (CUGlideMs, from where it was last sent), so the
   action lands as the pointer arrives. With the pointer off, nothing to
   wait for -- but the agent's marks still go at its next action. *)
function TClientComputer.Aim(X, Y: Integer): Integer;
var
  P: TScreenPoint;
  Ms: Integer;
  {$IFDEF MSWINDOWS}
  Cur: TPoint;
  {$ENDIF}
begin
  Result := 0;
  {$IFDEF MSWINDOWS}
  P.X := X;
  P.Y := Y;
  if not FHaveAim then
  begin
    if GetCursorPos(Cur) then
    begin
      FAimFrom.X := Cur.X;
      FAimFrom.Y := Cur.Y;
    end
    else
      FAimFrom := P;
    FHaveAim := True;
  end;
  if FShowPointer then Result := CUGlideMs(FAimFrom, P, CUAnimationsOn);
  FAimFrom := P;
  Ms := Result;
  TThread.Queue(nil,
    procedure
    begin
      if (GAlive = Self) and (FOverlay <> nil) then
        FOverlay.Glide(P.X, P.Y, Ms);
    end);
  {$ENDIF}
end;

(* Worker thread. Where Windows keeps PasClaw's windows out of a capture
   by itself (build 19041 on), nothing; before that they are hidden for
   it, waited for briefly, and the compositor given a moment. *)
procedure TClientComputer.Capturing(On: Boolean);
var
  Hide: Boolean;
begin
  {$IFDEF MSWINDOWS}
  if CUCaptureExclusion then Exit;
  Hide := On;
  FCapDone.ResetEvent;
  TThread.Queue(nil,
    procedure
    begin
      if GAlive = Self then
      begin
        CUHideOwnForCapture(Hide);
        FCapDone.SetEvent;
      end;
    end);
  if (FCapDone.WaitFor(500) = wrSignaled) and Hide then
    Sleep(60);
  {$ENDIF}
end;

function TClientComputer.Annotate(const Marks: TCUMarkArray; Secs: Integer;
  Clear: Boolean; out Msg: string): Boolean;
var
  M: TCUMarkArray;
  S: Integer;
  C: Boolean;
begin
  {$IFDEF MSWINDOWS}
  Msg := '';
  M := Copy(Marks);
  S := Secs;
  C := Clear;
  TThread.Queue(nil,
    procedure
    begin
      if (GAlive = Self) and (FOverlay <> nil) then
      begin
        if C then FOverlay.ClearMarks;
        if Length(M) > 0 then FOverlay.ShowMarks(M, S);
      end;
    end);
  Result := True;
  {$ELSE}
  Result := inherited Annotate(Marks, Secs, Clear, Msg);
  {$ENDIF}
end;

procedure TClientComputer.Preview(const Marks: TCUMarkArray);
var
  M: TCUMarkArray;
begin
  {$IFDEF MSWINDOWS}
  M := Copy(Marks);
  TThread.Queue(nil,
    procedure
    begin
      if (GAlive = Self) and (FOverlay <> nil) then FOverlay.Preview(M);
    end);
  {$ENDIF}
end;

procedure TClientComputer.StopConversation(const Conv: string);
begin
  if FClient = nil then Exit;
  if FClient.StopConversation(Conv) then
  begin
    {$IFDEF MSWINDOWS}
    if FStrip <> nil then TComputerStrip(FStrip).Stopped('');
    {$ENDIF}
    if FOverlay <> nil then FOverlay.Stopped('');
  end;
end;

procedure TClientComputer.TurnOver(const Conv: string);
begin
  if FClient <> nil then FClient.TurnOver(Conv);
end;

procedure TClientComputer.TurnBegun(const Conv: string);
begin
  if FClient <> nil then FClient.TurnBegun(Conv);
end;

procedure TClientComputer.ShowAsk(const Question: string);
begin
  {$IFDEF MSWINDOWS}
  TThread.Queue(nil,
    procedure
    begin
      (* Still open? This runs when the main thread gets to it, and an
         Esc Esc it handled first has already answered the question no.
         Drawn then, it was a question nobody was waiting on -- up on a
         turn that had been stopped. *)
      if (GAlive = Self) and (FStrip <> nil) and (FClient <> nil) and FClient.AskOpen then
        TComputerStrip(FStrip).Ask(Question);
    end);
  {$ELSE}
  { nowhere to ask: no }
  FClient.Answer(caDeny);
  {$ENDIF}
end;

procedure TClientComputer.HideAsk;
begin
  {$IFDEF MSWINDOWS}
  (* Waited for, briefly: what comes next is often a screenshot, and it
     must not show the question and its buttons (the model would see an
     "Allow once" it might try to click). A second at most, so a busy or
     closing main thread never holds the request; then a moment for the
     windows the taller strip covered to repaint. *)
  FAskGone.ResetEvent;
  TThread.Queue(nil,
    procedure
    begin
      if GAlive = Self then
      begin
        if FStrip <> nil then TComputerStrip(FStrip).EndAsk;
        FAskGone.SetEvent;
      end;
    end);
  if FAskGone.WaitFor(1000) = wrSignaled then
    Sleep(150);
  {$ENDIF}
end;

procedure TClientComputer.Busy(Active: Boolean; const Doing: string);
begin
  {$IFDEF MSWINDOWS}
  TThread.Queue(nil,
    procedure
    begin
      if (GAlive = Self) and (FStrip <> nil) then TComputerStrip(FStrip).Busy(Active, Doing);
    end);
  {$ENDIF}
end;

function TClientComputer.PersonKeyAgeMs: Int64;
begin
  Result := -1;
  {$IFDEF MSWINDOWS}
  { only while the hook is in (the strip shows): otherwise nothing is known }
  if GHook = 0 then Exit;
  if GPersonKeySeen then Result := Int64(Cardinal(GetTickCount - GPersonKeyTick))
  else Result := High(Int64);    { watching, and no key yet }
  (* A mouse button or the wheel of the person's, as the overlay's mouse
     hook saw it (not PasClaw's injected clicks), counts as a key does.
     Their movement does not: that is the deadzone's to judge. *)
  if (FOverlay <> nil) and (FOverlay.PersonButtonTick <> 0) and
     (Int64(Cardinal(GetTickCount - FOverlay.PersonButtonTick)) < Result) then
    Result := Int64(Cardinal(GetTickCount - FOverlay.PersonButtonTick));
  {$ENDIF}
end;

procedure TClientComputer.State(const Text: string; Connected: Boolean);
begin
  TThread.Queue(nil,
    procedure
    begin
      if (GAlive = Self) and Assigned(FOnState) then FOnState(Text);
    end);
end;

end.
