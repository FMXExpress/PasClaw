unit PasclawRichText;
(*
  PasclawRichText - one paragraph of a reply drawn with its inline spans
  (PasclawInline): bold, italic, strike, code in the code face, links and
  citations in the accent, underlined. A link under the pointer turns the
  cursor to a hand and says its address (OnHover); a click on it asks
  OnLink to open it. The caller sizes the control (the transcript measures
  its rows itself); NeededHeight says how tall the text wants to be at a
  width, for a caller that would rather measure. Delphi only (FMX).
*)

interface

uses
  System.Classes, System.Types, System.UITypes, System.Math,
  System.Generics.Collections,
  FMX.Types, FMX.Controls, FMX.Graphics, FMX.TextLayout,
  PasclawInline;

type
  TRichLinkEvent = procedure(Sender: TObject; const Url: string) of object;

  TRichPara = class(TControl)
  private
    FSpans: TInlineSpans;
    FStarts: TArray<Integer>;
    FText: string;
    FLayout: TTextLayout;
    FFonts: TObjectList<TFont>;
    FFamily: string;
    FCodeFamily: string;
    FSize: Single;
    FBold: Boolean;
    FColor: TAlphaColor;
    FLinkColor: TAlphaColor;
    FCodeColor: TAlphaColor;
    FHover: Integer;
    FDown: TPointF;
    FOnLink: TRichLinkEvent;
    FOnHover: TRichLinkEvent;
    FLaidW: Single;
    procedure Build(W: Single);
    function SpanAt(X, Y: Single): Integer;
  protected
    procedure Paint; override;
    procedure Resize; override;
    procedure MouseMove(Shift: TShiftState; X, Y: Single); override;
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState;
      X, Y: Single); override;
    procedure MouseUp(Button: TMouseButton; Shift: TShiftState;
      X, Y: Single); override;
    procedure DoMouseLeave; override;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;
    procedure SetContent(const Spans: TInlineSpans; const Family,
      CodeFamily: string; Size: Single; Bold: Boolean; Color, LinkColor,
      CodeColor: TAlphaColor);
    function NeededHeight(W: Single): Single;
    function HasLinks: Boolean;
    property OnLink: TRichLinkEvent read FOnLink write FOnLink;
    property OnHover: TRichLinkEvent read FOnHover write FOnHover;
  end;

implementation

constructor TRichPara.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FFonts := TObjectList<TFont>.Create(True);
  FHover := -1;
  FLaidW := -1;
  FSize := 12;
  FColor := TAlphaColors.Black;
  HitTest := False;
end;

destructor TRichPara.Destroy;
begin
  FLayout.Free;
  FFonts.Free;
  inherited Destroy;
end;

function TRichPara.HasLinks: Boolean;
begin
  Result := SpansHaveLinks(FSpans);
end;

procedure TRichPara.SetContent(const Spans: TInlineSpans; const Family,
  CodeFamily: string; Size: Single; Bold: Boolean; Color, LinkColor,
  CodeColor: TAlphaColor);
var
  I: Integer;
  T: string;
begin
  FSpans := Copy(Spans);
  FFamily := Family;
  FCodeFamily := CodeFamily;
  FSize := Size;
  FBold := Bold;
  FColor := Color;
  FLinkColor := LinkColor;
  FCodeColor := CodeColor;
  SetLength(FStarts, Length(FSpans));
  FText := '';
  for I := 0 to High(FSpans) do
  begin
    FStarts[I] := Length(FText);
    if FSpans[I].Kind = ikImage then
      T := ''
    else if FSpans[I].Kind = ikCite then
      T := '[' + FSpans[I].Text + ']'
    else
      T := FSpans[I].Text;
    FText := FText + T;
  end;
  { only a paragraph with somewhere to go takes the pointer }
  HitTest := HasLinks;
  FLaidW := -1;
  Repaint;
end;

procedure TRichPara.Build(W: Single);
var
  I, Len: Integer;
  F: TFont;
  C: TAlphaColor;
  Style: TFontStyles;
