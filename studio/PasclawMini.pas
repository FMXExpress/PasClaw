unit PasclawMini;
(*
  The mini bar: Studio made small, a floating bar for when the big window
  is in the way -- above all while the agent is using this computer
  (PasclawComputer), so the screen it works on stays clear.

    the bar      borderless, always on top, rounded, with a shadow.
                 Left to right: the grip (drag it; near the top or the
                 bottom of the screen it snaps to that edge), the message
                 box (Enter sends, Shift+Enter is a new line; it grows to
                 four lines), reply audio and computer use (the
                 composer's two, each with its menu), Dictate, Voice,
                 Stop while a turn runs and Send otherwise, and back to
                 Studio. On a screen too narrow for all of it the buttons
                 give way before the box does (MiniBarParts).
    the status   one small line: connected or not, thinking, running a
                 tool, replying, listening.
    the reply    the latest reply, as it streams, each tool line cut to
                 one line. Compact, or expanded to 320 px with a scroll;
                 gone while there is none, or until the next one when
                 put away. Above the bar, or below it when the bar is
                 docked at the top.

  It is a view of the main window's chat, not a second chat client: what
  it sends goes through the form's own send, steer and stop (OnSend,
  OnStop), Dictate and Voice are the composer's own (OnDictate, OnVoice),
  the reply-audio and computer-use menus are the form's, item for item,
  with the form's handlers (OnAudioMenu, OnComputerMenu), and what it
  shows -- those two buttons' icons, hints and colours included -- is read
  from the form (OnState) a few times a second.
  So a message sent here is in the main transcript, one sent there shows
  here, and going back and forth keeps the conversation.

  Its title is STUDIO_MINI_BAR_TITLE, which PasClaw.ComputerUse.Act counts
  as PasClaw's own window: the agent cannot click or type in it. It is
  kept out of PasClaw's screenshots (PasClaw.Client.Overlay's
  CURegisterOwnWindow). On
  Windows it also moves up out of the way of the "PasClaw is using this
  computer" strip while that shows.

  Where it was and whether the reply was expanded are kept in the Studio
  ini's [mini] section and put back next time, on a screen that is there.
*)

interface

uses
  System.SysUtils, System.Types, System.UITypes, System.Classes,
  System.Math, System.IniFiles,
  FMX.Types, FMX.Controls, FMX.Forms, FMX.Graphics, FMX.Objects,
  FMX.Layouts, FMX.StdCtrls, FMX.Memo, FMX.Controls.Presentation,
  FMX.ScrollBox, FMX.TextLayout, FMX.Menus,
  PasclawText,
  PasClaw.ComputerUse.Act;   { STUDIO_MINI_BAR_TITLE }

