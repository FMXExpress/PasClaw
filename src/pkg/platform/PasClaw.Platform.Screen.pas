(*
  PasClaw.Platform.Screen - the real screen, pointer and keyboard of the
  machine PasClaw runs on, behind one small interface.

  This is the platform half of the computer-use tools
  (PasClaw.Tools.ComputerUse). It only does what it is told: every rule
  about WHETHER to act -- the config switch, the hard floors, the pause
  when the person takes over, the question to the operator -- lives in the
  tools unit, in one place, for every platform. Nothing here decides.

  TScreenBackend is the interface; ScreenBackend hands back the one for
  this build:

    Linux    X11 through the programs an X desktop usually has:
             `xdotool` for the pointer, keys and window list; `import`
             (ImageMagick) or `scrot` for the picture; `loginctl` to see a
             locked session. PasClaw has no X bindings of its own, and a
             missing program is named in the error. A Wayland session is
             refused: xdotool cannot drive one.
    Windows  the Win32 API: SendInput, GetCursorPos / SetCursorPos, BitBlt
             and GetDIBits into the PNG writer below, EnumWindows;
             GetForegroundWindow and GetWindowThreadProcessId for which
             window is in front and whose it is; UI Automation (COM) for
             a window's controls as text.
             Built with Delphi for Win64 and run under Wine on an X
             server by `make test-computer-use-win`
             (src/tests/computer_use_win_tests.dpr); it also compiles with
             Free Pascal for 32-bit Windows. Not yet run on a real
             Windows desktop: the lock screen, UAC, DPI scaling, more
             than one display and the foreground lock are untested.
    others   "not supported yet" (macOS, and anything else).

  The PNG writer (EncodePng) and reader of a PNG's size (PngSize) are
  plain Pascal and are tested on every platform, so the only untested
  part of a Windows screenshot is the capture itself.
*)
unit PasClaw.Platform.Screen;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes;