begin
  if W < 1 then
    W := 1;
  if (FLayout <> nil) and SameValue(W, FLaidW, 0.5) then
    Exit;
  if FLayout = nil then
    FLayout := TTextLayoutManager.DefaultTextLayout.Create;
  FFonts.Clear;
  FLayout.BeginUpdate;
  try
    FLayout.ClearAttributes;
    FLayout.Text := FText;
    if FFamily <> '' then
      FLayout.Font.Family := FFamily;
    FLayout.Font.Size := FSize;
    if FBold then
      FLayout.Font.Style := [TFontStyle.fsBold]
    else
      FLayout.Font.Style := [];
    FLayout.Color := FColor;
    FLayout.WordWrap := True;
    FLayout.HorizontalAlign := TTextAlign.Leading;
    FLayout.VerticalAlign := TTextAlign.Leading;
    FLayout.MaxSize := TPointF.Create(W, 100000);
    for I := 0 to High(FSpans) do
    begin
      if I < High(FSpans) then
        Len := FStarts[I + 1] - FStarts[I]
      else
        Len := Length(FText) - FStarts[I];
      if Len <= 0 then
        Continue;
      Style := [];
      if FBold or FSpans[I].Bold then
        Include(Style, TFontStyle.fsBold);
      if FSpans[I].Italic then
        Include(Style, TFontStyle.fsItalic);
      if FSpans[I].Strike then
        Include(Style, TFontStyle.fsStrikeOut);
      C := FColor;
      F := TFont.Create;
      FFonts.Add(F);
      F.Family := FLayout.Font.Family;
      F.Size := FSize;
      case FSpans[I].Kind of
        ikCode:
          begin
            if FCodeFamily <> '' then
              F.Family := FCodeFamily;
            F.Size := FSize * 0.95;
            C := FCodeColor;
          end;
        ikLink, ikCite:
          (* the underline is drawn in Paint, so a link is marked where a
             text layout ignores attributes (FMX's GDI+ one, seen under
             Wine) as well as where it honours them *)
          C := FLinkColor;
      end;
      if (Style = []) and (C = FColor) and (FSpans[I].Kind = ikText) then
        Continue;
      F.Style := Style;
      FLayout.AddAttribute(TTextRange.Create(FStarts[I], Len),
        TTextAttribute.Create(F, C));
    end;
  finally
    FLayout.EndUpdate;
  end;
  FLaidW := W;
end;

function TRichPara.NeededHeight(W: Single): Single;
begin
  Build(W);
  Result := FLayout.TextHeight;
end;

procedure TRichPara.Resize;
begin
  inherited Resize;
  FLaidW := -1;
end;

procedure TRichPara.Paint;
var
  I, Stop: Integer;
  R: TRectF;
  Rects: TRegion;
  Y: Single;
begin
  Build(Width);
  FLayout.TopLeft := TPointF.Create(0, 0);
  FLayout.Opacity := AbsoluteOpacity;
  FLayout.RenderLayout(Canvas);
  { each link and citation underlined in the link colour, line by line }
  Canvas.Stroke.Kind := TBrushKind.Solid;
  Canvas.Stroke.Color := FLinkColor;
  Canvas.Stroke.Thickness := 1;
  for I := 0 to High(FSpans) do
  begin
    if (FSpans[I].Kind <> ikLink) and (FSpans[I].Kind <> ikCite) then
      Continue;
    if I < High(FSpans) then
      Stop := FStarts[I + 1]
    else
      Stop := Length(FText);
    if Stop <= FStarts[I] then
      Continue;
    Rects := FLayout.RegionForRange(TTextRange.Create(FStarts[I], Stop - FStarts[I]));
    for R in Rects do
    begin
      Y := Round(R.Bottom - 2) + 0.5;
      Canvas.DrawLine(TPointF.Create(R.Left, Y), TPointF.Create(R.Right, Y),
        AbsoluteOpacity);
    end;
  end;
end;

function TRichPara.SpanAt(X, Y: Single): Integer;
var
  P, I, Stop: Integer;
begin
  Result := -1;
  if FLayout = nil then
    Exit;
  FLayout.TopLeft := TPointF.Create(0, 0);
  P := FLayout.PositionAtPoint(TPointF.Create(X, Y));
  if P < 0 then
    Exit;
  for I := 0 to High(FSpans) do
  begin
    if I < High(FSpans) then
      Stop := FStarts[I + 1]
    else
      Stop := Length(FText);
    if (P >= FStarts[I]) and (P < Stop) then
    begin
      if (FSpans[I].Kind = ikLink) or (FSpans[I].Kind = ikCite) then
        Result := I;
      Exit;
    end;
  end;
end;

procedure TRichPara.MouseMove(Shift: TShiftState; X, Y: Single);
var
  I: Integer;
begin
  inherited MouseMove(Shift, X, Y);
  I := SpanAt(X, Y);
  if I = FHover then
    Exit;
  FHover := I;
  if I >= 0 then
  begin
    Cursor := crHandPoint;
    Hint := FSpans[I].Url;
    ShowHint := True;
    if Assigned(FOnHover) then
      FOnHover(Self, FSpans[I].Url);
  end
  else
  begin
    Cursor := crDefault;
    Hint := '';
    if Assigned(FOnHover) then
      FOnHover(Self, '');
  end;
end;

procedure TRichPara.MouseDown(Button: TMouseButton; Shift: TShiftState;
  X, Y: Single);
begin
  inherited MouseDown(Button, Shift, X, Y);
  FDown := TPointF.Create(X, Y);
end;

procedure TRichPara.MouseUp(Button: TMouseButton; Shift: TShiftState;
  X, Y: Single);
var
  I: Integer;
begin
  inherited MouseUp(Button, Shift, X, Y);
  if (Button <> TMouseButton.mbLeft) or (Abs(X - FDown.X) > 4) or
    (Abs(Y - FDown.Y) > 4) then
    Exit;
  I := SpanAt(X, Y);
  if (I >= 0) and Assigned(FOnLink) then
    FOnLink(Self, FSpans[I].Url);
end;

procedure TRichPara.DoMouseLeave;
begin
  inherited DoMouseLeave;
  if FHover >= 0 then
  begin
    FHover := -1;
    Cursor := crDefault;
    if Assigned(FOnHover) then
      FOnHover(Self, '');
  end;
end;

end.
