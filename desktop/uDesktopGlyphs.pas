unit uDesktopGlyphs;

{ The desktop's project icons.

  Small colour drawings on a 32 x 32 grid, one per kind of project: mail,
  a calendar, a to-do list, notes, books, a pot for recipes, a terminal,
  a chart, and so on. They go in TRetroDesktopIcon.Glyph, so each style
  still frames them: outlines -- the edge against the desktop -- are drawn
  in the style's ink (TagString 'outline' / 'ink'); the fills, and the
  lines inside a drawing, are fixed colours.

  DesktopGlyphName picks one for a project. The project's icon hint wins
  when it names a specific drawing; the suite's hints were chosen from the
  web desktop's eight (page, disk, gear...), so a word in the name or title
  -- Calendar, Cookbook, Mail -- comes before those generic ones.

  The web desktop (desktop.html) shows these same drawings and words:
  scripts/gen-desktop-icons.py reads this unit and writes them into the
  page, so it can only parse what is here -- string paths, the palette
  constants, Circle and Cog. After a change, re-run it; `make
  lint-desktop-icons` fails until the page matches. }

interface

uses
  System.Classes, FMX.Controls;

{ Which drawing a project gets: its icon hint when that names a specific
  one, else a word in its name or title, else the hint's generic picture,
  else an app or a folder. Always one MakeDesktopGlyph knows. }
function DesktopGlyphName(const Hint, Name, Title: string;
  HasApp: Boolean): string;

{ The drawing, 32 x 32, for TRetroDesktopIcon.Glyph. Unknown names get the
  app drawing. }
function MakeDesktopGlyph(AOwner: TComponent;
  const GlyphName: string): TControl;

implementation

uses
  System.SysUtils, System.Types, System.UITypes, System.Math,
  FMX.Types, FMX.Objects, FMX.Graphics, FMX.Layouts;

const
  Glyphs: array[0..21] of string = (
    'folder', 'app', 'page', 'notes', 'chat', 'disk', 'globe', 'brain',
    'gear', 'mail', 'calendar', 'todo', 'library', 'cookbook', 'terminal',
    'chart', 'image', 'music', 'code', 'game', 'clock', 'robot');

  { stand-ins: what a hint says when nothing closer was on offer }
  Generic: array[0..4] of string = ('app', 'folder', 'page', 'disk', 'gear');

type
  TWordGlyph = record
    W, Glyph: string;   { W ending in '*' matches as a prefix }
  end;

