unit PasclawMcpForm;
(*
  PasclawMcpForm - the MCP tab's Tool and Result pages without FMX, so FPC
  can compile and test them (make test-studio-mcp-presets). Studio draws
  what this unit decides.

    - A small JSON reader and writer of its own (TMjNode), so key order,
      numbers as written and \u escapes come out the same under both
      compilers; JsonPrettyText for what the Raw JSON box shows.
    - The tool form: a tool's input schema as a tree of fields (TSfForm,
      TSfField). Text, numbers, whole numbers, a switch, a choice for an
      enum, a group for a nested object (any depth up to SF_MAX_DEPTH), a
      list for an array whose items are added and removed one at a time
      (scalars or objects alike), a choice of shapes for a oneOf/anyOf,
      and JSON text for what is deeper or has no shape.
      $ref (#/...) and allOf are folded in; a oneOf/anyOf with one branch
      that is not null (a nullable type) is that branch; one whose
      branches are all constants is an enum of them; otherwise it is a
      variant, its branches named by title, then type. Defaults are shown,
      not sent: as the web's tool forms, only what is set goes out, except
      that a required field left empty sends its default.
      ToJson checks the form (required, numbers, whole numbers, minimum
      and maximum, lengths, item counts, JSON text) and says what is
      wrong where; LoadJson takes the Raw JSON back into the fields, and
      keys the schema doesn't name are kept and sent again.
    - The result: a tools/call answer as blocks to draw, as the web's tool
      view unwraps an MCP result -- text (JSON text shown as JSON), a
      picture, audio, a resource, a link, structured content -- with
      isError and a JSON-RPC error marked as errors.
    - The sign-in words for a server that signs in with OAuth.
*)

{$IFDEF FPC}{$MODE DELPHI}{$H+}{$ENDIF}

interface

uses
  {$IFDEF FPC}SysUtils, Classes{$ELSE}System.SysUtils, System.Classes{$ENDIF};

const
  SF_MAX_DEPTH = 5;

