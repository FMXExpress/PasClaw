(*
  PasClaw.Client.SettingsSchema - the config.json settings a client can show,
  and the logic of editing them, with no UI.

  The table is the web UI's SET_SECTIONS (src/pkg/gateway/webui.html), made
  into Pascal constants by scripts/gen-studio-settings.py: sections, their
  groups, and each field's config path, control, label, description,
  default, limits, unit and choices, plus how Studio shows it (drawn by its
  generic renderer, covered by one of its own cards, or a button to the page
  that edits it). make lint-studio-settings fails when the table falls
  behind the web's.

  What is here besides the table, so it can be tested without FireMonkey
  (make test-client-settings-schema):
    - reading a value out of config.json by its dotted path, as the text an
      editor shows (SsValueText), and the default when the file leaves the
      key out;
    - turning an editor's text back into JSON, refusing what the field
      cannot take (a number out of range, broken JSON) with the reason
      (SsTextToRaw);
    - TSsEdits: the fields that changed, merged into config.json as it is
      now with everything else left exactly as it was, ready for one
      PUT /v1/config;
    - the line a save answers with, from the gateway's applied_now and
      after_restart (SsSaveNote);
    - the settings search (SsFieldMatches).

  Studio talks to a gateway that may be on another machine, so all of this
  works on the JSON text the gateway's HTTP API sends and takes.
*)
unit PasClaw.Client.SettingsSchema;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes, PasClaw.JSON,
  PasClaw.Client.SettingsLists;   { the fallback chain, subagents, channels }