const
  { words in a project's name, title or hint, and the drawing they mean.
    Plain words also match with an 's' on the end. }
  Words: array[0..96] of TWordGlyph = (
    (W: 'mail*';      Glyph: 'mail'),
    (W: 'email*';     Glyph: 'mail'),
    (W: 'inbox';      Glyph: 'mail'),
    (W: 'newsletter'; Glyph: 'mail'),
    (W: 'calendar*';  Glyph: 'calendar'),
    (W: 'agenda';     Glyph: 'calendar'),
    (W: 'schedul*';   Glyph: 'calendar'),
    (W: 'planner';    Glyph: 'calendar'),
    (W: 'event';      Glyph: 'calendar'),
    (W: 'todo*';      Glyph: 'todo'),
    (W: 'task';       Glyph: 'todo'),
    (W: 'checklist';  Glyph: 'todo'),
    (W: 'chore';      Glyph: 'todo'),
    (W: 'habit';      Glyph: 'todo'),
    (W: 'note*';      Glyph: 'notes'),
    (W: 'memo';       Glyph: 'notes'),
    (W: 'journal*';   Glyph: 'notes'),
    (W: 'diary';      Glyph: 'notes'),
    (W: 'librar*';    Glyph: 'library'),
    (W: 'book';       Glyph: 'library'),
    (W: 'ebook';      Glyph: 'library'),
    (W: 'reader';     Glyph: 'library'),
    (W: 'reading';    Glyph: 'library'),
    (W: 'cook*';      Glyph: 'cookbook'),
    (W: 'recipe';     Glyph: 'cookbook'),
    (W: 'kitchen';    Glyph: 'cookbook'),
    (W: 'meal';       Glyph: 'cookbook'),
    (W: 'food';       Glyph: 'cookbook'),
    (W: 'chat*';      Glyph: 'chat'),
    (W: 'message';    Glyph: 'chat'),
    (W: 'messenger';  Glyph: 'chat'),
    (W: 'talk';       Glyph: 'chat'),
    (W: 'forum';      Glyph: 'chat'),
    (W: 'brain*';     Glyph: 'brain'),
    (W: 'memor*';     Glyph: 'brain'),
    (W: 'mind*';      Glyph: 'brain'),
    (W: 'wiki*';      Glyph: 'brain'),
    (W: 'knowledge';  Glyph: 'brain'),
    (W: 'music*';     Glyph: 'music'),
    (W: 'song';       Glyph: 'music'),
    (W: 'audio';      Glyph: 'music'),
    (W: 'sound';      Glyph: 'music'),
    (W: 'radio';      Glyph: 'music'),
    (W: 'playlist';   Glyph: 'music'),
    (W: 'podcast';    Glyph: 'music'),
    (W: 'photo*';     Glyph: 'image'),
    (W: 'image';      Glyph: 'image'),
    (W: 'picture';    Glyph: 'image'),
    (W: 'gallery';    Glyph: 'image'),
    (W: 'camera';     Glyph: 'image'),
    (W: 'paint*';     Glyph: 'image'),
    (W: 'draw*';      Glyph: 'image'),
    (W: 'chart*';     Glyph: 'chart'),
    (W: 'stats';      Glyph: 'chart'),
    (W: 'dashboard';  Glyph: 'chart'),
    (W: 'financ*';    Glyph: 'chart'),
    (W: 'budget*';    Glyph: 'chart'),
    (W: 'money';      Glyph: 'chart'),
    (W: 'expense';    Glyph: 'chart'),
    (W: 'invoice';    Glyph: 'chart'),
    (W: 'report';     Glyph: 'chart'),
    (W: 'metric';     Glyph: 'chart'),
    (W: 'analytic*';  Glyph: 'chart'),
    (W: 'game*';      Glyph: 'game'),
    (W: 'puzzle';     Glyph: 'game'),
    (W: 'chess';      Glyph: 'game'),
    (W: 'arcade';     Glyph: 'game'),
    (W: 'quiz';       Glyph: 'game'),
    (W: 'code';       Glyph: 'code'),
    (W: 'coding';     Glyph: 'code'),
    (W: 'dev';        Glyph: 'code'),
    (W: 'api';        Glyph: 'code'),
    (W: 'script';     Glyph: 'code'),
    (W: 'compiler';   Glyph: 'code'),
    (W: 'pascal';     Glyph: 'code'),
    (W: 'delphi';     Glyph: 'code'),
    (W: 'terminal';   Glyph: 'terminal'),
    (W: 'shell';      Glyph: 'terminal'),
    (W: 'console';    Glyph: 'terminal'),
    (W: 'cli';        Glyph: 'terminal'),
    (W: 'web';        Glyph: 'globe'),
    (W: 'website';    Glyph: 'globe'),
    (W: 'site';       Glyph: 'globe'),
    (W: 'browser';    Glyph: 'globe'),
    (W: 'blog';       Glyph: 'globe'),
    (W: 'clock';      Glyph: 'clock'),
    (W: 'time*';      Glyph: 'clock'),
    (W: 'alarm';      Glyph: 'clock'),
    (W: 'pomodoro';   Glyph: 'clock'),
    (W: 'stopwatch';  Glyph: 'clock'),
    (W: 'bot';        Glyph: 'robot'),
    (W: 'robot';      Glyph: 'robot'),
    (W: 'agent';      Glyph: 'robot'),
    (W: 'assistant';  Glyph: 'robot'),
    (W: 'setting*';   Glyph: 'gear'),
    (W: 'config*';    Glyph: 'gear'),
    (W: 'backup*';    Glyph: 'disk'));