type
  TMjKind = (mjNull, mjBool, mjNumber, mjString, mjArray, mjObject);

  TMjNode = class
  public
    Kind: TMjKind;
    Str: string;               { a string's value; a number as written; true/false }
    Keys: array of string;     { an object's, beside Items }
    Items: array of TMjNode;
    constructor Create(AKind: TMjKind; const AStr: string = '');
    destructor Destroy; override;
    function Count: Integer;
    function IndexOf(const Key: string): Integer;
    function Get(const Key: string): TMjNode;
    function GetStr(const Key: string; const Default: string = ''): string;
    function GetNum(const Key: string; out V: Double): Boolean;
    procedure Add(const Key: string; Node: TMjNode);
    procedure AddItem(Node: TMjNode);
    procedure Remove(const Key: string);
    function Clone: TMjNode;
    function ToJson: string;
    function Pretty(Indent: Integer = 0): string;
  end;

function MjParse(const S: string): TMjNode;   { nil when S is not one JSON value }
function MjQuote(const S: string): string;
function JsonPrettyText(const S: string): string;   { S itself when not JSON }
function JsonNumberText(const S: string; out Norm: string; out V: Double): Boolean;

type
  TSfKind = (fkText, fkNumber, fkInteger, fkBool, fkEnum, fkObject, fkArray,
    fkVariant, fkJson);

  TSfForm = class;

  TSfField = class
  public
    Form: TSfForm;
    Parent: TSfField;
    Key: string;               { '' for an array's item }
    Index: Integer;            { an item's place in its array }
    Kind: TSfKind;
    Title: string;
    Description: string;
    Required: Boolean;
    DefaultJson: string;       { '' for none }
    EnumJson: array of string; { each choice as JSON }
    EnumLabels: array of string;
    HasMin, HasMax: Boolean;
    Minimum, Maximum: Double;
    MinLength, MaxLength, MinItems, MaxItems: Integer;   { -1: none }
    Long: Boolean;             { a box of lines rather than one }
    Depth: Integer;
    SchemaJson: string;        { this field's schema, folded }
    ItemSchemaJson: string;    { an array's items' }
    Variants: array of string; { a variant's branches }
    VariantLabels: array of string;
    VariantIndex: Integer;
    { what is in it }
    Text: string;              { text, a number as typed, JSON text }
    IsSet: Boolean;
    Checked: Boolean;
    EnumIndex: Integer;        { -1: not set }
    Children: array of TSfField;
    ExtraJson: string;         { an object's members the schema doesn't name }
    Problem: string;           { from the last ToJson }
    destructor Destroy; override;
    function Path: string;
    function LabelText: string;   { the title, and * when required }
    function DefaultText: string; { the default as a person reads it }
    function KindName: string;
  end;

  TSfForm = class
  private
    FRoot: TMjNode;            { the tool's schema, for $ref }
    FSchemaText: string;
    function Eff(P: TMjNode; Depth: Integer): TMjNode;
    function Resolve(const Ref: string): TMjNode;
    function BuildField(const Key: string; S: TMjNode; Req: Boolean;
      Depth: Integer; AParent: TSfField): TSfField;
    procedure BuildChildren(F: TSfField; S: TMjNode);
    procedure LoadNode(F: TSfField; N: TMjNode);
    function Emit(F: TSfField; Problems: TStrings; out Json: string): Boolean;
    procedure Fail(F: TSfField; Problems: TStrings; const Msg: string);
  public
    Root: TSfField;            { nil when the schema has no properties }
    constructor Create(const SchemaText: string);
    destructor Destroy; override;
    function HasFields: Boolean;
    procedure Reset;
    (* Fills the fields from JSON text; False with Problem when it is not an
       object. The fields are rebuilt: an array gets its items back. *)
    function LoadJson(const ArgsText: string; out Problem: string): Boolean;
    (* The arguments as JSON, as far as they can be told; Problems gets
       each "path: what is wrong", and every field its Problem. *)
    function ToJson(Problems: TStrings): string;
    function Valid: Boolean;
    procedure SetText(F: TSfField; const S: string);
    procedure SetChecked(F: TSfField; B: Boolean);
    procedure SetEnum(F: TSfField; Index: Integer);
    function AddItem(F: TSfField): TSfField;
    procedure RemoveItem(F: TSfField; Index: Integer);
    procedure SelectVariant(F: TSfField; Index: Integer);
    function FieldCount: Integer;   { every field, nested ones too }
  end;

(* The tool's schema from what GET /v1/mcp/tools gave: the object itself,
   or one under inputSchema, parameters or schema. *)
function McpToolSchemaText(const S: string): string;

type
  TMcpBlockKind = (mbText, mbJson, mbImage, mbAudio, mbResource, mbLink,
    mbStructured, mbError, mbOther);

  TMcpBlock = record
    Kind: TMcpBlockKind;
    Title: string;
    Text: string;
    MimeType: string;
    Data: string;              { base64, a picture's or audio's }
    Uri: string;
    Raw: string;               { the block as JSON, pretty }
  end;
  TMcpBlocks = array of TMcpBlock;

  TMcpResultView = record
    IsError: Boolean;
    Headline: string;
    Blocks: TMcpBlocks;
  end;

function McpResultView(const ResponseText: string; HttpStatus: Integer): TMcpResultView;
function McpBlockCopyText(const B: TMcpBlock): string;
function McpResultCopyText(const V: TMcpResultView): string;
(* A link Studio opens in the browser: http and https only. *)
function McpLinkOpenable(const Uri: string): Boolean;
(* image/png and the like, or '' for a type that is not a picture's. *)
function McpImageMime(const Mime: string): string;
function McpBase64Size(const Data: string): Int64;
function McpSizeText(Bytes: Int64): string;

(* Sign-in, from GET /v1/mcp's needs_auth, sign_in and sign_in_error:
   the pill's words ('' when there is nothing to say) and the note. *)
function McpSignInLabel(const State: string; NeedsAuth: Boolean;
  const SignIn: string): string;
function McpSignInNote(const Name, State: string; NeedsAuth: Boolean;
  const SignIn, SignInError: string): string;
function McpSignInWanted(const State: string; NeedsAuth: Boolean): Boolean;
(* What Refresh did when it asked the gateway to take up config.json. *)
function McpApplyStatusText(Status: Integer; const Error: string): string;
(* The tool list narrowed by a search: name or description. *)
function McpToolMatches(const Name, Description, Query: string): Boolean;

implementation

{ ---------------------------------------------------------------- JSON -- }

constructor TMjNode.Create(AKind: TMjKind; const AStr: string);
begin
  inherited Create;
  Kind := AKind;
  Str := AStr;
end;

destructor TMjNode.Destroy;
var
  i: Integer;
begin
  for i := 0 to High(Items) do
    Items[i].Free;
  inherited Destroy;
end;

function TMjNode.Count: Integer;
begin
  Result := Length(Items);
end;

function TMjNode.IndexOf(const Key: string): Integer;
var
  i: Integer;
begin
  if Kind = mjObject then
    for i := 0 to High(Keys) do
      if Keys[i] = Key then
        Exit(i);
  Result := -1;
end;

function TMjNode.Get(const Key: string): TMjNode;
var
  i: Integer;
begin
  i := IndexOf(Key);
  if i < 0 then
    Result := nil
  else
    Result := Items[i];
end;

function TMjNode.GetStr(const Key, Default: string): string;
var
  N: TMjNode;
begin
  N := Get(Key);
  if (N <> nil) and (N.Kind = mjString) then
    Result := N.Str
  else
    Result := Default;
end;

function TMjNode.GetNum(const Key: string; out V: Double): Boolean;
var
  N: TMjNode;
  Norm: string;
begin
  V := 0;
  N := Get(Key);
  Result := (N <> nil) and (N.Kind = mjNumber) and JsonNumberText(N.Str, Norm, V);
end;

procedure TMjNode.Add(const Key: string; Node: TMjNode);
var
  i: Integer;
begin
  i := IndexOf(Key);
  if i >= 0 then
  begin
    Items[i].Free;
    Items[i] := Node;
    Exit;
  end;
  SetLength(Keys, Length(Keys) + 1);
  Keys[High(Keys)] := Key;
  SetLength(Items, Length(Items) + 1);
  Items[High(Items)] := Node;
end;

procedure TMjNode.AddItem(Node: TMjNode);
begin
  SetLength(Items, Length(Items) + 1);
  Items[High(Items)] := Node;
end;

procedure TMjNode.Remove(const Key: string);
var
  i, j: Integer;
begin
  i := IndexOf(Key);
  if i < 0 then
    Exit;
  Items[i].Free;
  for j := i to High(Items) - 1 do
  begin
    Items[j] := Items[j + 1];
    Keys[j] := Keys[j + 1];
  end;
  SetLength(Items, Length(Items) - 1);
  SetLength(Keys, Length(Keys) - 1);
end;

function TMjNode.Clone: TMjNode;
var
  i: Integer;
begin
  Result := TMjNode.Create(Kind, Str);
  SetLength(Result.Keys, Length(Keys));
  for i := 0 to High(Keys) do
    Result.Keys[i] := Keys[i];
  SetLength(Result.Items, Length(Items));
  for i := 0 to High(Items) do
    Result.Items[i] := Items[i].Clone;
end;

function MjQuote(const S: string): string;
var
  i: Integer;
  C: Char;
  SB: TStringBuilder;
begin
  SB := TStringBuilder.Create;
  try
    SB.Append('"');
    for i := 1 to Length(S) do
    begin
      C := S[i];
      if C = '"' then SB.Append('\"')
      else if C = '\' then SB.Append('\\')
      else if C = #8 then SB.Append('\b')
      else if C = #9 then SB.Append('\t')
      else if C = #10 then SB.Append('\n')
      else if C = #12 then SB.Append('\f')
      else if C = #13 then SB.Append('\r')
      else if Ord(C) < 32 then SB.Append('\u' + IntToHex(Ord(C), 4))
      else SB.Append(C);
    end;
    SB.Append('"');
    Result := SB.ToString;
  finally
    SB.Free;
  end;
end;

function TMjNode.ToJson: string;
var
  i: Integer;
begin
  case Kind of
    mjNull: Result := 'null';
    mjBool, mjNumber: Result := Str;
    mjString: Result := MjQuote(Str);
    mjArray:
      begin
        Result := '[';
        for i := 0 to High(Items) do
        begin
          if i > 0 then Result := Result + ',';
          Result := Result + Items[i].ToJson;
        end;
        Result := Result + ']';
      end;
  else
    begin
      Result := '{';
      for i := 0 to High(Items) do
      begin
        if i > 0 then Result := Result + ',';
        Result := Result + MjQuote(Keys[i]) + ':' + Items[i].ToJson;
      end;
      Result := Result + '}';
    end;
  end;
end;

function TMjNode.Pretty(Indent: Integer): string;
var
  i: Integer;
  Pad, Pad2: string;
begin
  if ((Kind <> mjArray) and (Kind <> mjObject)) or (Length(Items) = 0) then
    Exit(ToJson);
  Pad := StringOfChar(' ', Indent);
  Pad2 := StringOfChar(' ', Indent + 2);
  if Kind = mjArray then
    Result := '['
  else
    Result := '{';
  for i := 0 to High(Items) do
  begin
    if i > 0 then
      Result := Result + ',';
    Result := Result + #10 + Pad2;
    if Kind = mjObject then
      Result := Result + MjQuote(Keys[i]) + ': ';
    Result := Result + Items[i].Pretty(Indent + 2);
  end;
  Result := Result + #10 + Pad;
  if Kind = mjArray then
    Result := Result + ']'
  else
    Result := Result + '}';
end;

type
  TMjParser = record
    S: string;
    P: Integer;
  end;

procedure SkipWs(var R: TMjParser);
begin
  while (R.P <= Length(R.S)) and CharInSet(R.S[R.P], [' ', #9, #10, #13]) do
    Inc(R.P);
end;

function CodePointText(Cp: Cardinal): string;
begin
{$IFDEF FPC}
  if Cp < $80 then
    Result := Chr(Cp)
  else if Cp < $800 then
    Result := Chr($C0 or (Cp shr 6)) + Chr($80 or (Cp and $3F))
  else if Cp < $10000 then
    Result := Chr($E0 or (Cp shr 12)) + Chr($80 or ((Cp shr 6) and $3F)) +
      Chr($80 or (Cp and $3F))
  else
    Result := Chr($F0 or (Cp shr 18)) + Chr($80 or ((Cp shr 12) and $3F)) +
      Chr($80 or ((Cp shr 6) and $3F)) + Chr($80 or (Cp and $3F));
{$ELSE}
  if Cp < $10000 then
    Result := Char(Cp)
  else
    Result := Char($D800 + ((Cp - $10000) shr 10)) +
      Char($DC00 + ((Cp - $10000) and $3FF));
{$ENDIF}
end;

function Hex4(var R: TMjParser; out V: Cardinal): Boolean;
var
  i: Integer;
  C: Char;
begin
  V := 0;
  Result := False;
  if R.P + 3 > Length(R.S) then
    Exit;
  for i := 0 to 3 do
  begin
    C := R.S[R.P + i];
    if CharInSet(C, ['0'..'9']) then V := V * 16 + Cardinal(Ord(C) - Ord('0'))
    else if CharInSet(C, ['a'..'f']) then V := V * 16 + Cardinal(Ord(C) - Ord('a') + 10)
    else if CharInSet(C, ['A'..'F']) then V := V * 16 + Cardinal(Ord(C) - Ord('A') + 10)
    else Exit;
  end;
  Inc(R.P, 4);
  Result := True;
end;

function ParseString(var R: TMjParser; out Value: string): Boolean;
var
  C: Char;
  Cp, Lo: Cardinal;
  SB: TStringBuilder;
begin
  Result := False;
  Value := '';
  Inc(R.P);   { the quote }
  SB := TStringBuilder.Create;
  try
    while R.P <= Length(R.S) do
    begin
      C := R.S[R.P];
      if C = '"' then
      begin
        Inc(R.P);
        Value := SB.ToString;
        Exit(True);
      end;
      if Ord(C) < 32 then
        Exit;
      if C <> '\' then
      begin
        SB.Append(C);
        Inc(R.P);
        Continue;
      end;
      Inc(R.P);
      if R.P > Length(R.S) then
        Exit;
      C := R.S[R.P];
      Inc(R.P);
      case C of
        '"': SB.Append('"');
        '\': SB.Append('\');
        '/': SB.Append('/');
        'b': SB.Append(#8);
        'f': SB.Append(#12);
        'n': SB.Append(#10);
        'r': SB.Append(#13);
        't': SB.Append(#9);
        'u':
          begin
            if not Hex4(R, Cp) then
              Exit;
            if (Cp >= $D800) and (Cp < $DC00) and (R.P + 1 <= Length(R.S)) and
              (R.S[R.P] = '\') and (R.S[R.P + 1] = 'u') then
            begin
              Inc(R.P, 2);
              if not Hex4(R, Lo) then
                Exit;
              if (Lo >= $DC00) and (Lo < $E000) then
                Cp := $10000 + ((Cp - $D800) shl 10) + (Lo - $DC00)
              else
              begin
                SB.Append(CodePointText($FFFD));
                Cp := Lo;
              end;
            end;
            SB.Append(CodePointText(Cp));
          end;
      else
        Exit;
      end;
    end;
  finally
    SB.Free;
  end;
end;

function StrictNumber(const S: string): Boolean;
{ JSON's own number: a minus, digits with no leading zero, a fraction, an exponent }
var
  i, n: Integer;
begin
  Result := False;
  n := Length(S);
  i := 1;
  if (i <= n) and (S[i] = '-') then Inc(i);
  if i > n then Exit;
  if S[i] = '0' then
    Inc(i)
  else if CharInSet(S[i], ['1'..'9']) then
    while (i <= n) and CharInSet(S[i], ['0'..'9']) do Inc(i)
  else
    Exit;
  if (i <= n) and (S[i] = '.') then
  begin
    Inc(i);
    if (i > n) or not CharInSet(S[i], ['0'..'9']) then Exit;
    while (i <= n) and CharInSet(S[i], ['0'..'9']) do Inc(i);
  end;
  if (i <= n) and CharInSet(S[i], ['e', 'E']) then
  begin
    Inc(i);
    if (i <= n) and CharInSet(S[i], ['+', '-']) then Inc(i);
    if (i > n) or not CharInSet(S[i], ['0'..'9']) then Exit;
    while (i <= n) and CharInSet(S[i], ['0'..'9']) do Inc(i);
  end;
  Result := i > n;
end;

function ParseValue(var R: TMjParser; Depth: Integer): TMjNode;
var
  C: Char;
  Key, Value: string;
  Child: TMjNode;
  Start: Integer;
begin
  Result := nil;
  SkipWs(R);
  if (R.P > Length(R.S)) or (Depth > 200) then
    Exit;
  C := R.S[R.P];
  if C = '{' then
  begin
    Inc(R.P);
    Result := TMjNode.Create(mjObject);
    SkipWs(R);
    if (R.P <= Length(R.S)) and (R.S[R.P] = '}') then
    begin
      Inc(R.P);
      Exit;
    end;
    repeat
      SkipWs(R);
      if (R.P > Length(R.S)) or (R.S[R.P] <> '"') or not ParseString(R, Key) then
      begin
        FreeAndNil(Result);
        Exit;
      end;
      SkipWs(R);
      if (R.P > Length(R.S)) or (R.S[R.P] <> ':') then
      begin
        FreeAndNil(Result);
        Exit;
      end;
      Inc(R.P);
      Child := ParseValue(R, Depth + 1);
      if Child = nil then
      begin
        FreeAndNil(Result);
        Exit;
      end;
      Result.Add(Key, Child);
      SkipWs(R);
      if R.P > Length(R.S) then
      begin
        FreeAndNil(Result);
        Exit;
      end;
      C := R.S[R.P];
      Inc(R.P);
      if C = '}' then
        Exit;
      if C <> ',' then
      begin
        FreeAndNil(Result);
        Exit;
      end;
    until False;
  end;
  if C = '[' then
  begin
    Inc(R.P);
    Result := TMjNode.Create(mjArray);
    SkipWs(R);
    if (R.P <= Length(R.S)) and (R.S[R.P] = ']') then
    begin
      Inc(R.P);
      Exit;
    end;
    repeat
      Child := ParseValue(R, Depth + 1);
      if Child = nil then
      begin
        FreeAndNil(Result);
        Exit;
      end;
      Result.AddItem(Child);
      SkipWs(R);
      if R.P > Length(R.S) then
      begin
        FreeAndNil(Result);
        Exit;
      end;
      C := R.S[R.P];
      Inc(R.P);
      if C = ']' then
        Exit;
      if C <> ',' then
      begin
        FreeAndNil(Result);
        Exit;
      end;
    until False;
  end;
  if C = '"' then
  begin
    if ParseString(R, Value) then
      Result := TMjNode.Create(mjString, Value);
    Exit;
  end;
  if Copy(R.S, R.P, 4) = 'true' then
  begin
    Inc(R.P, 4);
    Exit(TMjNode.Create(mjBool, 'true'));
  end;
  if Copy(R.S, R.P, 5) = 'false' then
  begin
    Inc(R.P, 5);
    Exit(TMjNode.Create(mjBool, 'false'));
  end;
  if Copy(R.S, R.P, 4) = 'null' then
  begin
    Inc(R.P, 4);
    Exit(TMjNode.Create(mjNull));
  end;
  Start := R.P;
  while (R.P <= Length(R.S)) and CharInSet(R.S[R.P], ['0'..'9', '-', '+', '.', 'e', 'E']) do
    Inc(R.P);
  Value := Copy(R.S, Start, R.P - Start);
  if StrictNumber(Value) then
    Result := TMjNode.Create(mjNumber, Value);
end;

function MjParse(const S: string): TMjNode;
var
  R: TMjParser;
begin
  R.S := S;
  R.P := 1;
  Result := ParseValue(R, 0);
  if Result = nil then
    Exit;
  SkipWs(R);
  if R.P <= Length(R.S) then
    FreeAndNil(Result);
end;

function JsonPrettyText(const S: string): string;
var
  N: TMjNode;
begin
  N := MjParse(S);
  if N = nil then
    Exit(S);
  try
    Result := N.Pretty(0);
  finally
    N.Free;
  end;
end;

function JsonNumberText(const S: string; out Norm: string; out V: Double): Boolean;
(* A number as a person may type it: an optional sign, digits with an
   optional point, an optional exponent ("+1", ".5", "2." too). Norm is the
   same number as JSON writes it. *)
var
  i, n: Integer;
  T, IntPart, FracPart, ExpPart, Sign: string;
  FS: TFormatSettings;
  SawDigit: Boolean;
begin
  Result := False;
  Norm := '';
  V := 0;
  T := Trim(S);
  n := Length(T);
  if n = 0 then
    Exit;
  i := 1;
  Sign := '';
  if CharInSet(T[1], ['+', '-']) then
  begin
    if T[1] = '-' then
      Sign := '-';
    Inc(i);
  end;
  IntPart := '';
  while (i <= n) and CharInSet(T[i], ['0'..'9']) do
  begin
    IntPart := IntPart + T[i];
    Inc(i);
  end;
  FracPart := '';
  SawDigit := IntPart <> '';
  if (i <= n) and (T[i] = '.') then
  begin
    Inc(i);
    while (i <= n) and CharInSet(T[i], ['0'..'9']) do
    begin
      FracPart := FracPart + T[i];
      Inc(i);
    end;
    SawDigit := SawDigit or (FracPart <> '');
  end;
  if not SawDigit then
    Exit;
  ExpPart := '';
  if (i <= n) and CharInSet(T[i], ['e', 'E']) then
  begin
    Inc(i);
    if (i <= n) and CharInSet(T[i], ['+', '-']) then
    begin
      if T[i] = '-' then
        ExpPart := '-';
      Inc(i);
    end;
    if (i > n) or not CharInSet(T[i], ['0'..'9']) then
      Exit;
    while (i <= n) and CharInSet(T[i], ['0'..'9']) do
    begin
      ExpPart := ExpPart + T[i];
      Inc(i);
    end;
    ExpPart := 'e' + ExpPart;
  end;
  if i <= n then
    Exit;
  { no leading zeros in JSON: 007 is 7 }
  while (Length(IntPart) > 1) and (IntPart[1] = '0') do
    Delete(IntPart, 1, 1);
  if IntPart = '' then
    IntPart := '0';
  Norm := Sign + IntPart;
  if FracPart <> '' then
    Norm := Norm + '.' + FracPart;
  Norm := Norm + ExpPart;
  FS := FormatSettings;
  FS.DecimalSeparator := '.';
  FS.ThousandSeparator := ',';
  Result := TryStrToFloat(StringReplace(Norm, 'e', 'E', []), V, FS);
end;

{ ----------------------------------------------------------- the form -- }

const
  LONG_WORDS: array[0..12] of string = ('prompt', 'text', 'content', 'body',
    'message', 'instruction', 'system', 'markdown', 'template', 'script',
    'code', 'caption', 'description');
  SCHEMA_KEYS: array[0..3] of string = ('inputSchema', 'input_schema',
    'parameters', 'schema');

function LongName(const Key: string): Boolean;
var
  i: Integer;
  L: string;
begin
  L := LowerCase(Key);
  for i := 0 to High(LONG_WORDS) do
    if Pos(LONG_WORDS[i], L) > 0 then
      Exit(True);
  Result := False;
end;

function NumText(V: Double): string;
var
  FS: TFormatSettings;
begin
  FS := FormatSettings;
  FS.DecimalSeparator := '.';
  if (Frac(V) = 0) and (Abs(V) < 1e15) then
    Result := IntToStr(Trunc(V))
  else
    Result := FloatToStr(V, FS);
end;

function McpToolSchemaText(const S: string): string;
var
  N, Q: TMjNode;
  i: Integer;
begin
  N := MjParse(S);
  if N = nil then
    Exit('{}');
  try
    if N.Kind <> mjObject then
      Exit('{}');
    if N.Get('properties') = nil then
      for i := 0 to High(SCHEMA_KEYS) do
      begin
        Q := N.Get(SCHEMA_KEYS[i]);
        if (Q <> nil) and (Q.Kind = mjObject) then
          Exit(Q.ToJson);
      end;
    Result := N.ToJson;
  finally
    N.Free;
  end;
end;

destructor TSfField.Destroy;
var
  i: Integer;
begin
  for i := 0 to High(Children) do
    Children[i].Free;
  inherited Destroy;
end;

function TSfField.Path: string;
begin
  if Parent = nil then
    Exit('');
  if Parent.Kind = fkVariant then
    Exit(Parent.Path);
  if Parent.Kind = fkArray then
    Result := Parent.Path + '[' + IntToStr(Index) + ']'
  else if Parent.Path = '' then
    Result := Key
  else
    Result := Parent.Path + '.' + Key;
end;

function TSfField.LabelText: string;
begin
  if (Parent <> nil) and (Parent.Kind = fkArray) then
    Result := 'Item ' + IntToStr(Index + 1)
  else
    Result := Title;
  if Required then
    Result := Result + ' *';
end;

function TSfField.DefaultText: string;
var
  N: TMjNode;
begin
  Result := '';
  if DefaultJson = '' then
    Exit;
  N := MjParse(DefaultJson);
  if N = nil then
    Exit(DefaultJson);
  try
    if N.Kind = mjString then
      Result := N.Str
    else
      Result := N.ToJson;
  finally
    N.Free;
  end;
end;

function TSfField.KindName: string;
const
  NAMES: array[TSfKind] of string = ('text', 'number', 'integer', 'boolean',
    'enum', 'object', 'array', 'variant', 'json');
begin
  Result := NAMES[Kind];
end;

constructor TSfForm.Create(const SchemaText: string);
begin
  inherited Create;
  FSchemaText := McpToolSchemaText(SchemaText);
  FRoot := MjParse(FSchemaText);
  if (FRoot <> nil) and (FRoot.Kind <> mjObject) then
    FreeAndNil(FRoot);
  Reset;
end;

destructor TSfForm.Destroy;
begin
  Root.Free;
  FRoot.Free;
  inherited Destroy;
end;

procedure TSfForm.Reset;
var
  E, P: TMjNode;
begin
  FreeAndNil(Root);
  if FRoot = nil then
    Exit;
  E := Eff(FRoot, 0);
  try
    P := E.Get('properties');
    if (P = nil) or (P.Kind <> mjObject) or (P.Count = 0) then
      Exit;
    Root := TSfField.Create;
    Root.Form := Self;
    Root.Kind := fkObject;
    Root.Required := True;
    Root.IsSet := True;
    Root.SchemaJson := E.ToJson;
    Root.MinLength := -1; Root.MaxLength := -1;
    Root.MinItems := -1; Root.MaxItems := -1;
    Root.EnumIndex := -1;
    Root.VariantIndex := -1;
    BuildChildren(Root, E);
  finally
    E.Free;
  end;
end;

function TSfForm.HasFields: Boolean;
begin
  Result := (Root <> nil) and (Length(Root.Children) > 0);
end;

function TSfForm.Resolve(const Ref: string): TMjNode;
var
  Parts: TStringList;
  i: Integer;
  Seg: string;
begin
  Result := nil;
  if FRoot = nil then
    Exit;
  if Ref = '#' then
    Exit(FRoot);
  if Copy(Ref, 1, 2) <> '#/' then
    Exit;
  Parts := TStringList.Create;
  try
    Parts.StrictDelimiter := True;
    Parts.Delimiter := '/';
    Parts.DelimitedText := Copy(Ref, 3, MaxInt);
    Result := FRoot;
    for i := 0 to Parts.Count - 1 do
    begin
      Seg := StringReplace(StringReplace(Parts[i], '~1', '/', [rfReplaceAll]),
        '~0', '~', [rfReplaceAll]);
      if (Result = nil) or (Result.Kind <> mjObject) then
        Exit(nil);
      Result := Result.Get(Seg);
    end;
    if (Result <> nil) and (Result.Kind <> mjObject) then
      Result := nil;
  finally
    Parts.Free;
  end;
end;

function IsNullSchema(N: TMjNode): Boolean;
var
  T: TMjNode;
begin
  Result := False;
  if (N = nil) or (N.Kind <> mjObject) then
    Exit;
  T := N.Get('type');
  Result := (T <> nil) and (T.Kind = mjString) and (T.Str = 'null');
end;

procedure Overlay(Dest, Src: TMjNode; Replace: Boolean);
var
  i: Integer;
begin
  for i := 0 to High(Src.Keys) do
    if Replace or (Dest.IndexOf(Src.Keys[i]) < 0) then
      Dest.Add(Src.Keys[i], Src.Items[i].Clone);
end;

procedure MergeRequired(Q, Req: TMjNode);
var
  j, k: Integer;
  Have: Boolean;
  Dest: TMjNode;
begin
  if (Req = nil) or (Req.Kind <> mjArray) then
    Exit;
  Dest := Q.Get('required');
  if (Dest = nil) or (Dest.Kind <> mjArray) then
  begin
    Dest := TMjNode.Create(mjArray);
    Q.Add('required', Dest);
  end;
  for j := 0 to Req.Count - 1 do
  begin
    Have := False;
    for k := 0 to Dest.Count - 1 do
      if Dest.Items[k].Str = Req.Items[j].Str then
        Have := True;
    if not Have then
      Dest.AddItem(Req.Items[j].Clone);
  end;
end;

function TSfForm.Eff(P: TMjNode; Depth: Integer): TMjNode;
(* P with $ref, allOf and a one-branch (or all-constant) oneOf/anyOf
   folded in; its own keys win. A new node: the caller frees it. *)
var
  Alts, Arr, Base, E, Q, Props, T, EnumArr, Dest: TMjNode;
  i, j, w: Integer;
  K2: string;
  AllConst: Boolean;
begin
  if (P = nil) or (P.Kind <> mjObject) then
    Exit(TMjNode.Create(mjObject));
  Q := P.Clone;
  if Depth > 8 then
    Exit(Q);
  T := Q.Get('$ref');
  if (T <> nil) and (T.Kind = mjString) then
  begin
    Base := Resolve(T.Str);
    Q.Remove('$ref');
    if (Base <> nil) and (Base <> P) then
    begin
      E := Eff(Base, Depth + 1);
      Overlay(E, Q, True);
      Q.Free;
      Q := E;
    end;
  end;
  Arr := Q.Get('allOf');
  if (Arr <> nil) and (Arr.Kind = mjArray) then
  begin
    Arr := Arr.Clone;
    Q.Remove('allOf');
    try
      for i := 0 to Arr.Count - 1 do
      begin
        E := Eff(Arr.Items[i], Depth + 1);
        try
          Props := E.Get('properties');
          if (Props <> nil) and (Props.Kind = mjObject) then
          begin
            Dest := Q.Get('properties');
            if (Dest = nil) or (Dest.Kind <> mjObject) then
            begin
              Dest := TMjNode.Create(mjObject);
              Q.Add('properties', Dest);
            end;
            Overlay(Dest, Props, False);
          end;
          MergeRequired(Q, E.Get('required'));
          E.Remove('properties');
          E.Remove('required');
          Overlay(Q, E, False);
        finally
          E.Free;
        end;
      end;
    finally
      Arr.Free;
    end;
  end;
  for w := 0 to 1 do
  begin
    if w = 0 then K2 := 'anyOf' else K2 := 'oneOf';
    Arr := Q.Get(K2);
    if (Arr = nil) or (Arr.Kind <> mjArray) then
      Continue;
    Alts := TMjNode.Create(mjArray);
    try
      for i := 0 to Arr.Count - 1 do
        if (Arr.Items[i].Kind = mjObject) and not IsNullSchema(Arr.Items[i]) then
          Alts.AddItem(Eff(Arr.Items[i], Depth + 1));
      if Alts.Count = 1 then
      begin
        { a nullable type: that type }
        Q.Remove(K2);
        E := Alts.Items[0].Clone;
        Overlay(E, Q, True);
        Q.Free;
        Q := E;
        Continue;
      end;
      if Alts.Count < 2 then
      begin
        Q.Remove(K2);
        Continue;
      end;
      AllConst := True;
      for i := 0 to Alts.Count - 1 do
        if (Alts.Items[i].Get('const') = nil) and
          ((Alts.Items[i].Get('enum') = nil) or (Alts.Items[i].Get('enum').Kind <> mjArray)) then
          AllConst := False;
      if AllConst and (Q.Get('enum') = nil) then
      begin
        EnumArr := TMjNode.Create(mjArray);
        for i := 0 to Alts.Count - 1 do
          if Alts.Items[i].Get('const') <> nil then
            EnumArr.AddItem(Alts.Items[i].Get('const').Clone)
          else
            for j := 0 to Alts.Items[i].Get('enum').Count - 1 do
              EnumArr.AddItem(Alts.Items[i].Get('enum').Items[j].Clone);
        Q.Add('enum', EnumArr);
        Q.Remove(K2);
      end
      else
      begin
        { the branches, folded, kept for the variant }
        Q.Add(K2, Alts);
        Alts := nil;
      end;
    finally
      Alts.Free;
    end;
  end;
  Result := Q;
end;

function SchemaType(S: TMjNode): string;
var
  T: TMjNode;
  i: Integer;
begin
  Result := '';
  if (S.Get('enum') <> nil) and (S.Get('enum').Kind = mjArray) and
    (S.Get('enum').Count > 0) then
    Exit('enum');
  if S.Get('const') <> nil then
    Exit('enum');
  T := S.Get('type');
  if T <> nil then
  begin
    if T.Kind = mjString then
      Result := T.Str
    else if T.Kind = mjArray then
      for i := 0 to T.Count - 1 do
        if (T.Items[i].Kind = mjString) and (T.Items[i].Str <> 'null') then
          Exit(T.Items[i].Str);
  end;
  if ((S.Get('anyOf') <> nil) or (S.Get('oneOf') <> nil)) and
    (S.Get('properties') = nil) then
    Exit('variant');
  if Result <> '' then
    Exit;
  if S.Get('properties') <> nil then
    Exit('object');
  if S.Get('items') <> nil then
    Exit('array');
  Result := 'string';
end;

function VariantLabel(S: TMjNode; Index: Integer): string;
var
  T: string;
  P: TMjNode;
begin
  Result := S.GetStr('title');
  if Result <> '' then
    Exit;
  T := SchemaType(S);
  P := S.Get('properties');
  if (T = 'object') and (P <> nil) and (P.Kind = mjObject) and (P.Count > 0) then
  begin
    Result := 'Object with ' + P.Keys[0];
    if P.Count > 1 then
      Result := Result + ', ' + P.Keys[1];
    if P.Count > 2 then
      Result := Result + ', ...';
  end
  else if (T <> '') and (T <> 'variant') then
    Result := UpperCase(Copy(T, 1, 1)) + Copy(T, 2, MaxInt)
  else
    Result := 'Option ' + IntToStr(Index + 1);
end;

function TSfForm.BuildField(const Key: string; S: TMjNode; Req: Boolean;
  Depth: Integer; AParent: TSfField): TSfField;
var
  E, N, Items, Alts: TMjNode;
  T: string;
  V: Double;
  i: Integer;
begin
  E := Eff(S, 0);
  try
    Result := TSfField.Create;
    Result.Form := Self;
    Result.Parent := AParent;
    Result.Key := Key;
    Result.Depth := Depth;
    Result.Required := Req;
    Result.EnumIndex := -1;
    Result.VariantIndex := -1;
    Result.MinLength := -1; Result.MaxLength := -1;
    Result.MinItems := -1; Result.MaxItems := -1;
    Result.SchemaJson := E.ToJson;
    Result.Title := E.GetStr('title');
    if Result.Title = '' then
      Result.Title := Key;
    Result.Description := E.GetStr('description');
    N := E.Get('default');
    if (N <> nil) and (N.Kind <> mjNull) then
      Result.DefaultJson := N.ToJson;
    if E.GetNum('minimum', V) then begin Result.HasMin := True; Result.Minimum := V; end;
    if E.GetNum('maximum', V) then begin Result.HasMax := True; Result.Maximum := V; end;
    if E.GetNum('minLength', V) then Result.MinLength := Trunc(V);
    if E.GetNum('maxLength', V) then Result.MaxLength := Trunc(V);
    if E.GetNum('minItems', V) then Result.MinItems := Trunc(V);
    if E.GetNum('maxItems', V) then Result.MaxItems := Trunc(V);
    T := SchemaType(E);
    if T = 'enum' then
    begin
      Result.Kind := fkEnum;
      N := E.Get('enum');
      if (N = nil) or (N.Kind <> mjArray) or (N.Count = 0) then
      begin
        N := TMjNode.Create(mjArray);
        N.AddItem(E.Get('const').Clone);
        E.Add('enum', N);
      end;
      SetLength(Result.EnumJson, N.Count);
      SetLength(Result.EnumLabels, N.Count);
      for i := 0 to N.Count - 1 do
      begin
        Result.EnumJson[i] := N.Items[i].ToJson;
        if N.Items[i].Kind = mjString then
          Result.EnumLabels[i] := N.Items[i].Str
        else
          Result.EnumLabels[i] := N.Items[i].ToJson;
      end;
    end
    else if T = 'string' then
    begin
      Result.Kind := fkText;
      Result.Long := LongName(Key) or (Result.MaxLength > 200) or
        (E.GetStr('format') = 'textarea');
    end
    else if T = 'number' then
      Result.Kind := fkNumber
    else if T = 'integer' then
      Result.Kind := fkInteger
    else if T = 'boolean' then
      Result.Kind := fkBool
    else if (T = 'object') and (Depth < SF_MAX_DEPTH) and (E.Get('properties') <> nil) and
      (E.Get('properties').Kind = mjObject) and (E.Get('properties').Count > 0) then
    begin
      Result.Kind := fkObject;
      BuildChildren(Result, E);
    end
    else if (T = 'array') and (Depth < SF_MAX_DEPTH) and (E.Get('items') <> nil) and
      (E.Get('items').Kind = mjObject) then
    begin
      Result.Kind := fkArray;
      Items := Eff(E.Get('items'), 0);
      try
        Result.ItemSchemaJson := Items.ToJson;
      finally
        Items.Free;
      end;
    end
    else if (T = 'variant') and (Depth < SF_MAX_DEPTH) then
    begin
      Result.Kind := fkVariant;
      Alts := E.Get('oneOf');
      if Alts = nil then
        Alts := E.Get('anyOf');
      SetLength(Result.Variants, Alts.Count);
      SetLength(Result.VariantLabels, Alts.Count);
      for i := 0 to Alts.Count - 1 do
      begin
        Result.Variants[i] := Alts.Items[i].ToJson;
        Result.VariantLabels[i] := VariantLabel(Alts.Items[i], i);
      end;
      SelectVariant(Result, 0);
    end
    else
      Result.Kind := fkJson;
  finally
    E.Free;
  end;
end;

procedure TSfForm.BuildChildren(F: TSfField; S: TMjNode);
var
  Props, Req, P: TMjNode;
  Order: array of Integer;
  Ord: array of Double;
  i, j, Tmp: Integer;
  V, TmpD: Double;
  IsReq: Boolean;
  C: TSfField;
begin
  Props := S.Get('properties');
  if (Props = nil) or (Props.Kind <> mjObject) then
    Exit;
  Req := S.Get('required');
  SetLength(Order, Props.Count);
  SetLength(Ord, Props.Count);
  for i := 0 to Props.Count - 1 do
  begin
    Order[i] := i;
    P := Props.Items[i];
    if (P.Kind = mjObject) and P.GetNum('x-order', V) then
      Ord[i] := V
    else
      Ord[i] := 1e9;
  end;
  { stable: by x-order, then as listed }
  for i := 1 to High(Order) do
  begin
    j := i;
    while (j > 0) and (Ord[j - 1] > Ord[j]) do
    begin
      Tmp := Order[j]; Order[j] := Order[j - 1]; Order[j - 1] := Tmp;
      TmpD := Ord[j]; Ord[j] := Ord[j - 1]; Ord[j - 1] := TmpD;
      Dec(j);
    end;
  end;
  for i := 0 to High(Order) do
  begin
    P := Props.Items[Order[i]];
    if P.Kind <> mjObject then
      Continue;
    IsReq := False;
    if (Req <> nil) and (Req.Kind = mjArray) then
      for j := 0 to Req.Count - 1 do
        if (Req.Items[j].Kind = mjString) and (Req.Items[j].Str = Props.Keys[Order[i]]) then
          IsReq := True;
    C := BuildField(Props.Keys[Order[i]], P, IsReq, F.Depth + 1, F);
    SetLength(F.Children, Length(F.Children) + 1);
    F.Children[High(F.Children)] := C;
  end;
end;

procedure TSfForm.SetText(F: TSfField; const S: string);
begin
  F.Text := S;
  F.IsSet := Trim(S) <> '';
end;

procedure TSfForm.SetChecked(F: TSfField; B: Boolean);
begin
  F.Checked := B;
  F.IsSet := True;
end;

procedure TSfForm.SetEnum(F: TSfField; Index: Integer);
begin
  if (Index < 0) or (Index > High(F.EnumJson)) then
    Index := -1;
  F.EnumIndex := Index;
  F.IsSet := Index >= 0;
end;

function TSfForm.AddItem(F: TSfField): TSfField;
var
  S: TMjNode;
begin
  Result := nil;
  if F.Kind <> fkArray then
    Exit;
  S := MjParse(F.ItemSchemaJson);
  try
    Result := BuildField('', S, False, F.Depth + 1, F);
  finally
    S.Free;
  end;
  { an object someone added is there, even with nothing in it }
  Result.IsSet := Result.Kind in [fkObject, fkArray];
  Result.Index := Length(F.Children);
  SetLength(F.Children, Length(F.Children) + 1);
  F.Children[High(F.Children)] := Result;
  F.IsSet := True;
end;

procedure TSfForm.RemoveItem(F: TSfField; Index: Integer);
var
  i: Integer;
begin
  if (F.Kind <> fkArray) or (Index < 0) or (Index > High(F.Children)) then
    Exit;
  F.Children[Index].Free;
  for i := Index to High(F.Children) - 1 do
  begin
    F.Children[i] := F.Children[i + 1];
    F.Children[i].Index := i;
  end;
  SetLength(F.Children, Length(F.Children) - 1);
end;

procedure TSfForm.SelectVariant(F: TSfField; Index: Integer);
var
  S: TMjNode;
  C: TSfField;
  i: Integer;
begin
  if (F.Kind <> fkVariant) or (Index < 0) or (Index > High(F.Variants)) then
    Exit;
  if F.VariantIndex = Index then
    Exit;
  for i := 0 to High(F.Children) do
    F.Children[i].Free;
  SetLength(F.Children, 0);
  F.VariantIndex := Index;
  S := MjParse(F.Variants[Index]);
  try
    C := BuildField(F.Key, S, F.Required, F.Depth, F);
  finally
    S.Free;
  end;
  C.Title := F.Title;
  if C.Description = '' then
    C.Description := F.Description;
  SetLength(F.Children, 1);
  F.Children[0] := C;
end;

function CountOf(F: TSfField): Integer;
var
  i: Integer;
begin
  Result := 1;
  for i := 0 to High(F.Children) do
    Inc(Result, CountOf(F.Children[i]));
end;

function TSfForm.FieldCount: Integer;
begin
  if Root = nil then
    Result := 0
  else
    Result := CountOf(Root) - 1;
end;

{ ---- JSON into the fields -- }

procedure ToJsonKind(F: TSfField; N: TMjNode);
(* A value the field cannot hold as what it is (text where a number goes,
   a value not among the choices): the field becomes JSON text, so nothing
   is changed on the way back out. *)
var
  i: Integer;
begin
  for i := 0 to High(F.Children) do
    F.Children[i].Free;
  SetLength(F.Children, 0);
  F.Kind := fkJson;
  F.Text := N.Pretty(0);
  F.IsSet := True;
end;

function SameJsonValue(const A: string; N: TMjNode): Boolean;
var
  M: TMjNode;
  NA, NB: string;
  VA, VB: Double;
begin
  M := MjParse(A);
  if M = nil then
    Exit(False);
  try
    if (M.Kind = mjNumber) and (N.Kind = mjNumber) then
      Result := JsonNumberText(M.Str, NA, VA) and JsonNumberText(N.Str, NB, VB) and
        (VA = VB)
    else
      Result := M.ToJson = N.ToJson;
  finally
    M.Free;
  end;
end;

function VariantFits(const SchemaJson: string; N: TMjNode): Boolean;
var
  S, P, R, En: TMjNode;
  T: string;
  i: Integer;
begin
  Result := False;
  S := MjParse(SchemaJson);
  if S = nil then
    Exit;
  try
    T := SchemaType(S);
    if T = 'enum' then
    begin
      En := S.Get('enum');
      if En <> nil then
        for i := 0 to En.Count - 1 do
          if SameJsonValue(En.Items[i].ToJson, N) then
            Exit(True);
      if S.Get('const') <> nil then
        Result := SameJsonValue(S.Get('const').ToJson, N);
      Exit;
    end;
    case N.Kind of
      mjString: Result := T = 'string';
      mjNumber: Result := (T = 'number') or ((T = 'integer') and (Pos('.', N.Str) = 0));
      mjBool: Result := T = 'boolean';
      mjArray: Result := T = 'array';
      mjObject:
        begin
          Result := T = 'object';
          if not Result then
            Exit;
          R := S.Get('required');
          if (R <> nil) and (R.Kind = mjArray) then
            for i := 0 to R.Count - 1 do
              if N.Get(R.Items[i].Str) = nil then
                Exit(False);
          P := S.Get('properties');
          if (P <> nil) and (P.Kind = mjObject) then
            for i := 0 to High(N.Keys) do
              if P.Get(N.Keys[i]) = nil then
                Exit(False);
        end;
    else
      Result := False;
    end;
  finally
    S.Free;
  end;
end;

procedure TSfForm.LoadNode(F: TSfField; N: TMjNode);
var
  i, j: Integer;
  C: TSfField;
  Found: Boolean;
begin
  if N.Kind = mjNull then
    Exit;
  case F.Kind of
    fkText:
      if N.Kind = mjString then
        SetText(F, N.Str)
      else
        ToJsonKind(F, N);
    fkNumber, fkInteger:
      if N.Kind = mjNumber then
        SetText(F, N.Str)
      else
        ToJsonKind(F, N);
    fkBool:
      if N.Kind = mjBool then
        SetChecked(F, N.Str = 'true')
      else
        ToJsonKind(F, N);
    fkEnum:
      begin
        for i := 0 to High(F.EnumJson) do
          if SameJsonValue(F.EnumJson[i], N) then
          begin
            SetEnum(F, i);
            Exit;
          end;
        ToJsonKind(F, N);
      end;
    fkObject:
      if N.Kind = mjObject then
      begin
        F.IsSet := True;
        F.ExtraJson := '';
        for i := 0 to High(N.Keys) do
        begin
          Found := False;
          for j := 0 to High(F.Children) do
            if F.Children[j].Key = N.Keys[i] then
            begin
              LoadNode(F.Children[j], N.Items[i]);
              Found := True;
              Break;
            end;
          if not Found then
          begin
            if F.ExtraJson <> '' then
              F.ExtraJson := F.ExtraJson + ',';
            F.ExtraJson := F.ExtraJson + MjQuote(N.Keys[i]) + ':' + N.Items[i].ToJson;
          end;
        end;
      end
      else
        ToJsonKind(F, N);
    fkArray:
      if N.Kind = mjArray then
      begin
        for i := 0 to High(F.Children) do
          F.Children[i].Free;
        SetLength(F.Children, 0);
        F.IsSet := True;
        for i := 0 to N.Count - 1 do
        begin
          C := AddItem(F);
          if N.Items[i].Kind = mjNull then
            ToJsonKind(C, N.Items[i])
          else
            LoadNode(C, N.Items[i]);
        end;
      end
      else
        ToJsonKind(F, N);
    fkVariant:
      begin
        for i := 0 to High(F.Variants) do
          if VariantFits(F.Variants[i], N) then
          begin
            SelectVariant(F, i);
            LoadNode(F.Children[0], N);
            Exit;
          end;
        ToJsonKind(F, N);
      end;
    fkJson:
      begin
        F.Text := N.Pretty(0);
        F.IsSet := True;
      end;
  end;
end;

function TSfForm.LoadJson(const ArgsText: string; out Problem: string): Boolean;
var
  N: TMjNode;
begin
  Problem := '';
  if Trim(ArgsText) = '' then
    N := TMjNode.Create(mjObject)
  else
    N := MjParse(ArgsText);
  if N = nil then
  begin
    Problem := 'The arguments are not valid JSON.';
    Exit(False);
  end;
  try
    if N.Kind <> mjObject then
    begin
      Problem := 'The arguments must be a JSON object: { ... }.';
      Exit(False);
    end;
    Reset;
    if Root <> nil then
      LoadNode(Root, N);
    Result := True;
  finally
    N.Free;
  end;
end;

{ ---- the fields out as JSON -- }

procedure TSfForm.Fail(F: TSfField; Problems: TStrings; const Msg: string);
var
  P: string;
begin
  if F.Problem = '' then
    F.Problem := Msg;
  if Problems = nil then
    Exit;
  P := F.Path;
  if P = '' then
    Problems.Add(Msg)
  else
    Problems.Add(P + ': ' + Msg);
end;

function TSfForm.Emit(F: TSfField; Problems: TStrings; out Json: string): Boolean;
(* Json is F's value; False when F is left out. A field that is wrong
   still gives the best JSON it can (its text as a string), so the Raw
   JSON box never loses what was typed. *)
var
  i, n: Integer;
  Norm, S, Part: string;
  V: Double;
  Inner: TStringList;
  Present: Boolean;
  JN: TMjNode;

  function Missing(const Msg: string): Boolean;
  begin
    Result := False;
    if not F.Required then
      Exit;
    if F.DefaultJson <> '' then
    begin
      Json := F.DefaultJson;
      Exit(True);
    end;
    Fail(F, Problems, Msg);
  end;

begin
  Json := '';
  Result := False;
  F.Problem := '';
  case F.Kind of
    fkText:
      begin
        if not F.IsSet or (F.Text = '') then
          Exit(Missing('Required.'));
        if (F.MinLength >= 0) and (Length(F.Text) < F.MinLength) then
          Fail(F, Problems, Format('At least %d characters.', [F.MinLength]));
        if (F.MaxLength >= 0) and (Length(F.Text) > F.MaxLength) then
          Fail(F, Problems, Format('At most %d characters.', [F.MaxLength]));
        Json := MjQuote(F.Text);
        Result := True;
      end;
    fkNumber, fkInteger:
      begin
        S := Trim(F.Text);
        if not F.IsSet or (S = '') then
          Exit(Missing('Required.'));
        Result := True;
        if not JsonNumberText(S, Norm, V) then
        begin
          Fail(F, Problems, 'Not a number.');
          Json := MjQuote(F.Text);
          Exit;
        end;
        if F.Kind = fkInteger then
        begin
          if (Frac(V) <> 0) or (Abs(V) > 9.0e15) then
          begin
            Fail(F, Problems, 'Expects a whole number.');
            Json := Norm;
            Exit;
          end;
          Norm := IntToStr(Trunc(V));
        end;
        if F.HasMin and (V < F.Minimum) then
          Fail(F, Problems, 'At least ' + NumText(F.Minimum) + '.');
        if F.HasMax and (V > F.Maximum) then
          Fail(F, Problems, 'At most ' + NumText(F.Maximum) + '.');
        Json := Norm;
      end;
    fkBool:
      begin
        if not F.IsSet then
        begin
          if not F.Required then Exit;
          if F.DefaultJson <> '' then Json := F.DefaultJson else Json := 'false';
          Exit(True);
        end;
        if F.Checked then Json := 'true' else Json := 'false';
        Result := True;
      end;
    fkEnum:
      begin
        if F.EnumIndex < 0 then
          Exit(Missing('Pick one.'));
        Json := F.EnumJson[F.EnumIndex];
        Result := True;
      end;
    fkObject:
      begin
        Inner := TStringList.Create;
        try
          S := '';
          Present := F.Required or F.IsSet or (F.ExtraJson <> '');
          for i := 0 to High(F.Children) do
            if Emit(F.Children[i], Inner, Part) then
            begin
              Present := True;
              if S <> '' then S := S + ',';
              S := S + MjQuote(F.Children[i].Key) + ':' + Part;
            end;
          if not Present then
          begin
            { nothing in it: what its fields require is not asked yet }
            for i := 0 to High(F.Children) do
              F.Children[i].Problem := '';
            Exit;
          end;
          if Problems <> nil then
            Problems.AddStrings(Inner);
          if F.ExtraJson <> '' then
          begin
            if S <> '' then S := S + ',';
            S := S + F.ExtraJson;
          end;
          Json := '{' + S + '}';
          Result := True;
        finally
          Inner.Free;
        end;
      end;
    fkArray:
      begin
        S := '';
        n := 0;
        for i := 0 to High(F.Children) do
          if Emit(F.Children[i], Problems, Part) then
          begin
            if S <> '' then S := S + ',';
            S := S + Part;
            Inc(n);
          end;
        if (n = 0) and not F.Required then
          Exit;
        if (F.MinItems >= 0) and (n < F.MinItems) then
          Fail(F, Problems, Format('At least %d items.', [F.MinItems]));
        if (F.MaxItems >= 0) and (n > F.MaxItems) then
          Fail(F, Problems, Format('At most %d items.', [F.MaxItems]));
        Json := '[' + S + ']';
        Result := True;
      end;
    fkVariant:
      if Length(F.Children) = 1 then
      begin
        F.Children[0].Required := F.Required;
        Result := Emit(F.Children[0], Problems, Json);
      end;
    fkJson:
      begin
        S := Trim(F.Text);
        if not F.IsSet or (S = '') then
          Exit(Missing('Required.'));
        Result := True;
        JN := MjParse(S);
        if JN = nil then
        begin
          Fail(F, Problems, 'Not valid JSON.');
          Json := MjQuote(F.Text);
          Exit;
        end;
        try
          Json := JN.ToJson;
        finally
          JN.Free;
        end;
      end;
  end;
end;

function TSfForm.ToJson(Problems: TStrings): string;
begin
  if Root = nil then
    Exit('{}');
  if not Emit(Root, Problems, Result) then
    Result := '{}';
end;

function TSfForm.Valid: Boolean;
var
  L: TStringList;
begin
  L := TStringList.Create;
  try
    ToJson(L);
    Result := L.Count = 0;
  finally
    L.Free;
  end;
end;

{ --------------------------------------------------------- the result -- }

function McpImageMime(const Mime: string): string;
var
  L: string;
  i: Integer;
begin
  L := LowerCase(Trim(Mime));
  Result := '';
  if (Copy(L, 1, 6) <> 'image/') or (Length(L) < 7) then
    Exit;
  for i := 7 to Length(L) do
    if not CharInSet(L[i], ['a'..'z', '0'..'9', '.', '+', '-']) then
      Exit;
  Result := L;
end;

function McpLinkOpenable(const Uri: string): Boolean;
var
  L: string;
  i: Integer;
begin
  L := LowerCase(Uri);
  Result := ((Copy(L, 1, 7) = 'http://') and (Length(L) > 7)) or
    ((Copy(L, 1, 8) = 'https://') and (Length(L) > 8));
  if Result then
    for i := 1 to Length(Uri) do
      if (Ord(Uri[i]) <= 32) or CharInSet(Uri[i], ['"', '<', '>', '\']) then
        Exit(False);
end;

function McpBase64Size(const Data: string): Int64;
var
  T: string;
  n, Pad: Integer;
begin
  T := Trim(Data);
  n := Length(T);
  Pad := 0;
  if (n > 0) and (T[n] = '=') then Inc(Pad);
  if (n > 1) and (T[n - 1] = '=') then Inc(Pad);
  Result := (Int64(n) * 3) div 4 - Pad;
  if Result < 0 then
    Result := 0;
end;

function McpSizeText(Bytes: Int64): string;
var
  FS: TFormatSettings;
begin
  FS := FormatSettings;
  FS.DecimalSeparator := '.';
  if Bytes < 1024 then
    Result := IntToStr(Bytes) + ' B'
  else if Bytes < 1024 * 1024 then
    Result := IntToStr((Bytes + 512) div 1024) + ' KB'
  else
    Result := Format('%.1f MB', [Bytes / (1024 * 1024)], FS);
end;

procedure AddBlock(var V: TMcpResultView; const B: TMcpBlock);
begin
  SetLength(V.Blocks, Length(V.Blocks) + 1);
  V.Blocks[High(V.Blocks)] := B;
end;

function NewBlock(K: TMcpBlockKind; const Title, Text: string): TMcpBlock;
begin
  Result.Kind := K;
  Result.Title := Title;
  Result.Text := Text;
  Result.MimeType := '';
  Result.Data := '';
  Result.Uri := '';
  Result.Raw := '';
end;

function TextBlock(const T: string): TMcpBlock;
var
  N: TMjNode;
  S: string;
begin
  S := Trim(T);
  N := nil;
  if (S <> '') and CharInSet(S[1], ['{', '[']) then
    N := MjParse(S);
  if N <> nil then
  begin
    Result := NewBlock(mbJson, 'JSON', N.Pretty(0));
    N.Free;
  end
  else
    Result := NewBlock(mbText, 'Text', T);
end;

procedure ContentBlocks(var V: TMcpResultView; Arr: TMjNode);
var
  i: Integer;
  C, R: TMjNode;
  T, Mime, Name: string;
  B: TMcpBlock;
begin
  for i := 0 to Arr.Count - 1 do
  begin
    C := Arr.Items[i];
    if C.Kind <> mjObject then
    begin
      B := NewBlock(mbOther, 'Content', C.Pretty(0));
      B.Raw := C.Pretty(0);
      AddBlock(V, B);
      Continue;
    end;
    T := C.GetStr('type');
    if T = 'text' then
      B := TextBlock(C.GetStr('text'))
    else if (T = 'image') and (C.GetStr('data') <> '') then
    begin
      Mime := McpImageMime(C.GetStr('mimeType'));
      if Mime = '' then
        Mime := 'image/png';
      B := NewBlock(mbImage, 'Image, ' + Mime + ', ' +
        McpSizeText(McpBase64Size(C.GetStr('data'))), '');
      B.MimeType := Mime;
      B.Data := C.GetStr('data');
    end
    else if (T = 'audio') and (C.GetStr('data') <> '') then
    begin
      B := NewBlock(mbAudio, 'Audio, ' + C.GetStr('mimeType', 'audio') + ', ' +
        McpSizeText(McpBase64Size(C.GetStr('data'))), '');
      B.MimeType := C.GetStr('mimeType');
      B.Data := C.GetStr('data');
    end
    else if T = 'resource_link' then
    begin
      Name := C.GetStr('name');
      if Name = '' then Name := C.GetStr('title');
      if Name = '' then Name := C.GetStr('uri');
      B := NewBlock(mbLink, 'Link, ' + Name, C.GetStr('description'));
      B.Uri := C.GetStr('uri');
      B.MimeType := C.GetStr('mimeType');
    end
    else if T = 'resource' then
    begin
      R := C.Get('resource');
      if (R = nil) or (R.Kind <> mjObject) then
        R := C;
      B := NewBlock(mbResource, 'Resource, ' + R.GetStr('uri'), '');
      B.Uri := R.GetStr('uri');
      B.MimeType := R.GetStr('mimeType');
      if R.Get('text') <> nil then
        B.Text := R.GetStr('text')
      else if (R.GetStr('blob') <> '') and (McpImageMime(B.MimeType) <> '') then
      begin
        B.Kind := mbImage;
        B.MimeType := McpImageMime(B.MimeType);
        B.Title := 'Image, ' + B.MimeType + ', ' + R.GetStr('uri');
        B.Data := R.GetStr('blob');
      end
      else if R.GetStr('blob') <> '' then
        B.Text := 'Binary, ' + McpSizeText(McpBase64Size(R.GetStr('blob')));
    end
    else
      B := NewBlock(mbOther, 'Content, ' + T, C.Pretty(0));
    { a picture's bytes are not worth reading as JSON }
    if B.Data = '' then
      B.Raw := C.Pretty(0);
    AddBlock(V, B);
  end;
end;

function McpResultView(const ResponseText: string; HttpStatus: Integer): TMcpResultView;
var
  N, R, E, C, S: TMjNode;
  B: TMcpBlock;
  Msg: string;
  HttpOk: Boolean;
begin
  Result.IsError := False;
  Result.Headline := '';
  SetLength(Result.Blocks, 0);
  HttpOk := (HttpStatus >= 200) and (HttpStatus <= 299);
  N := MjParse(ResponseText);
  try
    if (N = nil) or (N.Kind <> mjObject) then
    begin
      Result.IsError := not HttpOk;
      if Result.IsError then
        Result.Headline := 'The gateway answered HTTP ' + IntToStr(HttpStatus)
      else
        Result.Headline := 'The tool answered';
      if Trim(ResponseText) <> '' then
      begin
        B := TextBlock(ResponseText);
        if Result.IsError then
        begin
          B.Kind := mbError;
          B.Title := 'Error';
        end;
        AddBlock(Result, B);
      end;
      Exit;
    end;
    E := N.Get('error');
    if (E <> nil) and (E.Kind <> mjNull) then
    begin
      Result.IsError := True;
      if E.Kind = mjObject then
      begin
        Msg := E.GetStr('message');
        if E.Get('code') <> nil then
          Result.Headline := 'Error ' + E.Get('code').ToJson
        else
          Result.Headline := 'Error';
        if E.Get('data') <> nil then
          Msg := Trim(Msg + #10#10 + E.Get('data').Pretty(0));
      end
      else
      begin
        Result.Headline := 'Error';
        if E.Kind = mjString then Msg := E.Str else Msg := E.ToJson;
      end;
      if not HttpOk then
        Result.Headline := Result.Headline + ' (HTTP ' + IntToStr(HttpStatus) + ')';
      B := NewBlock(mbError, 'Error', Msg);
      B.Raw := E.Pretty(0);
      AddBlock(Result, B);
      Exit;
    end;
    R := N.Get('result');
    if (R = nil) and ((N.Get('content') <> nil) or (N.Get('structuredContent') <> nil)) then
      R := N;
    if (R = nil) or (R.Kind <> mjObject) then
    begin
      Result.IsError := not HttpOk;
      Result.Headline := 'The tool answered';
      if R <> nil then
        B := NewBlock(mbJson, 'Result', R.Pretty(0))
      else
        B := NewBlock(mbJson, 'JSON', N.Pretty(0));
      B.Raw := B.Text;
      AddBlock(Result, B);
      Exit;
    end;
    Result.IsError := (R.Get('isError') <> nil) and (R.Get('isError').Str = 'true');
    C := R.Get('content');
    if (C <> nil) and (C.Kind = mjArray) then
      ContentBlocks(Result, C);
    S := R.Get('structuredContent');
    if (S <> nil) and (S.Kind <> mjNull) then
    begin
      B := NewBlock(mbStructured, 'Structured content', S.Pretty(0));
      B.Raw := B.Text;
      AddBlock(Result, B);
    end;
    if Length(Result.Blocks) = 0 then
    begin
      B := NewBlock(mbJson, 'Result', R.Pretty(0));
      B.Raw := B.Text;
      AddBlock(Result, B);
    end;
    if Result.IsError then
    begin
      Result.Headline := 'The tool reported an error';
      { its words are the error's: the first block says so }
      if (Result.Blocks[0].Kind = mbText) or (Result.Blocks[0].Kind = mbJson) then
      begin
        Result.Blocks[0].Kind := mbError;
        Result.Blocks[0].Title := 'Error';
      end;
    end
    else if Length(Result.Blocks) = 1 then
      Result.Headline := 'The tool answered'
    else
      Result.Headline := 'The tool answered in ' + IntToStr(Length(Result.Blocks)) + ' parts';
  finally
    N.Free;
  end;
end;

function McpBlockCopyText(const B: TMcpBlock): string;
begin
  case B.Kind of
    mbImage, mbAudio:
      begin
        Result := '[' + B.Title + ']';
        if B.Uri <> '' then
          Result := Result + ' ' + B.Uri;
      end;
    mbLink, mbResource:
      begin
        Result := B.Uri;
        if B.Text <> '' then
          Result := Trim(Result + #10 + B.Text);
      end;
  else
    Result := B.Text;
  end;
end;

function McpResultCopyText(const V: TMcpResultView): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(V.Blocks) do
  begin
    if i > 0 then
      Result := Result + #10#10;
    Result := Result + McpBlockCopyText(V.Blocks[i]);
  end;
end;

{ ------------------------------------------------------------ sign-in -- }

function McpSignInWanted(const State: string; NeedsAuth: Boolean): Boolean;
begin
  Result := NeedsAuth and (State = 'failed');
end;

function McpSignInLabel(const State: string; NeedsAuth: Boolean;
  const SignIn: string): string;
begin
  Result := '';
  if McpSignInWanted(State, NeedsAuth) then
  begin
    if SignIn = 'pending' then
      Result := 'Signing in'
    else if SignIn = 'done' then
      Result := 'Sign-in expired'
    else
      Result := 'Needs sign-in';
  end
  else if (SignIn = 'done') and (State = 'ready') then
    Result := 'Signed in';
end;

function McpSignInNote(const Name, State: string; NeedsAuth: Boolean;
  const SignIn, SignInError: string): string;
begin
  Result := '';
  if not McpSignInWanted(State, NeedsAuth) then
    Exit;
  if SignIn = 'pending' then
    Exit('Waiting for you to finish signing in, in the browser. Studio checks ' +
      'every few seconds. Signed in on another computer? Its page ends on an ' +
      'address that does not load: paste it below.');
  if SignIn = 'done' then
    Result := 'The sign-in to ' + Name + ' has run out. Sign in again: ' +
      'PasClaw keeps the new token and connects.'
  else
    Result := 'Sign in to ' + Name + '. It uses OAuth: you sign in on its own ' +
      'site, and PasClaw keeps the token and connects.';
  if (SignIn = 'failed') and (Trim(SignInError) <> '') then
    Result := Result + ' The last sign-in didn''t finish: ' + Trim(SignInError);
end;

function McpApplyStatusText(Status: Integer; const Error: string): string;
begin
  if (Status >= 200) and (Status <= 299) then
    Result := 'MCP servers loaded; config.json taken up as it is'
  else if Status = 0 then
    Result := 'MCP servers loaded; the gateway was not asked to take up config.json'
  else if Trim(Error) <> '' then
    Result := 'MCP servers loaded; config.json not taken up: ' + Trim(Error)
  else
    Result := 'MCP servers loaded; config.json not taken up (HTTP ' +
      IntToStr(Status) + ')';
end;

function McpToolMatches(const Name, Description, Query: string): Boolean;
var
  Q: string;
begin
  Q := LowerCase(Trim(Query));
  Result := (Q = '') or (Pos(Q, LowerCase(Name)) > 0) or
    (Pos(Q, LowerCase(Description)) > 0);
end;

end.
