(*
  PasClaw.Client.Summon - reaching PasClaw from anywhere on the computer:
  a global hotkey that opens a small "Ask PasClaw" bar, and an icon in the
  notification area with a short menu.

  The idea is Opensky's (github.com/saadkamal/opensky, MIT): one chord,
  pressed in any app, puts a one-line box in front of you; Enter sends what
  you typed, Esc puts it away. The code here is PasClaw's own.

  Both FireMonkey apps use it -- the desktop (desktop/uDesktopMain.pas) and
  Studio (studio/MasterDetail.pas) -- and neither knows any Win32: they hand
  it a chord, say what to do with a sentence (OnAsk) and with a menu pick
  (OnMenu), and it does the rest. No FireMonkey here either: the bar is a
  plain Win32 window with one edit box, which is also what lets it come up
  over another app's window without bringing the whole PasClaw app along.

  Windows only for now. On every other platform the unit compiles, every
  call is a harmless no-op, and SummonSupported is False with
  SummonNotSupported saying so. Free Pascal builds it the same way (the
  chord parser is shared and tested: make test-client-summon), but only
  Delphi on Windows gets the real thing.
*)
unit PasClaw.Client.Summon;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

{$IFDEF MSWINDOWS}{$IFNDEF FPC}{$DEFINE SUMMON_WIN}{$ENDIF}{$ENDIF}

interface

uses
  {$IFDEF FPC}SysUtils, Classes{$ELSE}System.SysUtils, System.Classes{$ENDIF}
  {$IFDEF SUMMON_WIN}
  , Winapi.Windows, Winapi.Messages, Winapi.ShellAPI, Winapi.MultiMon,
  System.Win.Registry
  {$ENDIF};

