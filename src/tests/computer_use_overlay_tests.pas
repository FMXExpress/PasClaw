program computer_use_overlay_tests;
(*
  What the person sees of the agent on the screen it works, as plain rules
  (PasClaw.ComputerUse.Overlay, and the preview in PasClaw.ComputerUse.Act):

    - screen_point's marks: the JSON both ends exchange, what is refused,
      the seconds, an arrow's start, the area a mark covers;
    - the marks on the screen: the agent's replace the agent's, a preview
      stays until it is taken away, expiry;
    - the pointer's glide: bounded, none with animations off or for a
      short hop, eased out;
    - the emergency stop: a corner the pointer cannot go past, on any of
      several monitors (side by side, offset, to the left of the primary),
      held for 300 ms, by the person and not by PasClaw;
    - the person's input told from PasClaw's own by a hook's flags, and the
      quiet time after it with its deadzone;
    - what the model is told when the person took over;
    - the agent's pointer as a picture: its tip, its fill, premultiplied;
    - the preview of a risky click, a batch's steps numbered;
    - the request on the wire: annotate, and the new settings, with an old
      gateway's request reading as before.

  With --png <dir>, also writes the pointer in each of its looks to
  <dir>/pointer-looks.png (4x, on a light and a dark band), which is the
  same picture the Windows overlay puts on the screen.

  Each check below was seen to fail with the code it checks broken
  (the commit that added this lists them).
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes,
  FPImage, FPWritePNG,
  PasClaw.Platform.Screen,
  PasClaw.JSON,
  PasClaw.ComputerUse.Overlay,
  PasClaw.ComputerUse.Act,
  PasClaw.Client.SettingsSchema,
  PasClaw.Client.OverlaySettings;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then
  begin
    WriteLn('FAIL: ', Msg);
    Inc(Failures);
  end;
end;

procedure CheckEq(Got, Want: Int64; const Msg: string);
begin
  Check(Got = Want, Format('%s (got %d, want %d)', [Msg, Got, Want]));
end;

procedure CheckHas(const S, Sub, Msg: string);
begin
  Check(Pos(Sub, S) > 0, Msg + ': "' + S + '" lacks "' + Sub + '"');
end;

function P(X, Y: Integer): TScreenPoint;
begin
  Result.X := X;
  Result.Y := Y;
end;

function R(X, Y, W, H: Integer): TScreenRect;
begin
  Result.X := X; Result.Y := Y; Result.W := W; Result.H := H;
end;

function Mk(K: TCUMarkKind; X, Y, W, H: Integer; const Text: string): TCUMark;
begin
  Result := Default(TCUMark);
  Result.Kind := K;
  Result.X := X; Result.Y := Y; Result.W := W; Result.H := H;
  Result.Text := Text;
end;

procedure TestMarks;
var
  M, Back: TCUMarkArray;
  Err: string;
  K: TCUMarkKind;
  I: Integer;
  T: TScreenPoint;
  B: TScreenRect;
begin
  SetLength(M, 3);
  M[0] := Mk(mkBox, 10, 20, 200, 40, 'the Save button');
  M[1] := Mk(mkArrow, 300, 310, 0, 0, '');
  M[1].HasFrom := True; M[1].FX := 100; M[1].FY := 120;
  M[2] := Mk(mkLabel, 5, 6, 0, 0, 'here');
  Check(CUMarksFromJSON(CUMarksToJSON(M), Back, Err), 'the marks read back: ' + Err);
  CheckEq(Length(Back), 3, 'all three');
  Check(Back[0].Kind = mkBox, 'a box');
  CheckEq(Back[0].W, 200, 'its width');
  CheckEq(Back[0].H, 40, 'its height');
  Check(Back[0].Text = 'the Save button', 'its caption');
  Check(Back[1].HasFrom and (Back[1].FX = 100) and (Back[1].FY = 120), 'the arrow''s start');
  Check(not Back[2].HasFrom, 'a label has no start');
  Check(Back[2].Text = 'here', 'the label''s words');
  Check(not CUMarksFromJSON('{"kind":"box"}', Back, Err), 'not a list: refused');
  Check(not CUMarksFromJSON('[{"kind":"blob","x":1,"y":2}]', Back, Err), 'an unknown kind');
  CheckHas(Err, 'box, circle, arrow, label', 'says what the kinds are');
  Check(CUMarkKindOf('Rectangle', K) and (K = mkBox), 'rectangle is a box');
  Check(CUMarkKindOf('ellipse', K) and (K = mkCircle), 'ellipse is a circle');

  Check(CUCheckMarks(M, Err), 'three good marks: ' + Err);
  Check(not CUCheckMarks(nil, Err), 'no marks');
  SetLength(Back, CUMaxMarks + 1);
  for I := 0 to High(Back) do Back[I] := Mk(mkLabel, I, I, 0, 0, 'x');
  Check(not CUCheckMarks(Back, Err), 'one too many');
  CheckHas(Err, 'at most 8', 'says the limit');
  SetLength(Back, CUMaxMarks);
  Check(CUCheckMarks(Back, Err), 'exactly the limit is fine');
  SetLength(Back, 1);
  Back[0] := Mk(mkLabel, 1, 1, 0, 0, '  ');
  Check(not CUCheckMarks(Back, Err), 'a label of spaces');
  Back[0] := Mk(mkLabel, 1, 1, 0, 0, StringOfChar('a', CUMaxMarkText + 1));
  Check(not CUCheckMarks(Back, Err), 'a label one character too long');
  Back[0] := Mk(mkLabel, 1, 1, 0, 0, StringOfChar('a', CUMaxMarkText));
  Check(CUCheckMarks(Back, Err), 'a label at the limit');
  Back[0] := Mk(mkCircle, 1, 1, 0, 30, '');
  Check(not CUCheckMarks(Back, Err), 'a circle with no width');
  Back[0] := Mk(mkArrow, 1, 1, 0, 0, '');
  Check(CUCheckMarks(Back, Err), 'an arrow needs no size');

  CheckEq(CUMarkSecs(0), CUMarkDefaultSecs, 'no seconds: the default');
  CheckEq(CUMarkSecs(-3), CUMarkDefaultSecs, 'negative: the default');
  CheckEq(CUMarkSecs(12), 12, 'within the limit: as given');
  CheckEq(CUMarkSecs(999), CUMarkMaxSecs, 'over the limit: the limit');

  T := CUArrowTail(Mk(mkArrow, 500, 400, 0, 0, ''), R(0, 0, 1920, 1080));
  Check((T.X < 500) and (T.Y < 400), 'an arrow comes from up and to the left');
  T := CUArrowTail(Mk(mkArrow, 20, 30, 0, 0, ''), R(0, 0, 1920, 1080));
  Check((T.X > 20) and (T.Y > 30), 'near the top-left corner it comes from the other side');
  T := CUArrowTail(M[1], R(0, 0, 1920, 1080));
  Check((T.X = 100) and (T.Y = 120), 'a start that was given is kept');

  B := CUMarkBounds(M[0]);
  Check((B.X < 10) and (B.Y < 20) and (B.X + B.W > 210) and (B.Y + B.H > 60),
    'a box''s bounds hold the box, with room');
  B := CUMarkBounds(Mk(mkTarget, 400, 300, 0, 0, ''));
  Check((B.X <= 400 - 28) and (B.X + B.W >= 400 + 28), 'a target''s bounds hold its ring');
  WriteLn('  ok: marks: JSON, limits, seconds, an arrow''s start, bounds');
end;

procedure TestAnnotations;
var
  A: TCUAnnotations;
  M: TCUMarkArray;
begin
  A := TCUAnnotations.Create;
  try
    SetLength(M, 2);
    M[0] := Mk(mkBox, 1, 1, 10, 10, '');
    M[1] := Mk(mkLabel, 5, 5, 0, 0, 'hi');
    A.Show(M, 4, 1000);
    CheckEq(A.Count, 2, 'two marks up');
    CheckEq(A.NextExpiryMs, 5000, 'they go 4 s on');
    SetLength(M, 1);
    M[0] := Mk(mkTarget, 50, 50, 0, 0, 'Click');
    A.Preview(M);
    CheckEq(A.Count, 3, 'the preview joins them');
    Check(not A.Expire(4999), 'nothing goes before its time');
    Check(A.Expire(5000), 'the agent''s marks go at their time');
    CheckEq(A.Count, 1, 'the preview stays: it has no time');
    Check(A.Live[0].Kind = mkTarget, 'it is the preview');
    SetLength(M, 1);
    M[0] := Mk(mkArrow, 9, 9, 0, 0, '');
    A.Show(M, 0, 6000);
    A.Show(M, 0, 6100);
    CheckEq(A.Count, 2, 'the agent''s new marks replace its old ones');
    CheckEq(A.NextExpiryMs, 6100 + CUMarkDefaultSecs * 1000, 'with the default seconds');
    A.ClearAgent;
    CheckEq(A.Count, 1, 'its next action takes the agent''s away');
    A.ClearPreview;
    CheckEq(A.Count, 0, 'the answer takes the preview away');
    CheckEq(A.NextExpiryMs, 0, 'nothing to expire');
  finally
    A.Free;
  end;
  WriteLn('  ok: the marks on the screen: replaced, kept, expired, cleared');
end;

procedure TestGlide;
var
  Ms, I, Prev, Cur: Integer;
  Q: TScreenPoint;
begin
  CheckEq(CUGlideMs(P(0, 0), P(800, 600), False), 0, 'animations off: a jump');
  CheckEq(CUGlideMs(P(100, 100), P(102, 101), True), 0, 'a short hop: a jump');
  Ms := CUGlideMs(P(0, 0), P(40, 0), True);
  Check((Ms >= CUGlideMinMs) and (Ms < CUGlideMaxMs), Format('a short way: short (%d ms)', [Ms]));
  Check(CUGlideMs(P(0, 0), P(400, 0), True) > Ms, 'a longer way takes longer');
  CheckEq(CUGlideMs(P(0, 0), P(5000, 3000), True), CUGlideMaxMs, 'never longer than the limit');
  Ms := 200;
  Q := CUGlideAt(P(0, 0), P(100, 50), 0, Ms);
  Check((Q.X = 0) and (Q.Y = 0), 'it starts where it was');
  Q := CUGlideAt(P(0, 0), P(100, 50), Ms, Ms);
  Check((Q.X = 100) and (Q.Y = 50), 'it ends at the point');
  Q := CUGlideAt(P(0, 0), P(100, 50), Ms + 500, Ms);
  Check((Q.X = 100) and (Q.Y = 50), 'and stays there after');
  Q := CUGlideAt(P(0, 0), P(100, 50), Ms div 2, Ms);
  Check(Q.X > 50, Format('eased out: past halfway at half the time (%d)', [Q.X]));
  Prev := -1;
  for I := 0 to 20 do
  begin
    Cur := CUGlideAt(P(0, 0), P(100, 0), I * 10, Ms).X;
    Check(Cur >= Prev, 'it never goes back');
    Prev := Cur;
  end;
  Q := CUGlideAt(P(10, 10), P(90, 90), 50, 0);
  Check((Q.X = 90) and (Q.Y = 90), 'no time: at the point at once');
  WriteLn('  ok: the glide: bounded, a jump without animations, eased out');
end;

procedure TestCorners;
var
  One, Side, Offset, Left3: TCUScreenRects;
  C: Integer;
  W: TCUCornerWatch;
begin
  SetLength(One, 1);
  One[0] := R(0, 0, 1920, 1080);
  Check(CUHardCorner(P(0, 0), One, 2, C) and (C = 0), 'top-left');
  Check(CUHardCorner(P(1919, 0), One, 2, C) and (C = 1), 'top-right');
  Check(CUHardCorner(P(1919, 1079), One, 2, C) and (C = 2), 'bottom-right');
  Check(CUHardCorner(P(0, 1079), One, 2, C) and (C = 3), 'bottom-left');
  Check(CUHardCorner(P(2, 2), One, 2, C), 'within the tolerance');
  Check(not CUHardCorner(P(3, 2), One, 2, C), 'just outside it');
  Check(not CUHardCorner(P(0, 500), One, 2, C), 'an edge is not a corner');
  Check(not CUHardCorner(P(960, 540), One, 2, C), 'the middle');
  Check(not CUHardCorner(P(-5, -5), One, 2, C), 'off every screen');

  { two side by side: the corners where they meet are passed through }
  SetLength(Side, 2);
  Side[0] := R(0, 0, 1920, 1080);
  Side[1] := R(1920, 0, 1920, 1080);
  Check(not CUHardCorner(P(1919, 0), Side, 2, C), 'the first''s top-right leads on to the second');
  Check(not CUHardCorner(P(1920, 1079), Side, 2, C), 'the second''s bottom-left leads back');
  Check(CUHardCorner(P(3839, 0), Side, 2, C) and (C = 4 + 1), 'the second''s top-right is a corner');
  Check(CUHardCorner(P(0, 1079), Side, 2, C) and (C = 3), 'the first''s bottom-left is');

  { the second taller and higher: where nothing is beyond, a corner }
  SetLength(Offset, 2);
  Offset[0] := R(0, 0, 1920, 1080);
  Offset[1] := R(1920, -200, 1280, 1024);
  Check(not CUHardCorner(P(1919, 0), Offset, 2, C), 'beside the second: no corner');
  Check(CUHardCorner(P(1919, 1079), Offset, 2, C) and (C = 2),
    'below the second''s bottom: the first''s bottom-right is a corner');
  Check(CUHardCorner(P(1920, -200), Offset, 2, C) and (C = 4), 'the second''s top-left, above the first');

  { a monitor to the left of the primary, at negative coordinates }
  SetLength(Left3, 2);
  Left3[0] := R(0, 0, 1920, 1080);
  Left3[1] := R(-1280, 0, 1280, 1024);
  Check(CUHardCorner(P(-1280, 0), Left3, 2, C) and (C = 4), 'the left monitor''s top-left');
  Check(not CUHardCorner(P(0, 0), Left3, 2, C), 'the primary''s top-left leads on to it');
  Check(CUHardCorner(P(0, 1079), Left3, 2, C) and (C = 3), 'below its bottom: the primary''s bottom-left');

  W := TCUCornerWatch.Create;
  try
    Check(not W.Feed(P(0, 0), True, One, 1000), 'into the corner: not yet');
    Check(not W.Feed(P(1, 0), True, One, 1200), 'held 200 ms: not yet');
    Check(W.Feed(P(0, 1), True, One, 1300), 'held 300 ms: stop');
    Check(not W.Feed(P(0, 0), True, One, 1500), 'once only');
    Check(not W.Feed(P(500, 500), True, One, 1600), 'out of it');
    Check(not W.Feed(P(0, 0), True, One, 1700), 'back in: the hold starts again');
    Check(W.Feed(P(0, 0), True, One, 2000), 'held again: stop again');
    W.Reset;
    Check(not W.Feed(P(0, 0), False, One, 3000), 'PasClaw put it there');
    Check(not W.Feed(P(0, 0), False, One, 3500), 'PasClaw''s pointer never stops the agent');
    Check(not W.Feed(P(0, 0), True, One, 3600), 'the person''s from now');
    Check(not W.Feed(P(1919, 0), True, One, 3800), 'another corner: the hold starts there');
    Check(not W.Feed(P(1919, 0), True, One, 4000), 'held 200 ms there');
    Check(W.Feed(P(1919, 0), True, One, 4100), 'held 300 ms there');
    W.Reset;
    Check(not W.Feed(P(0, 0), True, One, 5000), 'in');
    Check(not W.Feed(P(0, 0), False, One, 5200), 'the agent moved it meanwhile');
    Check(not W.Feed(P(0, 0), True, One, 5350), 'the hold started again');
  finally
    W.Free;
  end;
  WriteLn('  ok: the corner stop: hard corners on several monitors, held 300 ms, the person''s only');
end;

procedure TestInput;
var
  Q: TCUInputQuiet;
begin
  Check(CUKeyIsPersons(0), 'a key with no flags is the person''s');
  Check(CUKeyIsPersons($01 or $20 or $80), 'extended, alt-down, key-up: still the person''s');
  Check(not CUKeyIsPersons(CU_LLKHF_INJECTED), 'an injected key is not');
  Check(not CUKeyIsPersons(CU_LLKHF_LOWER_IL_INJECTED), 'nor one from a lower integrity level');
  Check(CUMouseIsPersons(0), 'a mouse event with no flags is the person''s');
  Check(not CUMouseIsPersons(CU_LLMHF_INJECTED), 'an injected mouse event is not');
  Check(not CUMouseIsPersons(CU_LLMHF_LOWER_IL_INJECTED), 'nor a lower-IL one');

  Q := TCUInputQuiet.Create;
  try
    Q.QuietMs := 1500;
    Q.MovePx := 16;
    Check(not Q.Moved(P(100, 100), 1000), 'the first look only sets where it is');
    Check(not Q.Paused(1000), 'not paused');
    Check(not Q.Moved(P(105, 110), 1100), 'a tremble inside the deadzone');
    Check(not Q.Paused(1100), 'still not paused');
    Check(Q.Moved(P(100, 120), 1200), 'past it (20 px down)');
    Check(Q.Paused(1200), 'paused');
    CheckEq(Q.ResumeInMs(1700), 1000, 'resumes 1.5 s after the last input');
    Check(Q.Paused(2699), 'to the last millisecond');
    Check(not Q.Paused(2700), 'and resumes');
    CheckEq(Q.ResumeInMs(2700), 0, 'nothing left');
    Q.Pressed(3000);
    Check(Q.Paused(3100), 'a key counts at once');
    Q.AgentAt(P(600, 600));
    Check(not Q.Moved(P(605, 600), 9000), 'measured from where the agent left it');
    Check(Q.Moved(P(630, 600), 9100), 'past the deadzone from there');
    Q.MovePx := 0;
    Check(Q.Moved(P(631, 600), 9200), 'deadzone 0: any movement');
  finally
    Q.Free;
  end;
  WriteLn('  ok: the person''s input by the hook''s flags; the quiet time and its deadzone');
end;

procedure TestNotes;
var
  S: string;
begin
  S := CUTookOverNote(P(1, 2), P(300, 400), 1500);
  CheckHas(S, 'Not done: ', 'it was not done');
  CheckHas(S, 'the person took over', 'why');
  CheckHas(S, 'paused', 'the agent is paused');
  CheckHas(S, '(300, 400)', 'where the pointer went');
  CheckHas(S, '1500 ms', 'how long it waits');
  CheckHas(S, 'Take a new screenshot', 'look again first');
  CheckHas(S, 'the screen may have changed', 'and why');
  S := CUStillQuietNote(420);
  CheckHas(S, '420 ms', 'how long is left');
  CheckHas(S, 'Take a new screenshot', 'look again first');
  WriteLn('  ok: what the model is told when the person took over');
end;

function Px(const B: TBytes; Size, X, Y, C: Integer): Integer;
begin
  Result := B[(Y * Size + X) * 4 + C];
end;

procedure TestPointerPicture;
var
  B, B2: TBytes;
  I, Size, Opaque: Integer;
  Look: TCUPointerLook;
begin
  Size := 32;
  CURenderPointer(Size, plAct, 255, B);
  CheckEq(Length(B), Size * Size * 4, 'Size x Size, 4 bytes each');
  Check(Px(B, Size, 1, 2, 3) > 100, 'the tip is drawn');
  CheckEq(Px(B, Size, Size - 1, 0, 3), 0, 'the top-right is clear');
  CheckEq(Px(B, Size, 0, Size - 1, 3), 0, 'below the arrow is clear');
  { inside the body, past the white edge: the accent }
  Check((Px(B, Size, 5, 12, 3) = 255) and (Px(B, Size, 5, 12, 2) = $2A) and
        (Px(B, Size, 5, 12, 1) = $66) and (Px(B, Size, 5, 12, 0) = $DD),
    Format('the body is the accent #2A66DD (got %d,%d,%d a%d)',
      [Px(B, Size, 5, 12, 2), Px(B, Size, 5, 12, 1), Px(B, Size, 5, 12, 0), Px(B, Size, 5, 12, 3)]));
  Opaque := 0;
  for I := 0 to Size * Size - 1 do
  begin
    Check((B[I * 4] <= B[I * 4 + 3]) and (B[I * 4 + 1] <= B[I * 4 + 3]) and
          (B[I * 4 + 2] <= B[I * 4 + 3]), 'premultiplied: no channel above alpha');
    if B[I * 4 + 3] = 255 then Inc(Opaque);
  end;
  Check((Opaque > 80) and (Opaque < Size * Size div 2), Format('an arrow''s worth of it (%d px)', [Opaque]));
  CURenderPointer(Size, plAct, 128, B2);
  Check((Px(B2, Size, 5, 12, 3) >= 127) and (Px(B2, Size, 5, 12, 3) <= 129), 'faded by Alpha');
  CURenderPointer(Size, plAct, 0, B2);
  Opaque := 0;
  for I := 0 to High(B2) do Inc(Opaque, B2[I]);
  CheckEq(Opaque, 0, 'Alpha 0: nothing');
  for Look := Succ(plAct) to High(TCUPointerLook) do
  begin
    CURenderPointer(Size, Look, 255, B2);
    Check(Px(B2, Size, 5, 12, 2) <> Px(B, Size, 5, 12, 2), 'each look its own colour');
  end;
  CURenderPointer(64, plAct, 255, B2);
  Check(Px(B2, 64, 10, 24, 3) = 255, 'a larger one: filled where the arrow is');
  Check((CUThinkAlpha(0, True) <= 235) and (CUThinkAlpha(800, True) >= 120), 'the pulse stays in range');
  Check(CUThinkAlpha(0, True) <> CUThinkAlpha(800, True), 'and pulses');
  CheckEq(CUThinkAlpha(0, False), CUThinkAlpha(800, False), 'without animations: steady');
  WriteLn('  ok: the pointer: tip, accent fill, premultiplied, faded, one colour per look');
end;

procedure TestPreview;
var
  Q: TCURequest;
  M: TCUMarkArray;
begin
  Q := Default(TCURequest);
  Q.Verb := cvClick; Q.X := 412; Q.Y := 300; Q.Button := 1; Q.Count := 1;
  M := CUPreviewMarks(Q);
  CheckEq(Length(M), 1, 'a click: one mark');
  Check((M[0].Kind = mkTarget) and (M[0].X = 412) and (M[0].Y = 300), 'where it lands');
  Check(M[0].Text = 'Click', 'what it does: ' + M[0].Text);
  Q.Count := 2;
  Check(CUPreviewMarks(Q)[0].Text = 'Double-click', 'a double click');
  Q.Count := 1; Q.Button := 3;
  Check(CUPreviewMarks(Q)[0].Text = 'Right-click', 'a right click');
  Q.Verb := cvScroll; Q.DY := 3;
  Check(CUPreviewMarks(Q)[0].Text = 'Scroll down 3', 'a scroll');
  Q.Verb := cvType;
  CheckEq(Length(CUPreviewMarks(Q)), 0, 'typing has no point to show');
  Q := Default(TCURequest);
  Q.Verb := cvBatch;
  SetLength(Q.Steps, 3);
  Q.Steps[0].Verb := cvKey;
  Q.Steps[1].Verb := cvClick; Q.Steps[1].X := 5; Q.Steps[1].Y := 6; Q.Steps[1].Button := 1; Q.Steps[1].Count := 1;
  Q.Steps[2].Verb := cvMove; Q.Steps[2].X := 7; Q.Steps[2].Y := 8;
  M := CUPreviewMarks(Q);
  CheckEq(Length(M), 2, 'a batch: one mark per step with a point');
  Check(M[0].Text = 'Step 2: Click', 'numbered by its step: ' + M[0].Text);
  Check((M[1].X = 7) and (M[1].Text = 'Step 3: Move the pointer here'), 'the move');
  WriteLn('  ok: the preview of a click, a scroll and a batch');
end;

procedure TestWire;
var
  Q, Back: TCURequest;
  Err: string;
begin
  Q := Default(TCURequest);
  Q.Verb := cvAnnotate;
  Q.Tool := 'screen_point';
  SetLength(Q.Marks, 1);
  Q.Marks[0] := Mk(mkCircle, 40, 50, 60, 70, 'this');
  Q.MarkSecs := 9;
  Check(CURequestFromJSON('annotate', 'screen_point', CURequestToJSON(Q), Back, Err), 'annotate reads back: ' + Err);
  Check(Back.Verb = cvAnnotate, 'as annotate');
  CheckEq(Length(Back.Marks), 1, 'its mark');
  CheckEq(Back.Marks[0].H, 70, 'whole');
  CheckEq(Back.MarkSecs, 9, 'its seconds');
  Check(not Back.MarkClear, 'not a clear');
  Check(not CURequestActs(Back), 'drawing a mark does not act: it is offered at look');
  Check(not Back.NoTakeover and not Back.NoPointer and not Back.NoCornerStop, 'everything on by default');
  Q.Verb := cvClick;
  Q.NoTakeover := True; Q.NoCornerStop := True;
  Check(CURequestFromJSON('click', 'screen_click', CURequestToJSON(Q), Back, Err), 'a click reads back');
  Check(Back.NoTakeover and Back.NoCornerStop and not Back.NoPointer, 'the settings travel');
  Check(CURequestFromJSON('click', 'screen_click', '{"x":1,"y":2}', Back, Err), 'an old gateway''s request');
  Check(not Back.NoTakeover, 'reads with the pause on, as before');
  Check(not CURequestFromJSON('batch', 'screen_do',
    '{"steps":[{"do":"annotate","marks":[]}]}', Back, Err), 'annotate is not a step of a batch');
  WriteLn('  ok: on the wire: annotate, the settings, an old request');
end;

procedure TestSettings;
var
  V: TCUOverlayValues;
  Merged, Again, Err: string;
  O: TJsonObject;
begin
  Check(CUOverlayCaption(0) = 'Show the agent''s pointer', 'the label from the web''s table: ' + CUOverlayCaption(0));
  CheckHas(CUOverlayHint(2), 'corner', 'the description');
  Check(CUOverlayRead('{"computer_use":{"enabled":true}}', V), 'a config reads');
  Check(V[0] and V[1] and V[2], 'left out: on (the defaults)');
  Check(CUOverlayRead('{"computer_use":{"pointer":false,"corner_stop":false}}', V), 'reads');
  Check((not V[0]) and V[1] and (not V[2]), 'as the file says');
  Check(not CUOverlayRead('not json', V), 'not a config');
  Check(CUOverlaySet('{"computer_use":{"enabled":true,"quiet_ms":900},"other":1}', 1, False,
    Merged, Err), 'turned off: ' + Err);
  O := TJsonObject.Parse(Merged);
  try
    Check(SsGetRaw(O, 'computer_use.takeover') = 'false', 'written off');
    Check(SsGetRaw(O, 'computer_use.enabled') = 'true', 'its neighbours kept');
    Check(SsGetRaw(O, 'computer_use.quiet_ms') = '900', 'all of them');
    Check(SsGetRaw(O, 'other') = '1', 'and the rest of the file');
  finally
    O.Free;
  end;
  { not the same string in and out: an out string is emptied on the way in }
  Check(CUOverlaySet(Merged, 1, True, Again, Err), 'back on: ' + Err);
  Check(CUOverlayRead(Again, V) and V[1], 'on again');
  Check(not CUOverlaySet('{}', 7, True, Merged, Err), 'no such setting');
  WriteLn('  ok: the three settings for a client with no Settings page, from the shared schema');
end;

procedure WritePointerPng(const Dir: string);
const
  Scale = 4;
  Cell = 32;
var
  Img: TFPMemoryImage;
  W: TFPWriterPNG;
  B: TBytes;
  Look: TCUPointerLook;
  X, Y, I, Band, Ox, Oy, A: Integer;
  Bg, C: TFPColor;
  BR, BG_, BB: Integer;
begin
  ForceDirectories(Dir);
  Img := TFPMemoryImage.Create(4 * (Cell + 8) * Scale, 2 * (Cell + 8) * Scale);
  try
    for Band := 0 to 1 do
      for Y := Band * (Cell + 8) * Scale to (Band + 1) * (Cell + 8) * Scale - 1 do
        for X := 0 to Img.Width - 1 do
        begin
          if Band = 0 then Bg := FPColor($F0F0, $F0F0, $F0F0) else Bg := FPColor($1E1E, $1E1E, $1E1E);
          Img.Colors[X, Y] := Bg;
        end;
    for Band := 0 to 1 do
      for Look := Low(TCUPointerLook) to High(TCUPointerLook) do
      begin
        CURenderPointer(Cell, Look, 255, B);
        Ox := (Ord(Look) * (Cell + 8) + 4) * Scale;
        Oy := (Band * (Cell + 8) + 4) * Scale;
        if Band = 0 then BR := $F0 else BR := $1E;
        BG_ := BR; BB := BR;
        for Y := 0 to Cell * Scale - 1 do
          for X := 0 to Cell * Scale - 1 do
          begin
            I := ((Y div Scale) * Cell + (X div Scale)) * 4;
            A := B[I + 3];
            { premultiplied over the band's colour }
            C.Red   := (B[I + 2] + BR * (255 - A) div 255) * 257;
            C.Green := (B[I + 1] + BG_ * (255 - A) div 255) * 257;
            C.Blue  := (B[I] + BB * (255 - A) div 255) * 257;
            C.Alpha := $FFFF;
            Img.Colors[Ox + X, Oy + Y] := C;
          end;
      end;
    W := TFPWriterPNG.Create;
    try
      Img.SaveToFile(IncludeTrailingPathDelimiter(Dir) + 'pointer-looks.png', W);
    finally
      W.Free;
    end;
  finally
    Img.Free;
  end;
  WriteLn('  wrote ', IncludeTrailingPathDelimiter(Dir) + 'pointer-looks.png');
end;

begin
  TestMarks;
  TestAnnotations;
  TestGlide;
  TestCorners;
  TestInput;
  TestNotes;
  TestPointerPicture;
  TestPreview;
  TestWire;
  TestSettings;
  if (ParamCount >= 2) and (ParamStr(1) = '--png') then WritePointerPng(ParamStr(2));
  if Failures > 0 then
  begin
    WriteLn(Format('computer_use_overlay_tests: %d failure(s)', [Failures]));
    Halt(1);
  end;
  WriteLn('computer_use_overlay_tests: all passed');
end.
