(*
  PasclawSettingsLists - Studio's own editors for the Settings rows that
  used to send it to the web UI: the fallback chain (Providers), the named
  subagents (Agent), the channels (Channels) and the reply sounds' preview
  (Voice). One TSsListEditor each, in a row of Studio's Settings drawn from
  the schema (MasterDetail's SsBuildRow, Where = swEditor).

  They edit what the web's controls do (webui.html: fallbackControl,
  cardsControl with SET_CARDS.subagents and .channels, the "sounds"
  action), with its fields, labels and checks; the checks themselves are in
  PasClaw.Client.SettingsLists, tested under Free Pascal. An editor's Text
  is JSON, which goes into the page's changes like any other row's and is
  saved with them (TSsEdits merges it into config.json): nothing is saved
  from here.

  A saved secret (a channel's target) comes from the gateway masked; it is
  shown as an empty box that keeps it, and sent back masked, so the gateway
  puts the real value back (RestoreMaskedConfigSecrets).
*)
unit PasclawSettingsLists;

interface

uses
  System.SysUtils, System.Classes, System.Types, System.UITypes, System.JSON,
  System.Math,
  FMX.Types, FMX.Controls, FMX.StdCtrls, FMX.Edit, FMX.ComboEdit, FMX.ListBox,
  FMX.Memo, FMX.Layouts, FMX.Objects, FMX.Graphics,
  PasClaw.Client.SettingsLists;

type
  TSsStyleLabelProc = procedure(L: TLabel; Muted: Boolean) of object;
  TSsStyleButtonProc = procedure(B: TButton; Primary: Boolean) of object;
  TSsPreviewProc = procedure(const Kind: string) of object;

  TSsListEditor = class(TLayout)
  private
    FList: string;
    FItems: TJSONArray;          { the cards' entries, as they are now }
    FBase: TJSONArray;           { the file's, for the masked secrets }
    FOrigins: TArray<Integer>;
    FRowsP, FRowsM: TSlStrings;
    FProviders, FModels: TArray<string>;
    FFilling: Boolean;
    FLastW: Single;
    FOnChanged, FOnHeight: TNotifyEvent;
    FOnPreview: TSsPreviewProc;
    FStyleLabel: TSsStyleLabelProc;
    FStyleButton: TSsStyleButtonProc;
    procedure Rebuild;
    procedure Fit;
    procedure FitWidth(W: Single);
    procedure Changed;
    function NewLabel(AParent: TFmxObject; const Text: string; Muted: Boolean): TLabel;
    function NewButton(AParent: TFmxObject; const Text, Hint: string; W: Single;
      Click: TNotifyEvent): TButton;
    procedure BuildFallbacks;
    procedure BuildCards;
    procedure BuildSounds;
    procedure FbProvChange(Sender: TObject);
    procedure FbModelChange(Sender: TObject);
    procedure FbRemoveClick(Sender: TObject);
    procedure FbAddClick(Sender: TObject);
    procedure CardFieldChange(Sender: TObject);
    procedure CardRemoveClick(Sender: TObject);
    procedure CardAddClick(Sender: TObject);
    procedure SoundClick(Sender: TObject);
    function Item(I: Integer): TJSONObject;
    function BaseValue(I: Integer; const Key: string): string;
    procedure PaintTitles;
  protected
    procedure Resize; override;
  public
    constructor CreateFor(AOwner: TComponent; const List: string;
      StyleLabel: TSsStyleLabelProc; StyleButton: TSsStyleButtonProc);
    destructor Destroy; override;
    (* Text: the editor's text (as SsValueText makes it); BaseText the
       file's array for a list (the masked secrets and where each entry
       came from) *)
    procedure Load(const Text, BaseText: string);
    { the providers config.json has, and the models to offer }
    procedure SetChoices(const Providers, Models: TArray<string>);
    function Text: string;
    { the first problem, '' for none (PasClaw.Client.SettingsLists) }
    function Problem: string;
    (* how tall it is at width W (a Settings page fitting its rows), without
       telling OnHeight: the caller is fitting already *)
    procedure FitTo(W: Single);
    property List: string read FList;
    property OnChanged: TNotifyEvent read FOnChanged write FOnChanged;
    { its height changed: the row it is in must be fitted again }
    property OnHeight: TNotifyEvent read FOnHeight write FOnHeight;
    property OnPreview: TSsPreviewProc read FOnPreview write FOnPreview;
  end;

implementation

const
  ROW_H = 30;
  GAP = 6;
  LABEL_H = 18;

constructor TSsListEditor.CreateFor(AOwner: TComponent; const List: string;
  StyleLabel: TSsStyleLabelProc; StyleButton: TSsStyleButtonProc);
begin
  inherited Create(AOwner);
  FList := List;
  FStyleLabel := StyleLabel;
  FStyleButton := StyleButton;
  FItems := TJSONArray.Create;
  HitTest := False;
  Height := ROW_H;
end;

destructor TSsListEditor.Destroy;
begin
  FItems.Free;
  FBase.Free;
  inherited;
end;

function TSsListEditor.NewLabel(AParent: TFmxObject; const Text: string; Muted: Boolean): TLabel;
begin
  Result := TLabel.Create(Self);
  Result.Parent := AParent;
  Result.Text := Text;
  Result.HitTest := False;
  Result.TextSettings.VertAlign := TTextAlign.Leading;
  if Assigned(FStyleLabel) then
    FStyleLabel(Result, Muted);
end;

function TSsListEditor.NewButton(AParent: TFmxObject; const Text, Hint: string; W: Single;
  Click: TNotifyEvent): TButton;
begin
  Result := TButton.Create(Self);
  Result.Parent := AParent;
  Result.Text := Text;
  Result.Width := W;
  Result.Height := ROW_H - 4;
  Result.Hint := Hint;
  Result.ShowHint := Hint <> '';
  Result.OnClick := Click;
  if Assigned(FStyleButton) then
    FStyleButton(Result, False);
end;

function NameOf(O: TJSONObject): string;
begin
  Result := '';
  if (O <> nil) and (O.GetValue('name') is TJSONString) then
    Result := TJSONString(O.GetValue('name')).Value;
end;

procedure TSsListEditor.Load(const Text, BaseText: string);
var
  V: TJSONValue;
  I, J: Integer;
  Used: TArray<Boolean>;
begin
  FreeAndNil(FBase);
  FItems.Free;
  FItems := TJSONArray.Create;
  FOrigins := nil;
  if FList = 'fallbacks' then
    SlFallbacksRows(Text, FRowsP, FRowsM)
  else if FList <> 'sounds' then
  begin
    V := TJSONObject.ParseJSONValue(BaseText);
    if V is TJSONArray then
      FBase := TJSONArray(V)
    else
      V.Free;
    V := TJSONObject.ParseJSONValue(Text);
    if V is TJSONArray then
    begin
      FItems.Free;
      FItems := TJSONArray(V);
    end
    else
      V.Free;
    { which of the file's entries each one is: by its name, each used
      once (an unsaved change shown again over the file has its own
      order); none, a new one }
    SetLength(FOrigins, FItems.Count);
    SetLength(Used, 0);
    if FBase <> nil then
      SetLength(Used, FBase.Count);
    for I := 0 to FItems.Count - 1 do
    begin
      FOrigins[I] := -1;
      if (FBase = nil) or (Item(I) = nil) then
        Continue;
      for J := 0 to FBase.Count - 1 do
        if not Used[J] and (FBase.Items[J] is TJSONObject) and
           (NameOf(TJSONObject(FBase.Items[J])) = NameOf(Item(I))) then
        begin
          Used[J] := True;
          FOrigins[I] := J;
          Break;
        end;
    end;
  end;
  Rebuild;
end;

procedure TSsListEditor.SetChoices(const Providers, Models: TArray<string>);
begin
  FProviders := Providers;
  FModels := Models;
end;

function TSsListEditor.Text: string;
begin
  if FList = 'fallbacks' then
    Result := SlFallbacksFrom(FRowsP, FRowsM)
  else if FList = 'sounds' then
    Result := ''
  else
    Result := FItems.ToJSON;
end;

function TSsListEditor.Problem: string;
var
  Base: string;
begin
  if FList = 'fallbacks' then
    Result := SlCheckFallbacks(Text)
  else if FList = 'sounds' then
    Result := ''
  else
  begin
    if FBase <> nil then Base := FBase.ToJSON else Base := '[]';
    Result := SlCheckList(FList, Text, FOrigins, Base);
  end;
end;

procedure TSsListEditor.Changed;
begin
  if FFilling then
    Exit;
  if Assigned(FOnChanged) then
    FOnChanged(Self);
end;

function TSsListEditor.Item(I: Integer): TJSONObject;
begin
  Result := nil;
  if (I >= 0) and (I < FItems.Count) and (FItems.Items[I] is TJSONObject) then
    Result := TJSONObject(FItems.Items[I]);
end;

function TSsListEditor.BaseValue(I: Integer; const Key: string): string;
var
  Oi: Integer;
  V: TJSONValue;
begin
  Result := '';
  if (I < 0) or (I > High(FOrigins)) or (FBase = nil) then
    Exit;
  Oi := FOrigins[I];
  if (Oi < 0) or (Oi >= FBase.Count) or not (FBase.Items[Oi] is TJSONObject) then
    Exit;
  V := TJSONObject(FBase.Items[Oi]).GetValue(Key);
  if V is TJSONString then
    Result := TJSONString(V).Value;
end;

procedure TSsListEditor.Rebuild;
begin
  FFilling := True;
  BeginUpdate;
  try
    while ChildrenCount > 0 do
      Children[0].Free;
    if FList = 'fallbacks' then
      BuildFallbacks
    else if FList = 'sounds' then
      BuildSounds
    else
      BuildCards;
  finally
    EndUpdate;
    FFilling := False;
  end;
  Fit;
end;

{ ---- the fallback chain ---- }

procedure TSsListEditor.BuildFallbacks;
var
  I, J, At: Integer;
  Row: TLayout;
  CB: TComboBox;
  CE: TComboEdit;
  L: TLabel;
begin
  if Length(FRowsP) = 0 then
  begin
    L := NewLabel(Self, 'No fallbacks: an error from the default provider is shown as it is.', True);
    L.Align := TAlignLayout.Top;
    L.Height := LABEL_H + 4;
  end;
  for I := 0 to High(FRowsP) do
  begin
    Row := TLayout.Create(Self);
    Row.Parent := Self;
    Row.Align := TAlignLayout.Top;
    Row.Height := ROW_H;
    Row.Position.Y := 100000 + I;
    Row.Margins.Bottom := GAP;
    CB := TComboBox.Create(Self);
    CB.Parent := Row;
    CB.Align := TAlignLayout.Left;
    CB.Width := 180;
    CB.Margins.Right := GAP;
    CB.Tag := I;
    CB.Hint := 'Fallback ' + IntToStr(I + 1) + ': its provider';
    CB.ShowHint := True;
    At := -1;
    for J := 0 to High(FProviders) do
    begin
      CB.Items.Add(FProviders[J]);
      if FProviders[J] = FRowsP[I] then At := J;
    end;
    if (At < 0) and (FRowsP[I] <> '') then
    begin
      CB.Items.Add(FRowsP[I]);
      At := CB.Items.Count - 1;
    end;
    CB.ItemIndex := At;
    CB.OnChange := FbProvChange;
    NewButton(Row, 'Remove', 'Remove fallback ' + IntToStr(I + 1), 76, FbRemoveClick).Align :=
      TAlignLayout.Right;
    Row.Children[Row.ChildrenCount - 1].Tag := I;
    CE := TComboEdit.Create(Self);
    CE.Parent := Row;
    CE.Align := TAlignLayout.Client;
    CE.Margins.Right := GAP;
    CE.Tag := I;
    CE.TextPrompt := 'Provider''s default model';
    CE.Hint := 'Fallback ' + IntToStr(I + 1) + ': its model';
    CE.ShowHint := True;
    for J := 0 to High(FModels) do
      CE.Items.Add(FModels[J]);
    CE.Text := FRowsM[I];
    CE.OnChangeTracking := FbModelChange;
  end;
  Row := TLayout.Create(Self);
  Row.Parent := Self;
  Row.Align := TAlignLayout.Top;
  Row.Position.Y := 200000;
  Row.Height := ROW_H;
  NewButton(Row, '+ Add a fallback', 'Another provider to try, after the ones above',
    150, FbAddClick).Align := TAlignLayout.Left;
end;

procedure TSsListEditor.FbProvChange(Sender: TObject);
var
  CB: TComboBox;
begin
  if FFilling then Exit;
  CB := TComboBox(Sender);
  if (CB.Tag < 0) or (CB.Tag > High(FRowsP)) then Exit;
  if CB.ItemIndex >= 0 then
    FRowsP[CB.Tag] := CB.Items[CB.ItemIndex]
  else
    FRowsP[CB.Tag] := '';
  Changed;
end;

procedure TSsListEditor.FbModelChange(Sender: TObject);
var
  CE: TComboEdit;
begin
  if FFilling then Exit;
  CE := TComboEdit(Sender);
  if (CE.Tag < 0) or (CE.Tag > High(FRowsM)) then Exit;
  FRowsM[CE.Tag] := Trim(CE.Text);
  Changed;
end;

procedure TSsListEditor.FbRemoveClick(Sender: TObject);
var
  I: Integer;
begin
  I := TFmxObject(Sender).Tag;
  if (I < 0) or (I > High(FRowsP)) then Exit;
  Delete(FRowsP, I, 1);
  Delete(FRowsM, I, 1);
  Rebuild;
  Changed;
end;

procedure TSsListEditor.FbAddClick(Sender: TObject);
begin
  FRowsP := FRowsP + [''];
  FRowsM := FRowsM + [''];
  Rebuild;
  Changed;
end;

{ ---- a list of cards ---- }

function ValueText(O: TJSONObject; const F: TSlField): string;
var
  V: TJSONValue;
  A: TJSONArray;
  I: Integer;
begin
  Result := '';
  if O = nil then Exit;
  V := O.GetValue(F.Key);
  if V = nil then
  begin
    if F.Kind = slNum then Result := F.Def;
    Exit;
  end;
  if V is TJSONArray then
  begin
    A := TJSONArray(V);
    for I := 0 to A.Count - 1 do
    begin
      if Result <> '' then Result := Result + sLineBreak;
      if A.Items[I] is TJSONString then
        Result := Result + TJSONString(A.Items[I]).Value
      else
        Result := Result + A.Items[I].ToJSON;
    end;
  end
  else if V is TJSONString then
    Result := TJSONString(V).Value
  else if not (V is TJSONNull) then
    Result := V.ToJSON;
end;

procedure TSsListEditor.BuildCards;
var
  I, K, J, At: Integer;
  O: TJSONObject;
  Fields: TSlFields;
  Card, Head, Box: TLayout;
  Frame: TRectangle;
  L: TLabel;
  Ctl: TControl;
  E: TEdit;
  CB: TComboBox;
  CE: TComboEdit;
  M: TMemo;
  Vals, Caps: TSlStrings;
  FieldVal, Noun: string;
begin
  Fields := SlFields(FList);
  Noun := SlNoun(FList);
  if FItems.Count = 0 then
  begin
    L := NewLabel(Self, 'None yet.', True);
    L.Align := TAlignLayout.Top;
    L.Height := LABEL_H + 4;
  end;
  for I := 0 to FItems.Count - 1 do
  begin
    O := Item(I);
    if O = nil then Continue;
    Card := TLayout.Create(Self);
    Card.Parent := Self;
    Card.Align := TAlignLayout.Top;
    Card.Position.Y := 100000 + I * 100;
    Card.Margins.Bottom := GAP * 2;
    Card.Padding.Rect := TRectF.Create(GAP * 1.5, GAP, GAP * 1.5, GAP);
    Card.TagString := 'card';
    Frame := TRectangle.Create(Self);
    Frame.Parent := Card;
    Frame.Align := TAlignLayout.Contents;
    Frame.HitTest := False;
    Frame.Fill.Kind := TBrushKind.None;
    Frame.Stroke.Color := $40808080;
    Frame.XRadius := 6;
    Frame.YRadius := 6;
    Frame.SendToBack;

    Head := TLayout.Create(Self);
    Head.Parent := Card;
    Head.Align := TAlignLayout.Top;
    Head.Height := ROW_H;
    NewButton(Head, 'Remove', 'Remove this ' + Noun + ' (taken out of config.json when you save)',
      84, CardRemoveClick).Align := TAlignLayout.Right;
    Head.Children[Head.ChildrenCount - 1].Tag := I;
    L := NewLabel(Head, '', False);
    L.Align := TAlignLayout.Client;
    L.TextSettings.VertAlign := TTextAlign.Center;
    L.TextSettings.Font.Style := [TFontStyle.fsBold];
    L.TagString := 'title';
    L.Tag := I;

    for K := 0 to High(Fields) do
    begin
      Box := TLayout.Create(Self);
      Box.Parent := Card;
      Box.Align := TAlignLayout.Top;
      Box.Position.Y := 1000 + K * 10;
      Box.Margins.Top := GAP div 2;
      Box.TagString := 'field';
      L := NewLabel(Box, Fields[K].Caption, False);
      L.Align := TAlignLayout.Top;
      L.Height := LABEL_H;
      FieldVal := ValueText(O, Fields[K]);
      Ctl := nil;
      case Fields[K].Kind of
        slSelect:
          begin
            CB := TComboBox.Create(Self);
            SlSelectOptions(Fields[K], Vals, Caps);
            At := -1;
            for J := 0 to High(Vals) do
            begin
              CB.Items.Add(Caps[J]);
              if Vals[J] = FieldVal then At := J;
            end;
            CB.ItemIndex := At;
            CB.OnChange := CardFieldChange;
            CB.Width := 260;
            Ctl := CB;
          end;
        slModel:
          begin
            CE := TComboEdit.Create(Self);
            for J := 0 to High(FModels) do
              CE.Items.Add(FModels[J]);
            CE.Text := FieldVal;
            CE.TextPrompt := 'blank: the parent''s model';
            CE.OnChangeTracking := CardFieldChange;
            CE.Width := 360;
            Ctl := CE;
          end;
        slTextArea, slList:
          begin
            M := TMemo.Create(Self);
            M.Lines.Text := FieldVal;
            M.WordWrap := Fields[K].Kind = slTextArea;
            if Fields[K].Kind = slList then
              M.Height := ROW_H * 2.5
            else
              M.Height := ROW_H * 4;
            M.OnChangeTracking := CardFieldChange;
            Ctl := M;
          end;
      else
        begin
          E := TEdit.Create(Self);
          if Fields[K].Kind = slSecret then
          begin
            E.Password := True;
            if FieldVal = SlMask then
            begin
              E.TextPrompt := 'Saved. Leave empty to keep it';
              FieldVal := '';
            end;
          end;
          if Fields[K].Kind = slNum then
            E.FilterChar := '0123456789';
          E.Text := FieldVal;
          E.OnChangeTracking := CardFieldChange;
          if Fields[K].Wide then E.Width := 520 else E.Width := 260;
          Ctl := E;
        end;
      end;
      Ctl.Parent := Box;
      Ctl.Align := TAlignLayout.Top;
      if not (Ctl is TMemo) then
        Ctl.Height := ROW_H - 2;
      Ctl.Tag := I;
      Ctl.TagString := Fields[K].Key;
      Ctl.Hint := Fields[K].Caption;
      if Fields[K].Hint <> '' then
      begin
        L := NewLabel(Box, Fields[K].Hint, True);
        L.Align := TAlignLayout.Top;
        L.Position.Y := 10000;
        L.WordWrap := True;
        L.Height := LABEL_H;
        L.TagString := 'hint';
      end;
    end;
  end;
  Head := TLayout.Create(Self);
  Head.Parent := Self;
  Head.Align := TAlignLayout.Top;
  Head.Position.Y := 1E7;
  Head.Height := ROW_H;
  NewButton(Head, '+ Add a ' + Noun, 'A new ' + Noun + ', saved with the page', 160,
    CardAddClick).Align := TAlignLayout.Left;
  PaintTitles;
end;

procedure TSsListEditor.PaintTitles;
var
  I: Integer;
  O: TJSONObject;
  Card: TFmxObject;
  L: TLabel;
  T, Sub: string;

  procedure Walk(Obj: TFmxObject);
  var
    K: Integer;
  begin
    for K := 0 to Obj.ChildrenCount - 1 do
    begin
      if (Obj.Children[K] is TLabel) and (TLabel(Obj.Children[K]).TagString = 'title') then
      begin
        L := TLabel(Obj.Children[K]);
        O := Item(L.Tag);
        T := '';
        Sub := '';
        if O <> nil then
        begin
          if O.GetValue('name') is TJSONString then
            T := Trim(TJSONString(O.GetValue('name')).Value);
          if (FList = 'subagents') and (O.GetValue('model') is TJSONString) then
            Sub := TJSONString(O.GetValue('model')).Value
          else if (FList = 'channels') and (O.GetValue('kind') is TJSONString) then
            Sub := TJSONString(O.GetValue('kind')).Value;
        end;
        if T = '' then T := 'New ' + SlNoun(FList);
        if Sub <> '' then T := T + '   ' + Sub;
        L.Text := T;
      end
      else
        Walk(Obj.Children[K]);
    end;
  end;

begin
  for I := 0 to ChildrenCount - 1 do
  begin
    Card := Children[I];
    Walk(Card);
  end;
end;

procedure TSsListEditor.CardFieldChange(Sender: TObject);
var
  C: TFmxObject;
  O: TJSONObject;
  Key, S: string;
  Fields: TSlFields;
  F: TSlField;
  K, J: Integer;
  Vals, Caps: TSlStrings;
  A: TJSONArray;
  Lines: TStringList;
  N: Int64;
begin
  if FFilling then Exit;
  C := TFmxObject(Sender);
  O := Item(C.Tag);
  Key := C.TagString;
  if O = nil then Exit;
  Fields := SlFields(FList);
  F := Default(TSlField);
  for K := 0 to High(Fields) do
    if Fields[K].Key = Key then F := Fields[K];
  if F.Key = '' then Exit;
  O.RemovePair(Key).Free;
  case F.Kind of
    slSelect:
      begin
        SlSelectOptions(F, Vals, Caps);
        J := TComboBox(Sender).ItemIndex;
        if (J >= 0) and (J <= High(Vals)) then
          O.AddPair(Key, Vals[J])
        else
          O.AddPair(Key, '');
      end;
    slList:
      begin
        A := TJSONArray.Create;
        Lines := TStringList.Create;
        try
          Lines.Text := TMemo(Sender).Lines.Text;
          for J := 0 to Lines.Count - 1 do
            if Trim(Lines[J]) <> '' then
              A.Add(Trim(Lines[J]));
        finally
          Lines.Free;
        end;
        O.AddPair(Key, A);
      end;
    slTextArea:
      O.AddPair(Key, TMemo(Sender).Lines.Text.TrimRight);
    slNum:
      begin
        if not TryStrToInt64(Trim(TEdit(Sender).Text), N) then N := 0;
        O.AddPair(Key, TJSONNumber.Create(N));
      end;
    slSecret:
      begin
        S := TEdit(Sender).Text;
        { left empty: the saved one is kept (sent back masked) }
        if (S = '') and (BaseValue(C.Tag, Key) = SlMask) then
          S := SlMask;
        O.AddPair(Key, S);
      end;
    slModel:
      O.AddPair(Key, Trim(TComboEdit(Sender).Text));
  else
    O.AddPair(Key, TEdit(Sender).Text);
  end;
  PaintTitles;
  Changed;
end;

procedure TSsListEditor.CardRemoveClick(Sender: TObject);
var
  I: Integer;
begin
  I := TFmxObject(Sender).Tag;
  if (I < 0) or (I >= FItems.Count) then Exit;
  FItems.Remove(I).Free;
  Delete(FOrigins, I, 1);
  Rebuild;
  Changed;
end;

procedure TSsListEditor.CardAddClick(Sender: TObject);
var
  V: TJSONValue;
begin
  V := TJSONObject.ParseJSONValue(SlNewItem(FList));
  if not (V is TJSONObject) then
  begin
    V.Free;
    Exit;
  end;
  FItems.AddElement(V);
  FOrigins := FOrigins + [-1];
  Rebuild;
  Changed;
end;

{ ---- the reply sounds' preview ---- }

procedure TSsListEditor.BuildSounds;
var
  Row: TFlowLayout;
  I: Integer;
  B: TButton;
begin
  Row := TFlowLayout.Create(Self);
  Row.Parent := Self;
  Row.Align := TAlignLayout.Top;
  Row.Height := ROW_H;
  Row.HorizontalGap := GAP;
  Row.VerticalGap := GAP;
  Row.TagString := 'flow';
  for I := 0 to SlSoundKindCount - 1 do
  begin
    B := NewButton(Row, SlSoundCaption(SlSoundKinds[I]),
      'Hear the ' + SlSoundKinds[I] + ' sound, in the style chosen below', 92, SoundClick);
    B.TagString := SlSoundKinds[I];
  end;
end;

procedure TSsListEditor.SoundClick(Sender: TObject);
begin
  if Assigned(FOnPreview) then
    FOnPreview(TFmxObject(Sender).TagString);
end;

{ ---- heights ---- }

function HintHeight(L: TLabel; W: Single): Single;
var
  Chars: Single;
begin
  { an estimate that errs tall: the body font's average width }
  Chars := Max(Single(20), W / Max(Single(5), L.TextSettings.Font.Size * 0.55));
  Result := LABEL_H * Max(1, Ceil(Length(L.Text) / Chars));
end;

procedure TSsListEditor.FitTo(W: Single);
var
  Was: TNotifyEvent;
begin
  Was := FOnHeight;
  FOnHeight := nil;
  try
    FitWidth(W);
  finally
    FOnHeight := Was;
  end;
end;

procedure TSsListEditor.Fit;
begin
  FitWidth(Width);
end;

procedure TSsListEditor.FitWidth(W: Single);
var
  I, K, J: Integer;
  C, Box: TControl;
  H, BH, Old: Single;
begin
  if W < 120 then W := 120;
  FLastW := W;
  Old := Height;
  H := 0;
  for I := 0 to ChildrenCount - 1 do
  begin
    if not (Children[I] is TControl) then Continue;
    C := TControl(Children[I]);
    if C.TagString = 'card' then
    begin
      BH := C.Padding.Top + C.Padding.Bottom;
      for K := 0 to C.ChildrenCount - 1 do
        if (C.Children[K] is TControl) and (TControl(C.Children[K]).Align = TAlignLayout.Top) then
        begin
          Box := TControl(C.Children[K]);
          if Box.TagString = 'field' then
          begin
            Box.Height := 0;
            for J := 0 to Box.ChildrenCount - 1 do
              if Box.Children[J] is TControl then
              begin
                if (Box.Children[J] is TLabel) and (TLabel(Box.Children[J]).TagString = 'hint') then
                  TLabel(Box.Children[J]).Height := HintHeight(TLabel(Box.Children[J]),
                    W - C.Padding.Left - C.Padding.Right);
                Box.Height := Box.Height + TControl(Box.Children[J]).Height +
                  TControl(Box.Children[J]).Margins.Top + TControl(Box.Children[J]).Margins.Bottom;
              end;
          end;
          BH := BH + Box.Height + Box.Margins.Top + Box.Margins.Bottom;
        end;
      C.Height := BH;
    end
    else if C.TagString = 'flow' then
      { seven buttons in rows as wide as the editor }
      C.Height := Ceil(SlSoundKindCount / Max(1, Floor((W + GAP) / (92 + GAP)))) * (ROW_H + GAP + 0.0);
    H := H + C.Height + C.Margins.Top + C.Margins.Bottom;
  end;
  Height := Max(Single(ROW_H), H);
  if (Abs(Height - Old) > 0.5) and Assigned(FOnHeight) then
    FOnHeight(Self);
end;

procedure TSsListEditor.Resize;
begin
  inherited;
  if Abs(Width - FLastW) > 8 then
    Fit;
end;

end.