type
  (* A chord, read from text such as 'Ctrl+Alt+Space'. Key is a Windows
     virtual-key code ('A'..'Z', '0'..'9', F1..F24, Space), whatever the
     platform, so the parser is the same everywhere. *)
  TSummonChord = record
    Ctrl, Alt, Shift, Win: Boolean;
    Key: Cardinal;
    Text: string;     { as it should read back: 'Ctrl+Alt+Space' }
  end;

  { What the tray menu offers. smStartAtLogin is handled here (the Run
    value is written or removed) and then reported, so the app can say so.
    smMini is offered only when the app names it (MiniItem). }
  TSummonMenuItem = (smShow, smAsk, smStop, smStartAtLogin, smQuit, smMini);

  TSummonTextEvent = procedure(const Text: string) of object;
  TSummonMenuEvent = procedure(Item: TSummonMenuItem) of object;
  { True while a turn is running, so the menu's Stop can be greyed. }
  TSummonQueryEvent = function: Boolean of object;

  TSummon = class
  private
    FAppName: string;
    FTip: string;
    FChord: TSummonChord;
    FHotkeyOn: Boolean;
    FTrayOn: Boolean;
    FTrayWanted: Boolean;   { asked for; FTrayOn once the tray has taken it }
    FTrayTries: Integer;
    FOnAsk: TSummonTextEvent;
    FOnMenu: TSummonMenuEvent;
    FOnRunning: TSummonQueryEvent;
    FLastError: string;
    FPending: string;
    FMiniItem: string;
    {$IFDEF SUMMON_WIN}
    FWnd: HWND;
    FBar: HWND;
    FEdit: HWND;
    FBarFont: HFONT;
    FCapFont: HFONT;
    FIcon: HICON;
    FTaskbarMsg: UINT;
    FEditProc: Pointer;
    procedure WndProc(var Msg: TMessage);
    procedure TrayMenu;
    function AddTrayIcon: Boolean;
    procedure BuildBar;
    procedure SendFromBar;
    {$ENDIF}
  public
    { AppName names the Run value and the tray icon's tooltip:
      'PasClaw Desktop', 'PasClaw Studio'. }
    constructor Create(const AppName: string);
    destructor Destroy; override;

    { '' / 'off' / 'none' unregisters. False with Err when the text is not
      a chord or the chord is taken -- Err is one sentence for the app's
      status line. }
    function SetHotkey(const ChordText: string; out Err: string): Boolean;
    function HotkeyText: string;     { '' when none is registered }

    { True when the icon is in, or will go in once the taskbar is up (it
      retries for a minute, and again whenever Explorer restarts). }
    function ShowTrayIcon(out Err: string): Boolean;
    procedure HideTrayIcon;
    function TrayIconShown: Boolean;

    procedure ShowAskBar;
    procedure HideAskBar;
    function AskBarVisible: Boolean;

    { A sentence from the bar (Enter), already trimmed and never empty.
      Called on the main thread, after the bar has gone. }
    property OnAsk: TSummonTextEvent read FOnAsk write FOnAsk;
    property OnMenu: TSummonMenuEvent read FOnMenu write FOnMenu;
    property OnRunning: TSummonQueryEvent read FOnRunning write FOnRunning;
    { why the last Start at login change failed; '' when it did not }
    property LastError: string read FLastError;
    { The tray menu's item for the app's small window ('Mini bar'), under
      Show; none when ''. OnMenu gets smMini. }
    property MiniItem: string read FMiniItem write FMiniItem;
  end;

const
  SummonNotSupported =
    'The global hotkey and tray icon are not supported on this platform yet.';

{ True where the hotkey, the bar and the tray icon are real (Windows). }
function SummonSupported: Boolean;
{ Ctrl+Alt+Space on Windows, Cmd+Option+Space on macOS. }
function DefaultSummonChord: string;
{ '', 'off', 'none', 'disabled': the hotkey is turned off. }
function SummonChordOff(const S: string): Boolean;
{ 'ctrl+alt+space', 'Control + Option + K', 'Win+Shift+F9'. At least one of
  Ctrl, Alt or Win, and one key. Text comes back in a canonical spelling. }
function ParseSummonChord(const S: string; out Chord: TSummonChord;
  out Err: string): Boolean;

{ The HKCU ...\CurrentVersion\Run value named AppName, pointing at this
  exe. On: written; off: removed (only when it is ours). }
function StartAtLoginOn(const AppName: string): Boolean;
function SetStartAtLogin(const AppName: string; On_: Boolean;
  out Err: string): Boolean;

{ Restore a minimised window and put it in front: the app passes its main
  form's HWND (FMX.Platform.Win.FormToHWND). A no-op elsewhere. }
procedure BringWindowForward(Wnd: NativeUInt);

implementation

const
  VK_SPACE_ = $20;
  VK_F1_    = $70;

function SummonSupported: Boolean;
begin
  {$IFDEF SUMMON_WIN}
  Result := True;
  {$ELSE}
  Result := False;
  {$ENDIF}
end;

function DefaultSummonChord: string;
begin
  {$IFDEF MACOS}
  Result := 'Cmd+Option+Space';
  {$ELSE}
  Result := 'Ctrl+Alt+Space';
  {$ENDIF}
end;

function SummonChordOff(const S: string): Boolean;
var
  T: string;
begin
  T := LowerCase(Trim(S));
  Result := (T = '') or (T = 'off') or (T = 'none') or (T = 'disabled');
end;

function ParseSummonChord(const S: string; out Chord: TSummonChord;
  out Err: string): Boolean;
var
  Parts: TStringList;
  I, N: Integer;
  P, KeyName: string;
begin
  Result := False;
  Err := '';
  Chord.Ctrl := False; Chord.Alt := False; Chord.Shift := False;
  Chord.Win := False; Chord.Key := 0; Chord.Text := '';
  KeyName := '';
  Parts := TStringList.Create;
  try
    Parts.Delimiter := '+';
    Parts.StrictDelimiter := True;
    Parts.DelimitedText := Trim(S);
    for I := 0 to Parts.Count - 1 do
    begin
      P := LowerCase(Trim(Parts[I]));
      if P = '' then
      begin
        Err := '"' + Trim(S) + '" is not a chord: write it like ' +
               DefaultSummonChord + '.';
        Exit;
      end;
      if (P = 'ctrl') or (P = 'control') or (P = 'ctl') then Chord.Ctrl := True
      else if (P = 'alt') or (P = 'option') or (P = 'opt') then Chord.Alt := True
      else if P = 'shift' then Chord.Shift := True
      else if (P = 'win') or (P = 'cmd') or (P = 'command') or
              (P = 'super') or (P = 'meta') then Chord.Win := True
      else
      begin
        if Chord.Key <> 0 then
        begin
          Err := '"' + Trim(S) + '" names two keys; a chord has one, ' +
                 'with Ctrl, Alt, Shift or Win.';
          Exit;
        end;
        if P = 'space' then
        begin
          Chord.Key := VK_SPACE_;
          KeyName := 'Space';
        end
        else if (Length(P) = 1) and CharInSet(P[1], ['a'..'z', '0'..'9']) then
        begin
          Chord.Key := Ord(UpCase(P[1]));
          KeyName := UpperCase(P);
        end
        else if (Length(P) in [2, 3]) and (P[1] = 'f') and
                TryStrToInt(Copy(P, 2, 2), N) and (N >= 1) and (N <= 24) then
        begin
          Chord.Key := VK_F1_ + Cardinal(N - 1);
          KeyName := 'F' + IntToStr(N);
        end
        else
        begin
          Err := '"' + Trim(Parts[I]) + '" is not a key the hotkey can use: ' +
                 'a letter, a digit, F1-F24 or Space.';
          Exit;
        end;
      end;
    end;
  finally
    Parts.Free;
  end;
  if Chord.Key = 0 then
  begin
    Err := '"' + Trim(S) + '" has no key: add one, as in ' +
           DefaultSummonChord + '.';
    Exit;
  end;
  { Shift alone would steal a capital letter from every app on the computer }
  if not (Chord.Ctrl or Chord.Alt or Chord.Win) then
  begin
    Err := '"' + Trim(S) + '" needs Ctrl, Alt or Win, or it would take the ' +
           'key away from every other app.';
    Exit;
  end;
  {$IFDEF MACOS}
  if Chord.Win then Chord.Text := Chord.Text + 'Cmd+';
  if Chord.Ctrl then Chord.Text := Chord.Text + 'Ctrl+';
  if Chord.Alt then Chord.Text := Chord.Text + 'Option+';
  {$ELSE}
  if Chord.Ctrl then Chord.Text := Chord.Text + 'Ctrl+';
  if Chord.Alt then Chord.Text := Chord.Text + 'Alt+';
  if Chord.Win then Chord.Text := Chord.Text + 'Win+';
  {$ENDIF}
  if Chord.Shift then Chord.Text := Chord.Text + 'Shift+';
  Chord.Text := Chord.Text + KeyName;
  Result := True;
end;

{$IFDEF SUMMON_WIN}

const
  RunKey = 'Software\Microsoft\Windows\CurrentVersion\Run';
  HotkeyId = $5043;              { 'PC' }
  WM_SUMMON_TRAY = WM_APP + 77;
  WM_SUMMON_SEND = WM_APP + 78;
  MOD_NOREPEAT_  = $4000;
  ERROR_HOTKEY_TAKEN_ = 1409;   { ERROR_HOTKEY_ALREADY_REGISTERED }
  EM_SETCUEBANNER_ = $1501;
  ID_SHOW  = 1;
  ID_ASK   = 2;
  ID_STOP  = 3;
  ID_LOGIN = 4;
  ID_QUIT  = 5;
  ID_MINI  = 6;
  TrayRetryTimer = 1;
  TrayRetries = 30;     { every 2 s: a minute for the taskbar to appear }
  BarClass = 'PasClawAskBar';

var
  { The one TSummon whose bar is up: the window procedures below are plain
    functions and find their object here. Each app makes one. }
  GSummon: TSummon = nil;

function ThisExe: string;
begin
  Result := ParamStr(0);
end;

function StartAtLoginOn(const AppName: string): Boolean;
var
  R: TRegistry;
  V: string;
begin
  Result := False;
  R := TRegistry.Create(KEY_READ);
  try
    R.RootKey := HKEY_CURRENT_USER;
    if R.OpenKeyReadOnly(RunKey) and R.ValueExists(AppName) then
    begin
      V := Trim(R.ReadString(AppName));
      if (Length(V) >= 2) and (V[1] = '"') then
        V := Copy(V, 2, Pos('"', Copy(V, 2, MaxInt)) - 1);
      Result := SameText(V, ThisExe);
    end;
  finally
    R.Free;
  end;
end;

function SetStartAtLogin(const AppName: string; On_: Boolean;
  out Err: string): Boolean;
var
  R: TRegistry;
begin
  Err := '';
  Result := False;
  R := TRegistry.Create(KEY_READ or KEY_WRITE);
  try
    try
      R.RootKey := HKEY_CURRENT_USER;
      if not R.OpenKey(RunKey, On_) then
      begin
        if not On_ then Exit(True);   { no key, so nothing to remove }
        Err := 'could not open the Run key';
        Exit;
      end;
      if On_ then
        R.WriteString(AppName, '"' + ThisExe + '"')
      { another copy's value under the same name is not ours to remove }
      else if R.ValueExists(AppName) and StartAtLoginOn(AppName) then
        R.DeleteValue(AppName);
      Result := True;
    except
      on E: Exception do Err := E.Message;
    end;
  finally
    R.Free;
  end;
end;

procedure BringWindowForward(Wnd: NativeUInt);
begin
  if Wnd = 0 then Exit;
  if IsIconic(HWND(Wnd)) then
    ShowWindow(HWND(Wnd), SW_RESTORE)
  else
    ShowWindow(HWND(Wnd), SW_SHOW);
  SetForegroundWindow(HWND(Wnd));
end;

(* The edit box's own procedure, ahead of the system's: Enter sends, Esc
   hides, and neither reaches the default handler, which would beep. *)
function SummonEditProc(Wnd: HWND; Msg: UINT; WP: WPARAM;
  LP: LPARAM): LRESULT; stdcall;
begin
  if GSummon = nil then Exit(DefWindowProcW(Wnd, Msg, WP, LP));
  case Msg of
    WM_KEYDOWN:
      if WP = VK_RETURN then
      begin
        GSummon.SendFromBar;
        Exit(0);
      end
      else if WP = VK_ESCAPE then
      begin
        GSummon.HideAskBar;
        Exit(0);
      end;
    WM_CHAR:
      if (WP = 13) or (WP = 27) then Exit(0);
  end;
  Result := CallWindowProcW(GSummon.FEditProc, Wnd, Msg, WP, LP);
end;

function SummonBarProc(Wnd: HWND; Msg: UINT; WP: WPARAM;
  LP: LPARAM): LRESULT; stdcall;
begin
  case Msg of
    { clicking anywhere else puts it away, as a launcher bar does }
    WM_ACTIVATE:
      if (LOWORD(WP) = WA_INACTIVE) and (GSummon <> nil) then
        GSummon.HideAskBar;
    WM_SETFOCUS:
      if (GSummon <> nil) and (GSummon.FEdit <> 0) then
      begin
        SetFocus(GSummon.FEdit);
        Exit(0);
      end;
    WM_CTLCOLORSTATIC:
      begin
        SetTextColor(HDC(WP), GetSysColor(COLOR_GRAYTEXT));
        SetBkColor(HDC(WP), GetSysColor(COLOR_WINDOW));
        Exit(LRESULT(GetSysColorBrush(COLOR_WINDOW)));
      end;
    WM_CLOSE:
      begin
        { Alt+F4 on the bar hides it; the app goes on }
        ShowWindow(Wnd, SW_HIDE);
        Exit(0);
      end;
  end;
  Result := DefWindowProcW(Wnd, Msg, WP, LP);
end;

constructor TSummon.Create(const AppName: string);
begin
  inherited Create;
  FAppName := AppName;
  FTip := AppName;
  GSummon := Self;
  FWnd := AllocateHWnd(WndProc);
  { Explorer sends this when it starts again: the icon has to be re-added }
  FTaskbarMsg := RegisterWindowMessage('TaskbarCreated');
end;

destructor TSummon.Destroy;
begin
  if FHotkeyOn then UnregisterHotKey(FWnd, HotkeyId);
  HideTrayIcon;
  if FBar <> 0 then DestroyWindow(FBar);
  if FBarFont <> 0 then DeleteObject(FBarFont);
  if FCapFont <> 0 then DeleteObject(FCapFont);
  if FIcon <> 0 then DestroyIcon(FIcon);
  if FWnd <> 0 then DeallocateHWnd(FWnd);
  if GSummon = Self then GSummon := nil;
  inherited;
end;

function TSummon.SetHotkey(const ChordText: string; out Err: string): Boolean;
var
  C: TSummonChord;
  Mods: UINT;
  Code: DWORD;
begin
  Err := '';
  if FHotkeyOn then
  begin
    UnregisterHotKey(FWnd, HotkeyId);
    FHotkeyOn := False;
  end;
  FChord.Text := '';
  if SummonChordOff(ChordText) then Exit(True);
  if not ParseSummonChord(ChordText, C, Err) then Exit(False);
  Mods := 0;
  if C.Ctrl then Mods := Mods or MOD_CONTROL;
  if C.Alt then Mods := Mods or MOD_ALT;
  if C.Shift then Mods := Mods or MOD_SHIFT;
  if C.Win then Mods := Mods or MOD_WIN;
  { MOD_NOREPEAT keeps a held chord from reopening the bar; older systems
    refuse the flag, so try again without it }
  FHotkeyOn := RegisterHotKey(FWnd, HotkeyId, Mods or MOD_NOREPEAT_, C.Key);
  if not FHotkeyOn then
  begin
    Code := GetLastError;
    if Code <> ERROR_HOTKEY_TAKEN_ then
      FHotkeyOn := RegisterHotKey(FWnd, HotkeyId, Mods, C.Key);
    if not FHotkeyOn then
    begin
      if Code = ERROR_HOTKEY_TAKEN_ then
        Err := C.Text + ' is already taken by another app, so the Ask bar ' +
               'has no hotkey. Pick another chord in Settings.'
      else
        Err := C.Text + ' could not be registered as a hotkey (' +
               SysErrorMessage(Code) + '). Pick another chord in Settings.';
      Exit(False);
    end;
  end;
  FChord := C;
  Result := True;
end;

function TSummon.HotkeyText: string;
begin
  if FHotkeyOn then Result := FChord.Text else Result := '';
end;

function TSummon.AddTrayIcon: Boolean;
var
  Nid: TNotifyIconData;
begin
  if FIcon = 0 then
    FIcon := LoadImage(HInstance, 'MAINICON', IMAGE_ICON,
      GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), 0);
  FillChar(Nid, SizeOf(Nid), 0);
  Nid.cbSize := SizeOf(Nid);
  Nid.Wnd := FWnd;
  Nid.uID := 1;
  Nid.uFlags := NIF_MESSAGE or NIF_ICON or NIF_TIP;
  Nid.uCallbackMessage := WM_SUMMON_TRAY;
  if FIcon <> 0 then Nid.hIcon := FIcon
  else Nid.hIcon := LoadIcon(0, IDI_APPLICATION);
  StrPLCopy(Nid.szTip, FTip, Length(Nid.szTip) - 1);
  Result := Shell_NotifyIcon(NIM_ADD, @Nid);
end;

function TSummon.ShowTrayIcon(out Err: string): Boolean;
begin
  Err := '';
  FTrayWanted := True;
  if FTrayOn then Exit(True);
  FTrayOn := AddTrayIcon;
  { Started at login, an app can be up before the taskbar is: then the icon
    goes in when the taskbar says it is there (TaskbarCreated), or at one
    of the retries, whichever is first. Only "false" if neither ever does. }
  if not FTrayOn then
  begin
    FTrayTries := 0;
    SetTimer(FWnd, TrayRetryTimer, 2000, nil);
  end;
  Result := True;
end;

procedure TSummon.HideTrayIcon;
var
  Nid: TNotifyIconData;
begin
  FTrayWanted := False;
  KillTimer(FWnd, TrayRetryTimer);
  if not FTrayOn then Exit;
  FillChar(Nid, SizeOf(Nid), 0);
  Nid.cbSize := SizeOf(Nid);
  Nid.Wnd := FWnd;
  Nid.uID := 1;
  Shell_NotifyIcon(NIM_DELETE, @Nid);
  FTrayOn := False;
end;

function TSummon.TrayIconShown: Boolean;
begin
  Result := FTrayOn;
end;

procedure TSummon.TrayMenu;
var
  M: HMENU;
  Pt: TPoint;
  Cmd: Integer;
  Flags: UINT;
  Ask, Err: string;
begin
  M := CreatePopupMenu;
  if M = 0 then Exit;
  try
    AppendMenuW(M, MF_STRING, ID_SHOW, 'Show PasClaw');
    if FMiniItem <> '' then
      AppendMenuW(M, MF_STRING, ID_MINI, PWideChar(FMiniItem));
    Ask := 'Ask'#$2026;
    if HotkeyText <> '' then Ask := Ask + #9 + HotkeyText;
    AppendMenuW(M, MF_STRING, ID_ASK, PWideChar(Ask));
    Flags := MF_STRING;
    if Assigned(FOnRunning) and not FOnRunning() then Flags := Flags or MF_GRAYED;
    AppendMenuW(M, Flags, ID_STOP, 'Stop');
    AppendMenuW(M, MF_SEPARATOR, 0, nil);
    Flags := MF_STRING;
    if StartAtLoginOn(FAppName) then Flags := Flags or MF_CHECKED;
    AppendMenuW(M, Flags, ID_LOGIN, 'Start at login');
    AppendMenuW(M, MF_SEPARATOR, 0, nil);
    AppendMenuW(M, MF_STRING, ID_QUIT, 'Quit');
    SetMenuDefaultItem(M, ID_SHOW, 0);
    GetCursorPos(Pt);
    { without this the menu stays up after a click elsewhere (KB135788) }
    SetForegroundWindow(FWnd);
    Cmd := Integer(TrackPopupMenu(M, TPM_RETURNCMD or TPM_RIGHTBUTTON or
      TPM_NONOTIFY, Pt.X, Pt.Y, 0, FWnd, nil));
    PostMessage(FWnd, WM_NULL, 0, 0);
  finally
    DestroyMenu(M);
  end;
  case Cmd of
    ID_SHOW: if Assigned(FOnMenu) then FOnMenu(smShow);
    ID_MINI: if Assigned(FOnMenu) then FOnMenu(smMini);
    ID_ASK:  ShowAskBar;
    ID_STOP: if Assigned(FOnMenu) then FOnMenu(smStop);
    ID_LOGIN:
      begin
        if SetStartAtLogin(FAppName, not StartAtLoginOn(FAppName), Err) then
          FLastError := ''
        else
          FLastError := Err;
        if Assigned(FOnMenu) then FOnMenu(smStartAtLogin);
      end;
    ID_QUIT: if Assigned(FOnMenu) then FOnMenu(smQuit);
  end;
end;

procedure TSummon.WndProc(var Msg: TMessage);
begin
  if Msg.Msg = WM_HOTKEY then
  begin
    if Msg.WParam = HotkeyId then
    begin
      { the chord again while the bar is up puts it away }
      if AskBarVisible then HideAskBar else ShowAskBar;
    end;
    Msg.Result := 0;
  end
  else if Msg.Msg = WM_SUMMON_TRAY then
  begin
    case LOWORD(Msg.LParam) of
      WM_LBUTTONUP, WM_LBUTTONDBLCLK:
        if Assigned(FOnMenu) then FOnMenu(smShow);
      WM_RBUTTONUP, WM_CONTEXTMENU:
        TrayMenu;
    end;
    Msg.Result := 0;
  end
  else if Msg.Msg = WM_SUMMON_SEND then
  begin
    { posted, not called from inside the edit box's own procedure: the app
      may open windows and run a turn, and none of that belongs there }
    if (FPending <> '') and Assigned(FOnAsk) then FOnAsk(FPending);
    FPending := '';
    Msg.Result := 0;
  end
  else if (FTaskbarMsg <> 0) and (Msg.Msg = FTaskbarMsg) then
  begin
    { a new taskbar (Explorer restarted, or the first one at login) }
    if FTrayWanted then
    begin
      FTrayOn := AddTrayIcon;
      if FTrayOn then KillTimer(FWnd, TrayRetryTimer);
    end;
    Msg.Result := 0;
  end
  else if (Msg.Msg = WM_TIMER) and (Msg.WParam = TrayRetryTimer) then
  begin
    Inc(FTrayTries);
    if FTrayWanted and not FTrayOn then FTrayOn := AddTrayIcon;
    if FTrayOn or not FTrayWanted or (FTrayTries >= TrayRetries) then
      KillTimer(FWnd, TrayRetryTimer);
    Msg.Result := 0;
  end
  else
    Msg.Result := DefWindowProcW(FWnd, Msg.Msg, Msg.WParam, Msg.LParam);
end;

procedure TSummon.BuildBar;
var
  WC: TWndClassExW;
  DC: HDC;
  Dpi, W, H, Pad, CapH, EditH: Integer;
  Cap: HWND;
begin
  if FBar <> 0 then Exit;
  FillChar(WC, SizeOf(WC), 0);
  WC.cbSize := SizeOf(WC);
  WC.lpfnWndProc := @SummonBarProc;
  WC.hInstance := HInstance;
  WC.hCursor := LoadCursor(0, IDC_ARROW);
  WC.hbrBackground := GetSysColorBrush(COLOR_WINDOW);
  WC.lpszClassName := BarClass;
  RegisterClassExW(WC);   { a second app run finds it registered: fine }

  DC := GetDC(0);
  Dpi := GetDeviceCaps(DC, LOGPIXELSY);
  ReleaseDC(0, DC);
  if Dpi <= 0 then Dpi := 96;
  W := MulDiv(560, Dpi, 96);
  Pad := MulDiv(10, Dpi, 96);
  CapH := MulDiv(18, Dpi, 96);
  EditH := MulDiv(30, Dpi, 96);
  H := Pad + CapH + MulDiv(4, Dpi, 96) + EditH + Pad + 2;

  FBar := CreateWindowExW(WS_EX_TOPMOST or WS_EX_TOOLWINDOW, BarClass,
    'Ask PasClaw', WS_POPUP or WS_BORDER, 0, 0, W, H, 0, 0, HInstance, nil);
  if FBar = 0 then Exit;

  FCapFont := CreateFontW(-MulDiv(9, Dpi, 72), 0, 0, 0, FW_NORMAL, 0, 0, 0,
    DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
    CLEARTYPE_QUALITY, DEFAULT_PITCH, 'Segoe UI');
  FBarFont := CreateFontW(-MulDiv(12, Dpi, 72), 0, 0, 0, FW_NORMAL, 0, 0, 0,
    DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
    CLEARTYPE_QUALITY, DEFAULT_PITCH, 'Segoe UI');

  Cap := CreateWindowExW(0, 'STATIC',
    'Ask PasClaw  '#$2014'  Enter sends, Esc hides',
    WS_CHILD or WS_VISIBLE, Pad, Pad, W - 2 * Pad, CapH, FBar, 0,
    HInstance, nil);
  SendMessageW(Cap, WM_SETFONT, WPARAM(FCapFont), 0);

  FEdit := CreateWindowExW(WS_EX_CLIENTEDGE, 'EDIT', '',
    WS_CHILD or WS_VISIBLE or WS_TABSTOP or ES_AUTOHSCROLL,
    Pad, Pad + CapH + MulDiv(4, Dpi, 96), W - 2 * Pad - 2, EditH, FBar, 0,
    HInstance, nil);
  SendMessageW(FEdit, WM_SETFONT, WPARAM(FBarFont), 0);
  SendMessageW(FEdit, EM_SETCUEBANNER_, 1,
    LPARAM(PWideChar('Ask, or tell it what to do')));
  FEditProc := Pointer(SetWindowLongPtrW(FEdit, GWLP_WNDPROC,
    LONG_PTR(@SummonEditProc)));
end;

procedure TSummon.ShowAskBar;
var
  Pt: TPoint;
  Mon: HMONITOR;
  MI: TMonitorInfo;
  R: TRect;
  W, H: Integer;
begin
  BuildBar;
  if FBar = 0 then Exit;
  GSummon := Self;
  { the screen the pointer is on, a quarter of the way down: where the eye
    already is, and clear of the window being worked in }
  GetCursorPos(Pt);
  Mon := MonitorFromPoint(Pt, MONITOR_DEFAULTTONEAREST);
  FillChar(MI, SizeOf(MI), 0);
  MI.cbSize := SizeOf(MI);
  if (Mon = 0) or not GetMonitorInfo(Mon, @MI) then
    SystemParametersInfo(SPI_GETWORKAREA, 0, @MI.rcWork, 0);
  GetWindowRect(FBar, R);
  W := R.Right - R.Left;
  H := R.Bottom - R.Top;
  SetWindowPos(FBar, HWND_TOPMOST,
    MI.rcWork.Left + (MI.rcWork.Right - MI.rcWork.Left - W) div 2,
    MI.rcWork.Top + (MI.rcWork.Bottom - MI.rcWork.Top) div 4 - H div 2,
    0, 0, SWP_NOSIZE or SWP_SHOWWINDOW);
  SetForegroundWindow(FBar);
  SetFocus(FEdit);
  SendMessageW(FEdit, EM_SETSEL, 0, -1);
end;

procedure TSummon.HideAskBar;
begin
  if (FBar <> 0) and IsWindowVisible(FBar) then
    ShowWindow(FBar, SW_HIDE);
end;

function TSummon.AskBarVisible: Boolean;
begin
  Result := (FBar <> 0) and IsWindowVisible(FBar);
end;

procedure TSummon.SendFromBar;
var
  N: Integer;
  S: string;
begin
  N := GetWindowTextLengthW(FEdit);
  SetLength(S, N);
  if N > 0 then GetWindowTextW(FEdit, PWideChar(S), N + 1);
  S := Trim(S);
  if S = '' then Exit;     { Enter on nothing: the bar stays, waiting }
  SetWindowTextW(FEdit, '');
  HideAskBar;
  FPending := S;
  PostMessage(FWnd, WM_SUMMON_SEND, 0, 0);
end;

{$ELSE}

{ ---- not Windows (yet): everything answers, nothing happens ---- }

function StartAtLoginOn(const AppName: string): Boolean;
begin
  Result := False;
end;

function SetStartAtLogin(const AppName: string; On_: Boolean;
  out Err: string): Boolean;
begin
  Err := SummonNotSupported;
  Result := False;
end;

procedure BringWindowForward(Wnd: NativeUInt);
begin
end;

constructor TSummon.Create(const AppName: string);
begin
  inherited Create;
  FAppName := AppName;
end;

destructor TSummon.Destroy;
begin
  inherited;
end;

function TSummon.SetHotkey(const ChordText: string; out Err: string): Boolean;
begin
  Err := '';
  if SummonChordOff(ChordText) then Exit(True);
  Err := SummonNotSupported;
  Result := False;
end;

function TSummon.HotkeyText: string;
begin
  Result := '';
end;

function TSummon.ShowTrayIcon(out Err: string): Boolean;
begin
  Err := SummonNotSupported;
  Result := False;
end;

procedure TSummon.HideTrayIcon;
begin
end;

function TSummon.TrayIconShown: Boolean;
begin
  Result := False;
end;

procedure TSummon.ShowAskBar;
begin
end;

procedure TSummon.HideAskBar;
begin
end;

function TSummon.AskBarVisible: Boolean;
begin
  Result := False;
end;

{$ENDIF}

end.
