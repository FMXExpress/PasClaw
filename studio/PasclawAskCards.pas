unit PasclawAskCards;
(*
  The question card, in Studio: what a tool call that must ask first
  wants to do, and Allow once / Allow for this chat / Deny -- the web
  UI's ask card (webui.html askCardHTML, jobAskCard). One card for both
  kinds of question: a turn's, drawn under its reply in the transcript,
  and a background job's, drawn above the message box and on the job's
  page in Background.

  The words, the state and what the buttons send are
  PasClaw.Client.Asks (tested under Free Pascal); this unit only lays
  them out. The form hands in how it styles things (TAskCardKit), so a
  card looks like the rest of Studio in either theme. A card is built at
  the width it is given and says how tall it is: the transcript's foot
  and the boxes above the composer stack them by that height.

  Keys: the buttons are ordinary buttons, reached with Tab and pressed
  with Enter or Space. The web binds no key of its own to its cards, and
  neither does this.
*)

interface

uses
  System.SysUtils, System.Classes, System.Types, System.UITypes, System.Math,
  FMX.Types, FMX.Controls, FMX.StdCtrls, FMX.Layouts, FMX.Objects, FMX.Memo,
  FMX.Graphics,
  PasClaw.Client.Api,     { TDesktopEvent }
  PasClaw.Client.Asks;