function IndexIn(const S: string; const A: array of string): Integer;
var
  I: Integer;
begin
  for I := 0 to High(A) do
    if A[I] = S then
      Exit(I);
  Result := -1;
end;

{ the drawing one lower-case word means, or '' }
function GlyphForWord(const Word: string): string;
var
  I: Integer;
  K: string;
begin
  Result := '';
  if Word = '' then
    Exit;
  for I := 0 to High(Words) do
  begin
    K := Words[I].W;
    if K.EndsWith('*') then
    begin
      if Word.StartsWith(Copy(K, 1, Length(K) - 1)) then
        Exit(Words[I].Glyph);
    end
    else if (Word = K) or (Word = K + 's') then
      Exit(Words[I].Glyph);
  end;
end;

{ the first word of Text that means a drawing, or '' }
function GlyphForText(const Text: string): string;
var
  I, Start: Integer;
  T: string;
begin
  Result := '';
  T := LowerCase(Text) + ' ';
  Start := 1;
  for I := 1 to Length(T) do
    if not CharInSet(T[I], ['a'..'z', '0'..'9']) then
    begin
      if I > Start then
      begin
        Result := GlyphForWord(Copy(T, Start, I - Start));
        if Result <> '' then
          Exit;
      end;
      Start := I + 1;
    end;
end;

function DesktopGlyphName(const Hint, Name, Title: string;
  HasApp: Boolean): string;
var
  H, FromHint: string;
begin
  H := LowerCase(Trim(Hint));
  if IndexIn(H, Glyphs) >= 0 then
    FromHint := H
  else
    FromHint := GlyphForText(H);
  if (FromHint <> '') and (IndexIn(FromHint, Generic) < 0) then
    Exit(FromHint);
  Result := GlyphForText(Name + ' ' + Title);
  if Result <> '' then
    Exit;
  if FromHint <> '' then
    Exit(FromHint);
  if HasApp then
    Result := 'app'
  else
    Result := 'folder';
end;

{ ---------------------------------------------------------------- drawing }

const
  White  = TAlphaColor($FFFFFFFF);
  Paper2 = TAlphaColor($FFE4E7EC);
  Rule   = TAlphaColor($FF9AA1AD);   { text lines, steel }
  Silver = TAlphaColor($FFC5CAD4);
  Blue   = TAlphaColor($FF3B82F6);
  Sky    = TAlphaColor($FF9FD0F5);
  Navy   = TAlphaColor($FF34415E);
  Red    = TAlphaColor($FFE5484D);
  Green  = TAlphaColor($FF30A46C);
  Lime   = TAlphaColor($FF4ADE80);
  Yellow = TAlphaColor($FFF5C451);
  Amber  = TAlphaColor($FFE0A82E);
  Orange = TAlphaColor($FFF76B15);
  Purple = TAlphaColor($FF8E4EC6);
  Violet = TAlphaColor($FF6E56CF);
  Pink   = TAlphaColor($FFF4A6B8);
  Pad    = TAlphaColor($FFFFF3A3);
  Night  = TAlphaColor($FF1F2430);
  { lines inside a drawing: on its own fills, not the desktop, so not in
    the style's ink -- a dark style's light ink vanished on white paper }
  Slate  = TAlphaColor($FF4A5160);