type
  TScreenTri = (stUnknown, stNo, stYes);

  TScreenPoint = record
    X, Y: Integer;
  end;

  { W = 0 means "the whole screen". }
  TScreenRect = record
    X, Y, W, H: Integer;
  end;

  TScreenWindow = record
    Id:    string;
    Title: string;
    Rect:  TScreenRect;
  end;
  TScreenWindowArray = array of TScreenWindow;

  (* Whose window it is, as far as the machine can say: the process that
     made it. The "PasClaw's own windows" floor goes by this where it is
     known, not by what the title happens to say
     (PasClaw.ComputerUse.Act.CUIsOwnWindow). *)
  TScreenProc = record
    Known: Boolean;    { the window's process could be told }
    Own:   Boolean;    { it is THIS process, or a window one of its windows owns }
    Exe:   string;     { the program's file name: lower case, no directory, no ".exe"; '' unknown }
  end;

  (* One element of a window as the accessibility layer describes it
     (ReadUI): a button, a menu item, a status bar's text, a list's row. *)
  TScreenNode = record
    Depth: Integer;          { 0 = the element asked for }
    Role:  string;           { "button", "menuitem", "statusbar", "edit"... }
    Name:  string;
    Value: string;           { an edit's text, a combo's choice; never a password's }
    HasRect: Boolean;
    Rect:  TScreenRect;      { screen pixels }
    Disabled, Focused, Password, Checked, Selected: Boolean;
  end;
  TScreenNodeArray = array of TScreenNode;

  TScreenMod  = (smCtrl, smAlt, smShift, smSuper);
  TScreenMods = set of TScreenMod;

  { One key press with its modifiers. Key is a name ScreenKeyKnown
    accepts ("s", "f4", "enter"), never text from the model as it came. }
  TScreenChord = record
    Mods: TScreenMods;
    Key:  string;
  end;
  TScreenChordArray = array of TScreenChord;

  TScreenBackend = class
  public
    function Name: string; virtual; abstract;
    { False with the reason when this machine cannot be driven: an
      unsupported platform, no display, a program that is not installed. }
    function Available(out Why: string): Boolean; virtual; abstract;
    function ScreenSize(out W, H: Integer; out Err: string): Boolean; virtual; abstract;
    function PointerPos(out P: TScreenPoint; out Err: string): Boolean; virtual; abstract;
    { Is the session locked? stUnknown when this machine cannot say. }
    function Locked: TScreenTri; virtual; abstract;
    { The title of the window the keyboard goes to; '' when unknown. }
    function FocusTitle: string; virtual; abstract;
    { The title of the top-level window under the pointer; '' when unknown. }
    function TitleUnderPointer: string; virtual; abstract;
    { Is the focused control a password box? stUnknown when unknowable. }
    function FocusIsPassword: TScreenTri; virtual; abstract;
    { A PNG of Region (the whole screen when Region.W = 0), scaled to
      OutW x OutH when those are set, written to OutFile. }
    function Capture(const Region: TScreenRect; OutW, OutH: Integer;
      const OutFile: string; out Err: string): Boolean; virtual; abstract;
    function MoveTo(X, Y: Integer; out Err: string): Boolean; virtual; abstract;
    { Button: 1 left, 2 middle, 3 right. Count: 1, or 2 for a double click. }
    function Click(X, Y, Button, Count: Integer; out Err: string): Boolean; virtual; abstract;
    { Wheel notches at X, Y: DY > 0 down, DX > 0 right. }
    function Scroll(X, Y, DX, DY: Integer; out Err: string): Boolean; virtual; abstract;
    function TypeText(const Text: string; out Err: string): Boolean; virtual; abstract;
    function PressKeys(const Chords: TScreenChordArray; out Err: string): Boolean; virtual; abstract;
    function ListWindows(out Wins: TScreenWindowArray; out Err: string): Boolean; virtual; abstract;
    function RaiseWindow(const Id: string; out Err: string): Boolean; virtual; abstract;

    (* ---- what follows has a default, so a backend (or a test's
       stand-in) that cannot say simply does not ---- *)

    { The window the keyboard goes to: id, title, rectangle. False when
      this machine cannot say. }
    function Foreground(out W: TScreenWindow): Boolean; virtual;
    { One window by its id (as ListWindows gives it). The default looks
      it up in ListWindows. }
    function WindowInfo(const Id: string; out W: TScreenWindow; out Err: string): Boolean; virtual;
    { Is window Id the one in front with the keyboard (or the owner of the
      one that is: a dialog it has up)? stUnknown when unknowable. }
    function IsForeground(const Id: string): TScreenTri; virtual;
    { Whose is the window the keyboard goes to / the top-level window
      under the pointer? Known = False when this machine cannot say. }
    function FocusProc: TScreenProc; virtual;
    function UnderPointerProc: TScreenProc; virtual;
    { Is a key or a mouse button held down right now, by anyone? Asked
      only while the agent itself presses nothing. stUnknown when
      unknowable. }
    function PersonInputNow: TScreenTri; virtual;
    (* A small picture of Region (the whole screen when Region.W = 0) to
       compare with the next one: ScreenSampleW x ScreenSampleH pixels,
       three bytes each. Cheap: no file, no PNG. False with Err where it
       cannot be had. *)
    function Sample(const Region: TScreenRect; out Frame: TBytes; out Err: string): Boolean; virtual;
    (* The accessibility tree under window WindowId -- or, with AtPoint,
       under the element at screen pixel X, Y -- as a flat list in reading
       order, at most MaxDepth deep and MaxNodes long (Truncated says more
       was there). A password field's value is never read. False with Err
       where there is no such layer. *)
    function ReadUI(const WindowId: string; AtPoint: Boolean; X, Y, MaxDepth, MaxNodes: Integer;
      out Nodes: TScreenNodeArray; out Truncated: Boolean; out Err: string): Boolean; virtual;
  end;

const
  ScreenSampleW = 96;
  ScreenSampleH = 54;

{ The backend for this machine. Owned here; never free it. }
function ScreenBackend: TScreenBackend;

{ Tests put a stand-in in its place; nil puts the real one back. The
  caller keeps ownership of what it passed. }
procedure SetScreenBackendForTests(B: TScreenBackend);

{ Is Key one of the key names a chord may hold? Lower case: a..z, 0..9,
  f1..f24 and the names in ScreenKeyNames. }
function ScreenKeyKnown(const Key: string): Boolean;
{ The named keys, for an error message. }
function ScreenKeyNames: string;

(* A rectangle measured on a screen FromW x FromH, as the same place on
   that screen measured ToW x ToH. On Windows with display scaling a
   program that is not DPI-aware is given a smaller, "virtual" screen
   (1920x1080 at 125% is 1536x864 to it): its pointer, its windows'
   rectangles and its screenshots are all in that space, while the desktop
   compositor's window bounds are in real pixels. This brings those into
   the program's own space. Edges are rounded outwards-in the same way
   (floor), so a rectangle the whole screen maps onto the whole screen. *)
function ScreenScaleRect(const R: TScreenRect; FromW, FromH, ToW, ToH: Integer): TScreenRect;

{ The width and height in a PNG file's header. False when the file is not
  a PNG. }
function PngSize(const FileName: string; out W, H: Integer): Boolean;

{ W x H pixels, three bytes each (red, green, blue), rows top to bottom,
  as a PNG file's bytes. Empty when the sizes do not fit the buffer. }
function EncodePng(const RGB: TBytes; W, H: Integer): TBytes;

implementation

uses
  {$IFDEF FPC}
    zstream
    {$IFDEF MSWINDOWS}, Windows, Variants{$ENDIF}
    {$IFDEF UNIX}, BaseUnix{$ENDIF}
  {$ELSE}
    System.ZLib
    {$IFDEF MSWINDOWS}, Winapi.Windows, System.Variants{$ENDIF}
  {$ENDIF}
  {$IFDEF LINUX}
    , PasClaw.Platform   { RunArgvCapture: a program run from its argv, no shell }
  {$ENDIF}
  ;

type
  TKeyName = record
    Name: string;    { what a chord holds }
    XSym: string;    { the X keysym xdotool takes }
    VK:   Word;      { the Windows virtual-key code }
  end;

const
  NamedKeys: array[0..27] of TKeyName = (
    (Name: 'enter';        XSym: 'Return';       VK: $0D),
    (Name: 'tab';          XSym: 'Tab';          VK: $09),
    (Name: 'escape';       XSym: 'Escape';       VK: $1B),
    (Name: 'space';        XSym: 'space';        VK: $20),
    (Name: 'backspace';    XSym: 'BackSpace';    VK: $08),
    (Name: 'delete';       XSym: 'Delete';       VK: $2E),
    (Name: 'insert';       XSym: 'Insert';       VK: $2D),
    (Name: 'home';         XSym: 'Home';         VK: $24),
    (Name: 'end';          XSym: 'End';          VK: $23),
    (Name: 'pageup';       XSym: 'Prior';        VK: $21),
    (Name: 'pagedown';     XSym: 'Next';         VK: $22),
    (Name: 'left';         XSym: 'Left';         VK: $25),
    (Name: 'up';           XSym: 'Up';           VK: $26),
    (Name: 'right';        XSym: 'Right';        VK: $27),
    (Name: 'down';         XSym: 'Down';         VK: $28),
    (Name: 'minus';        XSym: 'minus';        VK: $BD),
    (Name: 'equal';        XSym: 'equal';        VK: $BB),
    (Name: 'comma';        XSym: 'comma';        VK: $BC),
    (Name: 'period';       XSym: 'period';       VK: $BE),
    (Name: 'slash';        XSym: 'slash';        VK: $BF),
    (Name: 'backslash';    XSym: 'backslash';    VK: $DC),
    (Name: 'semicolon';    XSym: 'semicolon';    VK: $BA),
    (Name: 'apostrophe';   XSym: 'apostrophe';   VK: $DE),
    (Name: 'grave';        XSym: 'grave';        VK: $C0),
    (Name: 'bracketleft';  XSym: 'bracketleft';  VK: $DB),
    (Name: 'bracketright'; XSym: 'bracketright'; VK: $DD),
    (Name: 'printscreen';  XSym: 'Print';        VK: $2C),
    (Name: 'menu';         XSym: 'Menu';         VK: $5D));

{ 1..24 for "f1".."f24", else 0. }
function FunctionKeyNumber(const Key: string): Integer;
var
  N: Integer;
begin
  Result := 0;
  if (Length(Key) < 2) or (Length(Key) > 3) or (Key[1] <> 'f') then Exit;
  if (Key[2] < '1') or (Key[2] > '9') then Exit;   { no "f0", no "f01" }
  if (Length(Key) = 3) and ((Key[3] < '0') or (Key[3] > '9')) then Exit;
  N := StrToIntDef(Copy(Key, 2, MaxInt), 0);
  if (N >= 1) and (N <= 24) then Result := N;
end;

function NamedKeyIndex(const Key: string): Integer;
var
  i: Integer;
begin
  for i := Low(NamedKeys) to High(NamedKeys) do
    if NamedKeys[i].Name = Key then Exit(i);
  Result := -1;
end;

function ScreenKeyKnown(const Key: string): Boolean;
begin
  if Length(Key) = 1 then
    Exit(((Key[1] >= 'a') and (Key[1] <= 'z')) or ((Key[1] >= '0') and (Key[1] <= '9')));
  Result := (FunctionKeyNumber(Key) > 0) or (NamedKeyIndex(Key) >= 0);
end;

function ScreenKeyNames: string;
var
  i: Integer;
begin
  Result := '';
  for i := Low(NamedKeys) to High(NamedKeys) do
  begin
    if Result <> '' then Result := Result + ', ';
    Result := Result + NamedKeys[i].Name;
  end;
end;

function FloorDivScale(V, Mul, Divisor: Integer): Integer;
var
  P: Int64;
begin
  P := Int64(V) * Mul;
  if P >= 0 then Result := Integer(P div Divisor)
  else Result := -Integer((-P + Divisor - 1) div Divisor);
end;

function ScreenScaleRect(const R: TScreenRect; FromW, FromH, ToW, ToH: Integer): TScreenRect;
var
  X2, Y2: Integer;
begin
  Result := R;
  if (FromW <= 0) or (FromH <= 0) or (ToW <= 0) or (ToH <= 0) or
     ((FromW = ToW) and (FromH = ToH)) then Exit;
  Result.X := FloorDivScale(R.X, ToW, FromW);
  Result.Y := FloorDivScale(R.Y, ToH, FromH);
  X2 := FloorDivScale(R.X + R.W, ToW, FromW);
  Y2 := FloorDivScale(R.Y + R.H, ToH, FromH);
  Result.W := X2 - Result.X;
  Result.H := Y2 - Result.Y;
end;

{ ---- PNG ---- }

function PngSize(const FileName: string; out W, H: Integer): Boolean;
const
  Magic: array[0..7] of Byte = ($89, $50, $4E, $47, $0D, $0A, $1A, $0A);
var
  F: TFileStream;
  B: array[0..23] of Byte;
  i: Integer;
begin
  Result := False;
  W := 0;
  H := 0;
  if not FileExists(FileName) then Exit;
  try
    F := TFileStream.Create(FileName, fmOpenRead or fmShareDenyNone);
    try
      if F.Read(B[0], 24) <> 24 then Exit;
    finally
      F.Free;
    end;
  except
    Exit;
  end;
  for i := 0 to 7 do
    if B[i] <> Magic[i] then Exit;
  { the first chunk is IHDR: length, "IHDR", width, height, big-endian }
  if (B[12] <> Ord('I')) or (B[13] <> Ord('H')) or (B[14] <> Ord('D')) or (B[15] <> Ord('R')) then Exit;
  if (B[16] > $7F) or (B[20] > $7F) then Exit;
  W := (B[16] shl 24) or (B[17] shl 16) or (B[18] shl 8) or B[19];
  H := (B[20] shl 24) or (B[21] shl 16) or (B[22] shl 8) or B[23];
  Result := (W > 0) and (H > 0);
end;

var
  GCrcTable: array[0..255] of Cardinal;
  GCrcReady: Boolean = False;

procedure BuildCrcTable;
var
  n, k: Integer;
  c: Cardinal;
begin
  for n := 0 to 255 do
  begin
    c := Cardinal(n);
    for k := 0 to 7 do
      if (c and 1) <> 0 then c := Cardinal($EDB88320) xor (c shr 1)
      else c := c shr 1;
    GCrcTable[n] := c;
  end;
  GCrcReady := True;
end;

function Crc32Of(const Tag: array of Byte; const Data: TBytes): Cardinal;
var
  i: Integer;
  c: Cardinal;
begin
  if not GCrcReady then BuildCrcTable;
  c := Cardinal($FFFFFFFF);
  for i := 0 to High(Tag) do
    c := GCrcTable[(c xor Tag[i]) and $FF] xor (c shr 8);
  for i := 0 to High(Data) do
    c := GCrcTable[(c xor Data[i]) and $FF] xor (c shr 8);
  Result := c xor Cardinal($FFFFFFFF);
end;

procedure PutBE32(S: TStream; V: Cardinal);
var
  B: array[0..3] of Byte;
begin
  B[0] := (V shr 24) and $FF;
  B[1] := (V shr 16) and $FF;
  B[2] := (V shr 8) and $FF;
  B[3] := V and $FF;
  S.WriteBuffer(B[0], 4);
end;

procedure PutChunk(S: TStream; const Tag: string; const Data: TBytes);
var
  T: array[0..3] of Byte;
  i: Integer;
begin
  for i := 0 to 3 do T[i] := Ord(Tag[i + 1]);
  PutBE32(S, Cardinal(Length(Data)));
  S.WriteBuffer(T[0], 4);
  if Length(Data) > 0 then S.WriteBuffer(Data[0], Length(Data));
  PutBE32(S, Crc32Of(T, Data));
end;

function Deflated(const Raw: TBytes): TBytes;
var
  Dest: TMemoryStream;
  {$IFDEF FPC}
  Z: TCompressionStream;
  {$ELSE}
  Z: TZCompressionStream;
  {$ENDIF}
begin
  Result := nil;
  Dest := TMemoryStream.Create;
  try
    {$IFDEF FPC}
    Z := TCompressionStream.Create(clDefault, Dest);
    {$ELSE}
    Z := TZCompressionStream.Create(clDefault, Dest);
    {$ENDIF}
    try
      if Length(Raw) > 0 then Z.WriteBuffer(Raw[0], Length(Raw));
    finally
      Z.Free;   { flushes the last block into Dest }
    end;
    SetLength(Result, Dest.Size);
    if Dest.Size > 0 then
    begin
      Dest.Position := 0;
      Dest.ReadBuffer(Result[0], Dest.Size);
    end;
  finally
    Dest.Free;
  end;
end;

function EncodePng(const RGB: TBytes; W, H: Integer): TBytes;
const
  Magic: array[0..7] of Byte = ($89, $50, $4E, $47, $0D, $0A, $1A, $0A);
var
  Raw, Hdr, Empty: TBytes;
  Outp: TMemoryStream;
  y, Row: Integer;
begin
  Result := nil;
  if (W <= 0) or (H <= 0) or (W > 32767) or (H > 32767) then Exit;
  if Length(RGB) <> W * H * 3 then Exit;
  { each row: one filter byte (0 = none), then the row's pixels }
  Row := W * 3;
  SetLength(Raw, (Row + 1) * H);
  for y := 0 to H - 1 do
  begin
    Raw[y * (Row + 1)] := 0;
    Move(RGB[y * Row], Raw[y * (Row + 1) + 1], Row);
  end;
  SetLength(Hdr, 13);
  Hdr[0] := (W shr 24) and $FF; Hdr[1] := (W shr 16) and $FF;
  Hdr[2] := (W shr 8) and $FF;  Hdr[3] := W and $FF;
  Hdr[4] := (H shr 24) and $FF; Hdr[5] := (H shr 16) and $FF;
  Hdr[6] := (H shr 8) and $FF;  Hdr[7] := H and $FF;
  Hdr[8] := 8;    { bits per channel }
  Hdr[9] := 2;    { colour type: RGB }
  Hdr[10] := 0;   { compression: deflate }
  Hdr[11] := 0;   { filter method }
  Hdr[12] := 0;   { not interlaced }
  Empty := nil;
  Outp := TMemoryStream.Create;
  try
    Outp.WriteBuffer(Magic[0], 8);
    PutChunk(Outp, 'IHDR', Hdr);
    PutChunk(Outp, 'IDAT', Deflated(Raw));
    PutChunk(Outp, 'IEND', Empty);
    SetLength(Result, Outp.Size);
    Outp.Position := 0;
    Outp.ReadBuffer(Result[0], Outp.Size);
  finally
    Outp.Free;
  end;
end;

{ ---- what a backend need not have ---- }

function TScreenBackend.Foreground(out W: TScreenWindow): Boolean;
begin
  W := Default(TScreenWindow);
  Result := False;
end;

function TScreenBackend.WindowInfo(const Id: string; out W: TScreenWindow; out Err: string): Boolean;
var
  Wins: TScreenWindowArray;
  i: Integer;
begin
  W := Default(TScreenWindow);
  if not ListWindows(Wins, Err) then Exit(False);
  for i := 0 to High(Wins) do
    if Wins[i].Id = Id then
    begin
      W := Wins[i];
      Exit(True);
    end;
  Err := 'no window has the id "' + Id + '" (use an id screen_windows listed)';
  Result := False;
end;

function TScreenBackend.IsForeground(const Id: string): TScreenTri;
var
  W: TScreenWindow;
begin
  if not Foreground(W) then Exit(stUnknown);
  if W.Id = Id then Result := stYes else Result := stNo;
end;

function TScreenBackend.FocusProc: TScreenProc;
begin
  Result := Default(TScreenProc);
end;

function TScreenBackend.UnderPointerProc: TScreenProc;
begin
  Result := Default(TScreenProc);
end;

function TScreenBackend.PersonInputNow: TScreenTri;
begin
  Result := stUnknown;
end;

function TScreenBackend.Sample(const Region: TScreenRect; out Frame: TBytes; out Err: string): Boolean;
begin
  Frame := nil;
  Err := 'Watching the screen for changes is not supported on this platform yet.';
  Result := False;
end;

function TScreenBackend.ReadUI(const WindowId: string; AtPoint: Boolean; X, Y, MaxDepth,
  MaxNodes: Integer; out Nodes: TScreenNodeArray; out Truncated: Boolean; out Err: string): Boolean;
begin
  Nodes := nil;
  Truncated := False;
  Err := 'Reading a window''s controls as text is not supported here yet (it needs ' +
         'Windows UI Automation). Use screen_capture.';
  Result := False;
end;

{ ---- no backend: macOS, and anything else ---- }

type
  TUnsupportedScreen = class(TScreenBackend)
  public
    function Name: string; override;
    function Available(out Why: string): Boolean; override;
    function ScreenSize(out W, H: Integer; out Err: string): Boolean; override;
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
  end;

const
  NotSupportedYet =
    {$IFDEF DARWIN}
    'Computer use is not supported yet on macOS.';
    {$ELSE}
    'Computer use is not supported yet on this platform (Linux with X11 and Windows are).';
    {$ENDIF}

function TUnsupportedScreen.Name: string;
begin
  Result := 'none';
end;

function TUnsupportedScreen.Available(out Why: string): Boolean;
begin
  Why := NotSupportedYet;
  Result := False;
end;

function TUnsupportedScreen.ScreenSize(out W, H: Integer; out Err: string): Boolean;
begin
  W := 0; H := 0; Err := NotSupportedYet; Result := False;
end;

function TUnsupportedScreen.PointerPos(out P: TScreenPoint; out Err: string): Boolean;
begin
  P.X := 0; P.Y := 0; Err := NotSupportedYet; Result := False;
end;

function TUnsupportedScreen.Locked: TScreenTri;
begin
  Result := stUnknown;
end;

function TUnsupportedScreen.FocusTitle: string;
begin
  Result := '';
end;

function TUnsupportedScreen.TitleUnderPointer: string;
begin
  Result := '';
end;

function TUnsupportedScreen.FocusIsPassword: TScreenTri;
begin
  Result := stUnknown;
end;

function TUnsupportedScreen.Capture(const Region: TScreenRect; OutW, OutH: Integer;
  const OutFile: string; out Err: string): Boolean;
begin
  Err := NotSupportedYet; Result := False;
end;

function TUnsupportedScreen.MoveTo(X, Y: Integer; out Err: string): Boolean;
begin
  Err := NotSupportedYet; Result := False;
end;

function TUnsupportedScreen.Click(X, Y, Button, Count: Integer; out Err: string): Boolean;
begin
  Err := NotSupportedYet; Result := False;
end;

function TUnsupportedScreen.Scroll(X, Y, DX, DY: Integer; out Err: string): Boolean;
begin
  Err := NotSupportedYet; Result := False;
end;

function TUnsupportedScreen.TypeText(const Text: string; out Err: string): Boolean;
begin
  Err := NotSupportedYet; Result := False;
end;

function TUnsupportedScreen.PressKeys(const Chords: TScreenChordArray; out Err: string): Boolean;
begin
  Err := NotSupportedYet; Result := False;
end;

function TUnsupportedScreen.ListWindows(out Wins: TScreenWindowArray; out Err: string): Boolean;
begin
  Wins := nil; Err := NotSupportedYet; Result := False;
end;

function TUnsupportedScreen.RaiseWindow(const Id: string; out Err: string): Boolean;
begin
  Err := NotSupportedYet; Result := False;
end;

{$IFDEF LINUX}
{ ---- Linux: X11 through xdotool and a screenshot program ---- }

type
  TX11Screen = class(TScreenBackend)
  private
    function Tool(const Exe: string): string;
    function Run(const Exe: string; const Args: array of string;
      out Output: string): Integer;
    function XDo(const Args: array of string; out Output, Err: string): Boolean;
    function ActiveId(out Id: string; out FromWM: Boolean): Boolean;
    function ProcOfWindow(const Id: string): TScreenProc;
  public
    function Name: string; override;
    function Available(out Why: string): Boolean; override;
    function ScreenSize(out W, H: Integer; out Err: string): Boolean; override;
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
    function Foreground(out W: TScreenWindow): Boolean; override;
    function WindowInfo(const Id: string; out W: TScreenWindow; out Err: string): Boolean; override;
    function IsForeground(const Id: string): TScreenTri; override;
    function FocusProc: TScreenProc; override;
    function UnderPointerProc: TScreenProc; override;
    function Sample(const Region: TScreenRect; out Frame: TBytes; out Err: string): Boolean; override;
  end;

const
  X11RunMs = 15000;   { no one of these programs has a reason to take longer }

(* The program's full path from PATH, '' when it is not there. Only
   absolute PATH entries count: a relative one (or an empty one, which
   means the current directory) would let a file named xdotool in the
   workspace be what moves the pointer. *)
function TX11Screen.Tool(const Exe: string): string;
var
  Dirs: TStringList;
  i: Integer;
  Cand: string;
begin
  Result := '';
  Dirs := TStringList.Create;
  try
    Dirs.Delimiter := ':';
    Dirs.StrictDelimiter := True;
    Dirs.DelimitedText := GetEnvironmentVariable('PATH');
    for i := 0 to Dirs.Count - 1 do
    begin
      if (Dirs[i] = '') or (Dirs[i][1] <> '/') then Continue;
      Cand := IncludeTrailingPathDelimiter(Dirs[i]) + Exe;
      if not FileExists(Cand) then Continue;
      {$IFDEF FPC}
      if fpAccess(PChar(Cand), X_OK) <> 0 then Continue;
      {$ENDIF}
      Exit(Cand);
    end;
  finally
    Dirs.Free;
  end;
end;

function TX11Screen.Run(const Exe: string; const Args: array of string;
  out Output: string): Integer;
var
  L: TStringList;
  i: Integer;
begin
  L := TStringList.Create;
  try
    for i := 0 to High(Args) do L.Add(Args[i]);
    Result := RunArgvCapture(Exe, L, '', Output, X11RunMs);
  finally
    L.Free;
  end;
end;

function TX11Screen.XDo(const Args: array of string; out Output, Err: string): Boolean;
var
  Exe: string;
  Code: Integer;
begin
  Output := '';
  Err := '';
  Exe := Tool('xdotool');
  if Exe = '' then
  begin
    Err := 'xdotool is not installed (not on PATH); it is what moves the pointer and presses keys.';
    Exit(False);
  end;
  Code := Run(Exe, Args, Output);
  Result := Code = 0;
  if not Result then
    Err := Format('xdotool %s failed (exit %d): %s', [Args[0], Code, Trim(Output)]);
end;

function TX11Screen.Name: string;
begin
  Result := 'x11';
end;

function TX11Screen.Available(out Why: string): Boolean;
begin
  Why := '';
  Result := False;
  if (GetEnvironmentVariable('WAYLAND_DISPLAY') <> '') or
     SameText(GetEnvironmentVariable('XDG_SESSION_TYPE'), 'wayland') then
  begin
    Why := 'Computer use is not supported yet on Wayland (this is a Wayland session); ' +
           'on Linux it needs an X11 session.';
    Exit;
  end;
  if GetEnvironmentVariable('DISPLAY') = '' then
  begin
    Why := 'No X display: DISPLAY is not set for the PasClaw process, so there is no screen to see.';
    Exit;
  end;
  if Tool('xdotool') = '' then
  begin
    Why := 'xdotool is not installed (not on PATH). Computer use on Linux needs xdotool, ' +
           'and import (ImageMagick) or scrot for screenshots.';
    Exit;
  end;
  Result := True;
end;

function ShellVar(const Text, Key: string; out V: Integer): Boolean;
var
  L: TStringList;
  i: Integer;
  S: string;
begin
  Result := False;
  V := 0;
  L := TStringList.Create;
  try
    L.Text := Text;
    for i := 0 to L.Count - 1 do
    begin
      S := Trim(L[i]);
      if Copy(S, 1, Length(Key) + 1) = Key + '=' then
        Exit(TryStrToInt(Copy(S, Length(Key) + 2, MaxInt), V));
    end;
  finally
    L.Free;
  end;
end;

function TX11Screen.ScreenSize(out W, H: Integer; out Err: string): Boolean;
var
  Outp, S: string;
  P: Integer;
begin
  W := 0; H := 0;
  if not XDo(['getdisplaygeometry'], Outp, Err) then Exit(False);
  S := Trim(Outp);
  P := Pos(' ', S);
  Result := (P > 0) and TryStrToInt(Copy(S, 1, P - 1), W) and
            TryStrToInt(Trim(Copy(S, P + 1, MaxInt)), H) and (W > 0) and (H > 0);
  if not Result then Err := 'xdotool getdisplaygeometry said "' + S + '"';
end;

function TX11Screen.PointerPos(out P: TScreenPoint; out Err: string): Boolean;
var
  Outp: string;
begin
  P.X := 0; P.Y := 0;
  if not XDo(['getmouselocation', '--shell'], Outp, Err) then Exit(False);
  Result := ShellVar(Outp, 'X', P.X) and ShellVar(Outp, 'Y', P.Y);
  if not Result then Err := 'xdotool getmouselocation said "' + Trim(Outp) + '"';
end;

(* systemd's word on the session: `loginctl show-session <id> -p LockedHint`
   prints LockedHint=yes while the lock screen is up. Without loginctl, or
   without a session id, there is no cheap way to know, and the answer is
   stUnknown -- which the tools treat as "not known to be locked". *)
function TX11Screen.Locked: TScreenTri;
var
  Exe, Sid, Outp: string;
  i: Integer;
begin
  Result := stUnknown;
  Sid := GetEnvironmentVariable('XDG_SESSION_ID');
  if Sid = '' then Exit;
  for i := 1 to Length(Sid) do
    if not CharInSet(Sid[i], ['0'..'9', 'a'..'z', 'A'..'Z', '_', '-']) then Exit;
  Exe := Tool('loginctl');
  if Exe = '' then Exit;
  if Run(Exe, ['show-session', Sid, '-p', 'LockedHint'], Outp) <> 0 then Exit;
  Outp := LowerCase(Trim(Outp));
  if Pos('lockedhint=yes', Outp) > 0 then Result := stYes
  else if Pos('lockedhint=no', Outp) > 0 then Result := stNo;
end;

function TX11Screen.FocusTitle: string;
var
  Outp, Err: string;
begin
  Result := '';
  if XDo(['getactivewindow', 'getwindowname'], Outp, Err) then
    Result := Trim(Outp)
  else if XDo(['getwindowfocus', 'getwindowname'], Outp, Err) then
    Result := Trim(Outp);
end;

function TX11Screen.TitleUnderPointer: string;
var
  Outp, Err: string;
  Id, i: Integer;
  P: TScreenPoint;
  Wins: TScreenWindowArray;
begin
  Result := '';
  if not XDo(['getmouselocation', '--shell'], Outp, Err) then Exit;
  if ShellVar(Outp, 'WINDOW', Id) and (Id > 0) then
  begin
    if XDo(['getwindowname', IntToStr(Id)], Outp, Err) then Result := Trim(Outp);
    Exit;
  end;
  (* WINDOW=0: xdotool looks for the window the window manager manages,
     and there is no window manager (a bare X server). Fall back to the
     named windows whose rectangle holds the pointer. Without stacking
     order there is no telling which is on top, so all of them are named:
     the caller asks "could this be such-and-such a window", and for that
     too many titles is the safe mistake. *)
  if not (ShellVar(Outp, 'X', P.X) and ShellVar(Outp, 'Y', P.Y)) then Exit;
  if not ListWindows(Wins, Err) then Exit;
  for i := 0 to High(Wins) do
    if (P.X >= Wins[i].Rect.X) and (P.Y >= Wins[i].Rect.Y) and
       (P.X < Wins[i].Rect.X + Wins[i].Rect.W) and (P.Y < Wins[i].Rect.Y + Wins[i].Rect.H) then
    begin
      if Result <> '' then Result := Result + ' | ';
      Result := Result + Wins[i].Title;
    end;
end;

function TX11Screen.FocusIsPassword: TScreenTri;
begin
  { X has no way to ask "is the focused control a password box". }
  Result := stUnknown;
end;

function TX11Screen.Capture(const Region: TScreenRect; OutW, OutH: Integer;
  const OutFile: string; out Err: string): Boolean;
var
  Exe, Outp: string;
  L: TStringList;
  Code: Integer;
begin
  Err := '';
  Result := False;
  L := TStringList.Create;
  try
    Exe := Tool('import');
    if Exe <> '' then
    begin
      L.Add('-silent');
      L.Add('-window'); L.Add('root');
      if Region.W > 0 then
      begin
        L.Add('-crop');
        L.Add(Format('%dx%d+%d+%d', [Region.W, Region.H, Region.X, Region.Y]));
        L.Add('+repage');
      end;
      if (OutW > 0) and (OutH > 0) then
      begin
        L.Add('-resize'); L.Add(Format('%dx%d!', [OutW, OutH]));
      end;
      { plain 8-bit RGB: left alone, ImageMagick writes a grey screen as a
        16-bit greyscale PNG }
      L.Add('-depth'); L.Add('8');
      L.Add('-define'); L.Add('png:color-type=2');
      L.Add('png:' + OutFile);
    end
    else
    begin
      Exe := Tool('scrot');
      if Exe = '' then
      begin
        Err := 'No screenshot program: neither import (ImageMagick) nor scrot is installed (not on PATH).';
        Exit;
      end;
      { scrot cannot scale; the picture comes back at the screen's size }
      L.Add('-o');
      if Region.W > 0 then
      begin
        L.Add('-a');
        L.Add(Format('%d,%d,%d,%d', [Region.X, Region.Y, Region.W, Region.H]));
      end;
      L.Add(OutFile);
    end;
    Code := RunArgvCapture(Exe, L, '', Outp, X11RunMs);
    Result := (Code = 0) and FileExists(OutFile);
    if not Result then
      Err := Format('%s failed (exit %d): %s', [ExtractFileName(Exe), Code, Trim(Outp)]);
  finally
    L.Free;
  end;
end;

function TX11Screen.MoveTo(X, Y: Integer; out Err: string): Boolean;
var
  Outp: string;
begin
  Result := XDo(['mousemove', IntToStr(X), IntToStr(Y)], Outp, Err);
end;

function TX11Screen.Click(X, Y, Button, Count: Integer; out Err: string): Boolean;
var
  Outp: string;
begin
  if Count > 1 then
    Result := XDo(['mousemove', IntToStr(X), IntToStr(Y), 'click', '--repeat',
                   IntToStr(Count), '--delay', '90', IntToStr(Button)], Outp, Err)
  else
    Result := XDo(['mousemove', IntToStr(X), IntToStr(Y), 'click', IntToStr(Button)], Outp, Err);
end;

function TX11Screen.Scroll(X, Y, DX, DY: Integer; out Err: string): Boolean;
var
  Outp: string;
begin
  { X has no wheel event: a notch is a click of button 4 (up), 5 (down),
    6 (left) or 7 (right). }
  Result := XDo(['mousemove', IntToStr(X), IntToStr(Y)], Outp, Err);
  if Result and (DY <> 0) then
  begin
    if DY > 0 then
      Result := XDo(['click', '--repeat', IntToStr(DY), '--delay', '30', '5'], Outp, Err)
    else
      Result := XDo(['click', '--repeat', IntToStr(-DY), '--delay', '30', '4'], Outp, Err);
  end;
  if Result and (DX <> 0) then
  begin
    if DX > 0 then
      Result := XDo(['click', '--repeat', IntToStr(DX), '--delay', '30', '7'], Outp, Err)
    else
      Result := XDo(['click', '--repeat', IntToStr(-DX), '--delay', '30', '6'], Outp, Err);
  end;
end;

function TX11Screen.TypeText(const Text: string; out Err: string): Boolean;
var
  Outp: string;
begin
  { "--" ends xdotool's options, so text that starts with a dash is text }
  Result := XDo(['type', '--delay', '12', '--', Text], Outp, Err);
end;

function XChord(const C: TScreenChord): string;
var
  N: Integer;
begin
  Result := '';
  if smCtrl  in C.Mods then Result := Result + 'ctrl+';
  if smAlt   in C.Mods then Result := Result + 'alt+';
  if smShift in C.Mods then Result := Result + 'shift+';
  if smSuper in C.Mods then Result := Result + 'super+';
  N := FunctionKeyNumber(C.Key);
  if Length(C.Key) = 1 then
    Result := Result + C.Key
  else if N > 0 then
    Result := Result + 'F' + IntToStr(N)
  else
    Result := Result + NamedKeys[NamedKeyIndex(C.Key)].XSym;
end;

function TX11Screen.PressKeys(const Chords: TScreenChordArray; out Err: string): Boolean;
var
  Exe, Outp: string;
  L: TStringList;
  i, Code: Integer;
begin
  Err := '';
  for i := 0 to High(Chords) do
    if not ScreenKeyKnown(Chords[i].Key) then
    begin
      Err := 'unknown key "' + Chords[i].Key + '"';
      Exit(False);
    end;
  Exe := Tool('xdotool');
  if Exe = '' then
  begin
    Err := 'xdotool is not installed (not on PATH); it is what moves the pointer and presses keys.';
    Exit(False);
  end;
  L := TStringList.Create;
  try
    L.Add('key');
    L.Add('--delay'); L.Add('40');
    for i := 0 to High(Chords) do L.Add(XChord(Chords[i]));
    Code := RunArgvCapture(Exe, L, '', Outp, X11RunMs);
    Result := Code = 0;
    if not Result then
      Err := Format('xdotool key failed (exit %d): %s', [Code, Trim(Outp)]);
  finally
    L.Free;
  end;
end;

function AllDigits(const S: string): Boolean;
var
  i: Integer;
begin
  Result := (S <> '') and (Length(S) <= 12);
  for i := 1 to Length(S) do
    if (S[i] < '0') or (S[i] > '9') then Exit(False);
end;

function TX11Screen.ListWindows(out Wins: TScreenWindowArray; out Err: string): Boolean;
const
  MaxWindows = 60;
var
  Outp, One, Ignore, Title, Geo: string;
  Ids, Lines: TStringList;
  i, N, P: Integer;
  W: TScreenWindow;
begin
  Wins := nil;
  { every visible window (".*" and not an empty pattern: an empty argument
    does not survive being passed to a program). xdotool search exits 1,
    saying nothing, when no window matches: that is an empty list. }
  if not XDo(['search', '--onlyvisible', '--name', '.*'], Outp, Err) then
  begin
    if (Tool('xdotool') = '') or (Trim(Outp) <> '') then Exit(False);
    Err := '';
    Exit(True);
  end;
  N := 0;
  Ids := TStringList.Create;
  Lines := TStringList.Create;
  try
    Ids.Text := Outp;
    for i := 0 to Ids.Count - 1 do
    begin
      if N >= MaxWindows then Break;
      W.Id := Trim(Ids[i]);
      if not AllDigits(W.Id) then Continue;
      { the name on the first line, then X= Y= WIDTH= HEIGHT= }
      if not XDo(['getwindowname', W.Id, 'getwindowgeometry', '--shell', W.Id], One, Ignore) then
        Continue;
      Lines.Text := One;
      if Lines.Count < 2 then Continue;
      Title := Lines[0];
      { a window with no name is a frame or a helper, not something to list }
      if (Trim(Title) = '') or (Copy(Title, 1, 7) = 'WINDOW=') then Continue;
      { past the name's line, so a window called "X=5" is not read as a position }
      P := Pos(#10, One);
      Geo := Copy(One, P + 1, MaxInt);
      if not (ShellVar(Geo, 'X', W.Rect.X) and ShellVar(Geo, 'Y', W.Rect.Y) and
              ShellVar(Geo, 'WIDTH', W.Rect.W) and ShellVar(Geo, 'HEIGHT', W.Rect.H)) then Continue;
      W.Title := Title;
      SetLength(Wins, N + 1);
      Wins[N] := W;
      Inc(N);
    end;
  finally
    Lines.Free;
    Ids.Free;
  end;
  Result := True;
end;

function TX11Screen.RaiseWindow(const Id: string; out Err: string): Boolean;
var
  Outp, Err2: string;
begin
  if not AllDigits(Id) then
  begin
    Err := 'not a window id: "' + Id + '" (use an id screen_windows listed)';
    Exit(False);
  end;
  { windowactivate asks the window manager; without one that answers,
    raise and focus the window directly }
  Result := XDo(['windowactivate', Id], Outp, Err);
  if not Result then
  begin
    Result := XDo(['windowraise', Id, 'windowfocus', Id], Outp, Err2);
    if Result then Err := '' else Err := Err + '; ' + Err2;
  end;
end;

(* The window with the keyboard: the one the window manager calls active
   (_NET_ACTIVE_WINDOW, FromWM), or, with no window manager to ask, the
   one X gives the keys to. *)
function TX11Screen.ActiveId(out Id: string; out FromWM: Boolean): Boolean;
var
  Outp, Err: string;
begin
  Id := '';
  FromWM := XDo(['getactivewindow'], Outp, Err) and AllDigits(Trim(Outp));
  if FromWM then
  begin
    Id := Trim(Outp);
    Exit(True);
  end;
  Result := XDo(['getwindowfocus'], Outp, Err) and AllDigits(Trim(Outp));
  if Result then Id := Trim(Outp);
end;

function TX11Screen.WindowInfo(const Id: string; out W: TScreenWindow; out Err: string): Boolean;
var
  One, Geo: string;
  P: Integer;
begin
  W := Default(TScreenWindow);
  if not AllDigits(Id) then
  begin
    Err := 'not a window id: "' + Id + '" (use an id screen_windows listed)';
    Exit(False);
  end;
  if not XDo(['getwindowname', Id, 'getwindowgeometry', '--shell', Id], One, Err) then
  begin
    Err := 'no window has the id ' + Id + ' (use an id screen_windows listed)';
    Exit(False);
  end;
  P := Pos(#10, One);
  if P = 0 then
  begin
    Err := 'xdotool did not describe window ' + Id;
    Exit(False);
  end;
  Geo := Copy(One, P + 1, MaxInt);
  Result := ShellVar(Geo, 'X', W.Rect.X) and ShellVar(Geo, 'Y', W.Rect.Y) and
            ShellVar(Geo, 'WIDTH', W.Rect.W) and ShellVar(Geo, 'HEIGHT', W.Rect.H);
  if not Result then
  begin
    Err := 'xdotool did not say where window ' + Id + ' is';
    Exit;
  end;
  W.Id := Id;
  W.Title := Trim(Copy(One, 1, P - 1));
end;

function TX11Screen.Foreground(out W: TScreenWindow): Boolean;
var
  Id, Err: string;
  FromWM: Boolean;
begin
  W := Default(TScreenWindow);
  Result := ActiveId(Id, FromWM) and WindowInfo(Id, W, Err);
end;

function TX11Screen.IsForeground(const Id: string): TScreenTri;
var
  Cur: string;
  FromWM: Boolean;
begin
  if not ActiveId(Cur, FromWM) then Exit(stUnknown);
  if StrToInt64Def(Cur, -1) = StrToInt64Def(Id, -2) then Exit(stYes);
  { with no window manager the keys may go to a window INSIDE the one
    named, which has another id: not a no }
  if FromWM then Result := stNo else Result := stUnknown;
end;

(* The process a window says it belongs to (_NET_WM_PID), and its program.
   A window that does not say -- or a process that cannot be looked at --
   is not Known, and the caller goes by the title as before. *)
function TX11Screen.ProcOfWindow(const Id: string): TScreenProc;
var
  Outp, Err: string;
  Pid: Integer;
  {$IFDEF FPC}
  Link: string;
  {$ENDIF}
begin
  Result := Default(TScreenProc);
  if not AllDigits(Id) then Exit;
  if not XDo(['getwindowpid', Id], Outp, Err) then Exit;
  if (not TryStrToInt(Trim(Outp), Pid)) or (Pid <= 0) then Exit;
  Result.Known := True;
  Result.Own := Cardinal(Pid) = Cardinal(GetProcessID);
  {$IFDEF FPC}
  Link := string(fpReadLink('/proc/' + IntToStr(Pid) + '/exe'));
  Result.Exe := LowerCase(ExtractFileName(Link));
  {$ENDIF}
  { a program that was replaced on disk while it runs }
  if Pos(' (deleted)', Result.Exe) > 0 then
    Result.Exe := Copy(Result.Exe, 1, Pos(' (deleted)', Result.Exe) - 1);
end;

function TX11Screen.FocusProc: TScreenProc;
var
  Id: string;
  FromWM: Boolean;
begin
  Result := Default(TScreenProc);
  if ActiveId(Id, FromWM) then Result := ProcOfWindow(Id);
end;

function TX11Screen.UnderPointerProc: TScreenProc;
var
  Outp, Err: string;
  Id: Integer;
begin
  Result := Default(TScreenProc);
  if not XDo(['getmouselocation', '--shell'], Outp, Err) then Exit;
  { WINDOW=0 (no window manager): TitleUnderPointer names every window
    there, and none of them is singled out to ask about }
  if ShellVar(Outp, 'WINDOW', Id) and (Id > 0) then
    Result := ProcOfWindow(IntToStr(Id));
end;

var
  GSampleSeq: Integer = 0;

function TX11Screen.Sample(const Region: TScreenRect; out Frame: TBytes; out Err: string): Boolean;
var
  Exe, Outp, Tmp: string;
  L: TStringList;
  Code: Integer;
  F: TFileStream;
begin
  Frame := nil;
  Err := '';
  Result := False;
  Exe := Tool('import');
  if Exe = '' then
  begin
    Err := 'Watching the screen for changes needs import (ImageMagick), which is not installed (not on PATH).';
    Exit;
  end;
  Inc(GSampleSeq);
  Tmp := IncludeTrailingPathDelimiter(GetTempDir) +
         Format('pasclaw-sample-%d-%d.rgb', [Integer(GetProcessID), GSampleSeq]);
  L := TStringList.Create;
  try
    L.Add('-silent');
    L.Add('-window'); L.Add('root');
    if Region.W > 0 then
    begin
      L.Add('-crop');
      L.Add(Format('%dx%d+%d+%d', [Region.W, Region.H, Region.X, Region.Y]));
      L.Add('+repage');
    end;
    L.Add('-resize'); L.Add(Format('%dx%d!', [ScreenSampleW, ScreenSampleH]));
    L.Add('-depth'); L.Add('8');
    L.Add('rgb:' + Tmp);
    Code := RunArgvCapture(Exe, L, '', Outp, X11RunMs);
    if (Code <> 0) or not FileExists(Tmp) then
    begin
      Err := Format('import failed (exit %d): %s', [Code, Trim(Outp)]);
      Exit;
    end;
    try
      F := TFileStream.Create(Tmp, fmOpenRead or fmShareDenyNone);
      try
        if F.Size = ScreenSampleW * ScreenSampleH * 3 then
        begin
          SetLength(Frame, F.Size);
          F.ReadBuffer(Frame[0], F.Size);
          Result := True;
        end
        else
          Err := 'import wrote a sample of the wrong size';
      finally
        F.Free;
      end;
    except
      on E: Exception do Err := 'could not read the sample: ' + E.Message;
    end;
  finally
    L.Free;
    SysUtils.DeleteFile(Tmp);
  end;
end;
{$ENDIF LINUX}

{$IFDEF MSWINDOWS}
{ ---- Windows: the Win32 API ----

  Tested under Wine (see the unit header for what that does not cover). }

type
  { INPUT, as SendInput takes it, declared here so both compilers see one
    layout (their own Windows units name its fields differently). The
    union starts on a pointer boundary, hence Pad on 64 bits; the
    keyboard form is shorter than the mouse form and is padded to match. }
  TCUMouseInput = record
    InputType: Cardinal;      { INPUT_MOUSE = 0 }
    {$IF SizeOf(Pointer) = 8}
    Pad: Cardinal;
    {$IFEND}
    dx, dy: LongInt;
    mouseData: Cardinal;
    dwFlags: Cardinal;
    time: Cardinal;
    dwExtraInfo: NativeUInt;
  end;

  TCUKeyInput = record
    InputType: Cardinal;      { INPUT_KEYBOARD = 1 }
    {$IF SizeOf(Pointer) = 8}
    Pad: Cardinal;
    {$IFEND}
    wVk: Word;
    wScan: Word;
    dwFlags: Cardinal;
    time: Cardinal;
    dwExtraInfo: NativeUInt;
    Tail: array[0..7] of Byte;
  end;

  { GUITHREADINFO }
  TCUGuiThreadInfo = record
    cbSize: Cardinal;
    flags: Cardinal;
    hwndActive, hwndFocus, hwndCapture, hwndMenuOwner, hwndMoveSize, hwndCaret: HWND;
    rcCaret: TRect;
  end;

const
  CU_INPUT_MOUSE    = 0;
  CU_INPUT_KEYBOARD = 1;
  CU_EXTENDEDKEY    = $0001;
  CU_KEYUP          = $0002;
  CU_UNICODE        = $0004;
  CU_LEFTDOWN       = $0002;
  CU_LEFTUP         = $0004;
  CU_RIGHTDOWN      = $0008;
  CU_RIGHTUP        = $0010;
  CU_MIDDLEDOWN     = $0020;
  CU_MIDDLEUP       = $0040;
  CU_WHEEL          = $0800;
  CU_HWHEEL         = $1000;
  CU_WHEEL_DELTA    = 120;
  CU_ES_PASSWORD    = $0020;
  CU_DESKTOP_SWITCH = $0100;   { DESKTOP_SWITCHDESKTOP }

function CU_SendInput(cInputs: Cardinal; pInputs: Pointer; cbSize: Integer): Cardinal; stdcall;
  external 'user32.dll' name 'SendInput';
function CU_GetGUIThreadInfo(idThread: Cardinal; pgui: Pointer): LongBool; stdcall;
  external 'user32.dll' name 'GetGUIThreadInfo';
function CU_OpenInputDesktop(dwFlags: Cardinal; fInherit: LongBool; dwAccess: Cardinal): THandle; stdcall;
  external 'user32.dll' name 'OpenInputDesktop';
function CU_CloseDesktop(hDesktop: THandle): LongBool; stdcall;
  external 'user32.dll' name 'CloseDesktop';
function CU_GetAncestor(Wnd: HWND; gaFlags: Cardinal): HWND; stdcall;
  external 'user32.dll' name 'GetAncestor';
function CU_GetClassNameW(Wnd: HWND; Buf: PWideChar; MaxCount: Integer): Integer; stdcall;
  external 'user32.dll' name 'GetClassNameW';
function CU_MapVirtualKeyW(uCode, uMapType: Cardinal): Cardinal; stdcall;
  external 'user32.dll' name 'MapVirtualKeyW';
function CU_GetWindowTextW(Wnd: HWND; Buf: PWideChar; MaxCount: Integer): Integer; stdcall;
  external 'user32.dll' name 'GetWindowTextW';
{ declared here, not taken from the compilers' own Windows units, which
  give several of these different names and parameter types }
function CU_GetWindowThreadProcessId(Wnd: HWND; Pid: Pointer): Cardinal; stdcall;
  external 'user32.dll' name 'GetWindowThreadProcessId';
function CU_AttachThreadInput(idAttach, idAttachTo: Cardinal; fAttach: LongBool): LongBool; stdcall;
  external 'user32.dll' name 'AttachThreadInput';
function CU_GetWindow(Wnd: HWND; Cmd: Cardinal): HWND; stdcall;
  external 'user32.dll' name 'GetWindow';
function CU_BringWindowToTop(Wnd: HWND): LongBool; stdcall;
  external 'user32.dll' name 'BringWindowToTop';
function CU_GetAsyncKeyState(vKey: Integer): SmallInt; stdcall;
  external 'user32.dll' name 'GetAsyncKeyState';
function CU_GetCurrentThreadId: Cardinal; stdcall;
  external 'kernel32.dll' name 'GetCurrentThreadId';
function CU_GetCurrentProcessId: Cardinal; stdcall;
  external 'kernel32.dll' name 'GetCurrentProcessId';
function CU_OpenProcess(Access: Cardinal; Inherit: LongBool; Pid: Cardinal): THandle; stdcall;
  external 'kernel32.dll' name 'OpenProcess';
function CU_GetTickCount: Cardinal; stdcall;
  external 'kernel32.dll' name 'GetTickCount';
function CU_EnumDisplaySettingsW(DeviceName: PWideChar; ModeNum: Cardinal; DevMode: Pointer): LongBool; stdcall;
  external 'user32.dll' name 'EnumDisplaySettingsW';
function CU_CoInitializeEx(Reserved: Pointer; CoInit: Cardinal): HRESULT; stdcall;
  external 'ole32.dll' name 'CoInitializeEx';
procedure CU_CoUninitialize; stdcall;
  external 'ole32.dll' name 'CoUninitialize';
function CU_CoCreateInstance(const ClsId: TGUID; Outer: Pointer; ClsContext: Cardinal;
  const IId: TGUID; out Obj): HRESULT; stdcall;
  external 'ole32.dll' name 'CoCreateInstance';

const
  CU_GW_OWNER       = 4;
  CU_GA_ROOT        = 2;
  CU_PROCESS_QUERY_LIMITED = $1000;
  CU_DWMWA_EXTENDED_FRAME_BOUNDS = 9;

(* ---- UI Automation (screen_read), the client side, as far as this unit
   uses it. Each interface is declared only up to the last method called:
   the methods are in the order of UIAutomationClient.h, which is what
   the calls go by. ---- *)
type
  ICUElement = interface(IUnknown)
    ['{D22108AA-8AC5-49A5-837B-37BBB3D7591E}']
    function SetFocus: HRESULT; stdcall;
    function GetRuntimeId(out RuntimeId: Pointer): HRESULT; stdcall;
    function FindFirst(Scope: Integer; Condition: IUnknown; out Found: ICUElement): HRESULT; stdcall;
    function FindAll(Scope: Integer; Condition: IUnknown; out Found: IUnknown): HRESULT; stdcall;
    function FindFirstBuildCache(Scope: Integer; Condition, CacheRequest: IUnknown;
      out Found: ICUElement): HRESULT; stdcall;
    function FindAllBuildCache(Scope: Integer; Condition, CacheRequest: IUnknown;
      out Found: IUnknown): HRESULT; stdcall;
    function BuildUpdatedCache(CacheRequest: IUnknown; out Updated: ICUElement): HRESULT; stdcall;
    function GetCurrentPropertyValue(PropertyId: Integer; out Value: OleVariant): HRESULT; stdcall;
  end;

  ICUWalker = interface(IUnknown)
    ['{4042C624-389C-4AFC-A630-9DF854A541FC}']
    function GetParentElement(Element: ICUElement; out Parent: ICUElement): HRESULT; stdcall;
    function GetFirstChildElement(Element: ICUElement; out First: ICUElement): HRESULT; stdcall;
    function GetLastChildElement(Element: ICUElement; out Last: ICUElement): HRESULT; stdcall;
    function GetNextSiblingElement(Element: ICUElement; out Next: ICUElement): HRESULT; stdcall;
  end;

  ICUAutomation = interface(IUnknown)
    ['{30CBE57D-D9D0-452A-AB13-7AC5AC4825EE}']
    function CompareElements(El1, El2: ICUElement; out AreSame: LongBool): HRESULT; stdcall;
    function CompareRuntimeIds(Id1, Id2: Pointer; out AreSame: LongBool): HRESULT; stdcall;
    function GetRootElement(out Root: ICUElement): HRESULT; stdcall;
    function ElementFromHandle(Wnd: Pointer; out Element: ICUElement): HRESULT; stdcall;
    function ElementFromPoint(Pt: TPoint; out Element: ICUElement): HRESULT; stdcall;
    function GetFocusedElement(out Element: ICUElement): HRESULT; stdcall;
    function GetRootElementBuildCache(CacheRequest: IUnknown; out Root: ICUElement): HRESULT; stdcall;
    function ElementFromHandleBuildCache(Wnd: Pointer; CacheRequest: IUnknown;
      out Element: ICUElement): HRESULT; stdcall;
    function ElementFromPointBuildCache(Pt: TPoint; CacheRequest: IUnknown;
      out Element: ICUElement): HRESULT; stdcall;
    function GetFocusedElementBuildCache(CacheRequest: IUnknown;
      out Element: ICUElement): HRESULT; stdcall;
    function CreateTreeWalker(Condition: IUnknown; out Walker: ICUWalker): HRESULT; stdcall;
    function get_ControlViewWalker(out Walker: ICUWalker): HRESULT; stdcall;
    function get_ContentViewWalker(out Walker: ICUWalker): HRESULT; stdcall;
    function get_RawViewWalker(out Walker: ICUWalker): HRESULT; stdcall;
    function get_RawViewCondition(out Condition: IUnknown): HRESULT; stdcall;
    function get_ControlViewCondition(out Condition: IUnknown): HRESULT; stdcall;
  end;

const
  CLSID_CUAutomation: TGUID = '{FF48DBA4-60EF-4201-AA87-54103EEF594E}';
  IID_CUAutomation:   TGUID = '{30CBE57D-D9D0-452A-AB13-7AC5AC4825EE}';
  { UIA property ids (UIAutomationClient.h) }
  UIA_BoundingRectangle = 30001;
  UIA_ControlType       = 30003;
  UIA_Name              = 30005;
  UIA_HasKeyboardFocus  = 30008;
  UIA_IsEnabled         = 30010;
  UIA_IsPassword        = 30019;
  UIA_IsOffscreen       = 30022;
  UIA_ValueValue        = 30045;
  UIA_IsSelected        = 30079;
  UIA_ToggleState       = 30086;
  { control types run from 50000 (button) to 50040 (appbar), in this order }
  UIA_FirstControlType  = 50000;
  UIARoles: array[0..40] of string = (
    'button', 'calendar', 'checkbox', 'combobox', 'edit', 'hyperlink', 'image',
    'listitem', 'list', 'menu', 'menubar', 'menuitem', 'progressbar', 'radiobutton',
    'scrollbar', 'slider', 'spinner', 'statusbar', 'tab', 'tabitem', 'text', 'toolbar',
    'tooltip', 'tree', 'treeitem', 'custom', 'group', 'thumb', 'datagrid', 'dataitem',
    'document', 'splitbutton', 'window', 'pane', 'header', 'headeritem', 'table',
    'titlebar', 'separator', 'semanticzoom', 'appbar');
  UIAReadMs     = 6000;   { a tree that takes longer is cut short }
  UIAMaxSiblings = 200;

type
  TWinScreen = class(TScreenBackend)
  private
    function SendMouse(Flags, Data: Cardinal): Boolean;
    function SendKey(VK, Scan: Word; Flags: Cardinal): Boolean;
    function SendVK(VK: Word; Up: Boolean): Boolean;
    function GrabRGB(SrcX, SrcY, SrcW, SrcH, W, H: Integer; out RGB: TBytes;
      out Err: string): Boolean;
  public
    function Name: string; override;
    function Available(out Why: string): Boolean; override;
    function ScreenSize(out W, H: Integer; out Err: string): Boolean; override;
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
    function Foreground(out W: TScreenWindow): Boolean; override;
    function WindowInfo(const Id: string; out W: TScreenWindow; out Err: string): Boolean; override;
    function IsForeground(const Id: string): TScreenTri; override;
    function FocusProc: TScreenProc; override;
    function UnderPointerProc: TScreenProc; override;
    function PersonInputNow: TScreenTri; override;
    function Sample(const Region: TScreenRect; out Frame: TBytes; out Err: string): Boolean; override;
    function ReadUI(const WindowId: string; AtPoint: Boolean; X, Y, MaxDepth, MaxNodes: Integer;
      out Nodes: TScreenNodeArray; out Truncated: Boolean; out Err: string): Boolean; override;
  end;

  TWinEnum = class
  public
    Wins: TScreenWindowArray;
  end;

function WideToStr(const W: WideString): string;
begin
  {$IFDEF FPC}
  Result := UTF8Encode(W);
  {$ELSE}
  Result := W;
  {$ENDIF}
end;

function StrToWide(const S: string): WideString;
begin
  {$IFDEF FPC}
  Result := UTF8Decode(S);
  {$ELSE}
  Result := S;
  {$ENDIF}
end;

function WindowTitle(Wnd: HWND): string;
var
  Buf: array[0..511] of WideChar;
  N: Integer;
  W: WideString;
begin
  N := CU_GetWindowTextW(Wnd, @Buf[0], 512);
  if N <= 0 then Exit('');
  SetString(W, PWideChar(@Buf[0]), N);
  Result := WideToStr(W);
end;

function TWinScreen.Name: string;
begin
  Result := 'win32';
end;

function TWinScreen.Available(out Why: string): Boolean;
begin
  Why := '';
  Result := True;
end;

{ The primary display. The pointer and SetCursorPos count from its
  top-left corner, so the picture does too. Other displays are not
  captured in this version. }
function TWinScreen.ScreenSize(out W, H: Integer; out Err: string): Boolean;
begin
  Err := '';
  W := GetSystemMetrics(SM_CXSCREEN);
  H := GetSystemMetrics(SM_CYSCREEN);
  Result := (W > 0) and (H > 0);
  if not Result then Err := 'GetSystemMetrics gave no screen size';
end;

function TWinScreen.PointerPos(out P: TScreenPoint; out Err: string): Boolean;
var
  Pt: TPoint;
begin
  Err := '';
  P.X := 0; P.Y := 0;
  Result := GetCursorPos(Pt);
  if Result then
  begin
    P.X := Pt.X;
    P.Y := Pt.Y;
  end
  else
    Err := 'GetCursorPos failed';
end;

{ While the lock screen (or a UAC prompt) is up, the desktop taking input
  is not the one this process may open. }
function TWinScreen.Locked: TScreenTri;
var
  D: THandle;
begin
  D := CU_OpenInputDesktop(0, False, CU_DESKTOP_SWITCH);
  if D = 0 then Exit(stYes);
  CU_CloseDesktop(D);
  Result := stNo;
end;

function TWinScreen.FocusTitle: string;
begin
  Result := WindowTitle(GetForegroundWindow);
end;

function TWinScreen.TitleUnderPointer: string;
var
  Pt: TPoint;
  Wnd, Top: HWND;
begin
  Result := '';
  if not GetCursorPos(Pt) then Exit;
  Wnd := WindowFromPoint(Pt);
  if Wnd = 0 then Exit;
  Top := CU_GetAncestor(Wnd, 2);   { GA_ROOT: the top-level window it belongs to }
  if Top = 0 then Top := Wnd;
  Result := WindowTitle(Top);
end;

{ An edit control with the ES_PASSWORD style: the classic password box.
  A password box a browser or a toolkit draws itself is not one of
  these and is not seen. }
function TWinScreen.FocusIsPassword: TScreenTri;
var
  Info: TCUGuiThreadInfo;
  Cls: array[0..63] of WideChar;
  N: Integer;
  W: WideString;
begin
  Result := stUnknown;
  FillChar(Info, SizeOf(Info), 0);
  Info.cbSize := SizeOf(Info);
  if not CU_GetGUIThreadInfo(0, @Info) then Exit;
  if Info.hwndFocus = 0 then Exit;
  N := CU_GetClassNameW(Info.hwndFocus, @Cls[0], 64);
  if N <= 0 then Exit;
  SetString(W, PWideChar(@Cls[0]), N);
  if Pos('edit', LowerCase(WideToStr(W))) = 0 then Exit;
  if (GetWindowLong(Info.hwndFocus, GWL_STYLE) and CU_ES_PASSWORD) <> 0 then
    Result := stYes
  else
    Result := stNo;
end;

(* Width x Height screen pixels at SrcX, SrcY, scaled to W x H, as three
   bytes a pixel (red, green, blue), rows top to bottom. *)
function TWinScreen.GrabRGB(SrcX, SrcY, SrcW, SrcH, W, H: Integer; out RGB: TBytes;
  out Err: string): Boolean;
var
  x, y: Integer;
  ScreenDC, MemDC: HDC;
  Bmp, OldBmp: HBITMAP;
  Info: TBitmapInfo;
  BGRA: TBytes;
begin
  Err := '';
  RGB := nil;
  Result := False;
  ScreenDC := GetDC(0);
  if ScreenDC = 0 then
  begin
    Err := 'GetDC failed';
    Exit;
  end;
  MemDC := CreateCompatibleDC(ScreenDC);
  Bmp := CreateCompatibleBitmap(ScreenDC, W, H);
  try
    if (MemDC = 0) or (Bmp = 0) then
    begin
      Err := 'could not create a bitmap for the screenshot';
      Exit;
    end;
    OldBmp := SelectObject(MemDC, Bmp);
    if (W = SrcW) and (H = SrcH) then
      Result := BitBlt(MemDC, 0, 0, W, H, ScreenDC, SrcX, SrcY, SRCCOPY)
    else
    begin
      SetStretchBltMode(MemDC, HALFTONE);
      Result := StretchBlt(MemDC, 0, 0, W, H, ScreenDC, SrcX, SrcY, SrcW, SrcH, SRCCOPY);
    end;
    SelectObject(MemDC, OldBmp);
    if not Result then
    begin
      Err := 'BitBlt failed (is the screen locked?)';
      Exit;
    end;
    Result := False;
    FillChar(Info, SizeOf(Info), 0);
    Info.bmiHeader.biSize := SizeOf(Info.bmiHeader);
    Info.bmiHeader.biWidth := W;
    Info.bmiHeader.biHeight := -H;   { negative: rows top to bottom }
    Info.bmiHeader.biPlanes := 1;
    Info.bmiHeader.biBitCount := 32;
    Info.bmiHeader.biCompression := BI_RGB;
    SetLength(BGRA, W * H * 4);
    if GetDIBits(MemDC, Bmp, 0, H, @BGRA[0], Info, DIB_RGB_COLORS) = 0 then
    begin
      Err := 'GetDIBits failed';
      Exit;
    end;
  finally
    if Bmp <> 0 then DeleteObject(Bmp);
    if MemDC <> 0 then DeleteDC(MemDC);
    ReleaseDC(0, ScreenDC);
  end;
  SetLength(RGB, W * H * 3);
  for y := 0 to H - 1 do
    for x := 0 to W - 1 do
    begin
      RGB[(y * W + x) * 3]     := BGRA[(y * W + x) * 4 + 2];
      RGB[(y * W + x) * 3 + 1] := BGRA[(y * W + x) * 4 + 1];
      RGB[(y * W + x) * 3 + 2] := BGRA[(y * W + x) * 4];
    end;
  Result := True;
end;

function TWinScreen.Capture(const Region: TScreenRect; OutW, OutH: Integer;
  const OutFile: string; out Err: string): Boolean;
var
  SrcX, SrcY, SrcW, SrcH, W, H: Integer;
  RGB, Png: TBytes;
  F: TFileStream;
begin
  Err := '';
  Result := False;
  if Region.W > 0 then
  begin
    SrcX := Region.X; SrcY := Region.Y; SrcW := Region.W; SrcH := Region.H;
  end
  else
  begin
    SrcX := 0; SrcY := 0;
    if not ScreenSize(SrcW, SrcH, Err) then Exit;
  end;
  if (OutW > 0) and (OutH > 0) then
  begin
    W := OutW; H := OutH;
  end
  else
  begin
    W := SrcW; H := SrcH;
  end;
  if not GrabRGB(SrcX, SrcY, SrcW, SrcH, W, H, RGB, Err) then Exit;
  Png := EncodePng(RGB, W, H);
  if Length(Png) = 0 then
  begin
    Err := 'could not encode the screenshot';
    Exit;
  end;
  try
    F := TFileStream.Create(OutFile, fmCreate);
    try
      F.WriteBuffer(Png[0], Length(Png));
    finally
      F.Free;
    end;
    Result := True;
  except
    on E: Exception do Err := 'could not write ' + OutFile + ': ' + E.Message;
  end;
end;

function TWinScreen.Sample(const Region: TScreenRect; out Frame: TBytes; out Err: string): Boolean;
var
  SrcX, SrcY, SrcW, SrcH: Integer;
begin
  Frame := nil;
  if Region.W > 0 then
  begin
    SrcX := Region.X; SrcY := Region.Y; SrcW := Region.W; SrcH := Region.H;
  end
  else
  begin
    SrcX := 0; SrcY := 0;
    if not ScreenSize(SrcW, SrcH, Err) then Exit(False);
  end;
  Result := GrabRGB(SrcX, SrcY, SrcW, SrcH, ScreenSampleW, ScreenSampleH, Frame, Err);
end;

function TWinScreen.SendMouse(Flags, Data: Cardinal): Boolean;
var
  I: TCUMouseInput;
begin
  FillChar(I, SizeOf(I), 0);
  I.InputType := CU_INPUT_MOUSE;
  I.dwFlags := Flags;
  I.mouseData := Data;
  Result := CU_SendInput(1, @I, SizeOf(I)) = 1;
end;

function TWinScreen.SendKey(VK, Scan: Word; Flags: Cardinal): Boolean;
var
  I: TCUKeyInput;
begin
  FillChar(I, SizeOf(I), 0);
  I.InputType := CU_INPUT_KEYBOARD;
  I.wVk := VK;
  I.wScan := Scan;
  I.dwFlags := Flags;
  Result := CU_SendInput(1, @I, SizeOf(I)) = 1;
end;

function TWinScreen.MoveTo(X, Y: Integer; out Err: string): Boolean;
begin
  Err := '';
  Result := SetCursorPos(X, Y);
  if not Result then Err := 'SetCursorPos failed';
end;

function TWinScreen.Click(X, Y, Button, Count: Integer; out Err: string): Boolean;
var
  Down, Up: Cardinal;
  i: Integer;
begin
  if not MoveTo(X, Y, Err) then Exit(False);
  case Button of
    2: begin Down := CU_MIDDLEDOWN; Up := CU_MIDDLEUP; end;
    3: begin Down := CU_RIGHTDOWN;  Up := CU_RIGHTUP;  end;
  else
    Down := CU_LEFTDOWN; Up := CU_LEFTUP;
  end;
  Result := True;
  for i := 1 to Count do
  begin
    if i > 1 then Sleep(90);
    if not (SendMouse(Down, 0) and SendMouse(Up, 0)) then
    begin
      Err := 'SendInput refused the click (a window of a higher integrity level is in front?)';
      Exit(False);
    end;
  end;
end;

function TWinScreen.Scroll(X, Y, DX, DY: Integer; out Err: string): Boolean;
begin
  if not MoveTo(X, Y, Err) then Exit(False);
  Result := True;
  { the wheel counts the other way: a positive amount is away from the
    person, which is up }
  if DY <> 0 then
    Result := SendMouse(CU_WHEEL, Cardinal(-DY * CU_WHEEL_DELTA));
  if Result and (DX <> 0) then
    Result := SendMouse(CU_HWHEEL, Cardinal(DX * CU_WHEEL_DELTA));
  if not Result then Err := 'SendInput refused the scroll';
end;

function TWinScreen.TypeText(const Text: string; out Err: string): Boolean;
var
  W: WideString;
  i: Integer;
  Ok: Boolean;
begin
  Err := '';
  W := StrToWide(Text);
  for i := 1 to Length(W) do
  begin
    if W[i] = #13 then Continue;
    if W[i] = #10 then
      Ok := SendVK($0D, False) and SendVK($0D, True)
    else if W[i] = #9 then
      Ok := SendVK($09, False) and SendVK($09, True)
    else
      Ok := SendKey(0, Word(Ord(W[i])), CU_UNICODE) and
            SendKey(0, Word(Ord(W[i])), CU_UNICODE or CU_KEYUP);
    if not Ok then
    begin
      Err := 'SendInput refused the typing (a window of a higher integrity level is in front?)';
      Exit(False);
    end;
    Sleep(8);
  end;
  Result := True;
end;

function VKOf(const Key: string): Word;
var
  N: Integer;
begin
  N := FunctionKeyNumber(Key);
  if Length(Key) = 1 then
    Result := Word(Ord(UpCase(Key[1])))   { 'A'..'Z' and '0'..'9' are their own codes }
  else if N > 0 then
    Result := Word($70 + N - 1)           { VK_F1 = $70 }
  else
    Result := NamedKeys[NamedKeyIndex(Key)].VK;
end;

(* The keys that sit outside the numeric keypad's block on a keyboard:
   the arrows, home, end, page up and down, insert, delete, the Windows
   and menu keys, print screen. Their key events carry the "extended"
   flag; without it Windows takes a press of, say, home for the keypad's
   7 with Num Lock off, and with shift held and Num Lock on the keypad
   key un-shifts: shift+home moves without selecting. *)
function VKIsExtended(VK: Word): Boolean;
begin
  case VK of
    $21..$28,          { page up, page down, end, home, the arrows }
    $2C, $2D, $2E,     { print screen, insert, delete }
    $5B, $5C, $5D:     { the Windows keys, menu }
      Result := True;
  else
    Result := False;
  end;
end;

(* A key down or up as a keyboard sends it: the virtual-key code, the
   key's scan code (some applications read only that, and a 0 there is a
   key no keyboard has) and the extended flag where the key has one. *)
function TWinScreen.SendVK(VK: Word; Up: Boolean): Boolean;
var
  Flags: Cardinal;
begin
  Flags := 0;
  if Up then Flags := CU_KEYUP;
  if VKIsExtended(VK) then Flags := Flags or CU_EXTENDEDKEY;
  Result := SendKey(VK, Word(CU_MapVirtualKeyW(VK, 0)), Flags);   { MAPVK_VK_TO_VSC }
end;

function TWinScreen.PressKeys(const Chords: TScreenChordArray; out Err: string): Boolean;
const
  ModVK: array[TScreenMod] of Word = ($11, $12, $10, $5B);   { ctrl, alt, shift, left Windows key }
var
  i: Integer;
  M: TScreenMod;
  VK: Word;
  Ok: Boolean;
begin
  Err := '';
  for i := 0 to High(Chords) do
    if not ScreenKeyKnown(Chords[i].Key) then
    begin
      Err := 'unknown key "' + Chords[i].Key + '"';
      Exit(False);
    end;
  for i := 0 to High(Chords) do
  begin
    VK := VKOf(Chords[i].Key);
    Ok := True;
    for M := Low(TScreenMod) to High(TScreenMod) do
      if M in Chords[i].Mods then Ok := SendVK(ModVK[M], False) and Ok;
    Ok := SendVK(VK, False) and Ok;
    Ok := SendVK(VK, True) and Ok;
    { modifiers come up whatever happened, so none is left held }
    for M := High(TScreenMod) downto Low(TScreenMod) do
      if M in Chords[i].Mods then Ok := SendVK(ModVK[M], True) and Ok;
    if not Ok then
    begin
      Err := 'SendInput refused the key press (a window of a higher integrity level is in front?)';
      Exit(False);
    end;
    Sleep(40);
  end;
  Result := True;
end;

type
  TDwmGetWindowAttribute = function(Wnd: HWND; Attr: Cardinal; Value: Pointer;
    Size: Cardinal): HRESULT; stdcall;
  TQueryFullProcessImageNameW = function(Process: THandle; Flags: Cardinal;
    ExeName: PWideChar; var Size: Cardinal): LongBool; stdcall;

var
  GDwmTried: Boolean = False;
  GDwmGetAttr: TDwmGetWindowAttribute = nil;
  GQueryTried: Boolean = False;
  GQueryImage: TQueryFullProcessImageNameW = nil;

(* The primary display in real pixels, whatever this program is told its
   screen is: the current display mode, which is not scaled for programs
   that are not DPI-aware. DEVMODEW is read as bytes (dmSize at 68,
   dmPelsWidth at 172, dmPelsHeight at 176), since the two compilers
   declare the record differently. False when the mode cannot be read. *)
function PhysicalScreenSize(out W, H: Integer): Boolean;
var
  Mode: array[0..255] of Byte;
begin
  W := 0;
  H := 0;
  FillChar(Mode, SizeOf(Mode), 0);
  PWord(@Mode[68])^ := 220;
  Result := CU_EnumDisplaySettingsW(nil, Cardinal(-1) { ENUM_CURRENT_SETTINGS }, @Mode[0]);
  if not Result then Exit;
  W := Integer(PCardinal(@Mode[172])^);
  H := Integer(PCardinal(@Mode[176])^);
  Result := (W > 0) and (H > 0);
end;

(* A window's rectangle as it is seen, in THIS program's coordinates --
   the ones GetCursorPos, SetCursorPos, GetSystemMetrics and a screenshot
   use. On Windows 10 and later GetWindowRect includes an invisible border
   for resizing, which the desktop compositor's bounds leave out; but
   those bounds are in real pixels, and a program that is not DPI-aware
   on a scaled display lives on a smaller virtual screen. So they are
   brought into this program's space (ScreenScaleRect, by the real and
   the reported size of the primary display), and when the result does
   not sit inside GetWindowRect's own rectangle -- another display with
   another scale, a mode that could not be read -- GetWindowRect's is
   kept: a few pixels of border too many, and in the right space.
   dwmapi.dll is looked for at run time, so the same program still starts
   where there is none (Windows XP). *)
function WinVisibleRect(Wnd: HWND; out R: TRect): Boolean;
var
  Lib: HMODULE;
  Outer: TRect;
  Frame, Own: TScreenRect;
  PW, PH, LW, LH: Integer;
begin
  if not GetWindowRect(Wnd, Outer) then Exit(False);
  if not GDwmTried then
  begin
    GDwmTried := True;
    Lib := LoadLibrary('dwmapi.dll');
    if Lib <> 0 then
      GDwmGetAttr := TDwmGetWindowAttribute(GetProcAddress(Lib, PAnsiChar('DwmGetWindowAttribute')));
  end;
  Result := True;
  if Assigned(GDwmGetAttr) and (not IsIconic(Wnd)) and
     (GDwmGetAttr(Wnd, CU_DWMWA_EXTENDED_FRAME_BOUNDS, @R, SizeOf(R)) = 0) and
     (R.Right > R.Left) and (R.Bottom > R.Top) then
  begin
    Frame.X := R.Left;
    Frame.Y := R.Top;
    Frame.W := R.Right - R.Left;
    Frame.H := R.Bottom - R.Top;
    LW := GetSystemMetrics(SM_CXSCREEN);
    LH := GetSystemMetrics(SM_CYSCREEN);
    if PhysicalScreenSize(PW, PH) then
      Own := ScreenScaleRect(Frame, PW, PH, LW, LH)
    else
      Own := Frame;
    { the visible frame is never outside the window's own rectangle (a
      pixel of rounding allowed) }
    if (Own.W > 0) and (Own.H > 0) and
       (Own.X >= Outer.Left - 1) and (Own.Y >= Outer.Top - 1) and
       (Own.X + Own.W <= Outer.Right + 1) and (Own.Y + Own.H <= Outer.Bottom + 1) then
    begin
      R.Left := Own.X;
      R.Top := Own.Y;
      R.Right := Own.X + Own.W;
      R.Bottom := Own.Y + Own.H;
      Exit;
    end;
  end;
  R := Outer;
end;

procedure FillWindow(Wnd: HWND; out W: TScreenWindow);
var
  R: TRect;
begin
  W := Default(TScreenWindow);
  W.Id := IntToStr(NativeUInt(Wnd));
  W.Title := WindowTitle(Wnd);
  if WinVisibleRect(Wnd, R) then
  begin
    W.Rect.X := R.Left;
    W.Rect.Y := R.Top;
    W.Rect.W := R.Right - R.Left;
    W.Rect.H := R.Bottom - R.Top;
  end;
end;

function EnumProc(Wnd: HWND; Param: LPARAM): BOOL; stdcall;
var
  E: TWinEnum;
  R: TRect;
  T: string;
  N: Integer;
begin
  Result := True;
  E := TWinEnum(Pointer(Param));
  if not IsWindowVisible(Wnd) then Exit;
  T := WindowTitle(Wnd);
  if T = '' then Exit;
  if not WinVisibleRect(Wnd, R) then Exit;
  N := Length(E.Wins);
  if N >= 60 then Exit(False);
  SetLength(E.Wins, N + 1);
  E.Wins[N].Id := IntToStr(NativeUInt(Wnd));
  E.Wins[N].Title := T;
  E.Wins[N].Rect.X := R.Left;
  E.Wins[N].Rect.Y := R.Top;
  E.Wins[N].Rect.W := R.Right - R.Left;
  E.Wins[N].Rect.H := R.Bottom - R.Top;
end;

function TWinScreen.ListWindows(out Wins: TScreenWindowArray; out Err: string): Boolean;
var
  E: TWinEnum;
begin
  Err := '';
  Wins := nil;
  E := TWinEnum.Create;
  try
    EnumWindows(@EnumProc, LPARAM(Pointer(E)));
    Wins := E.Wins;
  finally
    E.Free;
  end;
  Result := True;
end;

{ The window an id from the list names; 0 with Err when it names none. }
function WndOfId(const Id: string; out Err: string): HWND;
var
  V: Int64;
begin
  Err := '';
  Result := 0;
  if (not TryStrToInt64(Id, V)) or (V <= 0) then
  begin
    Err := 'not a window id: "' + Id + '" (use an id screen_windows listed)';
    Exit;
  end;
  Result := HWND(NativeUInt(V));
  if not IsWindow(Result) then
  begin
    Result := 0;
    Err := 'no window has the id ' + Id + ' any more';
  end;
end;

(* Windows lets a program take the foreground only in some cases (it has
   it already, it received the last input, ...). SetForegroundWindow is
   tried plainly first. When that does not arrive: joined to the input
   queue of the thread that has the foreground, which may hand it on; and
   last, a press of Alt, after which this process "received the last
   input" -- skipped when the foreground is this process's own window,
   which needs no trick and is not to be sent keys. Whether the window
   really came to the front is for the caller to look at (IsForeground). *)
function TWinScreen.RaiseWindow(const Id: string; out Err: string): Boolean;
var
  Wnd, Fg: HWND;
  FgThread, Me, FgPid: Cardinal;
begin
  Wnd := WndOfId(Id, Err);
  if Wnd = 0 then Exit(False);
  if IsIconic(Wnd) then ShowWindow(Wnd, SW_RESTORE);
  Result := True;
  if SetForegroundWindow(Wnd) and (GetForegroundWindow = Wnd) then
  begin
    { in front of the others as well as holding the keyboard: under Wine
      with a window manager the two do not always go together }
    CU_BringWindowToTop(Wnd);
    Exit;
  end;
  Fg := GetForegroundWindow;
  FgPid := 0;
  FgThread := 0;
  if Fg <> 0 then FgThread := CU_GetWindowThreadProcessId(Fg, @FgPid);
  Me := CU_GetCurrentThreadId;
  if (FgThread <> 0) and (FgThread <> Me) and CU_AttachThreadInput(Me, FgThread, True) then
  begin
    CU_BringWindowToTop(Wnd);
    SetForegroundWindow(Wnd);
    CU_AttachThreadInput(Me, FgThread, False);
  end;
  if GetForegroundWindow = Wnd then
  begin
    CU_BringWindowToTop(Wnd);
    Exit;
  end;
  if (Fg <> 0) and (FgPid <> CU_GetCurrentProcessId) then
  begin
    SendVK($12, False);   { Alt down, up }
    SendVK($12, True);
    SetForegroundWindow(Wnd);
  end;
  if GetForegroundWindow = Wnd then CU_BringWindowToTop(Wnd);
end;

function TWinScreen.Foreground(out W: TScreenWindow): Boolean;
var
  Wnd: HWND;
begin
  W := Default(TScreenWindow);
  Wnd := GetForegroundWindow;
  Result := Wnd <> 0;
  if Result then FillWindow(Wnd, W);
end;

function TWinScreen.WindowInfo(const Id: string; out W: TScreenWindow; out Err: string): Boolean;
var
  Wnd: HWND;
begin
  W := Default(TScreenWindow);
  Wnd := WndOfId(Id, Err);
  Result := Wnd <> 0;
  if Result then FillWindow(Wnd, W);
end;

function TWinScreen.IsForeground(const Id: string): TScreenTri;
var
  Wnd, Fg: HWND;
  Err: string;
  i: Integer;
begin
  Wnd := WndOfId(Id, Err);
  if Wnd = 0 then Exit(stNo);
  Fg := GetForegroundWindow;
  { the window itself, or a dialog it owns that Windows put in front of it }
  for i := 0 to 8 do
  begin
    if Fg = 0 then Break;
    if Fg = Wnd then Exit(stYes);
    Fg := CU_GetWindow(Fg, CU_GW_OWNER);
  end;
  Result := stNo;
end;

(* The process a window belongs to. Own: it is this process's, or is owned
   (as a dialog or a tool window is) by a window that is. *)
function WinProcOf(Wnd: HWND): TScreenProc;
var
  Pid, OwnerPid, Me, Size: Cardinal;
  Owner: HWND;
  H: THandle;
  Buf: array[0..1023] of WideChar;
  W: WideString;
  i: Integer;
begin
  Result := Default(TScreenProc);
  if Wnd = 0 then Exit;
  Pid := 0;
  CU_GetWindowThreadProcessId(Wnd, @Pid);
  if Pid = 0 then Exit;
  Result.Known := True;
  Me := CU_GetCurrentProcessId;
  Result.Own := Pid = Me;
  Owner := Wnd;
  for i := 0 to 8 do
  begin
    if Result.Own then Break;
    Owner := CU_GetWindow(Owner, CU_GW_OWNER);
    if Owner = 0 then Break;
    OwnerPid := 0;
    CU_GetWindowThreadProcessId(Owner, @OwnerPid);
    if OwnerPid = Me then Result.Own := True;
  end;
  if Result.Own then Exit;
  if not GQueryTried then
  begin
    GQueryTried := True;
    GQueryImage := TQueryFullProcessImageNameW(GetProcAddress(GetModuleHandle('kernel32.dll'),
      PAnsiChar('QueryFullProcessImageNameW')));
  end;
  if not Assigned(GQueryImage) then Exit;
  H := CU_OpenProcess(CU_PROCESS_QUERY_LIMITED, False, Pid);
  if H = 0 then Exit;
  try
    Size := 1023;
    if GQueryImage(H, 0, @Buf[0], Size) and (Size > 0) then
    begin
      SetString(W, PWideChar(@Buf[0]), Size);
      Result.Exe := LowerCase(ExtractFileName(WideToStr(W)));
      if Copy(Result.Exe, Length(Result.Exe) - 3, 4) = '.exe' then
        Result.Exe := Copy(Result.Exe, 1, Length(Result.Exe) - 4);
    end;
  finally
    CloseHandle(H);
  end;
end;

function TWinScreen.FocusProc: TScreenProc;
begin
  Result := WinProcOf(GetForegroundWindow);
end;

function TWinScreen.UnderPointerProc: TScreenProc;
var
  Pt: TPoint;
  Wnd, Top: HWND;
begin
  Result := Default(TScreenProc);
  if not GetCursorPos(Pt) then Exit;
  Wnd := WindowFromPoint(Pt);
  if Wnd = 0 then Exit;
  Top := CU_GetAncestor(Wnd, CU_GA_ROOT);
  if Top = 0 then Top := Wnd;
  Result := WinProcOf(Top);
end;

{ A mouse button or a key held down at this moment. }
function TWinScreen.PersonInputNow: TScreenTri;
var
  VK: Integer;
begin
  Result := stNo;
  for VK := 1 to 254 do
    if (CU_GetAsyncKeyState(VK) and $8000) <> 0 then Exit(stYes);
end;

{ ---- UI Automation ---- }

type
  TUIAWalk = class
  public
    Auto: ICUAutomation;
    Walker: ICUWalker;
    Nodes: TScreenNodeArray;
    Count, MaxNodes, MaxDepth: Integer;
    Truncated: Boolean;
    Start: Cardinal;
    function Prop(const El: ICUElement; Id: Integer; out V: OleVariant): Boolean;
    function PropStr(const El: ICUElement; Id: Integer): string;
    function PropBool(const El: ICUElement; Id: Integer): Boolean;
    function PropInt(const El: ICUElement; Id: Integer; Def: Integer): Integer;
    procedure Walk(const El: ICUElement; Depth: Integer);
  end;

function TUIAWalk.Prop(const El: ICUElement; Id: Integer; out V: OleVariant): Boolean;
begin
  try
    Result := (El.GetCurrentPropertyValue(Id, V) = 0) and not VarIsEmpty(V) and not VarIsNull(V);
  except
    Result := False;
  end;
end;

function TUIAWalk.PropStr(const El: ICUElement; Id: Integer): string;
var
  V: OleVariant;
  W: WideString;
begin
  Result := '';
  if not Prop(El, Id, V) then Exit;
  if (VarType(V) and varTypeMask) <> varOleStr then Exit;
  try
    W := V;
    Result := WideToStr(W);
  except
    Result := '';
  end;
end;

function TUIAWalk.PropBool(const El: ICUElement; Id: Integer): Boolean;
var
  V: OleVariant;
begin
  Result := False;
  if not Prop(El, Id, V) then Exit;
  if (VarType(V) and varTypeMask) <> varBoolean then Exit;
  try
    Result := V;
  except
    Result := False;
  end;
end;

function TUIAWalk.PropInt(const El: ICUElement; Id: Integer; Def: Integer): Integer;
var
  V: OleVariant;
begin
  Result := Def;
  if not Prop(El, Id, V) then Exit;
  case VarType(V) and varTypeMask of
    varSmallint, varInteger, varShortInt, varByte, varWord, varLongWord:
      try
        Result := V;
      except
        Result := Def;
      end;
  end;
end;

procedure TUIAWalk.Walk(const El: ICUElement; Depth: Integer);
var
  N: TScreenNode;
  V: OleVariant;
  CT, Kids: Integer;
  Child, Next: ICUElement;
  L, T, W, H: Double;
begin
  if El = nil then Exit;
  if (Count >= MaxNodes) or (CU_GetTickCount - Start > UIAReadMs) then
  begin
    Truncated := True;
    Exit;
  end;
  { what is scrolled out of sight is not on the screen to be read or
    clicked: a list of ten thousand rows is its visible rows }
  if (Depth > 0) and PropBool(El, UIA_IsOffscreen) then Exit;
  N := Default(TScreenNode);
  N.Depth := Depth;
  CT := PropInt(El, UIA_ControlType, 0) - UIA_FirstControlType;
  if (CT >= Low(UIARoles)) and (CT <= High(UIARoles)) then N.Role := UIARoles[CT]
  else N.Role := 'element';
  N.Name := PropStr(El, UIA_Name);
  N.Password := PropBool(El, UIA_IsPassword);
  { a password field's value is never asked for, let alone returned }
  if not N.Password then N.Value := PropStr(El, UIA_ValueValue);
  N.Disabled := not PropBool(El, UIA_IsEnabled);
  N.Focused := PropBool(El, UIA_HasKeyboardFocus);
  if (N.Role = 'checkbox') or (N.Role = 'radiobutton') or (N.Role = 'menuitem') or
     (N.Role = 'button') then
    N.Checked := PropInt(El, UIA_ToggleState, 0) = 1;
  if (N.Role = 'listitem') or (N.Role = 'treeitem') or (N.Role = 'tabitem') or
     (N.Role = 'dataitem') or (N.Role = 'radiobutton') then
    N.Selected := PropBool(El, UIA_IsSelected);
  if Prop(El, UIA_BoundingRectangle, V) and VarIsArray(V) and
     (VarArrayHighBound(V, 1) - VarArrayLowBound(V, 1) = 3) then
    try
      L := V[VarArrayLowBound(V, 1)];
      T := V[VarArrayLowBound(V, 1) + 1];
      W := V[VarArrayLowBound(V, 1) + 2];
      H := V[VarArrayLowBound(V, 1) + 3];
      if (W >= 1) and (H >= 1) and (Abs(L) < 100000) and (Abs(T) < 100000) and
         (W < 100000) and (H < 100000) then
      begin
        N.HasRect := True;
        N.Rect.X := Round(L);
        N.Rect.Y := Round(T);
        N.Rect.W := Round(W);
        N.Rect.H := Round(H);
      end;
    except
      N.HasRect := False;
    end;
  if Count >= Length(Nodes) then SetLength(Nodes, Count + 64);
  Nodes[Count] := N;
  Inc(Count);
  if Depth >= MaxDepth then Exit;
  Kids := 0;
  Child := nil;
  try
    if Walker.GetFirstChildElement(El, Child) <> 0 then Child := nil;
  except
    Child := nil;
  end;
  while Child <> nil do
  begin
    Walk(Child, Depth + 1);
    if Truncated then Exit;
    Inc(Kids);
    if Kids >= UIAMaxSiblings then
    begin
      Truncated := True;
      Exit;
    end;
    Next := nil;
    try
      if Walker.GetNextSiblingElement(Child, Next) <> 0 then Next := nil;
    except
      Next := nil;
    end;
    Child := Next;
  end;
end;

type
  TMenuEnum = class
  public
    Wnds: array of HWND;
  end;

{ The pop-up menus that are open: top-level windows of the class "#32768". }
function MenuEnumProc(Wnd: HWND; Param: LPARAM): BOOL; stdcall;
var
  E: TMenuEnum;
  Cls: array[0..31] of WideChar;
  N: Integer;
  W: WideString;
begin
  Result := True;
  E := TMenuEnum(Pointer(Param));
  if not IsWindowVisible(Wnd) then Exit;
  N := CU_GetClassNameW(Wnd, @Cls[0], 32);
  if N <= 0 then Exit;
  SetString(W, PWideChar(@Cls[0]), N);
  if W <> '#32768' then Exit;
  if Length(E.Wnds) >= 4 then Exit(False);
  SetLength(E.Wnds, Length(E.Wnds) + 1);
  E.Wnds[High(E.Wnds)] := Wnd;
end;

(* Everything that holds an interface lives in here, so all of them are
   let go before the caller leaves COM. *)
function UIARead(Wnd: HWND; AtPoint: Boolean; X, Y, MaxDepth, MaxNodes: Integer;
  out Nodes: TScreenNodeArray; out Truncated: Boolean; out Err: string): Boolean;
var
  Walk: TUIAWalk;
  Root: ICUElement;
  Pt: TPoint;
  Menus: TMenuEnum;
  i: Integer;
  Hr: HRESULT;
  Cond: IUnknown;
begin
  Nodes := nil;
  Truncated := False;
  Err := '';
  Result := False;
  Walk := TUIAWalk.Create;
  try
    try
      Hr := CU_CoCreateInstance(CLSID_CUAutomation, nil, 1 { CLSCTX_INPROC_SERVER },
        IID_CUAutomation, Walk.Auto);
      if (Hr <> 0) or (Walk.Auto = nil) then
      begin
        Err := Format('Windows UI Automation is not available here (0x%.8x). Use screen_capture.',
          [Cardinal(Hr)]);
        Exit;
      end;
      { the controls as a person sees them; where that view is not to be
        had (Wine), everything there is }
      if (Walk.Auto.get_ControlViewWalker(Walk.Walker) <> 0) or (Walk.Walker = nil) then
      begin
        Walk.Walker := nil;
        if (Walk.Auto.get_RawViewWalker(Walk.Walker) <> 0) or (Walk.Walker = nil) then
        begin
          { neither ready-made walker: one made from a condition }
          Walk.Walker := nil;
          Cond := nil;
          if ((Walk.Auto.get_ControlViewCondition(Cond) = 0) and (Cond <> nil)) or
             ((Walk.Auto.get_RawViewCondition(Cond) = 0) and (Cond <> nil)) then
            if Walk.Auto.CreateTreeWalker(Cond, Walk.Walker) <> 0 then Walk.Walker := nil;
          Cond := nil;
        end;
        if Walk.Walker = nil then
        begin
          Err := 'Windows UI Automation gave no way to walk a window''s controls. Use screen_capture.';
          Exit;
        end;
      end;
      Walk.MaxDepth := MaxDepth;
      Walk.MaxNodes := MaxNodes;
      Walk.Start := CU_GetTickCount;
      Root := nil;
      if AtPoint then
      begin
        Pt.X := X;
        Pt.Y := Y;
        Hr := Walk.Auto.ElementFromPoint(Pt, Root);
      end
      else
        Hr := Walk.Auto.ElementFromHandle(Pointer(Wnd), Root);
      if (Hr <> 0) or (Root = nil) then
      begin
        Err := Format('UI Automation could not read that (0x%.8x): the program may not ' +
          'describe its controls. Use screen_capture.', [Cardinal(Hr)]);
        Exit;
      end;
      Walk.Walk(Root, 0);
      Root := nil;
      if not AtPoint then
      begin
        { an open menu is a window of its own, not a child of the one read }
        Menus := TMenuEnum.Create;
        try
          EnumWindows(@MenuEnumProc, LPARAM(Pointer(Menus)));
          for i := 0 to High(Menus.Wnds) do
          begin
            if Walk.Truncated then Break;
            Root := nil;
            if (Walk.Auto.ElementFromHandle(Pointer(Menus.Wnds[i]), Root) = 0) and (Root <> nil) then
              Walk.Walk(Root, 0);
            Root := nil;
          end;
        finally
          Menus.Free;
        end;
      end;
      Nodes := Copy(Walk.Nodes, 0, Walk.Count);
      Truncated := Walk.Truncated;
      Result := True;
    except
      on E: Exception do
      begin
        Nodes := nil;
        Err := 'UI Automation failed: ' + E.Message + '. Use screen_capture.';
      end;
    end;
  finally
    Root := nil;
    Walk.Walker := nil;
    Walk.Auto := nil;
    Walk.Free;
  end;
end;

function TWinScreen.ReadUI(const WindowId: string; AtPoint: Boolean; X, Y, MaxDepth,
  MaxNodes: Integer; out Nodes: TScreenNodeArray; out Truncated: Boolean; out Err: string): Boolean;
var
  Wnd: HWND;
  Hr: HRESULT;
begin
  Nodes := nil;
  Truncated := False;
  Err := '';
  Wnd := 0;
  if not AtPoint then
  begin
    if WindowId = '' then Wnd := GetForegroundWindow
    else Wnd := WndOfId(WindowId, Err);
    if Wnd = 0 then
    begin
      if Err = '' then Err := 'no window has the keyboard';
      Exit(False);
    end;
  end;
  { the multithreaded apartment, as UI Automation asks of its clients. A
    thread that already chose another keeps it, and is not left by us. }
  Hr := CU_CoInitializeEx(nil, 0);
  try
    Result := UIARead(Wnd, AtPoint, X, Y, MaxDepth, MaxNodes, Nodes, Truncated, Err);
  finally
    if (Hr = 0) or (Hr = 1) then CU_CoUninitialize;
  end;
end;
{$ENDIF MSWINDOWS}

{ ---- which one ---- }

var
  GReal: TScreenBackend = nil;
  GTest: TScreenBackend = nil;

function ScreenBackend: TScreenBackend;
begin
  if GTest <> nil then Exit(GTest);
  if GReal = nil then
  begin
    {$IFDEF LINUX}
    GReal := TX11Screen.Create;
    {$ELSE}
      {$IFDEF MSWINDOWS}
      GReal := TWinScreen.Create;
      {$ELSE}
      GReal := TUnsupportedScreen.Create;
      {$ENDIF}
    {$ENDIF}
  end;
  Result := GReal;
end;

procedure SetScreenBackendForTests(B: TScreenBackend);
begin
  GTest := B;
end;

initialization

finalization
  FreeAndNil(GReal);

end.
