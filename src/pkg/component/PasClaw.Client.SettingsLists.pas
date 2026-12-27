(*
  PasClaw.Client.SettingsLists - the Settings lists Studio edits on its own
  pages rather than in the web UI: the fallback chain, the named subagents
  and the channels, and the reply sounds' preview. No UI here (Studio's
  editors are studio/PasclawSettingsLists.pas); tested under Free Pascal
  (make test-client-settings-schema).

  The web UI's Settings (webui.html) is the reference:
    - fallbackControl: fallbacks + fallback_models, one row per step, a
      provider and a model. "Choose a provider for every fallback." An
      empty chain takes "fallbacks" out of the file when it was not there;
      fallback_models is written only when a model is set or the file
      already had it;
    - SET_CARDS.subagents and SET_CARDS.channels: the fields, labels and
      lines below them (SlFields), and keyError: a new or renamed entry
      needs a name no other entry has, and a renamed one cannot keep a
      saved (masked) secret -- the gateway matches a masked secret back to
      its value by the name, so the secret would be lost;
    - SOUND_KINDS and SOUND_SAMPLES: the preview buttons, and the words
      Droid chatters for each.

  An editor's text is JSON: the array for a list of cards, and
  {"fallbacks":[...],"fallback_models":[...]} for the chain, so the edit
  rides PasClaw.Client.SettingsSchema's TSsEdits like any other field.
*)
unit PasClaw.Client.SettingsLists;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, PasClaw.JSON;

const
  (* what GET /v1/config shows for a saved secret (PasClaw.Config's
     MaskedSecretPlaceholder), written by code point so that the source
     stays ASCII *)
  {$IFDEF FPC}
  SlMask = #$E2#$80#$A2#$E2#$80#$A2#$E2#$80#$A2;
  {$ELSE}
  SlMask = #$2022#$2022#$2022;
  {$ENDIF}

  SlSoundKindCount = 7;
  SlSoundKinds: array[0..SlSoundKindCount - 1] of string =
    ('yes', 'no', 'done', 'error', 'question', 'warning', 'background');

