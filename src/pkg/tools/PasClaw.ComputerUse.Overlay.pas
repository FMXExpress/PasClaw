(*
  PasClaw.ComputerUse.Overlay - what the person sees of the agent on the
  screen it works, as plain rules: no windows, no Win32, no FireMonkey, so
  it builds with Free Pascal and is tested as it is.

  The drawing itself is PasClaw.Client.Overlay (Win32, shared by Studio and
  the FMX Desktop). What it draws, and when, is decided here:

    marks      the agent pointing instead of clicking (screen_point): a box,
               a circle, an arrow to a point, a short label; and the preview
               of a risky click while its question is up. TCUAnnotations
               keeps them, with their expiry.
    glide      the agent's own pointer goes to the point it is about to act
               at, shortly before it acts: how long (bounded; nothing when
               the system's animations are off) and where it is on the way.
    corners    the emergency stop: the pointer pushed into a corner of a
               screen -- a corner the pointer cannot go past, on any
               monitor -- and held there. TCUCornerWatch.
    input      the person's input told from PasClaw's own (the flags a
               low-level hook gets), and the quiet time after it
               (TCUInputQuiet) while the agent is paused.
    the note   what the model is told when the person took over.
    pointer    the agent's pointer as a picture (premultiplied BGRA), so
               how it looks is tested here and drawn as it is there.
*)
unit PasClaw.ComputerUse.Overlay;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Math,
  PasClaw.Platform.Screen;

const
  { screen_point }
  CUMaxMarks        = 8;
  CUMaxMarkText     = 80;
  CUMarkDefaultSecs = 6;
  CUMarkMaxSecs     = 30;
  CUMarkMaxEdge     = 20000;     { a box or circle no larger than this }
  (* The emergency stop: the pointer in a corner, within CUCornerTolPx of
     it, for CUCornerHoldMs. A corner the pointer passes on its way to the
     next monitor is not one. *)
  CUCornerHoldMs = 300;
  CUCornerTolPx  = 2;
  (* The pointer's glide to the point the agent is about to act at: at
     most this long, so no action waits long for an animation; none at
     all for a short hop or with the system's animations off. *)
  CUGlideMinMs  = 90;
  CUGlideMaxMs  = 260;
  CUGlideSkipPx = 4;
  { how long "Stopped" stays on the overlay }
  CUStoppedShowMs = 2500;

  (* The flags a low-level hook gets with each key and mouse event
     (KBDLLHOOKSTRUCT.flags, MSLLHOOKSTRUCT.flags). An event that
     SendInput made -- PasClaw's own -- carries INJECTED; one made by a
     program at a lower integrity level also LOWER_IL_INJECTED. *)
  CU_LLKHF_LOWER_IL_INJECTED = $02;
  CU_LLKHF_INJECTED          = $10;
  CU_LLMHF_INJECTED          = $01;
  CU_LLMHF_LOWER_IL_INJECTED = $02;

type
  TCUMarkKind = (mkBox, mkCircle, mkArrow, mkLabel, mkTarget);

  (* One mark, in SCREEN pixels of the computer it is drawn on.
       box, circle  the rectangle X, Y, W, H (a circle is the ellipse in it)
       arrow        to the point X, Y; from FX, FY when HasFrom, else from
                    a little above and to the left of it (CUArrowTail)
       label        a short text at X, Y
       target       a preview: where a click will land, with what it does
     Text: a label's words; for a box, circle or arrow a caption beside it. *)
  TCUMark = record
    Kind: TCUMarkKind;
    X, Y, W, H: Integer;
    FX, FY: Integer;
    HasFrom: Boolean;
    Text: string;
  end;
  TCUMarkArray = array of TCUMark;

  TCUScreenRects = array of TScreenRect;

function CUMarkKindName(K: TCUMarkKind): string;
function CUMarkKindOf(const S: string; out K: TCUMarkKind): Boolean;

{ The marks as a JSON array, and back. }
function CUMarksToJSON(const M: TCUMarkArray): string;
function CUMarksFromJSON(const S: string; out M: TCUMarkArray; out Err: string): Boolean;

(* May these marks be drawn? At most CUMaxMarks, a label with words and
   none longer than CUMaxMarkText, a box or circle with a size. False with
   Err, in words the model can act on. *)
function CUCheckMarks(const M: TCUMarkArray; out Err: string): Boolean;

{ How long marks stay: 0 or less is the default; at most CUMarkMaxSecs. }
function CUMarkSecs(Secs: Integer): Integer;

(* Where an arrow without a start starts: up and to the left of its point,
   or wherever there is room on Screen (a point near the left or top edge
   gets its arrow from the other side). *)
function CUArrowTail(const M: TCUMark; const Screen: TScreenRect): TScreenPoint;

(* The rectangle a mark covers, with room for its line and its caption:
   what a window has to repaint when it comes or goes. *)
function CUMarkBounds(const M: TCUMark): TScreenRect;

type
  TCUMarkLayer = (mlAgent, mlPreview);

  TCULiveMark = record
    Mark: TCUMark;
    Layer: TCUMarkLayer;
    ExpiresMs: Int64;      { 0: until taken away }
  end;

  (* The marks on the screen now. The agent's own (screen_point) replace
     the ones before and go after their seconds, or at the agent's next
     action; a preview stays until its question is answered. *)
  TCUAnnotations = class
  private
    FItems: array of TCULiveMark;
    procedure Drop(Layer: TCUMarkLayer);
  public
    procedure Show(const M: TCUMarkArray; Secs: Integer; NowMs: Int64);
    procedure Preview(const M: TCUMarkArray);
    procedure ClearAgent;
    procedure ClearPreview;
    procedure Clear;
    { Takes away what has run out. True when anything went. }
    function Expire(NowMs: Int64): Boolean;
    function Count: Integer;
    function Live: TCUMarkArray;
    { the soonest expiry, 0 when nothing expires }
    function NextExpiryMs: Int64;
  end;

{ ---- the glide ---- }

(* How long the pointer glides from A to B: 0 when animations are off or
   it is a short hop, else between CUGlideMinMs and CUGlideMaxMs, longer
   for a longer way. *)
function CUGlideMs(const A, B: TScreenPoint; Animations: Boolean): Integer;
(* Where it is ElapsedMs into a glide of TotalMs from A to B: eased out
   (fast, then settling), at B from TotalMs on. *)
function CUGlideAt(const A, B: TScreenPoint; ElapsedMs, TotalMs: Integer): TScreenPoint;

{ ---- the emergency stop ---- }

(* Is P in a corner of one of the monitors Mons -- within TolPx of it, and
   a corner the pointer cannot go past: no monitor beyond either of its
   two edges there? Corner: which (monitor index * 4 + 0 top-left, 1 top-
   right, 2 bottom-right, 3 bottom-left). *)
function CUHardCorner(const P: TScreenPoint; const Mons: TCUScreenRects;
  TolPx: Integer; out Corner: Integer): Boolean;

type
  (* The pointer held in a corner. Fed a few times a second with where the
     pointer is and whether the person put it there (not PasClaw): True
     once, when it has been in one corner for HoldMs. It has to leave the
     corner before it can fire again. *)
  TCUCornerWatch = class
  private
    FCorner: Integer;
    FSince: Int64;
    FFired: Boolean;
  public
    HoldMs, TolPx: Integer;
    constructor Create;
    function Feed(const P: TScreenPoint; Persons: Boolean;
      const Mons: TCUScreenRects; NowMs: Int64): Boolean;
    procedure Reset;
  end;

{ ---- the person's input ---- }

(* Did the person make this key or mouse event, rather than a program
   (PasClaw sending the agent's keys and clicks)? From the flags of a
   low-level hook's record. *)
function CUKeyIsPersons(Flags: Cardinal): Boolean;
function CUMouseIsPersons(Flags: Cardinal): Boolean;

type
  (* The quiet time after the person's input, for the overlay (the agent
     shown paused) and the hook's report. A key or a button counts at
     once; the pointer counts once it is MovePx from where it was last
     counted (a mouse on a desk trembles). Paused until QuietMs has gone
     by with nothing more. *)
  TCUInputQuiet = class
  private
    FAnchor: TScreenPoint;
    FHaveAnchor: Boolean;
    FLastMs: Int64;
  public
    QuietMs, MovePx: Integer;
    constructor Create;
    { True when this counted as input }
    function Moved(const P: TScreenPoint; NowMs: Int64): Boolean;
    procedure Pressed(NowMs: Int64);
    { the agent put the pointer at P: movement from there is measured }
    procedure AgentAt(const P: TScreenPoint);
    function Paused(NowMs: Int64): Boolean;
    function ResumeInMs(NowMs: Int64): Integer;
    { when input was last counted; 0 never }
    property LastMs: Int64 read FLastMs;
  end;

{ ---- what the model is told ---- }

(* The person took over: the pointer moved from From to Cur since the
   agent last acted or looked. The action was not done; the agent is
   paused until QuietMs of stillness, and must look again first. *)
function CUTookOverNote(const From, Cur: TScreenPoint; QuietMs: Integer): string;
{ still within the quiet time: LeftMs more }
function CUStillQuietNote(LeftMs: Integer): string;

{ ---- the agent's pointer, as a picture ---- }

type
  TCUPointerLook = (plAct, plThink, plPaused, plStopped);

const
  (* The accent, as the web UI's --accent-solid (#2a66dd), and the other
     looks, as $RRGGBB. *)
  CUPointerColor: array[TCUPointerLook] of Cardinal =
    ($2A66DD, $5B8DEF, $8A8F98, $DC2626);

(* The pointer, Size x Size pixels, top-down, 4 bytes each (B, G, R, A),
   premultiplied by alpha as UpdateLayeredWindow wants: an arrow with its
   tip at (1, 1), filled with the look's colour, a white edge round it. Alpha (0 to
   255) fades the whole of it (the thinking pulse). *)
procedure CURenderPointer(Size: Integer; Look: TCUPointerLook; Alpha: Byte;
  out Pixels: TBytes);

(* The thinking pulse: how opaque the pointer is at NowMs, between 120 and
   235, once round every 1.6 s. Without animations, a steady 180. *)
function CUThinkAlpha(NowMs: Int64; Animations: Boolean): Byte;

implementation

uses
  PasClaw.JSON;

const
  KindNames: array[TCUMarkKind] of string = ('box', 'circle', 'arrow', 'label', 'target');

function CUMarkKindName(K: TCUMarkKind): string;
begin
  Result := KindNames[K];
end;

function CUMarkKindOf(const S: string; out K: TCUMarkKind): Boolean;
var
  I: TCUMarkKind;
  L: string;
begin
  L := LowerCase(Trim(S));
  if (L = 'rect') or (L = 'rectangle') then L := 'box'
  else if (L = 'ellipse') or (L = 'ring') then L := 'circle'
  else if L = 'text' then L := 'label';
  for I := Low(TCUMarkKind) to High(TCUMarkKind) do
    if KindNames[I] = L then
    begin
      K := I;
      Exit(True);
    end;
  K := mkBox;
  Result := False;
end;

function CUMarksToJSON(const M: TCUMarkArray): string;
var
  A: TJsonArray;
  O: TJsonObject;
  I: Integer;
begin
  A := TJsonArray.Create;
  try
    for I := 0 to High(M) do
    begin
      O := TJsonObject.Create;
      O.PutStr('kind', KindNames[M[I].Kind]);
      O.PutInt('x', M[I].X);
      O.PutInt('y', M[I].Y);
      if M[I].Kind in [mkBox, mkCircle] then
      begin
        O.PutInt('width', M[I].W);
        O.PutInt('height', M[I].H);
      end;
      if M[I].HasFrom then
      begin
        O.PutInt('from_x', M[I].FX);
        O.PutInt('from_y', M[I].FY);
      end;
      if M[I].Text <> '' then O.PutStr('text', M[I].Text);
      A.AddObject(O);
    end;
    Result := A.ToJSON;
  finally
    A.Free;
  end;
end;

function CUMarksFromJSON(const S: string; out M: TCUMarkArray; out Err: string): Boolean;
var
  A: TJsonArray;
  O: TJsonObject;
  I: Integer;
  K: TCUMarkKind;
begin
  M := nil;
  Err := '';
  Result := False;
  A := nil;
  try
    A := TJsonArray.Parse(S);
  except
    A := nil;
  end;
  if A = nil then
  begin
    Err := 'the marks are not a list';
    Exit;
  end;
  try
    for I := 0 to A.Count - 1 do
    begin
      if I >= CUMaxMarks * 2 then Break;      { CUCheckMarks refuses it }
      O := A.ItemObject(I);
      if O = nil then
      begin
        Err := Format('mark %d is not an object', [I + 1]);
        Exit;
      end;
      try
        if not CUMarkKindOf(O.GetStr('kind', ''), K) then
        begin
          Err := Format('mark %d: "kind" is one of box, circle, arrow, label (not "%s")',
            [I + 1, O.GetStr('kind', '')]);
          Exit;
        end;
        SetLength(M, Length(M) + 1);
        M[High(M)].Kind := K;
        M[High(M)].X := Integer(O.GetInt('x', 0));
        M[High(M)].Y := Integer(O.GetInt('y', 0));
        M[High(M)].W := Integer(O.GetInt('width', 0));
        M[High(M)].H := Integer(O.GetInt('height', 0));
        M[High(M)].HasFrom := O.Has('from_x') and O.Has('from_y');
        M[High(M)].FX := Integer(O.GetInt('from_x', 0));
        M[High(M)].FY := Integer(O.GetInt('from_y', 0));
        M[High(M)].Text := O.GetStr('text', '');
      finally
        O.Free;
      end;
    end;
  finally
    A.Free;
  end;
  Result := True;
end;

function CUCheckMarks(const M: TCUMarkArray; out Err: string): Boolean;
var
  I: Integer;
begin
  Err := '';
  Result := False;
  if Length(M) = 0 then
  begin
    Err := 'no marks: give "marks", e.g. [{"kind":"box","x":10,"y":20,"width":200,' +
           '"height":40,"text":"this field"}], or "clear": true';
    Exit;
  end;
  if Length(M) > CUMaxMarks then
  begin
    Err := Format('too many marks at once: %d (at most %d)', [Length(M), CUMaxMarks]);
    Exit;
  end;
  for I := 0 to High(M) do
  begin
    if Length(M[I].Text) > CUMaxMarkText then
    begin
      Err := Format('mark %d: its text is %d characters; at most %d. Keep labels short.',
        [I + 1, Length(M[I].Text), CUMaxMarkText]);
      Exit;
    end;
    if (M[I].Kind = mkLabel) and (Trim(M[I].Text) = '') then
    begin
      Err := Format('mark %d: a label needs "text"', [I + 1]);
      Exit;
    end;
    if (M[I].Kind in [mkBox, mkCircle]) and
       ((M[I].W <= 0) or (M[I].H <= 0) or (M[I].W > CUMarkMaxEdge) or (M[I].H > CUMarkMaxEdge)) then
    begin
      Err := Format('mark %d: a %s needs a "width" and a "height" greater than 0',
        [I + 1, KindNames[M[I].Kind]]);
      Exit;
    end;
  end;
  Result := True;
end;

function CUMarkSecs(Secs: Integer): Integer;
begin
  if Secs <= 0 then Result := CUMarkDefaultSecs
  else if Secs > CUMarkMaxSecs then Result := CUMarkMaxSecs
  else Result := Secs;
end;

function CUArrowTail(const M: TCUMark; const Screen: TScreenRect): TScreenPoint;
const
  Reach = 90;
begin
  if M.HasFrom then
  begin
    Result.X := M.FX;
    Result.Y := M.FY;
    Exit;
  end;
  Result.X := M.X - Reach;
  Result.Y := M.Y - Reach;
  if (Screen.W > 0) and (Result.X < Screen.X) then Result.X := M.X + Reach;
  if (Screen.H > 0) and (Result.Y < Screen.Y) then Result.Y := M.Y + Reach;
end;

function CUMarkBounds(const M: TCUMark): TScreenRect;
const
  Pad = 12;           { the line's width and the rounding }
  CaptionW = 560;     { room for a caption of CUMaxMarkText characters }
  CaptionH = 40;
var
  L, T, R, B: Integer;
  Tail: TScreenPoint;
  None: TScreenRect;
begin
  None := Default(TScreenRect);
  case M.Kind of
    mkBox, mkCircle:
      begin
        L := M.X; T := M.Y; R := M.X + M.W; B := M.Y + M.H;
      end;
    mkArrow:
      begin
        Tail := CUArrowTail(M, None);
        L := Min(M.X, Tail.X); T := Min(M.Y, Tail.Y);
        R := Max(M.X, Tail.X); B := Max(M.Y, Tail.Y);
      end;
    mkTarget:
      begin
        L := M.X - 28; T := M.Y - 28; R := M.X + 28; B := M.Y + 28;
      end;
  else
    begin
      L := M.X; T := M.Y; R := M.X; B := M.Y;
    end;
  end;
  if M.Text <> '' then
  begin
    { the caption goes below and to the right of the mark's corner }
    R := Max(R, L + CaptionW);
    B := B + CaptionH;
    T := Min(T, M.Y - CaptionH);
  end;
  Result.X := L - Pad;
  Result.Y := T - Pad;
  Result.W := (R - L) + 2 * Pad;
  Result.H := (B - T) + 2 * Pad;
end;

{ ---- TCUAnnotations ---- }

procedure TCUAnnotations.Drop(Layer: TCUMarkLayer);
var
  I, N: Integer;
begin
  N := 0;
  for I := 0 to High(FItems) do
    if FItems[I].Layer <> Layer then
    begin
      FItems[N] := FItems[I];
      Inc(N);
    end;
  SetLength(FItems, N);
end;

procedure TCUAnnotations.Show(const M: TCUMarkArray; Secs: Integer; NowMs: Int64);
var
  I, N: Integer;
begin
  Drop(mlAgent);
  N := Length(FItems);
  SetLength(FItems, N + Length(M));
  for I := 0 to High(M) do
  begin
    FItems[N + I].Mark := M[I];
    FItems[N + I].Layer := mlAgent;
    FItems[N + I].ExpiresMs := NowMs + Int64(CUMarkSecs(Secs)) * 1000;
  end;
end;

procedure TCUAnnotations.Preview(const M: TCUMarkArray);
var
  I, N: Integer;
begin
  Drop(mlPreview);
  N := Length(FItems);
  SetLength(FItems, N + Length(M));
  for I := 0 to High(M) do
  begin
    FItems[N + I].Mark := M[I];
    FItems[N + I].Layer := mlPreview;
    FItems[N + I].ExpiresMs := 0;
  end;
end;

procedure TCUAnnotations.ClearAgent;
begin
  Drop(mlAgent);
end;

procedure TCUAnnotations.ClearPreview;
begin
  Drop(mlPreview);
end;

procedure TCUAnnotations.Clear;
begin
  SetLength(FItems, 0);
end;

function TCUAnnotations.Expire(NowMs: Int64): Boolean;
var
  I, N: Integer;
begin
  N := 0;
  for I := 0 to High(FItems) do
    if (FItems[I].ExpiresMs = 0) or (NowMs < FItems[I].ExpiresMs) then
    begin
      FItems[N] := FItems[I];
      Inc(N);
    end;
  Result := N <> Length(FItems);
  SetLength(FItems, N);
end;

function TCUAnnotations.Count: Integer;
begin
  Result := Length(FItems);
end;

function TCUAnnotations.Live: TCUMarkArray;
var
  I: Integer;
begin
  Result := nil;
  SetLength(Result, Length(FItems));
  for I := 0 to High(FItems) do
    Result[I] := FItems[I].Mark;
end;

function TCUAnnotations.NextExpiryMs: Int64;
var
  I: Integer;
begin
  Result := 0;
  for I := 0 to High(FItems) do
    if (FItems[I].ExpiresMs > 0) and ((Result = 0) or (FItems[I].ExpiresMs < Result)) then
      Result := FItems[I].ExpiresMs;
end;

{ ---- the glide ---- }

function CUGlideMs(const A, B: TScreenPoint; Animations: Boolean): Integer;
var
  D, DX, DY: Double;
begin
  Result := 0;
  if not Animations then Exit;
  DX := B.X - A.X;
  DY := B.Y - A.Y;
  D := Sqrt(DX * DX + DY * DY);
  if D < CUGlideSkipPx then Exit;
  Result := CUGlideMinMs + Round(D / 8);
  if Result > CUGlideMaxMs then Result := CUGlideMaxMs;
end;

function CUGlideAt(const A, B: TScreenPoint; ElapsedMs, TotalMs: Integer): TScreenPoint;
var
  T, E: Double;
begin
  if (TotalMs <= 0) or (ElapsedMs >= TotalMs) then Exit(B);
  if ElapsedMs <= 0 then Exit(A);
  T := ElapsedMs / TotalMs;
  E := 1 - Power(1 - T, 3);          { ease out: fast, then settling }
  Result.X := A.X + Round((B.X - A.X) * E);
  Result.Y := A.Y + Round((B.Y - A.Y) * E);
end;

{ ---- the emergency stop ---- }

function InMon(const R: TScreenRect; X, Y: Integer): Boolean;
begin
  Result := (X >= R.X) and (X < R.X + R.W) and (Y >= R.Y) and (Y < R.Y + R.H);
end;

function OnAnyMon(const Mons: TCUScreenRects; X, Y: Integer): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(Mons) do
    if InMon(Mons[I], X, Y) then Exit(True);
  Result := False;
end;

function CUHardCorner(const P: TScreenPoint; const Mons: TCUScreenRects;
  TolPx: Integer; out Corner: Integer): Boolean;
var
  I, C: Integer;
  M: TScreenRect;
  NearL, NearR, NearT, NearB, HardL, HardR, HardT, HardB: Boolean;
begin
  Corner := -1;
  if TolPx < 0 then TolPx := 0;
  for I := 0 to High(Mons) do
  begin
    M := Mons[I];
    if (M.W <= 0) or (M.H <= 0) or not InMon(M, P.X, P.Y) then Continue;
    NearL := P.X <= M.X + TolPx;
    NearR := P.X >= M.X + M.W - 1 - TolPx;
    NearT := P.Y <= M.Y + TolPx;
    NearB := P.Y >= M.Y + M.H - 1 - TolPx;
    (* An edge is hard where the pointer cannot go past it: no monitor
       just beyond it, at this height (or this width). *)
    HardL := not OnAnyMon(Mons, M.X - 1, P.Y);
    HardR := not OnAnyMon(Mons, M.X + M.W, P.Y);
    HardT := not OnAnyMon(Mons, P.X, M.Y - 1);
    HardB := not OnAnyMon(Mons, P.X, M.Y + M.H);
    C := -1;
    if NearL and NearT and HardL and HardT then C := 0
    else if NearR and NearT and HardR and HardT then C := 1
    else if NearR and NearB and HardR and HardB then C := 2
    else if NearL and NearB and HardL and HardB then C := 3;
    if C >= 0 then
    begin
      Corner := I * 4 + C;
      Exit(True);
    end;
  end;
  Result := False;
end;

constructor TCUCornerWatch.Create;
begin
  inherited Create;
  HoldMs := CUCornerHoldMs;
  TolPx := CUCornerTolPx;
  Reset;
end;

procedure TCUCornerWatch.Reset;
begin
  FCorner := -1;
  FSince := 0;
  FFired := False;
end;

function TCUCornerWatch.Feed(const P: TScreenPoint; Persons: Boolean;
  const Mons: TCUScreenRects; NowMs: Int64): Boolean;
var
  C: Integer;
begin
  Result := False;
  if (not Persons) or not CUHardCorner(P, Mons, TolPx, C) then
  begin
    Reset;
    Exit;
  end;
  if C <> FCorner then
  begin
    FCorner := C;
    FSince := NowMs;
    FFired := False;
    Exit;
  end;
  if (not FFired) and (NowMs - FSince >= HoldMs) then
  begin
    FFired := True;
    Result := True;
  end;
end;

{ ---- the person's input ---- }

function CUKeyIsPersons(Flags: Cardinal): Boolean;
begin
  Result := (Flags and (CU_LLKHF_INJECTED or CU_LLKHF_LOWER_IL_INJECTED)) = 0;
end;

function CUMouseIsPersons(Flags: Cardinal): Boolean;
begin
  Result := (Flags and (CU_LLMHF_INJECTED or CU_LLMHF_LOWER_IL_INJECTED)) = 0;
end;

constructor TCUInputQuiet.Create;
begin
  inherited Create;
  QuietMs := 1500;
  MovePx := 16;
end;

function TCUInputQuiet.Moved(const P: TScreenPoint; NowMs: Int64): Boolean;
var
  D: Integer;
begin
  Result := False;
  if not FHaveAnchor then
  begin
    FAnchor := P;
    FHaveAnchor := True;
    Exit;
  end;
  D := Abs(P.X - FAnchor.X);
  if Abs(P.Y - FAnchor.Y) > D then D := Abs(P.Y - FAnchor.Y);
  if (D = 0) or ((MovePx > 1) and (D < MovePx)) then Exit;
  FAnchor := P;
  FLastMs := NowMs;
  Result := True;
end;

procedure TCUInputQuiet.Pressed(NowMs: Int64);
begin
  FLastMs := NowMs;
end;

procedure TCUInputQuiet.AgentAt(const P: TScreenPoint);
begin
  FAnchor := P;
  FHaveAnchor := True;
end;

function TCUInputQuiet.Paused(NowMs: Int64): Boolean;
begin
  Result := (FLastMs > 0) and (NowMs - FLastMs < QuietMs);
end;

function TCUInputQuiet.ResumeInMs(NowMs: Int64): Integer;
begin
  if not Paused(NowMs) then Exit(0);
  Result := Integer(FLastMs + QuietMs - NowMs);
end;

{ ---- what the model is told ---- }

function CUTookOverNote(const From, Cur: TScreenPoint; QuietMs: Integer): string;
begin
  Result := Format('Not done: the person took over, so the agent is paused. The pointer ' +
    'moved from (%d, %d) to (%d, %d) since the agent last acted or looked, so someone is ' +
    'using the computer. Nothing is done until the pointer has been still for %d ms. Take ' +
    'a new screenshot before trying again: the screen may have changed.',
    [From.X, From.Y, Cur.X, Cur.Y, QuietMs]);
end;

function CUStillQuietNote(LeftMs: Integer): string;
begin
  Result := Format('Not done: waiting for the person to be finished (the agent is paused). ' +
    'The pointer has to stay still for another %d ms before the agent acts. Take a new ' +
    'screenshot before trying again: the screen may have changed.', [LeftMs]);
end;

{ ---- the pointer ---- }

type
  TPt = record
    X, Y: Double;
  end;

const
  (* The arrow, on a grid of 24: the classic pointer, tip at (0, 0). *)
  ArrowN = 7;
  Arrow: array[0..ArrowN - 1] of TPt = (
    (X: 0; Y: 0), (X: 0; Y: 17.5), (X: 4.2; Y: 13.6), (X: 7.2; Y: 20.4),
    (X: 10.2; Y: 19.1), (X: 7.3; Y: 12.4), (X: 12.6; Y: 12.4));

function InArrow(X, Y: Double): Boolean;
var
  I, J: Integer;
begin
  Result := False;
  J := ArrowN - 1;
  for I := 0 to ArrowN - 1 do
  begin
    if ((Arrow[I].Y > Y) <> (Arrow[J].Y > Y)) and
       (X < (Arrow[J].X - Arrow[I].X) * (Y - Arrow[I].Y) / (Arrow[J].Y - Arrow[I].Y) + Arrow[I].X) then
      Result := not Result;
    J := I;
  end;
end;

function EdgeDist(X, Y: Double): Double;
var
  I, J: Integer;
  AX, AY, BX, BY, T, L2, PX, PY, D: Double;
begin
  Result := 1e9;
  J := ArrowN - 1;
  for I := 0 to ArrowN - 1 do
  begin
    AX := Arrow[J].X; AY := Arrow[J].Y; BX := Arrow[I].X; BY := Arrow[I].Y;
    L2 := Sqr(BX - AX) + Sqr(BY - AY);
    if L2 <= 0 then T := 0
    else T := ((X - AX) * (BX - AX) + (Y - AY) * (BY - AY)) / L2;
    if T < 0 then T := 0 else if T > 1 then T := 1;
    PX := AX + T * (BX - AX);
    PY := AY + T * (BY - AY);
    D := Sqrt(Sqr(X - PX) + Sqr(Y - PY));
    if D < Result then Result := D;
    J := I;
  end;
end;

procedure CURenderPointer(Size: Integer; Look: TCUPointerLook; Alpha: Byte;
  out Pixels: TBytes);
const
  SS = 4;               { samples per pixel, each way }
  Outline = 1.5;        { the white edge round it, in grid units }
var
  X, Y, SX, SY, I: Integer;
  Scale, GX, GY, D: Double;
  FR, FG, FB: Integer;
  AccR, AccG, AccB, AccA: Double;
  Inside: Boolean;
  A: Double;
begin
  if Size < 8 then Size := 8;
  SetLength(Pixels, Size * Size * 4);
  FillChar(Pixels[0], Length(Pixels), 0);
  FR := (CUPointerColor[Look] shr 16) and $FF;
  FG := (CUPointerColor[Look] shr 8) and $FF;
  FB := CUPointerColor[Look] and $FF;
  { the arrow (24 x 21 on its grid) with its edge, in Size, tip at (1, 1) }
  Scale := 22 / (Size - 3);
  for Y := 0 to Size - 1 do
    for X := 0 to Size - 1 do
    begin
      AccR := 0; AccG := 0; AccB := 0; AccA := 0;
      for SY := 0 to SS - 1 do
        for SX := 0 to SS - 1 do
        begin
          GX := (X - 1 + (SX + 0.5) / SS) * Scale;
          GY := (Y - 1 + (SY + 0.5) / SS) * Scale;
          Inside := InArrow(GX, GY);
          D := EdgeDist(GX, GY);
          if Inside then
          begin
            AccR := AccR + FR; AccG := AccG + FG; AccB := AccB + FB; AccA := AccA + 255;
          end
          else if D <= Outline then
          begin
            AccR := AccR + 255; AccG := AccG + 255; AccB := AccB + 255; AccA := AccA + 255;
          end;
        end;
      if AccA <= 0 then Continue;
      A := (AccA / (SS * SS)) * (Alpha / 255);       { 0..255 }
      I := (Y * Size + X) * 4;
      { premultiplied: the colour's average over the covered samples, times alpha }
      Pixels[I]     := Round((AccB / AccA * 255) * A / 255);
      Pixels[I + 1] := Round((AccG / AccA * 255) * A / 255);
      Pixels[I + 2] := Round((AccR / AccA * 255) * A / 255);
      Pixels[I + 3] := Round(A);
    end;
end;

function CUThinkAlpha(NowMs: Int64; Animations: Boolean): Byte;
var
  Phase: Double;
begin
  if not Animations then Exit(180);
  Phase := (NowMs mod 1600) / 1600 * 2 * Pi;
  Result := Round(177.5 + 57.5 * Cos(Phase));
end;

end.