type
  { The control a field takes, as the web table's type names it. }
  TSsKind = (sfBool, sfNum, sfText, sfPath, sfUrl, sfSecret, sfSelect,
    sfModel, sfProvider, sfChannel, sfList, sfJson, sfHeaders, sfCards,
    sfFallbacks, sfAction);

  { How Studio shows it: drawn from this table, covered by one of Studio's
    own cards (Note says which), a row whose button opens the page that
    edits it (Target: tab:<Studio tab>, page:<Settings page>, web:<hash>),
    or a row with one of Studio's list editors (Card names which:
    fallbacks, subagents, channels, sounds -- PasClaw.Client.SettingsLists). }
  TSsWhere = (swGeneric, swSpecial, swLink, swEditor);

  TSsFlag = (sffMono, sffRequired, sffFloat);
  TSsFlags = set of TSsFlag;

  TSsSectionDef = record
    Id, Title, Page, Intro: string;
  end;

  TSsGroupDef = record
    Section: Integer;
    Title, Desc: string;
  end;

  TSsFieldDef = record
    Group: Integer;
    Path: string;
    Kind: TSsKind;
    Caption, Desc: string;
    Def: string;          { the default as JSON text; '' when there is none }
    MinV, MaxV: string;   { '' when unbounded }
    Units: string;
    Live: Integer;        { the web's live: 0 restart, 1 provider swap, 2 live, 3 MCP }
    Where: TSsWhere;
    Note: string;
    Target, Button: string;
    Card: string;         { swSpecial: the key Studio registers that card under }
    Paths: string;        { other keys it stands for, space-separated }
    Placeholder, Prov, NoneText: string;
    Flags: TSsFlags;
  end;

  TSsOptDef = record
    Field: Integer;
    Value, Caption: string;
  end;

  TSsStrings = array of string;

  TSsConfig = class;

  (* The fields a person has changed, by path, as editor text. Apply merges
     them into config.json as it is now: only these keys are written, every
     other key (one this table has no row for, a masked secret) goes back
     exactly as it came. *)
  TSsEdits = class
  private
    FPaths, FTexts: TStringList;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Put(const Path, Text: string);
    procedure Drop(const Path: string);
    procedure Clear;
    function Has(const Path: string): Boolean;
    function TextOf(const Path: string): string;
    function Count: Integer;
    function PathAt(I: Integer): string;
    { FileJSON: GET /v1/config?source=file as it is now. False, with Err,
      when it does not parse or an edit is refused (Err names the field). }
    function Apply(const FileJSON: string; out Merged, Err: string): Boolean;
    { A copy: what a save sends, taken when it starts, so the editors can
      go on changing this set while the save is on its way. Caller frees. }
    function Snapshot: TSsEdits;
    (* After Saved went through: drop each key it carried whose text here is
       still what it sent. A key changed again since (or one Saved did not
       carry) stays, as a change not saved yet. *)
    procedure Settle(Saved: TSsEdits);
    { After config.json is read again: drop the keys that are no longer a
      change from what it says. }
    procedure Prune(Config: TSsConfig);
  end;

  (* config.json as GET /v1/config?source=file sent it, parsed once, for a
     client that keeps no JSON of its own (Studio, whose JSON library's
     names would clash with PasClaw.JSON's). *)
  TSsConfig = class
  private
    FRoot: TJsonObject;
    FText: string;
  public
    destructor Destroy; override;
    { False (and empty) when Text is not a JSON object }
    function Load(const Text: string): Boolean;
    function Loaded: Boolean;
    property Text: string read FText;
    function ValueText(Idx: Integer): string;
    function Changed(Idx: Integer; const AText: string): Boolean;
    function Raw(const Path: string): string;
    (* The Key of each object in the array at ArrayPath, in order: the
       providers' names for a provider choice, the channels' for a channel. *)
    function Names(const ArrayPath, Key: string): TSsStrings;
  end;

{$I PasClaw.Client.SettingsSchema.inc}

function SsFindField(const Path: string): Integer;
function SsFindSection(const Id: string): Integer;
function SsSectionOfField(Idx: Integer): Integer;
procedure SsOptions(Idx: Integer; out Values, Captions: TSsStrings);

{ The value at a dotted path as JSON text, '' when the file leaves it out. }
function SsGetRaw(Root: TJsonObject; const Path: string): string;
{ Writes Raw (JSON text) at a dotted path, making the objects on the way;
  Raw = '' takes the key out. }
procedure SsSetRaw(Root: TJsonObject; const Path, Raw: string);

{ The text an editor shows for a field: the file's value, else the default.
  bool: 'true'/'false'; a list: one item per line (#10). }
function SsValueText(Root: TJsonObject; Idx: Integer): string;
function SsRawToText(Idx: Integer; const Raw: string): string;
{ The editor text as JSON; False with the reason when the field cannot take
  it. Raw = '' means take the key out (an emptied JSON block). }
function SsTextToRaw(Idx: Integer; const Text: string; out Raw, Err: string): Boolean;
{ Text differs from what the file (or the default) says. }
function SsChanged(Root: TJsonObject; Idx: Integer; const Text: string): Boolean;

(* A field's refusal in words: "<Caption> must be <Why>", or, for a Why
   that SsTextToRaw marks with "!" (a list's own sentence),
   "<Caption>: <sentence>". *)
function SsRefusal(Idx: Integer; const Why: string): string;

{ The line a PUT /v1/config's answer comes to: what applied now and what
  waits for a restart, by label. }
function SsSaveNote(const ResponseJSON: string): string;
{ A label for a dotted path: the field's, else the path itself. }
function SsLabelOf(const Path: string): string;

{ The line under the Save buttons. Saving wins; then an error note (a save
  that failed: its reason, with the changes kept for another try); then
  the changes not saved yet; else Note (the last save's answer). }
function SsPendingText(Edits: TSsEdits): string;
function SsBarText(Busy: Boolean; Edits: TSsEdits; const Note: string;
  NoteIsError: Boolean): string;

{ The keys of Studio's own cards (TSsFieldDef.Card) that hold a field
  matching Query: a search keeps them in view. Empty for an empty Query. }
function SsCardsForQuery(const Query: string): TSsStrings;

{ The settings search: every word of Query is in the field's label,
  description, path, group or section title (any case). }
function SsFieldMatches(Idx: Integer; const Query: string): Boolean;

implementation

const
  SS_LF = #10;

function SsFindField(const Path: string): Integer;
var
  I: Integer;
begin
  for I := 0 to SS_FIELD_COUNT - 1 do
    if SS_FIELDS[I].Path = Path then
      Exit(I);
  Result := -1;
end;

function SsFindSection(const Id: string): Integer;
var
  I: Integer;
begin
  for I := 0 to SS_SECTION_COUNT - 1 do
    if SS_SECTIONS[I].Id = Id then
      Exit(I);
  Result := -1;
end;

function SsSectionOfField(Idx: Integer): Integer;
begin
  Result := SS_GROUPS[SS_FIELDS[Idx].Group].Section;
end;

procedure SsOptions(Idx: Integer; out Values, Captions: TSsStrings);
var
  I, N: Integer;
begin
  N := 0;
  Values := nil;
  Captions := nil;
  for I := 0 to SS_OPT_COUNT - 1 do
    if SS_OPTS[I].Field = Idx then
    begin
      SetLength(Values, N + 1);
      SetLength(Captions, N + 1);
      Values[N] := SS_OPTS[I].Value;
      Captions[N] := SS_OPTS[I].Caption;
      Inc(N);
    end;
end;

function SplitPath(const Path: string): TSsStrings;
var
  P, N: Integer;
  S: string;
begin
  Result := nil;
  S := Path;
  N := 0;
  repeat
    P := Pos('.', S);
    SetLength(Result, N + 1);
    if P = 0 then
    begin
      Result[N] := S;
      S := '';
    end
    else
    begin
      Result[N] := Copy(S, 1, P - 1);
      Delete(S, 1, P);
    end;
    Inc(N);
  until (P = 0);
end;

function SsGetRaw(Root: TJsonObject; const Path: string): string;
var
  Parts: TSsStrings;
  O, Next: TJsonObject;
  I: Integer;
begin
  Result := '';
  if Root = nil then
    Exit;
  Parts := SplitPath(Path);
  O := Root;
  try
    for I := 0 to High(Parts) - 1 do
    begin
      Next := O.ChildObject(Parts[I]);
      if O <> Root then
        O.Free;
      O := Next;
      if O = nil then
        Exit;
    end;
    Result := O.GetRaw(Parts[High(Parts)], '');
  finally
    if (O <> nil) and (O <> Root) then
      O.Free;
  end;
end;

procedure SsSetRaw(Root: TJsonObject; const Path, Raw: string);
var
  Parts: TSsStrings;
  O, Next, Fresh: TJsonObject;
  I: Integer;
begin
  if Root = nil then
    Exit;
  Parts := SplitPath(Path);
  O := Root;
  try
    for I := 0 to High(Parts) - 1 do
    begin
      Next := O.ChildObject(Parts[I]);
      if Next = nil then
      begin
        { nothing to take out under a key that is not there }
        if Raw = '' then
          Exit;
        Fresh := TJsonObject.Create;
        O.PutObject(Parts[I], Fresh);
        Next := O.ChildObject(Parts[I]);
      end;
      if O <> Root then
        O.Free;
      O := Next;
    end;
    if Raw = '' then
      O.Remove(Parts[High(Parts)])
    else
      O.PutRaw(Parts[High(Parts)], Raw);
  finally
    if (O <> nil) and (O <> Root) then
      O.Free;
  end;
end;

function Invariant: TFormatSettings;
begin
  {$IFDEF FPC}
  Result := DefaultFormatSettings;
  {$ELSE}
  Result := TFormatSettings.Invariant;
  {$ENDIF}
  Result.DecimalSeparator := '.';
  Result.ThousandSeparator := #0;
end;

function NumText(const Raw: string): string;
{ '1568', '0.25' -- whatever the JSON library wrote (1.5E+000) }
var
  D: Double;
begin
  Result := Trim(Raw);
  if TryStrToFloat(Result, D, Invariant) then
  begin
    if (Frac(D) = 0) and (Abs(D) < 1E15) then
      Result := IntToStr(Trunc(D))
    else
      Result := FloatToStr(D, Invariant);
  end;
end;

function IsStringRaw(const Raw: string): Boolean;
begin
  Result := (Length(Raw) >= 2) and (Raw[1] = '"');
end;

function StringOfRaw(const Raw: string): string;
{ the string a JSON string literal holds }
var
  O: TJsonObject;
begin
  Result := Raw;
  O := JsonTryParse('{"v":' + Raw + '}');
  if O <> nil then
    try
      Result := O.GetStr('v', Raw);
    finally
      O.Free;
    end;
end;

function SsRawToText(Idx: Integer; const Raw: string): string;
var
  A: TJsonArray;
  I: Integer;
  T: string;
begin
  Result := '';
  if Raw = '' then
    Exit;
  case SS_FIELDS[Idx].Kind of
    sfBool:
      if Trim(Raw) = 'true' then Result := 'true' else Result := 'false';
    sfNum:
      Result := NumText(Raw);
    sfList:
      begin
        A := JsonTryParseArray(Raw);
        if A = nil then
          Exit;
        try
          for I := 0 to A.Count - 1 do
          begin
            T := A.ItemRaw(I, '');
            if IsStringRaw(T) then T := StringOfRaw(T);
            if Result <> '' then Result := Result + SS_LF;
            Result := Result + T;
          end;
        finally
          A.Free;
        end;
      end;
    sfJson, sfHeaders, sfCards, sfFallbacks, sfAction:
      Result := Raw;
  else
    if IsStringRaw(Raw) then
      Result := StringOfRaw(Raw)
    else if Trim(Raw) = 'null' then
      Result := ''
    else
      Result := Raw;
  end;
end;

function SsValueText(Root: TJsonObject; Idx: Integer): string;
var
  Raw: string;
begin
  { the chain is two keys, fallbacks and fallback_models, as one text }
  if SS_FIELDS[Idx].Kind = sfFallbacks then
    Exit(SlFallbacksText(Root));
  Raw := SsGetRaw(Root, SS_FIELDS[Idx].Path);
  if Raw = '' then
    Raw := SS_FIELDS[Idx].Def;
  Result := SsRawToText(Idx, Raw);
end;

function Lines(const Text: string): TStringList;
{ one trimmed, non-empty line per item }
var
  S, L: string;
  P: Integer;
begin
  Result := TStringList.Create;
  S := StringReplace(Text, #13, '', [rfReplaceAll]);
  while S <> '' do
  begin
    P := Pos(SS_LF, S);
    if P = 0 then
    begin
      L := S;
      S := '';
    end
    else
    begin
      L := Copy(S, 1, P - 1);
      Delete(S, 1, P);
    end;
    L := Trim(L);
    if L <> '' then
      Result.Add(L);
  end;
end;

function JsonText(const Text: string; out Raw: string): Boolean;
{ Text as JSON (an object or an array), re-serialised }
var
  O: TJsonObject;
  A: TJsonArray;
begin
  Raw := '';
  O := JsonTryParse(Text);
  if O <> nil then
  begin
    Raw := O.ToJSON;
    O.Free;
    Exit(True);
  end;
  A := JsonTryParseArray(Text);
  if A <> nil then
  begin
    Raw := A.ToJSON;
    A.Free;
    Exit(True);
  end;
  Result := False;
end;

function SsTextToRaw(Idx: Integer; const Text: string; out Raw, Err: string): Boolean;
var
  F: TSsFieldDef;
  T, Why: string;
  D, Lim: Double;
  L: TStringList;
  I: Integer;
begin
  F := SS_FIELDS[Idx];
  Raw := '';
  Err := '';
  T := Trim(Text);
  Result := False;
  case F.Kind of
    sfBool:
      if SameText(T, 'true') then Raw := 'true' else Raw := 'false';
    sfNum:
      begin
        if not TryStrToFloat(T, D, Invariant) then
        begin
          Err := 'a number';
          Exit;
        end;
        if (not (sffFloat in F.Flags)) and (Frac(D) <> 0) then
        begin
          Err := 'a whole number';
          Exit;
        end;
        if (F.MinV <> '') and TryStrToFloat(F.MinV, Lim, Invariant) and (D < Lim) then
        begin
          Err := 'at least ' + F.MinV;
          Exit;
        end;
        if (F.MaxV <> '') and TryStrToFloat(F.MaxV, Lim, Invariant) and (D > Lim) then
        begin
          Err := 'at most ' + F.MaxV;
          Exit;
        end;
        Raw := NumText(FloatToStr(D, Invariant));
      end;
    sfList:
      begin
        L := Lines(Text);
        try
          Raw := '[';
          for I := 0 to L.Count - 1 do
          begin
            if I > 0 then Raw := Raw + ',';
            Raw := Raw + '"' + JsonEscape(L[I]) + '"';
          end;
          Raw := Raw + ']';
        finally
          L.Free;
        end;
      end;
    sfJson, sfHeaders:
      begin
        if T = '' then
          Exit(True);    { taken out: PasClaw's built-in default }
        if not JsonText(T, Raw) then
        begin
          Err := 'valid JSON';
          Exit;
        end;
        if (F.Kind = sfHeaders) and (Raw <> '') and (Raw[1] <> '{') then
        begin
          Err := 'a JSON object of header names and values';
          Exit;
        end;
      end;
    sfCards:
      begin
        (* a list Studio edits itself (swEditor): the editor's JSON array.
           Its own checks (a name for each entry, ...) are the editor's;
           here only that it is an array. *)
        if F.Where <> swEditor then
        begin
          Err := 'edited on its own page';
          Exit;
        end;
        if (T = '') or (T[1] <> '[') or not JsonText(T, Raw) then
        begin
          Err := 'a JSON list';
          Exit;
        end;
      end;
    sfFallbacks:
      begin
        if (T = '') or (T[1] <> '{') or not JsonText(T, Raw) then
        begin
          Err := 'a JSON object of fallbacks and fallback_models';
          Exit;
        end;
        Why := SlCheckFallbacks(T);
        if Why <> '' then
        begin
          Err := '!' + Why;
          Exit;
        end;
      end;
    sfAction:
      begin
        Err := 'edited on its own page';
        Exit;
      end;
  else
    begin
      if (sffRequired in F.Flags) and (T = '') then
      begin
        Err := 'filled in';
        Exit;
      end;
      { the text as typed: a voice name's spaces are its own }
      Raw := '"' + JsonEscape(Text) + '"';
    end;
  end;
  Result := True;
end;

function SsRefusal(Idx: Integer; const Why: string): string;
var
  Cap: string;
begin
  if (Idx >= 0) and (Idx < SS_FIELD_COUNT) then Cap := SS_FIELDS[Idx].Caption else Cap := 'A setting';
  if (Why <> '') and (Why[1] = '!') then
    Result := Cap + ': ' + Copy(Why, 2, MaxInt)
  else
    Result := Cap + ' must be ' + Why;
end;

function SsChanged(Root: TJsonObject; Idx: Integer; const Text: string): Boolean;
var
  Was, A, B, Err: string;
begin
  Was := SsValueText(Root, Idx);
  if Text = Was then
    Exit(False);
  { the same value written another way (1 / 1.0, a reflowed JSON block) }
  if SsTextToRaw(Idx, Text, A, Err) and SsTextToRaw(Idx, Was, B, Err) then
    Result := A <> B
  else
    Result := True;
end;

{ ---- TSsEdits ---- }

constructor TSsEdits.Create;
begin
  inherited Create;
  FPaths := TStringList.Create;
  FTexts := TStringList.Create;
end;

destructor TSsEdits.Destroy;
begin
  FPaths.Free;
  FTexts.Free;
  inherited;
end;

procedure TSsEdits.Put(const Path, Text: string);
var
  I: Integer;
begin
  I := FPaths.IndexOf(Path);
  if I >= 0 then
    FTexts[I] := Text
  else
  begin
    FPaths.Add(Path);
    FTexts.Add(Text);
  end;
end;

procedure TSsEdits.Drop(const Path: string);
var
  I: Integer;
begin
  I := FPaths.IndexOf(Path);
  if I >= 0 then
  begin
    FPaths.Delete(I);
    FTexts.Delete(I);
  end;
end;

procedure TSsEdits.Clear;
begin
  FPaths.Clear;
  FTexts.Clear;
end;

function TSsEdits.Has(const Path: string): Boolean;
begin
  Result := FPaths.IndexOf(Path) >= 0;
end;

function TSsEdits.TextOf(const Path: string): string;
var
  I: Integer;
begin
  I := FPaths.IndexOf(Path);
  if I >= 0 then Result := FTexts[I] else Result := '';
end;

function TSsEdits.Count: Integer;
begin
  Result := FPaths.Count;
end;

function TSsEdits.PathAt(I: Integer): string;
begin
  Result := FPaths[I];
end;

function TSsEdits.Apply(const FileJSON: string; out Merged, Err: string): Boolean;
var
  Root: TJsonObject;
  I, Idx: Integer;
  Raw, Why: string;
begin
  Merged := '';
  Err := '';
  Result := False;
  Root := JsonTryParse(FileJSON);
  if Root = nil then
  begin
    Err := 'the gateway''s config.json did not come back as a JSON object';
    Exit;
  end;
  try
    for I := 0 to FPaths.Count - 1 do
    begin
      Idx := SsFindField(FPaths[I]);
      if Idx < 0 then
        Continue;
      if not SsTextToRaw(Idx, FTexts[I], Raw, Why) then
      begin
        Err := SsRefusal(Idx, Why);
        Exit;
      end;
      { changed back to what the file says: leave the key alone, so a key
        at its default stays out of the file }
      if not SsChanged(Root, Idx, FTexts[I]) then
        Continue;
      if SS_FIELDS[Idx].Kind = sfFallbacks then
        SlFallbacksApply(Root, FTexts[I])
      else
        SsSetRaw(Root, FPaths[I], Raw);
    end;
    Merged := Root.ToJSON;
    Result := True;
  finally
    Root.Free;
  end;
end;

function TSsEdits.Snapshot: TSsEdits;
var
  I: Integer;
begin
  Result := TSsEdits.Create;
  for I := 0 to FPaths.Count - 1 do
    Result.Put(FPaths[I], FTexts[I]);
end;

procedure TSsEdits.Settle(Saved: TSsEdits);
var
  I: Integer;
  P: string;
begin
  if Saved = nil then
    Exit;
  for I := 0 to Saved.Count - 1 do
  begin
    P := Saved.PathAt(I);
    if Has(P) and (TextOf(P) = Saved.TextOf(P)) then
      Drop(P);
  end;
end;

procedure TSsEdits.Prune(Config: TSsConfig);
var
  I, Idx: Integer;
begin
  if (Config = nil) or not Config.Loaded then
    Exit;
  for I := FPaths.Count - 1 downto 0 do
  begin
    Idx := SsFindField(FPaths[I]);
    if (Idx < 0) or not Config.Changed(Idx, FTexts[I]) then
    begin
      FPaths.Delete(I);
      FTexts.Delete(I);
    end;
  end;
end;

{ ---- the line under Save ---- }

function SsPendingText(Edits: TSsEdits): string;
var
  N, I: Integer;
  Names: string;
begin
  Result := '';
  if Edits = nil then
    Exit;
  N := Edits.Count;
  if N = 0 then
    Exit;
  Names := '';
  for I := 0 to N - 1 do
  begin
    if I = 6 then
    begin
      Names := Names + ' and ' + IntToStr(N - 6) + ' more';
      Break;
    end;
    if Names <> '' then Names := Names + ', ';
    Names := Names + SsLabelOf(Edits.PathAt(I));
  end;
  if N = 1 then
    Result := 'Not saved yet: ' + Names + '.'
  else
    Result := IntToStr(N) + ' changes not saved yet: ' + Names + '.';
end;

function SsBarText(Busy: Boolean; Edits: TSsEdits; const Note: string;
  NoteIsError: Boolean): string;
var
  N: Integer;
begin
  N := 0;
  if Edits <> nil then
    N := Edits.Count;
  if Busy then
    Result := 'Saving...'
  else if NoteIsError and (Note <> '') then
  begin
    Result := Note;
    if N = 1 then
      Result := Result + ' The change is kept: Save to try again.'
    else if N > 1 then
      Result := Result + ' The ' + IntToStr(N) + ' changes are kept: Save to try again.';
  end
  else if N > 0 then
    Result := SsPendingText(Edits)
  else
    Result := Note;
end;

function SsCardsForQuery(const Query: string): TSsStrings;
var
  I, J, N: Integer;
  Seen: Boolean;
begin
  Result := nil;
  if Trim(Query) = '' then
    Exit;
  N := 0;
  for I := 0 to SS_FIELD_COUNT - 1 do
    if (SS_FIELDS[I].Where = swSpecial) and (SS_FIELDS[I].Card <> '') and
      SsFieldMatches(I, Query) then
    begin
      Seen := False;
      for J := 0 to N - 1 do
        if Result[J] = SS_FIELDS[I].Card then
          Seen := True;
      if Seen then
        Continue;
      SetLength(Result, N + 1);
      Result[N] := SS_FIELDS[I].Card;
      Inc(N);
    end;
end;

{ ---- TSsConfig ---- }

destructor TSsConfig.Destroy;
begin
  FRoot.Free;
  inherited;
end;

function TSsConfig.Load(const Text: string): Boolean;
begin
  FreeAndNil(FRoot);
  FText := '';
  FRoot := JsonTryParse(Text);
  Result := FRoot <> nil;
  if Result then
    FText := Text;
end;

function TSsConfig.Loaded: Boolean;
begin
  Result := FRoot <> nil;
end;

function TSsConfig.ValueText(Idx: Integer): string;
begin
  Result := SsValueText(FRoot, Idx);
end;

function TSsConfig.Changed(Idx: Integer; const AText: string): Boolean;
begin
  Result := SsChanged(FRoot, Idx, AText);
end;

function TSsConfig.Raw(const Path: string): string;
begin
  Result := SsGetRaw(FRoot, Path);
end;

function TSsConfig.Names(const ArrayPath, Key: string): TSsStrings;
var
  A: TJsonArray;
  O: TJsonObject;
  I, N: Integer;
  S: string;
begin
  Result := nil;
  A := JsonTryParseArray(SsGetRaw(FRoot, ArrayPath));
  if A = nil then
    Exit;
  try
    N := 0;
    for I := 0 to A.Count - 1 do
    begin
      O := A.ItemObject(I);
      if O = nil then
        Continue;
      try
        S := O.GetStr(Key, '');
      finally
        O.Free;
      end;
      if S = '' then
        Continue;
      SetLength(Result, N + 1);
      Result[N] := S;
      Inc(N);
    end;
  finally
    A.Free;
  end;
end;

{ ---- the answer to a save ---- }

function SsLabelOf(const Path: string): string;
var
  I: Integer;
begin
  I := SsFindField(Path);
  if I >= 0 then
    Exit(SS_FIELDS[I].Caption);
  { a key under a field's block (sounds.on_reply under sounds) }
  for I := 0 to SS_FIELD_COUNT - 1 do
    if Pos(SS_FIELDS[I].Path + '.', Path) = 1 then
      Exit(SS_FIELDS[I].Caption);
  Result := Path;
end;

function LabelList(A: TJsonArray): string;
var
  I: Integer;
  L: TStringList;
  S: string;
begin
  Result := '';
  if A = nil then
    Exit;
  L := TStringList.Create;
  try
    for I := 0 to A.Count - 1 do
    begin
      S := SsLabelOf(A.ItemStr(I, ''));
      if (S <> '') and (L.IndexOf(S) < 0) then
        L.Add(S);
    end;
    for I := 0 to L.Count - 1 do
    begin
      if I > 0 then Result := Result + ', ';
      Result := Result + L[I];
    end;
  finally
    L.Free;
  end;
end;

function SsSaveNote(const ResponseJSON: string): string;
var
  O: TJsonObject;
  Now_, Later: TJsonArray;
  SNow, SLater: string;
begin
  O := JsonTryParse(ResponseJSON);
  if O = nil then
    Exit('Saved.');
  try
    Now_ := O.ChildArray('applied_now');
    Later := O.ChildArray('after_restart');
    try
      if (Now_ = nil) and (Later = nil) then
      begin
        { an older gateway: its own note }
        if O.GetStr('note', '') <> '' then
          Exit('Saved: ' + O.GetStr('note', ''));
        Exit('Saved.');
      end;
      SNow := LabelList(Now_);
      SLater := LabelList(Later);
      if (SNow = '') and (SLater = '') then
        Result := 'Saved; nothing changed in config.json.'
      else if SLater = '' then
        Result := 'Saved and applied now: ' + SNow + '.'
      else if SNow = '' then
        Result := 'Saved. After the gateway restarts: ' + SLater + '.'
      else
        Result := 'Saved. Applied now: ' + SNow + '. After the gateway restarts: ' +
          SLater + '.';
    finally
      Now_.Free;
      Later.Free;
    end;
  finally
    O.Free;
  end;
end;

{ ---- search ---- }

function SsFieldMatches(Idx: Integer; const Query: string): Boolean;
var
  Hay, Q, W: string;
  P: Integer;
  F: TSsFieldDef;
begin
  Q := LowerCase(Trim(Query));
  if Q = '' then
    Exit(True);
  F := SS_FIELDS[Idx];
  Hay := LowerCase(F.Caption + ' ' + F.Desc + ' ' + F.Path + ' ' + F.Paths + ' ' +
    SS_GROUPS[F.Group].Title + ' ' + SS_SECTIONS[SS_GROUPS[F.Group].Section].Title);
  Result := True;
  while Q <> '' do
  begin
    P := Pos(' ', Q);
    if P = 0 then
    begin
      W := Q;
      Q := '';
    end
    else
    begin
      W := Copy(Q, 1, P - 1);
      Delete(Q, 1, P);
    end;
    if (W <> '') and (Pos(W, Hay) = 0) then
      Exit(False);
  end;
end;

end.