type
  TSlFieldKind = (slText, slSelect, slSecret, slModel, slTextArea, slList, slNum);

  TSlField = record
    Key: string;
    Kind: TSlFieldKind;
    Caption, Hint: string;
    Required, Mono, Wide: Boolean;
    Def: string;               { JSON text of the default, '' for none }
    Opts: string;              { slSelect: value=caption pairs, #10 between }
    AddCaption: string;        { slList: the add button's words }
  end;
  TSlFields = array of TSlField;

  TSlStrings = array of string;

{ the fields of a list ('subagents' or 'channels'), in the web's order }
function SlFields(const List: string): TSlFields;
{ what one of the list's entries is called ("subagent", "channel") }
function SlNoun(const List: string): string;
{ the key an entry is matched by ('name') }
function SlKeyField(const List: string): string;
{ a new entry, as the web's newItem makes it }
function SlNewItem(const List: string): string;
{ an entry's second line on its card: a subagent's model, a channel's kind }
function SlSubOf(const List: string; Item: TJsonObject): string;
procedure SlSelectOptions(const F: TSlField; out Values, Captions: TSlStrings);

(* The first problem with a list as the editor has it, '' for none.
   ItemsJSON is the array now; Origins[i] is the index in BaseJSON (the
   file's array) item i came from, -1 for a new one. The web's keyError,
   for every entry, and its required fields. *)
function SlCheckList(const List, ItemsJSON: string; const Origins: array of Integer;
  const BaseJSON: string): string;

{ the chain's editor text from the file }
function SlFallbacksText(Root: TJsonObject): string;
{ the chain's text from rows: Providers[i], Models[i] }
function SlFallbacksFrom(const Providers, Models: array of string): string;
procedure SlFallbacksRows(const Text: string; out Providers, Models: TSlStrings);
{ '' or "Choose a provider for every fallback." }
function SlCheckFallbacks(const Text: string): string;
(* Text written into Root the web's way: "fallbacks" taken out when the
   chain is empty and the file did not have it, "fallback_models" only when
   a model is set or the file had it. *)
procedure SlFallbacksApply(Root: TJsonObject; const Text: string);

{ the words Droid chatters for a sound's preview (SOUND_SAMPLES) }
function SlSoundSample(const Kind: string): string;
{ a sound's button: "needs you" for question, else its name }
function SlSoundCaption(const Kind: string): string;

implementation

function F(const Key: string; Kind: TSlFieldKind; const Caption, Hint: string;
  Required, Mono, Wide: Boolean; const Def: string = ''; const Opts: string = '';
  const AddCaption: string = ''): TSlField;
begin
  Result.Key := Key;
  Result.Kind := Kind;
  Result.Caption := Caption;
  Result.Hint := Hint;
  Result.Required := Required;
  Result.Mono := Mono;
  Result.Wide := Wide;
  Result.Def := Def;
  Result.Opts := Opts;
  Result.AddCaption := AddCaption;
end;

const
  { SET_CHANNEL_KINDS }
  ChannelKinds = 'discord=Discord webhook'#10'slack=Slack webhook'#10'teams=Teams webhook'#10 +
    'webhook=Generic webhook'#10'line=LINE'#10'whatsapp=WhatsApp';

function SlFields(const List: string): TSlFields;
begin
  Result := nil;
  if List = 'subagents' then
    Result := [
      F('name', slText, 'Name', 'What spawn calls it.', True, True, False),
      F('model', slModel, 'Model', 'Blank uses the parent''s model.', False, False, False, '""'),
      F('description', slText, 'Description', 'One line the agent picks it by.', False, False, True),
      F('system_prompt', slTextArea, 'System prompt', '', False, False, True),
      F('tools', slList, 'Tools', 'Tool names it may call. Empty: none.', False, True, False,
        '[]', '', 'Add a tool'),
      F('max_iterations', slNum, 'Iteration cap', '0 means the default (4).', False, False, False, '0')]
  else if List = 'channels' then
    Result := [
      F('name', slText, 'Name', 'The name the model posts to.', True, True, False),
      F('kind', slSelect, 'Kind', '', False, False, False, '', ChannelKinds),
      F('target', slSecret, 'Target', 'Webhook URL, LINE user id or WhatsApp number.', False, False, True)];
end;

function SlNoun(const List: string): string;
begin
  if List = 'subagents' then Result := 'subagent'
  else if List = 'channels' then Result := 'channel'
  else Result := 'entry';
end;

function SlKeyField(const List: string): string;
begin
  Result := 'name';
end;

function SlNewItem(const List: string): string;
begin
  if List = 'subagents' then
    Result := '{"name":"","description":"","system_prompt":""}'
  else if List = 'channels' then
    Result := '{"name":"","kind":"discord","target":""}'
  else
    Result := '{}';
end;

function SlSubOf(const List: string; Item: TJsonObject): string;
begin
  Result := '';
  if Item = nil then
    Exit;
  if List = 'subagents' then
    Result := Item.GetStr('model', '')
  else if List = 'channels' then
    Result := Item.GetStr('kind', '');
end;

procedure SlSelectOptions(const F: TSlField; out Values, Captions: TSlStrings);
var
  L: TStringList;
  I, P: Integer;
begin
  Values := nil;
  Captions := nil;
  L := TStringList.Create;
  try
    L.Text := F.Opts;
    SetLength(Values, L.Count);
    SetLength(Captions, L.Count);
    for I := 0 to L.Count - 1 do
    begin
      P := Pos('=', L[I]);
      Values[I] := Copy(L[I], 1, P - 1);
      Captions[I] := Copy(L[I], P + 1, MaxInt);
    end;
  finally
    L.Free;
  end;
end;

function KeyOf(O: TJsonObject; const Key: string): string;
begin
  if O = nil then Result := '' else Result := Trim(O.GetStr(Key, ''));
end;

function SlCheckList(const List, ItemsJSON: string; const Origins: array of Integer;
  const BaseJSON: string): string;
var
  Items, Base: TJsonArray;
  It, Other, Orig: TJsonObject;
  Fields: TSlFields;
  I, J, K, Oi: Integer;
  Key, KeyName, Noun, Name: string;
  Renamed: Boolean;
begin
  Result := '';
  Items := JsonTryParseArray(ItemsJSON);
  if Items = nil then
    Exit('the list did not come out as JSON');
  Base := JsonTryParseArray(BaseJSON);
  Fields := SlFields(List);
  KeyName := SlKeyField(List);
  Noun := SlNoun(List);
  try
    for I := 0 to Items.Count - 1 do
    begin
      It := Items.ItemObject(I);
      if It = nil then
        Continue;
      Orig := nil;
      try
        Oi := -1;
        if I <= High(Origins) then
          Oi := Origins[I];
        if (Base <> nil) and (Oi >= 0) and (Oi < Base.Count) then
          Orig := Base.ItemObject(Oi);
        Key := KeyOf(It, KeyName);
        Name := Key;
        if Name = '' then Name := 'new ' + Noun;
        Renamed := (Orig <> nil) and (Orig.GetStr(KeyName, '') <> It.GetStr(KeyName, ''));
        if (Orig = nil) or Renamed then
        begin
          if Key = '' then
            Exit('Give the ' + Noun + ' a name.');
          for J := 0 to Items.Count - 1 do
            if J <> I then
            begin
              Other := Items.ItemObject(J);
              try
                if KeyOf(Other, KeyName) = Key then
                  Exit('Another ' + Noun + ' is already called "' + Key + '".');
              finally
                Other.Free;
              end;
            end;
          if Renamed then
            for K := 0 to High(Fields) do
              if (Fields[K].Kind = slSecret) and (It.GetStr(Fields[K].Key, '') = SlMask) then
                Exit('The saved ' + LowerCase(Fields[K].Caption) + ' belongs to "' +
                  Orig.GetStr(KeyName, '') + '". Enter it again to rename, or keep the old name.');
        end;
        for K := 0 to High(Fields) do
          if Fields[K].Required and (Fields[K].Key <> KeyName) and
             (Trim(It.GetStr(Fields[K].Key, '')) = '') then
            Exit(Name + ': fill in ' + LowerCase(Fields[K].Caption) + '.');
      finally
        Orig.Free;
        It.Free;
      end;
    end;
  finally
    Items.Free;
    Base.Free;
  end;
end;

{ ---- the fallback chain ---- }

function StrArray(const A: array of string): string;
var
  I: Integer;
begin
  Result := '[';
  for I := 0 to High(A) do
  begin
    if I > 0 then Result := Result + ',';
    Result := Result + '"' + JsonEscape(A[I]) + '"';
  end;
  Result := Result + ']';
end;

function ReadStrs(A: TJsonArray): TSlStrings;
var
  I: Integer;
begin
  Result := nil;
  if A = nil then
    Exit;
  SetLength(Result, A.Count);
  for I := 0 to A.Count - 1 do
    Result[I] := A.ItemStr(I, '');
end;

function SlFallbacksFrom(const Providers, Models: array of string): string;
var
  M: TSlStrings;
  I: Integer;
begin
  SetLength(M, Length(Providers));
  for I := 0 to High(Providers) do
    if I <= High(Models) then M[I] := Models[I] else M[I] := '';
  Result := '{"fallbacks":' + StrArray(Providers) + ',"fallback_models":' + StrArray(M) + '}';
end;

function SlFallbacksText(Root: TJsonObject): string;
var
  P, M: TSlStrings;
  A: TJsonArray;
begin
  P := nil;
  M := nil;
  if Root <> nil then
  begin
    A := Root.ChildArray('fallbacks');
    try
      P := ReadStrs(A);
    finally
      A.Free;
    end;
    A := Root.ChildArray('fallback_models');
    try
      M := ReadStrs(A);
    finally
      A.Free;
    end;
  end;
  Result := SlFallbacksFrom(P, M);
end;

procedure SlFallbacksRows(const Text: string; out Providers, Models: TSlStrings);
var
  O: TJsonObject;
  A: TJsonArray;
  I: Integer;
  M: TSlStrings;
begin
  Providers := nil;
  Models := nil;
  O := JsonTryParse(Text);
  if O = nil then
    Exit;
  try
    A := O.ChildArray('fallbacks');
    try
      Providers := ReadStrs(A);
    finally
      A.Free;
    end;
    A := O.ChildArray('fallback_models');
    try
      M := ReadStrs(A);
    finally
      A.Free;
    end;
  finally
    O.Free;
  end;
  SetLength(Models, Length(Providers));
  for I := 0 to High(Providers) do
    if I <= High(M) then Models[I] := M[I] else Models[I] := '';
end;

function SlCheckFallbacks(const Text: string): string;
var
  P, M: TSlStrings;
  I: Integer;
  O: TJsonObject;
begin
  Result := '';
  O := JsonTryParse(Text);
  if O = nil then
    Exit('the chain did not come out as JSON');
  O.Free;
  SlFallbacksRows(Text, P, M);
  for I := 0 to High(P) do
    if Trim(P[I]) = '' then
      Exit('Choose a provider for every fallback.');
end;

procedure SlFallbacksApply(Root: TJsonObject; const Text: string);
var
  P, M: TSlStrings;
  I: Integer;
  AnyModel: Boolean;
begin
  if Root = nil then
    Exit;
  SlFallbacksRows(Text, P, M);
  if (Length(P) = 0) and not Root.Has('fallbacks') then
    { nothing, and nothing was there }
  else
    Root.PutRaw('fallbacks', StrArray(P));
  AnyModel := False;
  for I := 0 to High(M) do
    if M[I] <> '' then
      AnyModel := True;
  if AnyModel or Root.Has('fallback_models') then
    Root.PutRaw('fallback_models', StrArray(M))
  else
    Root.Remove('fallback_models');
end;

{ ---- the reply sounds' preview ---- }

function SlSoundSample(const Kind: string): string;
begin
  if Kind = 'yes' then Result := 'Yes, it''s done.'
  else if Kind = 'no' then Result := 'No, that file does not exist.'
  else if Kind = 'done' then Result := 'All done, the tests passed.'
  else if Kind = 'error' then Result := 'The build failed.'
  else if Kind = 'question' then Result := 'Should I push it?'
  else if Kind = 'warning' then Result := 'Note that it needs a restart.'
  else if Kind = 'background' then Result := 'The background job is finished.'
  else Result := '';
end;

function SlSoundCaption(const Kind: string): string;
begin
  if Kind = 'question' then Result := 'needs you' else Result := Kind;
end;

end.
