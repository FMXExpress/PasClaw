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
             and GetDIBits into the PNG writer below, EnumWindows.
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
  end;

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
    {$IFDEF MSWINDOWS}, Windows{$ENDIF}
    {$IFDEF UNIX}, BaseUnix{$ENDIF}
  {$ELSE}
    System.ZLib
    {$IFDEF MSWINDOWS}, Winapi.Windows{$ENDIF}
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

type
  TWinScreen = class(TScreenBackend)
  private
    function SendMouse(Flags, Data: Cardinal): Boolean;
    function SendKey(VK, Scan: Word; Flags: Cardinal): Boolean;
    function SendVK(VK: Word; Up: Boolean): Boolean;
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

function TWinScreen.Capture(const Region: TScreenRect; OutW, OutH: Integer;
  const OutFile: string; out Err: string): Boolean;
var
  SrcX, SrcY, SrcW, SrcH, W, H, x, y: Integer;
  ScreenDC, MemDC: HDC;
  Bmp, OldBmp: HBITMAP;
  Info: TBitmapInfo;
  BGRA, RGB, Png: TBytes;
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
  if not GetWindowRect(Wnd, R) then Exit;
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

function TWinScreen.RaiseWindow(const Id: string; out Err: string): Boolean;
var
  V: Int64;
  Wnd: HWND;
begin
  Err := '';
  if (not TryStrToInt64(Id, V)) or (V <= 0) then
  begin
    Err := 'not a window id: "' + Id + '" (use an id screen_windows listed)';
    Exit(False);
  end;
  Wnd := HWND(NativeUInt(V));
  if not IsWindow(Wnd) then
  begin
    Err := 'no window has the id ' + Id + ' any more';
    Exit(False);
  end;
  if IsIconic(Wnd) then ShowWindow(Wnd, SW_RESTORE);
  Result := SetForegroundWindow(Wnd);
  if not Result then
    Err := 'Windows did not let PasClaw bring that window to the front';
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