type
  { What the bar shows, read from the main window. }
  TMiniState = record
    Online: Boolean;
    Sending: Boolean;
    Dictating: Boolean;
    DictBusy: Boolean;
    VoiceOn: Boolean;
    VoicePhase: string;
    { the chat's latest reply, as far as it has come: a line per tool
      call (U+23FA and its one-line summary), then its text }
    Reply: string;
    RunningTool: string; { the call without a result yet, while sending }
    { which reply it is (the chat and the message it answers): put away,
      a reply stays away until this changes }
    ReplyId: string;
    { the latest trouble with the microphone, Voice or dictation, and when
      it came (TThread.GetTickCount64) }
    Notice: string;
    NoticeAt: UInt64;
    { the composer's reply-audio and computer-use buttons as they are now:
      the style's icon ('' when the button shows a caption), the hint, and
      the state's colour (0 for none) }
    AudioLookup: string;
    AudioHint: string;
    AudioInk: TAlphaColor;
    ComputerLookup: string;
    ComputerHint: string;
    ComputerInk: TAlphaColor;
    ComputerEnabled: Boolean;   { not on this operating system: disabled }
  end;

  { The main window's palette for the theme in force. }
  TMiniPalette = record
    Dark: Boolean;
    Card: TAlphaColor;
    Border: TAlphaColor;
    Rule: TAlphaColor;
    Text: TAlphaColor;
    Muted: TAlphaColor;
    Icon: TAlphaColor;       { an icon button's glyph, as the style draws it }
    Accent: TAlphaColor;
    Ok: TAlphaColor;
    Danger: TAlphaColor;
  end;

  TMiniBar = class(TForm)
  private
    FConfigFile: string;
    FPal: TMiniPalette;
    FCard: TRectangle;
    FShadows: array[0..3] of TRectangle;
    FReplyBox: TLayout;
    FReplyHead: TLayout;
    FReplyTitle: TLabel;
    FReplySizeButton: TButton;
    FReplyHideButton: TButton;
    FReplyScroll: TVertScrollBox;
    FReplyLabel: TLabel;
    FRule: TRectangle;
    FStatusRow: TLayout;
    FStatusDot: TCircle;
    FStatusLabel: TLabel;
    FBarRow: TLayout;
    FGrip: TLayout;
    FGripPath: TPath;
    FMemo: TMemo;
    FAudioButton: TButton;
    FComputerButton: TButton;
    FMenu: TPopupMenu;       { the one last opened; the form made it }
    FBarW: Single;           { BAR_W, or less on a narrow screen }
    FParts: TMiniBarParts;   { which of the four buttons that give way show }
    FMicButton: TButton;
    FMicPath: TPath;
    FVoiceButton: TButton;
    FVoicePath: TPath;
    FSendButton: TButton;
    FBackButton: TButton;
    FTimer: TTimer;
    { where the bar is: the screen point of the card's bar block (status
      line and bar) top-left, and the edge it is docked to }
    FBarX, FBarY: Single;
    FEdge: TMiniEdge;
    FPushY: Single;          { moved up out of the strip's way; not saved }
    FExpanded: Boolean;
    FReplyHidden: Boolean;   { put away until the reply changes }
    FReplyBelow: Boolean;
    FReplyH: Single;         { the reply block's height; 0 when none shows }
    FReply: string;          { as shown (MiniReplyText) }
    FReplyRaw: string;
    FReplyId: string;
    FLastAction: UInt64;     { when the person last pressed something here }
    FState: TMiniState;
    FMemoLines: Integer;
    FDragging: Boolean;
    FDragFrom: TPointF;
    FDragBar: TPointF;
    FPlaced: Boolean;
    FLeaving: Boolean;
    FOnSend: TProc<string>;
    FOnStop: TProc;
    FOnDictate: TProc;
    FOnVoice: TProc;
    FOnBack: TProc;
    FOnState: TFunc<TMiniState>;
    FOnAudioMenu: TFunc<TPopupMenu>;
    FOnComputerMenu: TFunc<TPopupMenu>;
    FLookupExists: TFunc<string, Boolean>;
    procedure Build;
    function NewGlyphButton(const Glyph, HintText: string;
      out Path: TPath): TButton;
    procedure SetIcon(Button: TButton; const Lookup, Caption, HintText: string);
    procedure SetGlyphIcon(Button: TButton; Own: TPath;
      const Lookup, HintText: string);
    function IconColor(Button: TButton): TAlphaColor;
    function IconInk(Button: TButton): TAlphaColor;
    procedure OrderButtons;
    procedure FitWidth(const Work: TRectF);
    procedure PopupFor(Button: TButton; const Make: TFunc<TPopupMenu>);
    procedure AudioClick(Sender: TObject);
    procedure ComputerClick(Sender: TObject);
    procedure PaintIcon(Button: TButton);
    procedure IconStyleApplied(Sender: TObject);
    function HasLookup(const Lookup: string): Boolean;
    procedure MeasureReply;
    function BarRowH: Single;
    function BlockH: Single;
    function WorkAreaAt(const P: TPointF): TRectF;
    procedure Relayout;
    procedure Place;
    procedure Restore;
    procedure Save;
    procedure Refresh(Force: Boolean);
    procedure PaintButtons;
    function BoxWidth: Single;
    function MeasureMemo: Boolean;
    procedure SizeMemo;
    function StripTop(const Work: TRectF): Single;
    procedure Tick(Sender: TObject);
    procedure MemoKeyDown(Sender: TObject; var Key: Word; var KeyChar: Char;
      Shift: TShiftState);
    procedure MemoChange(Sender: TObject);
    procedure BarKeyDown(Sender: TObject; var Key: Word; var KeyChar: Char;
      Shift: TShiftState);
    procedure BarCloseQuery(Sender: TObject; var CanClose: Boolean);
    procedure GripDown(Sender: TObject; Button: TMouseButton;
      Shift: TShiftState; X, Y: Single);
    procedure GripMove(Sender: TObject; Shift: TShiftState; X, Y: Single);
    procedure GripUp(Sender: TObject; Button: TMouseButton;
      Shift: TShiftState; X, Y: Single);
    procedure SendClick(Sender: TObject);
    procedure MicClick(Sender: TObject);
    procedure VoiceClick(Sender: TObject);
    procedure BackClick(Sender: TObject);
    procedure ReplySizeClick(Sender: TObject);
    procedure ReplyHideClick(Sender: TObject);
  public
    { ConfigFile: the Studio ini, whose [mini] section the bar keeps. }
    constructor CreateBar(AOwner: TComponent; const ConfigFile: string);
    { colours and the style book; the main window's, on each theme switch }
    procedure ApplyTheme(const Pal: TMiniPalette; Book: TStyleBook);
    { show it where it was last time, the message box focused }
    procedure Enter;
    { hide it and remember where it was }
    procedure Leave;
    function Active: Boolean;
    { dictated words, while the bar is up: into its box, not the composer }
    procedure AddDictation(const Words: string);
    property OnSend: TProc<string> read FOnSend write FOnSend;
    property OnStop: TProc read FOnStop write FOnStop;
    property OnDictate: TProc read FOnDictate write FOnDictate;
    property OnVoice: TProc read FOnVoice write FOnVoice;
    property OnBack: TProc read FOnBack write FOnBack;
    property OnState: TFunc<TMiniState> read FOnState write FOnState;
    (* The composer's reply-audio and computer-use menus, made by the form
       for the bar to open at its own button: owned by the bar, the form's
       items and handlers. The bar frees the last one. *)
    property OnAudioMenu: TFunc<TPopupMenu> read FOnAudioMenu write FOnAudioMenu;
    property OnComputerMenu: TFunc<TPopupMenu> read FOnComputerMenu
      write FOnComputerMenu;
    property LookupExists: TFunc<string, Boolean> read FLookupExists
      write FLookupExists;
  end;

implementation

{$IFDEF MSWINDOWS}
uses
  Winapi.Windows, FMX.Platform.Win,
  PasClaw.Client.Overlay;   { kept out of PasClaw's own screenshots }
{$ENDIF}

const
{$I PasclawGlyphs.inc}

  BAR_W = 640;          { as wide as it wants to be }
  BAR_MIN_W = 300;      { and never narrower, however small the screen }
  BOX_MIN = 200;        { the message box keeps this; buttons give way }
  GRIP_W = 30;
  BTN_GAP = 4;
  ROW_PAD = 10;         { right of the last button }
  BOX_GAP = 6;          { between the box and the first button }
  MENU_GAP = 4;         { between a button and its menu }
  TINT_WASH = 0.16;     { the composer's wash behind a tinted icon }
  BAR_H = 56;           { the bar row at one line }
  STATUS_H = 20;
  REPLY_HEAD_H = 26;
  REPLY_COMPACT = 96;   { the reply's text, at most, compact }
  REPLY_EXPANDED = 320; { the whole reply area, at most, expanded }
  SHADOW = 12;          { room around the card for its shadow }
  RADIUS = 14;
  SNAP_REACH = 28;      { this near an edge after a drag: snapped to it }
  EDGE_INSET = 10;
  BTN = 36;
  MEMO_LINE_H = 19;
  MEMO_MAX_LINES = 4;
  FONT_SIZE = 13;
  NOTICE_CHARS = 88;     { a notice on the status line; all of it in the hint }
  TOOL_LINE_CHARS = 76;  { a tool line stays on one line of the bar }
  STRIP_CLASS = 'PasClawComputerStrip';   { PasclawComputer's strip }

{ ---- building ---------------------------------------------------------- }

constructor TMiniBar.CreateBar(AOwner: TComponent; const ConfigFile: string);
begin
  inherited CreateNew(AOwner);
  FConfigFile := ConfigFile;
  FBarW := BAR_W;
  FParts := [mpAudio, mpComputer, mpVoice, mpDictate];
  Caption := STUDIO_MINI_BAR_TITLE;
  BorderStyle := TFmxFormBorderStyle.None;
  FormStyle := TFormStyle.StayOnTop;
  Transparency := True;
  Position := TFormPosition.Designed;
  OnKeyDown := BarKeyDown;
  OnCloseQuery := BarCloseQuery;
  FExpanded := False;
  FEdge := meBottom;
  FPal.Dark := True;
  FPal.Card := $FF15181F;
  FPal.Border := $FF3A4150;
  FPal.Rule := $FF22262E;
  FPal.Text := $FFECEEF2;
  FPal.Muted := $FF8A92A1;
  FPal.Icon := $FFAEB5C2;
  FPal.Accent := $FF7EAAFF;
  FPal.Ok := $FF4CC38A;
  FPal.Danger := $FFFF7B72;
  Build;
  FTimer := TTimer.Create(Self);
  FTimer.Interval := 120;
  FTimer.OnTimer := Tick;
  FTimer.Enabled := False;
end;

function TMiniBar.NewGlyphButton(const Glyph, HintText: string;
  out Path: TPath): TButton;
begin
  Result := TButton.Create(Self);
  Result.Parent := FBarRow;
  Result.Align := TAlignLayout.Right;
  Result.Width := BTN;
  Result.Text := '';
  Result.Hint := HintText;
  Result.ShowHint := True;
  Result.Margins.Rect := RectF(BTN_GAP, (BAR_H - BTN) / 2, 0, (BAR_H - BTN) / 2);
  Result.OnApplyStyleLookup := IconStyleApplied;
  Path := TPath.Create(Self);
  Path.Parent := Result;
  Path.Align := TAlignLayout.Center;
  Path.Width := 16;
  Path.Height := 16;
  Path.HitTest := False;
  Path.Stroke.Kind := TBrushKind.None;
  Path.Fill.Kind := TBrushKind.Solid;
  Path.WrapMode := TPathWrapMode.Fit;
  Path.Data.Data := Glyph;
end;

procedure TMiniBar.Build;
var
  I: Integer;
begin
  for I := 0 to High(FShadows) do
  begin
    FShadows[I] := TRectangle.Create(Self);
    FShadows[I].Parent := Self;
    FShadows[I].HitTest := False;
    FShadows[I].Stroke.Kind := TBrushKind.None;
    FShadows[I].Fill.Kind := TBrushKind.Solid;
  end;

  FCard := TRectangle.Create(Self);
  FCard.Parent := Self;
  FCard.XRadius := RADIUS;
  FCard.YRadius := RADIUS;
  FCard.Fill.Kind := TBrushKind.Solid;
  FCard.Stroke.Kind := TBrushKind.Solid;
  FCard.Stroke.Thickness := 1;
  FCard.HitTest := False;

  { the reply: a head (what it is, its size, put it away) and the text }
  FReplyBox := TLayout.Create(Self);
  FReplyBox.Parent := FCard;
  FReplyBox.Visible := False;

  FReplyHead := TLayout.Create(Self);
  FReplyHead.Parent := FReplyBox;
  FReplyHead.Align := TAlignLayout.Top;
  FReplyHead.Height := REPLY_HEAD_H;

  FReplyHideButton := TButton.Create(Self);
  FReplyHideButton.Parent := FReplyHead;
  FReplyHideButton.Align := TAlignLayout.Right;
  FReplyHideButton.Width := 26;
  FReplyHideButton.Margins.Rect := RectF(2, 2, 0, 0);
  FReplyHideButton.OnApplyStyleLookup := IconStyleApplied;
  FReplyHideButton.OnClick := ReplyHideClick;

  FReplySizeButton := TButton.Create(Self);
  FReplySizeButton.Parent := FReplyHead;
  FReplySizeButton.Align := TAlignLayout.Right;
  FReplySizeButton.Width := 26;
  FReplySizeButton.Margins.Rect := RectF(2, 2, 0, 0);
  FReplySizeButton.OnApplyStyleLookup := IconStyleApplied;
  FReplySizeButton.OnClick := ReplySizeClick;

  FReplyTitle := TLabel.Create(Self);
  FReplyTitle.Parent := FReplyHead;
  FReplyTitle.Align := TAlignLayout.Client;
  FReplyTitle.Text := 'Latest reply';
  FReplyTitle.StyledSettings := [];
  FReplyTitle.TextSettings.Font.Size := 11;
  FReplyTitle.TextSettings.Font.Style := [TFontStyle.fsBold];
  FReplyTitle.TextSettings.VertAlign := TTextAlign.Center;
  FReplyTitle.TextSettings.WordWrap := False;
  FReplyTitle.HitTest := False;

  FReplyScroll := TVertScrollBox.Create(Self);
  FReplyScroll.Parent := FReplyBox;
  FReplyScroll.Align := TAlignLayout.Client;
  FReplyScroll.ShowScrollBars := True;

  FReplyLabel := TLabel.Create(Self);
  FReplyLabel.Parent := FReplyScroll;
  FReplyLabel.Align := TAlignLayout.None;
  FReplyLabel.AutoSize := False;
  FReplyLabel.StyledSettings := [];
  FReplyLabel.TextSettings.Font.Size := FONT_SIZE;
  FReplyLabel.TextSettings.WordWrap := True;
  FReplyLabel.TextSettings.VertAlign := TTextAlign.Leading;
  FReplyLabel.TextSettings.HorzAlign := TTextAlign.Leading;
  FReplyLabel.HitTest := False;

  FRule := TRectangle.Create(Self);
  FRule.Parent := FCard;
  FRule.Height := 1;
  FRule.HitTest := False;
  FRule.Stroke.Kind := TBrushKind.None;
  FRule.Fill.Kind := TBrushKind.Solid;
  FRule.Visible := False;

  FStatusRow := TLayout.Create(Self);
  FStatusRow.Parent := FCard;

  FStatusDot := TCircle.Create(Self);
  FStatusDot.Parent := FStatusRow;
  FStatusDot.Width := 7;
  FStatusDot.Height := 7;
  FStatusDot.Position.Point := PointF(36, (STATUS_H - 7) / 2 + 2);
  FStatusDot.Stroke.Kind := TBrushKind.None;
  FStatusDot.HitTest := False;

  FStatusLabel := TLabel.Create(Self);
  FStatusLabel.Parent := FStatusRow;
  FStatusLabel.Align := TAlignLayout.Client;
  FStatusLabel.Margins.Rect := RectF(50, 2, 14, 0);
  FStatusLabel.StyledSettings := [];
  FStatusLabel.TextSettings.Font.Size := 11;
  FStatusLabel.TextSettings.VertAlign := TTextAlign.Center;
  FStatusLabel.TextSettings.WordWrap := False;
  FStatusLabel.TextSettings.Trimming := TTextTrimming.Character;
  { hit-testable for its hint: a notice cut short is whole there }
  FStatusLabel.HitTest := True;
  FStatusLabel.ShowHint := True;

  FBarRow := TLayout.Create(Self);
  FBarRow.Parent := FCard;
  FBarRow.Padding.Rect := RectF(0, 0, ROW_PAD, 0);

  FGrip := TLayout.Create(Self);
  FGrip.Parent := FBarRow;
  FGrip.Align := TAlignLayout.Left;
  FGrip.Width := GRIP_W;
  FGrip.HitTest := True;
  FGrip.Cursor := crSizeAll;
  { the mouse stays the grip's while the button is down, however fast it
    outruns the window }
  FGrip.AutoCapture := True;
  FGrip.Hint := 'Drag to move the bar; near the top or bottom of the ' +
    'screen it docks there';
  FGrip.ShowHint := True;
  FGrip.OnMouseDown := GripDown;
  FGrip.OnMouseMove := GripMove;
  FGrip.OnMouseUp := GripUp;
  FGripPath := TPath.Create(Self);
  FGripPath.Parent := FGrip;
  FGripPath.Align := TAlignLayout.Center;
  FGripPath.Width := 12;
  FGripPath.Height := 18;
  FGripPath.HitTest := False;
  FGripPath.Stroke.Kind := TBrushKind.None;
  FGripPath.Fill.Kind := TBrushKind.Solid;
  FGripPath.WrapMode := TPathWrapMode.Fit;
  FGripPath.Data.Data := GLYPH_GRIP;

  { right-aligned, made from the right: back, Send, Voice, Dictate,
    computer use, reply audio }
  FBackButton := TButton.Create(Self);
  FBackButton.Parent := FBarRow;
  FBackButton.Align := TAlignLayout.Right;
  FBackButton.Width := BTN;
  FBackButton.Margins.Rect := RectF(BTN_GAP, (BAR_H - BTN) / 2, 0, (BAR_H - BTN) / 2);
  FBackButton.OnApplyStyleLookup := IconStyleApplied;
  FBackButton.OnClick := BackClick;

  FSendButton := TButton.Create(Self);
  FSendButton.Parent := FBarRow;
  FSendButton.Align := TAlignLayout.Right;
  FSendButton.Width := BTN;
  FSendButton.Margins.Rect := RectF(BTN_GAP, (BAR_H - BTN) / 2, 0, (BAR_H - BTN) / 2);
  FSendButton.OnApplyStyleLookup := IconStyleApplied;
  FSendButton.OnClick := SendClick;

  FVoiceButton := NewGlyphButton(GLYPH_VOICE, 'Voice: talk with PasClaw, ' +
    'hands free; press again to end', FVoicePath);
  FVoiceButton.OnClick := VoiceClick;
  FMicButton := NewGlyphButton(GLYPH_MIC, 'Dictate: speak, and the words go ' +
    'in the box; press again to stop', FMicPath);
  FMicButton.OnClick := MicClick;
  { the composer's two: what they show comes with the state (PaintButtons) }
  FComputerButton := TButton.Create(Self);
  FComputerButton.Parent := FBarRow;
  FComputerButton.Align := TAlignLayout.Right;
  FComputerButton.Width := BTN;
  FComputerButton.Margins.Rect := RectF(BTN_GAP, (BAR_H - BTN) / 2, 0, (BAR_H - BTN) / 2);
  FComputerButton.OnApplyStyleLookup := IconStyleApplied;
  FComputerButton.OnClick := ComputerClick;
  FAudioButton := TButton.Create(Self);
  FAudioButton.Parent := FBarRow;
  FAudioButton.Align := TAlignLayout.Right;
  FAudioButton.Width := BTN;
  FAudioButton.Margins.Rect := RectF(BTN_GAP, (BAR_H - BTN) / 2, 0, (BAR_H - BTN) / 2);
  FAudioButton.OnApplyStyleLookup := IconStyleApplied;
  FAudioButton.OnClick := AudioClick;
  OrderButtons;

  FMemo := TMemo.Create(Self);
  FMemo.Parent := FBarRow;
  FMemo.Align := TAlignLayout.Client;
  FMemo.Margins.Rect := RectF(0, 10, BOX_GAP, 10);
  FMemo.WordWrap := True;
  FMemo.TextPrompt := 'Ask PasClaw' + TEXT_ELLIPSIS;
  FMemo.StyledSettings := FMemo.StyledSettings -
    [TStyledSetting.Size, TStyledSetting.FontColor];
  FMemo.TextSettings.Font.Size := FONT_SIZE;
  FMemo.ShowScrollBars := False;
  FMemo.OnKeyDown := MemoKeyDown;
  FMemo.OnChangeTracking := MemoChange;
  FMemoLines := 1;
end;

function TMiniBar.HasLookup(const Lookup: string): Boolean;
begin
  Result := Assigned(FLookupExists) and FLookupExists(Lookup);
end;

(* The style's icon for the lookup, or the caption when the style has no
   such lookup: a readable word beats a blank button. *)
procedure TMiniBar.SetIcon(Button: TButton; const Lookup, Caption,
  HintText: string);
begin
  Button.Hint := HintText;
  Button.ShowHint := True;
  if (Lookup <> '') and HasLookup(Lookup) then
  begin
    if Button.StyleLookup <> Lookup then
      Button.StyleLookup := Lookup;
    Button.Text := '';
  end
  else
  begin
    Button.StyleLookup := '';
    Button.Text := Caption;
  end;
end;

(* Dictate and Voice: the composer's icons from the style books
   (mictoolbutton, voicetoolbutton). With a style that has none, the plain
   button shows the glyph as a path of its own. *)
procedure TMiniBar.SetGlyphIcon(Button: TButton; Own: TPath;
  const Lookup, HintText: string);
begin
  Button.Hint := HintText;
  Button.ShowHint := True;
  Button.Text := '';
  if HasLookup(Lookup) then
  begin
    if Button.StyleLookup <> Lookup then
      Button.StyleLookup := Lookup;
    Own.Visible := False;
  end
  else
  begin
    Button.StyleLookup := '';
    Own.Visible := True;
  end;
end;

(* The colour of the composer's state on its two buttons here: the form's
   own ink for it (accent while reply audio is on or the agent may look,
   amber for mouse and keyboard); 0 for none. *)
function TMiniBar.IconInk(Button: TButton): TAlphaColor;
begin
  Result := 0;
  if Button = FAudioButton then
    Result := FState.AudioInk
  else if Button = FComputerButton then
    Result := FState.ComputerInk;
end;

function TMiniBar.IconColor(Button: TButton): TAlphaColor;
begin
  Result := FPal.Icon;
  if IconInk(Button) <> 0 then
    Result := IconInk(Button)
  else if Button = FMicButton then
  begin
    if FState.Dictating then
      Result := FPal.Danger
    else if FState.DictBusy then
      Result := FPal.Accent;
  end
  else if Button = FVoiceButton then
  begin
    if FState.VoiceOn then
      Result := FPal.Accent;
  end
  else if Button = FSendButton then
  begin
    if FState.Sending then
      Result := FPal.Danger
    else
      Result := FPal.Accent;
  end;
end;

{ the glyph in the style's icon, in the colour the state says: the web's
  16 px box on the bar, smaller in the reply's head }
procedure TMiniBar.PaintIcon(Button: TButton);
var
  Obj: TFmxObject;
  P: TPath;
  Size: Single;
  Ink: TAlphaColor;
begin
  Ink := IconInk(Button);
  { showing a caption (no icons, or a style without the glyph): the state
    is the caption's colour, as in the composer }
  if Button.StyleLookup = '' then
  begin
    if Ink <> 0 then
    begin
      Button.StyledSettings := Button.StyledSettings - [TStyledSetting.FontColor];
      Button.TextSettings.FontColor := Ink;
    end
    else
      Button.StyledSettings := Button.StyledSettings + [TStyledSetting.FontColor];
    Exit;
  end;
  { the wash the bundled books give every icon button, behind a tinted one }
  Obj := Button.FindStyleResource('tintwash');
  if Obj is TRectangle then
  begin
    if Ink <> 0 then
    begin
      TRectangle(Obj).Fill.Color := Ink;
      TRectangle(Obj).Opacity := TINT_WASH;
    end
    else
      TRectangle(Obj).Opacity := 0;
  end;
  Obj := Button.FindStyleResource('icon');
  if not (Obj is TPath) then
    Exit;
  P := TPath(Obj);
  if (Button = FReplySizeButton) or (Button = FReplyHideButton) then
    Size := 13
  else
    Size := 18;
  P.Width := Size;
  P.Height := Size;
  P.Fill.Color := IconColor(Button);
end;

procedure TMiniBar.IconStyleApplied(Sender: TObject);
begin
  if Sender is TButton then
    PaintIcon(TButton(Sender));
end;

procedure TMiniBar.ApplyTheme(const Pal: TMiniPalette; Book: TStyleBook);
var
  I: Integer;
  A: Cardinal;
begin
  FPal := Pal;
  StyleBook := Book;
  FCard.Fill.Color := Pal.Card;
  FCard.Stroke.Color := Pal.Border;
  { a soft shadow, darker under a dark theme: rings of black, fainter
    the further out }
  for I := 0 to High(FShadows) do
  begin
    if Pal.Dark then
      A := Cardinal(70 - I * 16)
    else
      A := Cardinal(34 - I * 8);
    FShadows[I].Fill.Color := (A shl 24) or $000000;
  end;
  FRule.Fill.Color := Pal.Rule;
  FReplyTitle.TextSettings.FontColor := Pal.Muted;
  FReplyLabel.TextSettings.FontColor := Pal.Text;
  FStatusLabel.TextSettings.FontColor := Pal.Muted;
  FMemo.TextSettings.FontColor := Pal.Text;
  FGripPath.Fill.Color := Pal.Muted;
  SetIcon(FBackButton, 'expandtoolbutton', 'Studio',
    'Back to Studio: the full window (Ctrl+Shift+M)');
  SetIcon(FReplyHideButton, 'closetoolbutton', 'x',
    'Put the reply away until the next one');
  PaintButtons;
  Refresh(True);
end;

{ ---- state ------------------------------------------------------------- }

procedure TMiniBar.PaintButtons;
begin
  if FState.Sending then
    SetIcon(FSendButton, 'stoptoolbutton', 'Stop', 'Stop the running turn')
  else
    SetIcon(FSendButton, 'arrowuptoolbutton', 'Send', 'Send (Enter)');
  SetGlyphIcon(FMicButton, FMicPath, 'mictoolbutton', 'Dictate: speak, and the words go ' +
    'in the box; press again to stop');
  SetGlyphIcon(FVoiceButton, FVoicePath, 'voicetoolbutton', 'Voice: talk with PasClaw, ' +
    'hands free; press again to end');
  FMicPath.Fill.Color := IconColor(FMicButton);
  FVoicePath.Fill.Color := IconColor(FVoiceButton);
  { the composer's reply audio and computer use, as they are there now }
  SetIcon(FAudioButton, FState.AudioLookup, 'Audio', FState.AudioHint);
  SetIcon(FComputerButton, FState.ComputerLookup, 'Screen', FState.ComputerHint);
  FComputerButton.Enabled := FState.ComputerEnabled;
  PaintIcon(FAudioButton);
  PaintIcon(FComputerButton);
  { the arrow points the way the reply grows or shrinks }
  if FExpanded <> FReplyBelow then
    SetIcon(FReplySizeButton, 'arrowdowntoolbutton', '-', '')
  else
    SetIcon(FReplySizeButton, 'arrowuptoolbutton', '+', '');
  if FExpanded then
    FReplySizeButton.Hint := 'Show less of the reply (Esc)'
  else
    FReplySizeButton.Hint := 'Show more of the reply';
  PaintIcon(FMicButton);
  PaintIcon(FVoiceButton);
  PaintIcon(FSendButton);
  PaintIcon(FBackButton);
  PaintIcon(FReplySizeButton);
  PaintIcon(FReplyHideButton);
end;

procedure TMiniBar.Refresh(Force: Boolean);
var
  S: TMiniState;
  Old: TMiniState;
  Changed: Boolean;
begin
  if not Assigned(FOnState) then
    Exit;
  S := FOnState();
  Old := FState;
  FState := S;
  Changed := Force;
  if S.Reply <> FReplyRaw then
  begin
    FReplyRaw := S.Reply;
    FReply := MiniReplyText(S.Reply, TOOL_LINE_CHARS);
    Changed := True;
  end;
  { put away, it stays away while it streams; the next reply comes back }
  if S.ReplyId <> FReplyId then
  begin
    FReplyHidden := MiniReplyStaysHidden(FReplyHidden, FReplyId, S.ReplyId);
    FReplyId := S.ReplyId;
    Changed := True;
  end;
  { trouble with the microphone or Voice is said here: the window that
    says it is hidden }
  if MiniNoticeShows(S.Notice, S.NoticeAt, FLastAction,
    TThread.GetTickCount64) then
  begin
    FStatusLabel.Text := MiniNoticeLine(S.Notice, NOTICE_CHARS);
    FStatusLabel.Hint := S.Notice;
    FStatusLabel.TextSettings.FontColor := FPal.Danger;
    FStatusDot.Fill.Color := FPal.Danger;
  end
  else
  begin
    FStatusLabel.Text := MiniStatusText(S.Online, S.Sending, S.Dictating,
      S.DictBusy, S.VoiceOn, S.VoicePhase, S.RunningTool, S.Reply);
    FStatusLabel.Hint := '';
    FStatusLabel.TextSettings.FontColor := FPal.Muted;
    if S.Online then
      FStatusDot.Fill.Color := FPal.Ok
    else
      FStatusDot.Fill.Color := FPal.Danger;
  end;
  if Force or (Old.Sending <> S.Sending) or (Old.Dictating <> S.Dictating) or
    (Old.DictBusy <> S.DictBusy) or (Old.VoiceOn <> S.VoiceOn) or
    (Old.AudioLookup <> S.AudioLookup) or (Old.AudioHint <> S.AudioHint) or
    (Old.AudioInk <> S.AudioInk) or (Old.ComputerLookup <> S.ComputerLookup) or
    (Old.ComputerHint <> S.ComputerHint) or (Old.ComputerInk <> S.ComputerInk) or
    (Old.ComputerEnabled <> S.ComputerEnabled) then
  begin
    { a hint already up for one of the two would go on saying the old mode }
    if (Old.AudioHint <> S.AudioHint) or (Old.ComputerHint <> S.ComputerHint) then
      Application.CancelHint;
    PaintButtons;
  end;
  if Changed then
  begin
    FReplyLabel.Text := FReply;
    MeasureReply;
    Place;
    { follow the stream: the newest line in view }
    FReplyScroll.ViewportPosition := PointF(0,
      Max(0, FReplyLabel.Height - FReplyScroll.Height));
  end
  else
    Place;     { the strip may have come or gone }
end;

procedure TMiniBar.Tick(Sender: TObject);
begin
  if not Visible then
    Exit;
  Refresh(False);
end;

{ ---- geometry ---------------------------------------------------------- }

function TMiniBar.BarRowH: Single;
begin
  Result := Max(BAR_H, FMemoLines * MEMO_LINE_H + 20);
end;

function TMiniBar.BlockH: Single;
begin
  Result := STATUS_H + BarRowH;
end;

(* The reply's height, when its text, size or shown-ness changed: a text
   layout measures the wrapped text once, not on every tick. *)
procedure TMiniBar.MeasureReply;
var
  Layout: TTextLayout;
  TextH, Cap, W: Single;
begin
  FReplyH := 0;
  if (FReply = '') or FReplyHidden then
    Exit;
  { measured by a layout in the label's font at its width, now: a label's
    own AutoSize settles later, and read at once gave the last height }
  W := FBarW - 28 - 16;
  Layout := TTextLayoutManager.DefaultTextLayout.Create;
  try
    Layout.BeginUpdate;
    Layout.Font.Assign(FReplyLabel.TextSettings.Font);
    Layout.WordWrap := True;
    Layout.MaxSize := PointF(W, 100000);
    Layout.Text := FReply;
    Layout.EndUpdate;
    { and a line to spare: a word too long for a line (a path, a URL) is
      broken where it is drawn but not always where it is measured }
    TextH := Ceil(Layout.TextHeight) + FONT_SIZE + 6;
  finally
    Layout.Free;
  end;
  FReplyLabel.SetBounds(0, 0, W, TextH);
  if FExpanded then
    Cap := REPLY_EXPANDED - REPLY_HEAD_H
  else
    Cap := REPLY_COMPACT;
  FReplyH := REPLY_HEAD_H + Min(TextH, Cap) + 8;
end;

function TMiniBar.WorkAreaAt(const P: TPointF): TRectF;
var
  I: Integer;
  R: TRectF;
begin
  for I := 0 to Screen.DisplayCount - 1 do
  begin
    R := RectF(Screen.Displays[I].WorkArea.Left, Screen.Displays[I].WorkArea.Top,
      Screen.Displays[I].WorkArea.Right, Screen.Displays[I].WorkArea.Bottom);
    if R.Contains(P) then
      Exit(R);
  end;
  { off every screen: the main one }
  for I := 0 to Screen.DisplayCount - 1 do
    if Screen.Displays[I].Primary then
      Exit(RectF(Screen.Displays[I].WorkArea.Left, Screen.Displays[I].WorkArea.Top,
        Screen.Displays[I].WorkArea.Right, Screen.Displays[I].WorkArea.Bottom));
  if Screen.DisplayCount > 0 then
    Exit(RectF(Screen.Displays[0].WorkArea.Left, Screen.Displays[0].WorkArea.Top,
      Screen.Displays[0].WorkArea.Right, Screen.Displays[0].WorkArea.Bottom));
  Result := RectF(0, 0, Screen.Size.Width, Screen.Size.Height);
end;

(* The top of PasClaw's "using this computer" strip when it shows on this
   work area, in the bar's units; the work area's bottom when it does not. *)
function TMiniBar.StripTop(const Work: TRectF): Single;
{$IFDEF MSWINDOWS}
var
  Wnd: HWND;
  R: TRect;
  Scale: Single;
{$ENDIF}
begin
  Result := Work.Bottom;
  {$IFDEF MSWINDOWS}
  Wnd := Winapi.Windows.FindWindow(STRIP_CLASS, nil);
  if (Wnd = 0) or not IsWindowVisible(Wnd) or not GetWindowRect(Wnd, R) then
    Exit;
  { the strip is a Win32 window, placed in pixels }
  Scale := 1;
  if Handle <> nil then
    Scale := Max(1, Handle.Scale);
  if (R.Top / Scale >= Work.Top) and (R.Top / Scale < Work.Bottom) then
    Result := R.Top / Scale;
  {$ENDIF}
end;

(* The bar's buttons in their order. Right-aligned controls go by X, the
   largest rightmost; one that was left out and comes back would otherwise
   go where the alignment finds room for it. *)
procedure TMiniBar.OrderButtons;
begin
  FAudioButton.Position.X := 600;
  FComputerButton.Position.X := 800;
  FMicButton.Position.X := 1000;
  FVoiceButton.Position.X := 2000;
  FSendButton.Position.X := 3000;
  FBackButton.Position.X := 4000;
end;

(* The bar as wide as this work area lets it be, and the buttons that fit
   beside a message box of BOX_MIN (MiniBarParts): on a screen narrower
   than the bar wants, reply audio goes first, then computer use, then
   Voice, then Dictate. *)
procedure TMiniBar.FitWidth(const Work: TRectF);
var
  W: Single;
  Parts: TMiniBarParts;
begin
  W := MiniBarWidth(Work.Width, BAR_W, EDGE_INSET, BAR_MIN_W);
  Parts := MiniBarParts(W, GRIP_W + BOX_GAP + ROW_PAD + 2 * (BTN + BTN_GAP),
    BTN + BTN_GAP, BOX_MIN);
  if (W = FBarW) and (Parts = FParts) then
    Exit;
  FBarW := W;
  FParts := Parts;
  FAudioButton.Visible := mpAudio in Parts;
  FComputerButton.Visible := mpComputer in Parts;
  FVoiceButton.Visible := mpVoice in Parts;
  FMicButton.Visible := mpDictate in Parts;
  OrderButtons;
  MeasureReply;   { the reply wraps at the bar's width }
  { and so does a draft: the box is as tall as it needs at its new width.
    The caller lays the bar out after this, at that height. }
  MeasureMemo;
end;

(* Everything at its place for what is in it now: the card's parts, the
   window around the card, the window on the screen. The bar block stays
   where it was put; the reply grows away from it, up, or down when the
   bar is docked at the top. *)
procedure TMiniBar.Relayout;
var
  ReplyH, RowH, CardH, Y: Single;
  I: Integer;
begin
  ReplyH := FReplyH;
  RowH := BarRowH;
  CardH := STATUS_H + RowH;
  if ReplyH > 0 then
    CardH := CardH + ReplyH + 1;
  FReplyBox.Visible := ReplyH > 0;
  FRule.Visible := ReplyH > 0;
  Y := 0;
  if FReplyBelow then
  begin
    FStatusRow.SetBounds(0, Y, FBarW, STATUS_H);
    Y := Y + STATUS_H;
    FBarRow.SetBounds(0, Y, FBarW, RowH);
    Y := Y + RowH;
    if ReplyH > 0 then
    begin
      FRule.SetBounds(14, Y, FBarW - 28, 1);
      FReplyBox.SetBounds(14, Y + 1, FBarW - 28, ReplyH);
    end;
  end
  else
  begin
    if ReplyH > 0 then
    begin
      FReplyBox.SetBounds(14, 4, FBarW - 28, ReplyH - 4);
      Y := ReplyH;
      FRule.SetBounds(14, Y, FBarW - 28, 1);
      Y := Y + 1;
    end;
    FStatusRow.SetBounds(0, Y, FBarW, STATUS_H);
    Y := Y + STATUS_H;
    FBarRow.SetBounds(0, Y, FBarW, RowH);
  end;
  FCard.SetBounds(SHADOW, SHADOW, FBarW, CardH);
  for I := 0 to High(FShadows) do
  begin
    FShadows[I].SetBounds(SHADOW - 2 - I * 2.5, SHADOW - 1 - I * 2.5 + 2,
      FBarW + 4 + I * 5, CardH + 2 + I * 5);
    FShadows[I].XRadius := RADIUS + 2 + I * 2.5;
    FShadows[I].YRadius := RADIUS + 2 + I * 2.5;
  end;
  { the outermost ring first, so the nearer ones paint over it }
  for I := High(FShadows) downto 0 do
    FShadows[I].BringToFront;
  FCard.BringToFront;
end;

procedure TMiniBar.Place;
var
  Work: TRectF;
  ReplyH, Strip, BarTop, FormTop: Single;
  NewL, NewT, W, H: Integer;
  WasBelow: Boolean;
begin
  if FDragging then
    Exit;
  WasBelow := FReplyBelow;
  Work := WorkAreaAt(PointF(FBarX + FBarW / 2, FBarY + BlockH / 2));
  FitWidth(Work);
  { docked: kept to the edge whatever the bar's height now }
  case FEdge of
    meTop: FBarY := Work.Top + EDGE_INSET;
    meBottom: FBarY := Work.Bottom - EDGE_INSET - BlockH;
  end;
  FBarX := MiniClampAxis(FBarX, FBarW, Work.Left, Work.Right);
  FBarY := MiniClampAxis(FBarY, BlockH, Work.Top, Work.Bottom);
  { out of the strip's way while it shows: the bar goes up above it, and
    then its reply goes above the bar }
  BarTop := FBarY;
  Strip := StripTop(Work);
  if (Strip < Work.Bottom) and (FBarY + BlockH > Strip - 8) then
    BarTop := Max(Work.Top, Strip - 8 - BlockH);
  FPushY := BarTop - FBarY;
  if FPushY <> 0 then
    FReplyBelow := False
  else if FEdge = meTop then
    FReplyBelow := True
  else if FEdge = meBottom then
    FReplyBelow := False
  else
    FReplyBelow := FBarY + BlockH / 2 < (Work.Top + Work.Bottom) / 2;
  if FReplyBelow <> WasBelow then
    PaintButtons;   { the size arrow points the other way now }
  Relayout;
  ReplyH := FReplyH;
  if ReplyH > 0 then
    ReplyH := ReplyH + 1;
  if FReplyBelow then
    FormTop := BarTop - SHADOW
  else
    FormTop := BarTop - ReplyH - SHADOW;
  NewL := Round(FBarX - SHADOW);
  NewT := Round(FormTop);
  W := Round(FBarW + 2 * SHADOW);
  H := Round(FCard.Height + 2 * SHADOW);
  if (NewL <> Left) or (NewT <> Top) or (W <> Width) or (H <> Height) then
    SetBounds(NewL, NewT, W, H);
end;

(* The message box's width for the bar's width and the buttons showing
   now. Reckoned, not read from the memo: after a change of width the
   memo is realigned only when the bar is next laid out. *)
function TMiniBar.BoxWidth: Single;
begin
  Result := MiniBoxWidth(FBarW, GRIP_W + BOX_GAP + ROW_PAD + 2 * (BTN + BTN_GAP),
    BTN + BTN_GAP, FParts);
end;

(* The box grows with what is in it, a line at a time, up to four: the
   text is laid out as the memo wraps it (its font, the box's width less
   its padding), and the lines counted from the layout's height
   (MiniMemoLines). True when the count changed: the bar is another
   height now. *)
function TMiniBar.MeasureMemo: Boolean;
var
  Layout: TTextLayout;
  N: Integer;
  One, All: Single;
  Scroll: Boolean;
begin
  Layout := TTextLayoutManager.DefaultTextLayout.Create;
  try
    Layout.BeginUpdate;
    Layout.Font.Assign(FMemo.TextSettings.Font);
    Layout.WordWrap := False;
    Layout.MaxSize := PointF(100000, 100000);
    Layout.Text := 'Ag';
    Layout.EndUpdate;
    One := Max(1, Layout.TextHeight);
    Layout.BeginUpdate;
    Layout.WordWrap := True;
    Layout.MaxSize := PointF(Max(50, BoxWidth - 30), 100000);
    Layout.Text := FMemo.Text;
    if (FMemo.Text <> '') and CharInSet(FMemo.Text[Length(FMemo.Text)], [#10, #13]) then
      Layout.Text := FMemo.Text + 'x';   { a new line just begun counts }
    Layout.EndUpdate;
    All := Layout.TextHeight;
  finally
    Layout.Free;
  end;
  N := MiniMemoLines(All, One, FMemo.Text = '', MEMO_MAX_LINES, Scroll);
  FMemo.ShowScrollBars := Scroll;
  Result := N <> FMemoLines;
  FMemoLines := N;
end;

procedure TMiniBar.SizeMemo;
begin
  if MeasureMemo then
    Place;
end;

{ ---- remembering where it was ------------------------------------------ }

procedure TMiniBar.Restore;
var
  Ini: TIniFile;
  Work: TRectF;
  E: string;
begin
  Work := WorkAreaAt(PointF(Screen.Size.Width / 2, Screen.Size.Height / 2));
  FitWidth(Work);
  FBarX := Work.Left + (Work.Width - FBarW) / 2;
  FBarY := Work.Bottom - EDGE_INSET - BlockH;
  FEdge := meBottom;
  if FConfigFile = '' then
    Exit;
  try
    Ini := TIniFile.Create(FConfigFile);
    try
      if Ini.ValueExists('mini', 'x') then
      begin
        FBarX := Ini.ReadInteger('mini', 'x', Round(FBarX));
        FBarY := Ini.ReadInteger('mini', 'y', Round(FBarY));
        E := Ini.ReadString('mini', 'edge', 'bottom');
        if SameText(E, 'top') then
          FEdge := meTop
        else if SameText(E, 'free') then
          FEdge := meFree
        else
          FEdge := meBottom;
      end;
      FExpanded := Ini.ReadBool('mini', 'expanded', False);
    finally
      Ini.Free;
    end;
  except
    { an ini that cannot be read: the bar where it starts }
  end;
end;

procedure TMiniBar.Save;
var
  Ini: TIniFile;
begin
  if FConfigFile = '' then
    Exit;
  try
    Ini := TIniFile.Create(FConfigFile);
    try
      Ini.WriteInteger('mini', 'x', Round(FBarX));
      Ini.WriteInteger('mini', 'y', Round(FBarY));
      case FEdge of
        meTop: Ini.WriteString('mini', 'edge', 'top');
        meBottom: Ini.WriteString('mini', 'edge', 'bottom');
      else
        Ini.WriteString('mini', 'edge', 'free');
      end;
      Ini.WriteBool('mini', 'expanded', FExpanded);
    finally
      Ini.Free;
    end;
  except
    { not saved is not worth a dialog }
  end;
end;

{ ---- showing ----------------------------------------------------------- }

procedure TMiniBar.Enter;
begin
  if not FPlaced then
  begin
    Restore;
    FPlaced := True;
  end;
  FReplyHidden := False;
  MeasureReply;
  Refresh(True);
  Show;
  Refresh(True);
  FTimer.Enabled := True;
  {$IFDEF MSWINDOWS}
  if Handle <> nil then
  begin
    (* not screen content: the model never sees the bar in a screenshot
       (left out by Windows 10 2004 and later, hidden for the moment of
       a capture before that) *)
    CURegisterOwnWindow(WindowHandleToPlatform(Handle).Wnd, True);
    SetForegroundWindow(WindowHandleToPlatform(Handle).Wnd);
  end;
  {$ENDIF}
  Activate;
  FMemo.SetFocus;
end;

procedure TMiniBar.Leave;
begin
  FTimer.Enabled := False;
  FDragging := False;
  if Visible then
  begin
    Save;
    FLeaving := True;
    try
      Hide;
    finally
      FLeaving := False;
    end;
  end;
end;

function TMiniBar.Active: Boolean;
begin
  Result := Visible;
end;

procedure TMiniBar.AddDictation(const Words: string);
var
  Was: string;
begin
  if Words = '' then
    Exit;
  Was := FMemo.Text;
  if (Was <> '') and not CharInSet(Was[Length(Was)], [' ', #10, #13, #9]) then
    Was := Was + ' ';
  FMemo.Text := Was + Words;
  FMemo.GoToTextEnd;
  SizeMemo;
end;

{ ---- input ------------------------------------------------------------- }

procedure TMiniBar.MemoKeyDown(Sender: TObject; var Key: Word;
  var KeyChar: Char; Shift: TShiftState);
begin
  if (Key = vkReturn) and not (ssShift in Shift) then
  begin
    Key := 0;
    KeyChar := #0;
    SendClick(nil);
  end;
end;

procedure TMiniBar.MemoChange(Sender: TObject);
begin
  SizeMemo;
end;

procedure TMiniBar.BarKeyDown(Sender: TObject; var Key: Word;
  var KeyChar: Char; Shift: TShiftState);
begin
  { Ctrl+Shift+M, as in the main window: back to Studio }
  if (ssCtrl in Shift) and (ssShift in Shift) and
    ((Key = vkM) or (UpCase(KeyChar) = 'M')) then
  begin
    Key := 0;
    KeyChar := #0;
    BackClick(nil);
  end
  else if (Key = vkEscape) and (FReply <> '') and not FReplyHidden then
  begin
    Key := 0;
    if FExpanded then
      ReplySizeClick(nil)
    else
      ReplyHideClick(nil);
  end;
end;

procedure TMiniBar.BarCloseQuery(Sender: TObject; var CanClose: Boolean);
begin
  { Alt+F4 on the bar is back to Studio; the app closes from there }
  if FLeaving then
    Exit;
  CanClose := False;
  BackClick(nil);
end;

procedure TMiniBar.GripDown(Sender: TObject; Button: TMouseButton;
  Shift: TShiftState; X, Y: Single);
begin
  if Button <> TMouseButton.mbLeft then
    Exit;
  FDragging := True;
  FDragFrom := Screen.MousePos;
  { from where it shows, pushed out of the strip's way or not }
  FDragBar := PointF(FBarX, FBarY + FPushY);
end;

procedure TMiniBar.GripMove(Sender: TObject; Shift: TShiftState; X, Y: Single);
var
  P: TPointF;
  ReplyH: Single;
begin
  if not FDragging then
    Exit;
  { the button came up where the grip did not see it: the drag is over }
  if not (ssLeft in Shift) then
  begin
    GripUp(Sender, TMouseButton.mbLeft, Shift, X, Y);
    Exit;
  end;
  P := Screen.MousePos;
  FBarX := FDragBar.X + (P.X - FDragFrom.X);
  FBarY := FDragBar.Y + (P.Y - FDragFrom.Y);
  FEdge := meFree;
  FPushY := 0;
  { while it moves only the window moves: the parts stay as they were }
  ReplyH := FCard.Height - BlockH;
  if FReplyBelow then
    SetBounds(Round(FBarX - SHADOW), Round(FBarY - SHADOW), Width, Height)
  else
    SetBounds(Round(FBarX - SHADOW), Round(FBarY - ReplyH - SHADOW), Width, Height);
end;

procedure TMiniBar.GripUp(Sender: TObject; Button: TMouseButton;
  Shift: TShiftState; X, Y: Single);
var
  Work: TRectF;
begin
  if not FDragging then
    Exit;
  FDragging := False;
  Work := WorkAreaAt(PointF(FBarX + FBarW / 2, FBarY + BlockH / 2));
  FBarY := MiniSnapTop(FBarY, BlockH, Work.Top, Work.Bottom, SNAP_REACH,
    EDGE_INSET, FEdge);
  Place;
  Save;
end;

procedure TMiniBar.SendClick(Sender: TObject);
var
  Text: string;
begin
  FLastAction := TThread.GetTickCount64;
  Text := Trim(FMemo.Text);
  if Text = '' then
  begin
    if FState.Sending and Assigned(FOnStop) then
      FOnStop();
    Exit;
  end;
  FMemo.Text := '';
  SizeMemo;
  if Assigned(FOnSend) then
    FOnSend(Text);
  Refresh(True);
end;

procedure TMiniBar.MicClick(Sender: TObject);
begin
  FLastAction := TThread.GetTickCount64;
  if Assigned(FOnDictate) then
    FOnDictate();
  Refresh(True);
end;

procedure TMiniBar.VoiceClick(Sender: TObject);
begin
  FLastAction := TThread.GetTickCount64;
  if Assigned(FOnVoice) then
    FOnVoice();
  Refresh(True);
end;

(* One of the composer's menus, at this button: the form makes it (its
   own items and handlers, so a choice here is a choice there), and it
   opens over the button, or under it when the bar is docked at the top or
   there is no room over it (MiniMenuTop). The height is the items', as
   the composer reckons it; the screen keeps the width in view. *)
procedure TMiniBar.PopupFor(Button: TButton; const Make: TFunc<TPopupMenu>);
var
  P: TPointF;
  H: Single;
  I: Integer;
  Work: TRectF;
begin
  FLastAction := TThread.GetTickCount64;
  if not Assigned(Make) then
    Exit;
  FreeAndNil(FMenu);
  FMenu := Make();
  if FMenu = nil then
    Exit;
  H := 8;
  for I := 0 to FMenu.ItemsCount - 1 do
    if FMenu.Items[I].Text = '-' then
      H := H + 8
    else
      H := H + 24;
  P := Button.LocalToScreen(PointF(0, 0));
  Work := WorkAreaAt(P);
  Application.CancelHint;   { the button's hint would lie over the menu }
  FMenu.Popup(P.X, MiniMenuTop(P.Y, Button.Height, H, MENU_GAP, Work.Top,
    Work.Bottom, FReplyBelow));
  Refresh(True);
end;

procedure TMiniBar.AudioClick(Sender: TObject);
begin
  PopupFor(FAudioButton, FOnAudioMenu);
end;

procedure TMiniBar.ComputerClick(Sender: TObject);
begin
  PopupFor(FComputerButton, FOnComputerMenu);
end;

procedure TMiniBar.BackClick(Sender: TObject);
begin
  if Assigned(FOnBack) then
    FOnBack();
end;

procedure TMiniBar.ReplySizeClick(Sender: TObject);
begin
  FExpanded := not FExpanded;
  PaintButtons;
  MeasureReply;
  Refresh(True);
  Save;
end;

procedure TMiniBar.ReplyHideClick(Sender: TObject);
begin
  FReplyHidden := True;
  MeasureReply;
  Refresh(True);
end;

end.