type
  TGlyphPen = record
    Host: TControl;
    function Add(const D: string): TPath;
    { filled, outlined in the style's ink }
    procedure Shape(const D: string; Fill: TAlphaColor);
    { filled, no outline }
    procedure Flat(const D: string; Fill: TAlphaColor);
    { a line in the style's ink }
    procedure Line(const D: string; Width: Single = 1);
    { a line in a colour of its own }
    procedure Stroke(const D: string; Color: TAlphaColor; Width: Single);
  end;

function TGlyphPen.Add(const D: string): TPath;
begin
  Result := TPath.Create(Host);
  Result.Parent := Host;
  Result.HitTest := False;
  Result.SetBounds(0, 0, 32, 32);
  // the grid's own coordinates: every layer lines up with the others
  Result.WrapMode := TPathWrapMode.Original;
  Result.Data.Data := D;
  Result.Stroke.Cap := TStrokeCap.Round;
  Result.Stroke.Join := TStrokeJoin.Round;
end;

procedure TGlyphPen.Shape(const D: string; Fill: TAlphaColor);
var
  P: TPath;
begin
  P := Add(D);
  P.Fill.Kind := TBrushKind.Solid;
  P.Fill.Color := Fill;
  P.Stroke.Kind := TBrushKind.Solid;
  P.Stroke.Thickness := 1;
  P.Stroke.Color := TAlphaColors.Black;
  P.TagString := 'outline';
end;

procedure TGlyphPen.Flat(const D: string; Fill: TAlphaColor);
var
  P: TPath;
begin
  P := Add(D);
  P.Fill.Kind := TBrushKind.Solid;
  P.Fill.Color := Fill;
  P.Stroke.Kind := TBrushKind.None;
end;

procedure TGlyphPen.Line(const D: string; Width: Single);
var
  P: TPath;
begin
  P := Add(D);
  P.Fill.Kind := TBrushKind.None;
  P.Stroke.Kind := TBrushKind.Solid;
  P.Stroke.Thickness := Width;
  P.Stroke.Color := TAlphaColors.Black;
  P.TagString := 'outline';
end;

procedure TGlyphPen.Stroke(const D: string; Color: TAlphaColor;
  Width: Single);
var
  P: TPath;
begin
  P := Add(D);
  P.Fill.Kind := TBrushKind.None;
  P.Stroke.Kind := TBrushKind.Solid;
  P.Stroke.Thickness := Width;
  P.Stroke.Color := Color;
end;

{ a circle as path data: two half arcs }
function Circle(CX, CY, R: Single): string;
var
  FS: TFormatSettings;
begin
  FS := TFormatSettings.Create;
  FS.DecimalSeparator := '.';
  Result := Format('M%.2f %.2f a%.2f %.2f 0 1 0 %.2f 0 a%.2f %.2f 0 1 0 %.2f 0 z',
    [CX - R, CY, R, R, 2 * R, R, R, -2 * R], FS);
end;

{ a cog: Teeth teeth between radius Inner and Outer, round (16, 16) }
function Cog(Teeth: Integer; Inner, Outer: Single): string;
var
  FS: TFormatSettings;
  I: Integer;
  A, Step, Half, Flank: Single;
  S: string;

  procedure Pt(Angle, R: Single; First: Boolean);
  const
    Cmd: array[Boolean] of string = ('L', 'M');
  begin
    S := S + Format('%s%.2f %.2f ', [Cmd[First],
      16 + R * Cos(Angle), 16 + R * Sin(Angle)], FS);
  end;

begin
  FS := TFormatSettings.Create;
  FS.DecimalSeparator := '.';
  S := '';
  Step := 2 * Pi / Teeth;
  Half := Step * 0.22;    { half the tooth's top }
  Flank := Step * 0.32;   { half its root }
  for I := 0 to Teeth - 1 do
  begin
    A := I * Step - Pi / 2;
    Pt(A - Flank, Inner, I = 0);
    Pt(A - Half, Outer, False);
    Pt(A + Half, Outer, False);
    Pt(A + Flank, Inner, False);
  end;
  Result := S + 'z';
end;

procedure DrawFolder(var G: TGlyphPen);
begin
  G.Shape('M2.5 6.5h10l3 3h14v18h-27z', Amber);
  G.Shape('M2.5 11.5h27v16h-27z', Yellow);
  G.Flat('M3 12h26v1.5h-26z', TAlphaColor($FFFBE29A));
end;

procedure DrawApp(var G: TGlyphPen);
begin
  G.Shape('M3.5 4.5h25v23h-25z', White);
  G.Flat('M4 5h24v5.5h-24z', Blue);
  G.Stroke('M4 10.5h24', Slate, 1);
  G.Flat('M23.5 6.5h3v2.5h-3z', White);
  G.Flat('M7 14h18v2h-18z M7 18h18v2h-18z M7 22h11v2h-11z', Silver);
end;

procedure DrawPage(var G: TGlyphPen);
begin
  G.Shape('M7.5 2.5h13l5 5v22h-18z', White);
  G.Shape('M20.5 2.5v5h5z', Paper2);
  G.Flat('M10 12h12v1.6h-12z M10 16h12v1.6h-12z M10 20h12v1.6h-12z ' +
         'M10 24h8v1.6h-8z', Rule);
end;

procedure DrawNotes(var G: TGlyphPen);
begin
  G.Shape('M6.5 4.5h19v25h-19z', Pad);
  G.Flat('M7 5h18v4.5h-18z', Red);
  G.Stroke('M7 9.5h18', Slate, 1);
  G.Flat('M9 13h14v1.2h-14z M9 17h14v1.2h-14z M9 21h14v1.2h-14z ' +
         'M9 25h9v1.2h-9z', TAlphaColor($FF7FA7E0));
end;

procedure DrawChat(var G: TGlyphPen);
begin
  G.Shape('M3.5 5.5h25v16h-13l-7 6v-6h-5z', Blue);
  G.Flat('M8 10h16v2h-16z M8 14.5h11v2h-11z', White);
end;

procedure DrawDisk(var G: TGlyphPen);
begin
  G.Shape('M4.5 4.5h21l2 2v21h-23z', Navy);
  G.Shape('M9.5 4.5h13v9h-13z', Silver);
  G.Flat('M18 6h3v6h-3z', Navy);
  G.Shape('M8.5 17.5h15v10h-15z', White);
  G.Flat('M10.5 20h11v1.2h-11z M10.5 23h8v1.2h-8z', Rule);
end;

procedure DrawGlobe(var G: TGlyphPen);
begin
  G.Shape(Circle(16, 16, 12.5), Sky);
  G.Flat('M9 8c3-1 6 0 6 3s-3 3-4 6s-3 2-4 0s-1-7 2-9z ' +
         'M19 15c3 0 6 1 6 4s-3 5-5 5s-2-3-2-5s0-4 1-4z', Green);
  G.Stroke('M10.5 16a5.5 12.5 0 1 0 11 0a5.5 12.5 0 1 0 -11 0z M4 16h24',
           TAlphaColor($FF2B5C8A), 1);
end;

procedure DrawBrain(var G: TGlyphPen);
begin
  G.Shape('M16 6c-1.5-2-5.5-2-6.5 0.5c-3 0-5 2.5-4 5.5c-2.5 1.5-2.5 5.5 0 7' +
          'c-0.5 3 2 5.5 5 5c1 2 4 2.5 5.5 1z', Pink);
  G.Shape('M16 6c1.5-2 5.5-2 6.5 0.5c3 0 5 2.5 4 5.5c2.5 1.5 2.5 5.5 0 7' +
          'c0.5 3-2 5.5-5 5c-1 2-4 2.5-5.5 1z', Pink);
  G.Stroke('M10 11c2 0 3.5 1 3.5 3 M22 11c-2 0-3.5 1-3.5 3 ' +
           'M8.5 17c2-0.5 4 0.5 4 2.5 M23.5 17c-2-0.5-4 0.5-4 2.5',
           TAlphaColor($FFB5577A), 1);
end;

procedure DrawGear(var G: TGlyphPen);
begin
  G.Shape(Cog(8, 10, 13.5), Rule);
  G.Shape(Circle(16, 16, 4), White);
end;

procedure DrawMail(var G: TGlyphPen);
begin
  G.Shape('M3.5 7.5h25v18h-25z', White);
  G.Flat('M22 10h4v4.5h-4z', Red);   { the stamp }
  G.Stroke('M4 8l12 9.6l12-9.6 M4 25l9-8 M28 25l-9-8', Slate, 1);
end;

procedure DrawCalendar(var G: TGlyphPen);
begin
  G.Shape('M3.5 5.5h25v22h-25z', White);
  G.Flat('M4 6h24v5.5h-24z', Red);
  G.Stroke('M4 11.5h24', Slate, 1);
  G.Flat('M9 3h2v5h-2z M21 3h2v5h-2z', Slate);
  G.Flat('M7 14h3v3h-3z M12 14h3v3h-3z M17 14h3v3h-3z M22 14h3v3h-3z ' +
         'M7 18.5h3v3h-3z M12 18.5h3v3h-3z M22 18.5h3v3h-3z ' +
         'M7 23h3v3h-3z M12 23h3v3h-3z M17 23h3v3h-3z', Silver);
  G.Flat('M17 18.5h3v3h-3z', Red);   { today }
end;

procedure DrawTodo(var G: TGlyphPen);
begin
  G.Shape('M5.5 3.5h21v25h-21z', White);
  G.Stroke('M8.5 7.5h4v4h-4z M8.5 14.5h4v4h-4z M8.5 21.5h4v4h-4z', Slate, 1);
  G.Stroke('M9.3 9.4l1.3 1.4l2.8-3.6 M9.3 16.4l1.3 1.4l2.8-3.6', Green, 1.6);
  G.Flat('M15 9h8v1.6h-8z M15 16h8v1.6h-8z M15 23h6v1.6h-6z', Rule);
end;

procedure DrawLibrary(var G: TGlyphPen);
begin
  G.Shape('M4.5 6.5h6v22h-6z', Red);
  G.Shape('M10.5 3.5h7v25h-7z', Blue);
  G.Shape('M17.5 8.5h5v20h-5z', Green);
  G.Shape('M22.5 6.5h5v22h-5z', Yellow);
  G.Flat('M5 9h5v1.4h-5z M5 24h5v1.4h-5z M11 7h6v1.4h-6z M11 23h6v1.4h-6z ' +
         'M18 11h4v1.4h-4z M23 9h4v1.4h-4z M23 24h4v1.4h-4z', White);
  G.Line('M2.5 28.5h27');
end;

procedure DrawCookbook(var G: TGlyphPen);
begin
  G.Stroke('M12 7.5c-1.2-1.2 1.2-2.2 0-3.5 M16 7.5c-1.2-1.2 1.2-2.2 0-3.5 ' +
           'M20 7.5c-1.2-1.2 1.2-2.2 0-3.5', Rule, 1.2);
  G.Shape('M13.5 9.5h5v3h-5z', Rule);
  G.Shape('M5.5 12.5h21v2h-21z', Rule);
  G.Shape('M6.5 14.5h19v10a3 3 0 0 1 -3 3h-13a3 3 0 0 1 -3 -3z', Orange);
  G.Line('M3.5 16.5h3 M25.5 16.5h3', 1.5);
end;

procedure DrawTerminal(var G: TGlyphPen);
begin
  G.Shape('M3.5 5.5h25v21h-25z', Night);
  G.Flat('M4 6h24v3.5h-24z', Rule);
  G.Stroke('M4 9.5h24', Slate, 1);
  G.Stroke('M7.5 13.5l4 3l-4 3', Lime, 1.6);
  G.Flat('M13.5 19h7v1.8h-7z', Lime);
end;

procedure DrawChart(var G: TGlyphPen);
begin
  G.Shape('M3.5 4.5h25v23h-25z', White);
  G.Flat('M7 18h4v6h-4z', Blue);
  G.Flat('M13 11h4v13h-4z', Green);
  G.Flat('M19 14h4v10h-4z', Orange);
  G.Stroke('M6.5 24.5h19', Slate, 1);
end;

procedure DrawImage(var G: TGlyphPen);
begin
  G.Flat('M3.5 6.5h25v20h-25z', Sky);
  G.Flat('M4 26l8-10l6 6.5l4-4l6 7.5z', Green);
  G.Flat(Circle(22.5, 11.5, 2.5), Yellow);
  G.Line('M3.5 6.5h25v20h-25z');
end;

procedure DrawMusic(var G: TGlyphPen);
begin
  G.Shape(Circle(16, 16, 12.5), Purple);
  G.Flat(Circle(12, 22, 3) + ' ' + Circle(20, 20, 3), White);
  G.Flat('M13.6 9.5l9.4-2.5v13h-1.4v-9l-6.6 1.8v9.2h-1.4z', White);
end;

procedure DrawCode(var G: TGlyphPen);
begin
  G.Shape('M3.5 5.5h25v21h-25z', White);
  G.Flat('M4 6h24v3.5h-24z', Blue);
  G.Stroke('M4 9.5h24', Slate, 1);
  G.Stroke('M12 13.5l-4 3.5l4 3.5 M20 13.5l4 3.5l-4 3.5 M17.5 12.5l-3 9',
           Blue, 1.6);
end;

procedure DrawGame(var G: TGlyphPen);
begin
  G.Shape('M8 11.5h16a5 5 0 0 1 5 5v4a4 4 0 0 1 -7 2.6l-2-2.6h-8' +
          'l-2 2.6a4 4 0 0 1 -7 -2.6v-4a5 5 0 0 1 5 -5z', Violet);
  G.Flat('M8 15h2v6h-2z M6 17h6v2h-6z', White);
  G.Flat(Circle(21.5, 16, 1.5), Yellow);
  G.Flat(Circle(24.5, 19, 1.5), Red);
end;

procedure DrawClock(var G: TGlyphPen);
begin
  G.Shape(Circle(16, 16, 12.5), White);
  G.Flat('M15.2 5h1.6v3h-1.6z M15.2 24h1.6v3h-1.6z ' +
         'M5 15.2h3v1.6h-3z M24 15.2h3v1.6h-3z', Rule);
  G.Stroke('M16 16v-7.5 M16 16l5 3', Night, 1.6);
  G.Flat(Circle(16, 16, 1.4), Red);
end;

procedure DrawRobot(var G: TGlyphPen);
begin
  G.Line('M16 6v3.5');
  G.Shape(Circle(16, 4.5, 2), Red);
  G.Shape('M3.5 14.5h3v6h-3z M25.5 14.5h3v6h-3z', Rule);
  G.Shape('M9.5 9.5h13a3 3 0 0 1 3 3v10a3 3 0 0 1 -3 3h-13' +
          'a3 3 0 0 1 -3 -3v-10a3 3 0 0 1 3 -3z', Silver);
  G.Flat(Circle(12.5, 15.5, 2.5) + ' ' + Circle(19.5, 15.5, 2.5), White);
  G.Stroke(Circle(12.5, 15.5, 2.5) + ' ' + Circle(19.5, 15.5, 2.5), Slate, 1);
  G.Flat(Circle(12.5, 15.5, 1) + ' ' + Circle(19.5, 15.5, 1), Night);
  G.Flat('M11 21h10v1.8h-10z', Blue);
end;

function MakeDesktopGlyph(AOwner: TComponent;
  const GlyphName: string): TControl;
var
  Box: TLayout;
  G: TGlyphPen;
begin
  Box := TLayout.Create(AOwner);
  Box.SetBounds(0, 0, 32, 32);
  Box.HitTest := False;
  G.Host := Box;
  case IndexIn(GlyphName, Glyphs) of
    0:  DrawFolder(G);
    2:  DrawPage(G);
    3:  DrawNotes(G);
    4:  DrawChat(G);
    5:  DrawDisk(G);
    6:  DrawGlobe(G);
    7:  DrawBrain(G);
    8:  DrawGear(G);
    9:  DrawMail(G);
    10: DrawCalendar(G);
    11: DrawTodo(G);
    12: DrawLibrary(G);
    13: DrawCookbook(G);
    14: DrawTerminal(G);
    15: DrawChart(G);
    16: DrawImage(G);
    17: DrawMusic(G);
    18: DrawCode(G);
    19: DrawGame(G);
    20: DrawClock(G);
    21: DrawRobot(G);
  else
    DrawApp(G);
  end;
  Result := Box;
end;

end.