type
  TAskCardAnswer = reference to procedure(const Id: string; Choice: TAskChoice);

  TAskCardKit = record
    Dark: Boolean;
    TextColor, MutedColor, WarnColor: TAlphaColor;
    StyleLabel: TProc<TLabel, TAlphaColor, Single, Boolean>;
    StyleButton: TProc<TButton, Boolean>;
    (* a card that is decided: the theme's quiet surface and border *)
    StyleDone: TProc<TRectangle>;
    CodeMemo: TProc<TMemo>;
    { lines Text takes at Size in Width, and a caption's width }
    LinesFor: TFunc<string, Single, Single, Integer>;
    TextW: TFunc<string, Single, Boolean, Single>;
    ButtonH: Single;
  end;

  (* Studio's event feed (its one connection, PasClaw.Client.Computer's)
     as far as questions go: a question, a question resolved, the feed
     up or down. FeedEvent and FeedLink are called on the feed's thread
     and hand what matters to the UI thread. *)
  TAskFeedBridge = class
  private
    FOnRequest: TProc<string>;
    FOnResolved: TProc<string, string>;
    FOnLink: TProc<Boolean>;
  public
    constructor Create(const OnRequest: TProc<string>;
      const OnResolved: TProc<string, string>; const OnLink: TProc<Boolean>);
    procedure FeedEvent(const Ev: TDesktopEvent);
    procedure FeedLink(Connected: Boolean);
  end;

const
  ASK_CARD_PAD = 10;
  ASK_CARD_GAP = 6;
  ASK_ACTION_MAX_LINES = 14;   { the web's 16rem, then it scrolls }

(* One card in Parent, Width wide, at Top; returns it with its Height
   set. ChatTitle names the chat a job's question came from. *)
function AddAskCard(Parent: TFmxObject; Width, Top: Single; const A: TAskItem;
  const ChatTitle: string; const Kit: TAskCardKit;
  const OnAnswer: TAskCardAnswer): TControl;

(* Box emptied and filled with a card for each of Items, stacked from its
   top with a gap between them; the height they take (0 for none). *)
function FillAskBox(Box: TControl; Width: Single; const Items: TAskItems;
  const ChatTitleOf: TFunc<string, string>; const Kit: TAskCardKit;
  const OnAnswer: TAskCardAnswer): Single;

implementation

type
  (* A button's press, as the method FMX wants, carrying what to answer.
     Owned by the button, so it goes with it. *)
  TAskClick = class(TComponent)
  private
    FId: string;
    FChoice: TAskChoice;
    FOnAnswer: TAskCardAnswer;
    procedure Click(Sender: TObject);
  public
    class function Make(Button: TButton; const Id: string; Choice: TAskChoice;
      const OnAnswer: TAskCardAnswer): TNotifyEvent;
  end;

class function TAskClick.Make(Button: TButton; const Id: string;
  Choice: TAskChoice; const OnAnswer: TAskCardAnswer): TNotifyEvent;
var
  C: TAskClick;
begin
  C := TAskClick.Create(Button);
  C.FId := Id;
  C.FChoice := Choice;
  C.FOnAnswer := OnAnswer;
  Result := C.Click;
end;

procedure TAskClick.Click(Sender: TObject);
var
  Id: string;
  Choice: TAskChoice;
  Answer: TAskCardAnswer;
begin
  (* copied first: answering redraws the cards, which frees this button
     and this object with it *)
  Id := FId;
  Choice := FChoice;
  Answer := FOnAnswer;
  if Sender is TControl then
    TControl(Sender).Enabled := False;
  if Assigned(Answer) then
    TThread.ForceQueue(nil,
      procedure
      begin
        Answer(Id, Choice);
      end);
end;

constructor TAskFeedBridge.Create(const OnRequest: TProc<string>;
  const OnResolved: TProc<string, string>; const OnLink: TProc<Boolean>);
begin
  inherited Create;
  FOnRequest := OnRequest;
  FOnResolved := OnResolved;
  FOnLink := OnLink;
end;

procedure TAskFeedBridge.FeedEvent(const Ev: TDesktopEvent);
var
  Kind: TAskFeedKind;
  AskJSON, Id, Answer: string;
  OnRequest: TProc<string>;
  OnResolved: TProc<string, string>;
begin
  if (Ev.EvType <> 'permission_request') and (Ev.EvType <> 'permission_resolved') then
    Exit;
  Kind := AskFeedFrame(Ev.Raw, AskJSON, Id, Answer);
  OnRequest := FOnRequest;
  OnResolved := FOnResolved;
  case Kind of
    afRequest:
      if Assigned(OnRequest) then
        TThread.Queue(nil,
          procedure
          begin
            OnRequest(AskJSON);
          end);
    afResolved:
      if Assigned(OnResolved) then
        TThread.Queue(nil,
          procedure
          begin
            OnResolved(Id, Answer);
          end);
  end;
end;

procedure TAskFeedBridge.FeedLink(Connected: Boolean);
var
  OnLink: TProc<Boolean>;
begin
  OnLink := FOnLink;
  if Assigned(OnLink) then
    TThread.Queue(nil,
      procedure
      begin
        OnLink(Connected);
      end);
end;

function WarnSoft(const Kit: TAskCardKit): TAlphaColor;
begin
  { --warn-soft: the warn ink at a seventh (dark) or a tenth (light) }
  if Kit.Dark then
    Result := $24E0AC4A
  else
    Result := $1A8A5A00;
end;

function WarnInk(const Kit: TAskCardKit): TAlphaColor;
begin
  if Kit.Dark then
    Result := $FFE0AC4A
  else
    Result := $FF8A5A00;
end;

function AddAskCard(Parent: TFmxObject; Width, Top: Single; const A: TAskItem;
  const ChatTitle: string; const Kit: TAskCardKit;
  const OnAnswer: TAskCardAnswer): TControl;
var
  Card: TRectangle;
  T: TAskCardText;
  Y, InnerW: Single;
  Done: Boolean;

  procedure AddText(const Text: string; Color: TAlphaColor; Size: Single;
    Bold: Boolean);
  var
    L: TLabel;
    H: Single;
  begin
    if Text = '' then
      Exit;
    L := TLabel.Create(Card);
    L.Parent := Card;
    L.HitTest := False;
    L.WordWrap := True;
    L.AutoSize := False;
    L.Text := Text;
    L.TextSettings.VertAlign := TTextAlign.Leading;
    if Assigned(Kit.StyleLabel) then
      Kit.StyleLabel(L, Color, Size, Bold);
    H := Max(1, Kit.LinesFor(Text, Size, InnerW)) * (Size * 1.4) + 2;
    L.SetBounds(ASK_CARD_PAD, Y, InnerW, H);
    Y := Y + H + 2;
  end;

  procedure AddAction(const Text: string);
  var
    M: TMemo;
    H: Single;
    N: Integer;
  begin
    if Text = '' then
      Exit;
    M := TMemo.Create(Card);
    M.Parent := Card;
    M.ReadOnly := True;
    M.WordWrap := True;
    M.Text := Text;
    M.TabStop := False;
    if Assigned(Kit.CodeMemo) then
      Kit.CodeMemo(M);
    M.StyledSettings := M.StyledSettings - [TStyledSetting.Size];
    M.TextSettings.Font.Size := 12;
    { a monospace face is wider than the UI's: a fifth less room a line }
    N := Min(ASK_ACTION_MAX_LINES, Max(1, Kit.LinesFor(Text, 12, (InnerW - 16) * 0.8)));
    H := N * 17 + 14;
    M.SetBounds(ASK_CARD_PAD, Y + 2, InnerW, H);
    Y := Y + H + 6;
  end;

  procedure AddButtons;
  var
    C: TAskChoice;
    B: TButton;
    X, W, RowH: Single;
    Cap: string;
  begin
    X := ASK_CARD_PAD;
    RowH := Kit.ButtonH;
    Y := Y + 2;
    for C := Low(TAskChoice) to High(TAskChoice) do
    begin
      Cap := T.Buttons[C];
      W := Max(72, Ceil(Kit.TextW(Cap, 12.5, C = acAllow)) + 28);
      W := Min(W, InnerW);
      if (X > ASK_CARD_PAD) and (X + W > ASK_CARD_PAD + InnerW) then
      begin
        { no room left on the row: the next one, as the web's wrap }
        X := ASK_CARD_PAD;
        Y := Y + RowH + ASK_CARD_GAP;
      end;
      B := TButton.Create(Card);
      B.Parent := Card;
      B.TagString := 'noicon';
      B.Text := Cap;
      B.Hint := Cap + ': ' + T.Title;
      B.ShowHint := True;
      B.CanFocus := True;
      B.TabStop := True;
      B.SetBounds(X, Y, W, RowH);
      if Assigned(Kit.StyleButton) then
        Kit.StyleButton(B, C = acAllow);
      if A.State = akSending then
        B.Enabled := False;
      { the answer goes by the question's id: a card drawn again is
        another control }
      B.OnClick := TAskClick.Make(B, A.Id, C, OnAnswer);
      X := X + W + ASK_CARD_GAP;
    end;
    Y := Y + RowH + 4;
  end;

begin
  T := AskCardText(A, ChatTitle);
  Done := T.Outcome <> '';
  InnerW := Max(120, Width - ASK_CARD_PAD * 2);
  Card := TRectangle.Create(Parent);
  Card.Parent := Parent;
  Card.HitTest := False;
  Card.XRadius := 8;
  Card.YRadius := 8;
  Card.Stroke.Thickness := 1;
  Card.TagString := 'ask:' + A.Id;
  if Done then
  begin
    if Assigned(Kit.StyleDone) then
      Kit.StyleDone(Card);
    Card.Opacity := 0.85;
  end
  else
  begin
    Card.Fill.Kind := TBrushKind.Solid;
    Card.Fill.Color := WarnSoft(Kit);
    Card.Stroke.Kind := TBrushKind.Solid;
    Card.Stroke.Color := WarnInk(Kit);
  end;
  Y := ASK_CARD_PAD - 2;
  AddText(T.From, Kit.MutedColor, 12, False);
  AddText(T.Title, Kit.TextColor, 13, True);
  AddText(T.Why, Kit.MutedColor, 12.5, False);
  AddAction(T.Lines);
  AddText(T.Footer, Kit.MutedColor, 12.5, False);
  if Done then
    AddText(T.Outcome, Kit.MutedColor, 12.5, False)
  else
  begin
    AddButtons;
    if A.State = akSending then
      AddText('Sending the answer' + #$2026, Kit.MutedColor, 12, False);
  end;
  AddText(T.Note, Kit.WarnColor, 12, False);
  Card.SetBounds(0, Top, Width, Y + ASK_CARD_PAD - 4);
  Result := Card;
end;

function FillAskBox(Box: TControl; Width: Single; const Items: TAskItems;
  const ChatTitleOf: TFunc<string, string>; const Kit: TAskCardKit;
  const OnAnswer: TAskCardAnswer): Single;
var
  I: Integer;
  C: TControl;
  Title: string;
begin
  Box.BeginUpdate;
  try
    while Box.ChildrenCount > 0 do
      Box.Children[Box.ChildrenCount - 1].Free;
    Result := 0;
    for I := 0 to High(Items) do
    begin
      Title := '';
      if Assigned(ChatTitleOf) and (Items[I].Session <> '') then
        Title := ChatTitleOf(Items[I].Session);
      if Result > 0 then
        Result := Result + ASK_CARD_GAP;
      C := AddAskCard(Box, Width, Result, Items[I], Title, Kit, OnAnswer);
      Result := Result + C.Height;
    end;
  finally
    Box.EndUpdate;
  end;
end;

end.
