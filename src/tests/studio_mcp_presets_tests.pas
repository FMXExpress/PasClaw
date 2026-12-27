program studio_mcp_presets_tests;
(*
  Studio's MCP tab and prompt presets without FMX (studio/PasclawMcpForm.pas,
  studio/PasclawPresets.pas):

    - the JSON reader: key order, numbers as written, escapes and \u, bad
      input refused; pretty text;
    - numbers as a person types them;
    - a tool's schema to a form: nested objects, arrays of objects and of
      scalars, enums, $ref, allOf, a nullable anyOf, an all-constant oneOf,
      a real oneOf as a variant, required and default, x-order, the depth
      past which a field is JSON text;
    - the form to JSON with its checks: required (a default stands in),
      numbers and whole numbers, minimum and maximum, lengths, item counts,
      JSON text, an empty optional object left out but a started one
      checked;
    - Raw JSON back into the form and out again unchanged, keys the schema
      doesn't name kept, values a field can't hold kept as JSON;
    - a tools/call answer as blocks: text, JSON text, a picture, audio, an
      embedded resource and a picture inside one, a link, structured
      content, isError, a JSON-RPC error, an HTTP error, copy text;
    - which links open, which mime types are pictures;
    - sign-in words, the apply status line, the tool search;
    - presets: names, save, replace in another case, read back after a
      fresh open, a long one in parts, rename (also by case only), delete,
      an old one-piece value, a hand-written value, base64 both ways.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes, IniFiles,
  PasclawMcpForm, PasclawPresets;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok   ', Msg)
  else begin WriteLn('  FAIL ', Msg); Inc(Failures); end;
end;

procedure CheckEq(const Got, Want, Msg: string);
begin
  Check(Got = Want, Msg);
  if Got <> Want then
  begin
    WriteLn('       got:  ', Got);
    WriteLn('       want: ', Want);
  end;
end;

function Q(const S: string): string;
(* Test JSON written with ' for " *)
begin
  Result := StringReplace(S, '''', '"', [rfReplaceAll]);
end;

function FindField(F: TSfField; const Key: string): TSfField;
var
  i: Integer;
begin
  Result := nil;
  if F = nil then Exit;
  for i := 0 to High(F.Children) do
    if F.Children[i].Key = Key then
      Exit(F.Children[i]);
end;

procedure TestJson;
var
  N: TMjNode;
  Norm: string;
  V: Double;
begin
  WriteLn('JSON');
  N := MjParse(Q('{''b'':1,''a'':[true,null,1.50,-2e3],''s'':''x\"\n\u00e9\ud83d\ude00''}'));
  Check(N <> nil, 'parses');
  CheckEq(N.Keys[0] + N.Keys[1] + N.Keys[2], 'bas', 'key order kept');
  CheckEq(N.ToJson, Q('{''b'':1,''a'':[true,null,1.50,-2e3],''s'':''x\"\n') +
    #$C3#$A9#$F0#$9F#$98#$80 + '"}', 'numbers as written, escapes decoded');
  CheckEq(N.Get('s').Str, 'x"'#10#$C3#$A9#$F0#$9F#$98#$80, 'surrogate pair to UTF-8');
  N.Free;
  Check(MjParse('{"a":1,}') = nil, 'trailing comma refused');
  Check(MjParse('{"a":01}') = nil, 'leading zero refused');
  Check(MjParse('[1] x') = nil, 'text after the value refused');
  Check(MjParse('"a'#10'b"') = nil, 'raw newline in a string refused');
  Check(MjParse('') = nil, 'empty refused');
  CheckEq(JsonPrettyText('{"a":[1,{"b":2}],"c":{}}'),
    '{'#10'  "a": ['#10'    1,'#10'    {'#10'      "b": 2'#10'    }'#10'  ],'#10'  "c": {}'#10'}',
    'pretty');
  CheckEq(JsonPrettyText('not json'), 'not json', 'pretty leaves non-JSON alone');
  Check(JsonNumberText('+1', Norm, V) and (Norm = '1'), '+1 is 1');
  Check(JsonNumberText('.5', Norm, V) and (Norm = '0.5') and (V = 0.5), '.5 is 0.5');
  Check(JsonNumberText('2.', Norm, V) and (Norm = '2'), '2. is 2');
  Check(JsonNumberText('007', Norm, V) and (Norm = '7'), '007 is 7');
  Check(JsonNumberText('-1.5E3', Norm, V) and (Norm = '-1.5e3') and (V = -1500), 'exponent');
  Check(not JsonNumberText('1e', Norm, V), '1e is not a number');
  Check(not JsonNumberText('abc', Norm, V), 'abc is not a number');
  Check(not JsonNumberText('1,5', Norm, V), '1,5 is not a number');
  Check(not JsonNumberText('.', Norm, V), 'a point alone is not');
end;

const
  SCHEMA_NESTED =
    '{"type":"object","required":["query","filters"],' +
    '"$defs":{"Sort":{"type":"string","enum":["asc","desc"],"default":"asc"}},' +
    '"properties":{' +
      '"limit":{"type":"integer","minimum":1,"maximum":50,"default":10,"x-order":2},' +
      '"query":{"type":"string","description":"What to look for","minLength":2,"x-order":1},' +
      '"sort":{"$ref":"#/$defs/Sort"},' +
      '"filters":{"type":"object","required":["kind"],"properties":{' +
        '"kind":{"type":"string","enum":["issue","pr"]},' +
        '"labels":{"type":"array","items":{"type":"string"},"maxItems":3},' +
        '"since":{"anyOf":[{"type":"string","format":"date"},{"type":"null"}]},' +
        '"owner":{"type":"object","properties":{"login":{"type":"string"},"id":{"type":"integer"}}}' +
      '}},' +
      '"assignees":{"type":"array","items":{"type":"object","required":["login"],' +
        '"properties":{"login":{"type":"string"},"weight":{"type":"number","default":1}}}},' +
      '"mode":{"oneOf":[{"const":"fast"},{"const":"full"}]},' +
      '"target":{"oneOf":[{"title":"By URL","type":"object","required":["url"],' +
        '"properties":{"url":{"type":"string"}}},' +
        '{"type":"object","required":["path"],"properties":{"path":{"type":"string"},"line":{"type":"integer"}}}]},' +
      '"extra":{"allOf":[{"type":"object","properties":{"a":{"type":"boolean"}}},' +
        '{"required":["b"],"properties":{"b":{"type":"number"}}}]},' +
      '"anything":{"type":"object"},' +
      '"dry_run":{"type":"boolean","default":false}' +
    '}}';

procedure TestSchemaForm;
var
  F: TSfForm;
  R, Fi, Lb, Ow, As_, It, Ta, Ex: TSfField;
  P: TStringList;
  J: string;
  i: Integer;
begin
  WriteLn('schema to form');
  F := TSfForm.Create('{"inputSchema":' + SCHEMA_NESTED + '}');
  P := TStringList.Create;
  try
    Check(F.HasFields, 'inputSchema unwrapped');
    R := F.Root;
    CheckEq(R.Children[0].Key + ',' + R.Children[1].Key, 'query,limit', 'x-order first');
    CheckEq(FindField(R, 'query').LabelText, 'query *', 'required marked');
    Check(FindField(R, 'query').Kind = fkText, 'query is text');
    Check(FindField(R, 'limit').Kind = fkInteger, 'limit is integer');
    CheckEq(FindField(R, 'limit').DefaultText, '10', 'default shown');
    Check(FindField(R, 'sort').Kind = fkEnum, '$ref to an enum');
    CheckEq(FindField(R, 'sort').EnumLabels[1], 'desc', 'its choices');
    CheckEq(FindField(R, 'sort').DefaultText, 'asc', 'default from $ref');
    Fi := FindField(R, 'filters');
    Check(Fi.Kind = fkObject, 'nested object');
    Check(FindField(Fi, 'kind').Required, 'nested required');
    Lb := FindField(Fi, 'labels');
    Check((Lb.Kind = fkArray) and (Lb.MaxItems = 3), 'array of strings');
    Check(FindField(Fi, 'since').Kind = fkText, 'nullable anyOf is its type');
    Ow := FindField(Fi, 'owner');
    Check((Ow.Kind = fkObject) and (Ow.Depth = 2), 'object two deep');
    As_ := FindField(R, 'assignees');
    Check(As_.Kind = fkArray, 'array of objects');
    Check(FindField(R, 'mode').Kind = fkEnum, 'oneOf of constants is an enum');
    CheckEq(FindField(R, 'mode').EnumJson[1], '"full"', 'its values');
    Ta := FindField(R, 'target');
    Check(Ta.Kind = fkVariant, 'real oneOf is a variant');
    CheckEq(Ta.VariantLabels[0] + '|' + Ta.VariantLabels[1], 'By URL|Object with path, line', 'variant labels');
    Ex := FindField(R, 'extra');
    Check((Ex.Kind = fkObject) and (FindField(Ex, 'a') <> nil) and
      FindField(Ex, 'b').Required, 'allOf merged: properties and required');
    Check(FindField(R, 'anything').Kind = fkJson, 'object with no properties is JSON');
    Check(FindField(R, 'dry_run').Kind = fkBool, 'boolean');
    Check(FindField(R, 'query').Long = False, 'query is one line');

    { empty: required problems, defaults not sent }
    J := F.ToJson(P);
    CheckEq(P.Text, 'query: Required.'#10'filters.kind: Pick one.'#10, 'required problems, nested too');
    CheckEq(J, '{"filters":{}}', 'only the required object goes out');
    Check(not F.Valid, 'not valid');

    F.SetText(FindField(R, 'query'), 'x');
    F.SetText(FindField(R, 'limit'), '2.5');
    F.SetEnum(FindField(Fi, 'kind'), 1);
    It := F.AddItem(Lb);
    F.SetText(It, 'bug');
    F.AddItem(Lb);   { an empty one: left out }
    F.SetText(FindField(Ow, 'id'), 'abc');
    P.Clear;
    J := F.ToJson(P);
    CheckEq(P.Text, 'query: At least 2 characters.'#10'limit: Expects a whole number.'#10 +
      'filters.owner.id: Not a number.'#10, 'checks, with paths');
    CheckEq(FindField(Ow, 'id').Problem, 'Not a number.', 'the field has its problem');
    CheckEq(J, '{"query":"x","limit":2.5,"filters":{"kind":"pr","labels":["bug"],' +
      '"owner":{"id":"abc"}}}', 'what was typed stays in the JSON');

    F.SetText(FindField(R, 'query'), 'xy');
    F.SetText(FindField(R, 'limit'), '99');
    F.SetText(FindField(Ow, 'id'), '+7');
    P.Clear;
    J := F.ToJson(P);
    CheckEq(P.Text, 'limit: At most 50.'#10, 'maximum');
    F.SetText(FindField(R, 'limit'), '0');
    P.Clear;
    F.ToJson(P);
    CheckEq(P.Text, 'limit: At least 1.'#10, 'minimum');
    F.SetText(FindField(R, 'limit'), '5');

    { arrays of objects }
    It := F.AddItem(As_);
    P.Clear;
    J := F.ToJson(P);
    CheckEq(P.Text, 'assignees[0].login: Required.'#10, 'an added object item is checked');
    F.SetText(FindField(It, 'login'), 'ann');
    It := F.AddItem(As_);
    F.SetText(FindField(It, 'login'), 'bob');
    F.SetText(FindField(It, 'weight'), '0.5');
    CheckEq(It.LabelText, 'Item 2', 'an item''s label');
    F.RemoveItem(As_, 0);
    CheckEq(As_.Children[0].Path, 'assignees[0]', 'items renumbered');
    for i := 1 to 3 do
      F.SetText(F.AddItem(Lb), 'l' + IntToStr(i));
    P.Clear;
    J := F.ToJson(P);
    CheckEq(P.Text, 'filters.labels: At most 3 items.'#10, 'maxItems');
    F.RemoveItem(Lb, 2);
    F.RemoveItem(Lb, 2);
    F.RemoveItem(Lb, 2);

    { a variant }
    F.SelectVariant(Ta, 1);
    P.Clear;
    F.ToJson(P);
    CheckEq(P.Text, '', 'an optional variant left empty is left out');
    F.SetText(FindField(Ta.Children[0], 'line'), '3');
    P.Clear;
    J := F.ToJson(P);
    CheckEq(P.Text, 'target.path: Required.'#10, 'a started variant is checked');
    F.SetText(FindField(Ta.Children[0], 'path'), 'a.pas');
    F.SetChecked(FindField(R, 'dry_run'), True);
    F.SetText(FindField(R, 'anything'), '{"k": [1, 2]}');
    P.Clear;
    J := F.ToJson(P);
    CheckEq(P.Text, '', 'valid now');
    CheckEq(J, '{"query":"xy","limit":5,"filters":{"kind":"pr","labels":["bug"],' +
      '"owner":{"id":7}},"assignees":[{"login":"bob","weight":0.5}],' +
      '"target":{"path":"a.pas","line":3},"anything":{"k":[1,2]},"dry_run":true}',
      'the whole form as JSON');
    F.SetText(FindField(R, 'anything'), '{"k": ');
    P.Clear;
    F.ToJson(P);
    CheckEq(P.Text, 'anything: Not valid JSON.'#10, 'bad JSON text');
  finally
    P.Free;
    F.Free;
  end;
end;

procedure TestRoundTrip;
var
  F: TSfForm;
  P: TStringList;
  J, Why, In_: string;
  Ta: TSfField;
begin
  WriteLn('raw JSON and back');
  F := TSfForm.Create(SCHEMA_NESTED);
  P := TStringList.Create;
  try
    In_ := '{"query":"hello","filters":{"kind":"issue","labels":["a","b"],"since":"2026-01-01",' +
      '"owner":{"login":"z","zz":1}},"assignees":[{"login":"q"},{"login":"r","weight":2}],' +
      '"target":{"url":"https://x"},"mode":"fast","sort":"desc","extra":{"b":1.25},' +
      '"anything":{"deep":{"x":[1]}},"unknown":[1,2]}';
    Check(F.LoadJson(In_, Why), 'loads');
    Ta := FindField(F.Root, 'target');
    CheckEq(Ta.VariantLabels[Ta.VariantIndex], 'By URL', 'the branch that fits');
    CheckEq(IntToStr(Length(FindField(F.Root, 'assignees').Children)), '2', 'items back');
    J := F.ToJson(P);
    CheckEq(P.Text, '', 'no problems');
    CheckEq(J, '{"query":"hello","sort":"desc","filters":{"kind":"issue","labels":["a","b"],' +
      '"since":"2026-01-01","owner":{"login":"z","zz":1}},"assignees":[{"login":"q"},' +
      '{"login":"r","weight":2}],"mode":"fast","target":{"url":"https://x"},' +
      '"extra":{"b":1.25},"anything":{"deep":{"x":[1]}},"unknown":[1,2]}',
      'out again: same values, unknown keys kept');
    Check(F.LoadJson('{"limit":"ten","filters":{"kind":"bug"},"query":"ok"}', Why), 'mismatched loads');
    Check(FindField(F.Root, 'limit').Kind = fkJson, 'text where a number goes: JSON');
    Check(FindField(FindField(F.Root, 'filters'), 'kind').Kind = fkJson, 'not a choice: JSON');
    J := F.ToJson(P);
    CheckEq(J, '{"query":"ok","limit":"ten","filters":{"kind":"bug"}}', 'kept as it was');
    Check(not F.LoadJson('[1]', Why) and (Why <> ''), 'an array is refused');
    Check(not F.LoadJson('{', Why) and (Why = 'The arguments are not valid JSON.'), 'bad JSON refused');
    Check(F.LoadJson('', Why), 'empty is {}');
  finally
    P.Free;
    F.Free;
  end;
  F := TSfForm.Create('{"type":"object"}');
  try
    Check(not F.HasFields, 'no properties: no form');
    CheckEq(F.ToJson(nil), '{}', 'and {}');
  finally
    F.Free;
  end;
  F := TSfForm.Create('not json');
  try
    Check(not F.HasFields, 'a broken schema: no form');
  finally
    F.Free;
  end;
  { depth: past SF_MAX_DEPTH an object is JSON text }
  F := TSfForm.Create('{"properties":{"a":{"properties":{"b":{"properties":{"c":' +
    '{"properties":{"d":{"properties":{"e":{"properties":{"f":{"type":"string"}}}}}}}}}}}}}');
  try
    Ta := F.Root.Children[0].Children[0].Children[0].Children[0].Children[0];
    CheckEq(Ta.Key + ':' + Ta.KindName, 'e:json', 'deep object becomes JSON');
  finally
    F.Free;
  end;
  { a nullable anyOf takes its one type: here a whole number with a range }
  F := TSfForm.Create('{"properties":{"n":{"anyOf":[{"type":"integer","maximum":3},' +
    '{"type":"null"}],"description":"how many"}}}');
  try
    Ta := F.Root.Children[0];
    Check((Ta.Kind = fkInteger) and Ta.HasMax and (Ta.Description = 'how many'),
      'nullable integer: its type, its range, its own description');
  finally
    F.Free;
  end;
  { a required field with a default sends it }
  F := TSfForm.Create('{"required":["n","on"],"properties":{"n":{"type":"number","default":3},' +
    '"on":{"type":"boolean","default":true},"t":{"type":"string","default":"x"}}}');
  try
    CheckEq(F.ToJson(nil), '{"n":3,"on":true}', 'required defaults sent, optional not');
  finally
    F.Free;
  end;
end;

procedure TestResult;
var
  V: TMcpResultView;
begin
  WriteLn('result blocks');
  V := McpResultView('{"jsonrpc":"2.0","id":1,"result":{"content":[' +
    '{"type":"text","text":"Hello **there**"},' +
    '{"type":"text","text":" {\"a\":1} "},' +
    '{"type":"image","data":"iVBORw0KGgo=","mimeType":"image/png"},' +
    '{"type":"audio","data":"AAAA","mimeType":"audio/wav"},' +
    '{"type":"resource","resource":{"uri":"file:///a.txt","mimeType":"text/plain","text":"inside"}},' +
    '{"type":"resource","resource":{"uri":"mem://p","mimeType":"image/gif","blob":"R0lG"}},' +
    '{"type":"resource_link","uri":"https://ex.com/r","name":"Report","description":"the report"},' +
    '{"type":"weird","x":1}],"structuredContent":{"n":2}}}', 200);
  Check(not V.IsError, 'not an error');
  CheckEq(IntToStr(Length(V.Blocks)), '9', 'nine blocks');
  CheckEq(V.Headline, 'The tool answered in 9 parts', 'headline');
  Check((V.Blocks[0].Kind = mbText) and (V.Blocks[0].Text = 'Hello **there**'), 'text as written');
  Check((V.Blocks[1].Kind = mbJson) and (V.Blocks[1].Text = '{'#10'  "a": 1'#10'}'), 'JSON text shown as JSON');
  Check((V.Blocks[2].Kind = mbImage) and (V.Blocks[2].MimeType = 'image/png') and
    (V.Blocks[2].Data = 'iVBORw0KGgo='), 'picture');
  CheckEq(V.Blocks[2].Title, 'Image, image/png, 8 B', 'picture title');
  CheckEq(V.Blocks[2].Raw, '', 'no raw for a picture');
  Check(V.Blocks[3].Kind = mbAudio, 'audio');
  Check((V.Blocks[4].Kind = mbResource) and (V.Blocks[4].Text = 'inside') and
    (V.Blocks[4].Uri = 'file:///a.txt'), 'embedded resource');
  Check((V.Blocks[5].Kind = mbImage) and (V.Blocks[5].MimeType = 'image/gif'), 'picture in a resource');
  Check((V.Blocks[6].Kind = mbLink) and (V.Blocks[6].Uri = 'https://ex.com/r'), 'link');
  CheckEq(V.Blocks[6].Title, 'Link, Report', 'link title');
  Check(V.Blocks[7].Kind = mbOther, 'unknown type kept');
  Check((V.Blocks[8].Kind = mbStructured) and (Pos('"n": 2', V.Blocks[8].Text) > 0), 'structured');
  CheckEq(McpBlockCopyText(V.Blocks[6]), 'https://ex.com/r'#10'the report', 'copy a link');
  CheckEq(McpBlockCopyText(V.Blocks[2]), '[Image, image/png, 8 B]', 'copy a picture');
  Check(Pos('Hello **there**'#10#10'{', McpResultCopyText(V)) = 1, 'copy all');

  V := McpResultView('{"result":{"isError":true,"content":[{"type":"text","text":"no such repo"}]}}', 200);
  Check(V.IsError and (V.Blocks[0].Kind = mbError) and (V.Blocks[0].Text = 'no such repo'), 'isError marked');
  CheckEq(V.Headline, 'The tool reported an error', 'error headline');
  V := McpResultView('{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"Unknown tool","data":{"t":"x"}}}', 200);
  Check(V.IsError and (V.Blocks[0].Kind = mbError), 'RPC error');
  CheckEq(V.Headline, 'Error -32602', 'its code');
  Check(Pos('Unknown tool'#10#10'{', V.Blocks[0].Text) = 1, 'message, then data');
  V := McpResultView('{"error":"unauthorized"}', 401);
  Check(V.IsError and (V.Headline = 'Error (HTTP 401)') and (V.Blocks[0].Text = 'unauthorized'), 'gateway error');
  V := McpResultView('Bad Gateway', 502);
  Check(V.IsError and (V.Headline = 'The gateway answered HTTP 502') and
    (V.Blocks[0].Kind = mbError), 'not JSON, not OK');
  V := McpResultView('{"result":{"content":[]}}', 200);
  Check((Length(V.Blocks) = 1) and (V.Blocks[0].Kind = mbJson), 'empty content: the result');
  V := McpResultView('{"result":{"content":[{"type":"image","data":"AA==","mimeType":"text/html"}]}}', 200);
  CheckEq(V.Blocks[0].MimeType, 'image/png', 'a non-picture mime is not trusted');

  Check(McpLinkOpenable('https://a.b/c?d=1'), 'https opens');
  Check(McpLinkOpenable('http://a'), 'http opens');
  Check(not McpLinkOpenable('file:///etc/passwd'), 'file does not');
  Check(not McpLinkOpenable('javascript:alert(1)'), 'javascript does not');
  Check(not McpLinkOpenable('https://a b'), 'a space does not');
  Check(not McpLinkOpenable('https://'), 'no host does not');
  CheckEq(McpImageMime(' Image/JPEG '), 'image/jpeg', 'mime normalized');
  CheckEq(McpImageMime('image/svg+xml'), 'image/svg+xml', 'svg+xml');
  CheckEq(McpImageMime('image/'), '', 'no subtype');
  CheckEq(McpImageMime('image/png;x'), '', 'odd chars');
  CheckEq(McpSizeText(1536), '2 KB', 'size KB');
  CheckEq(McpSizeText(3 * 1024 * 1024), '3.0 MB', 'size MB');
end;

procedure TestSignIn;
begin
  WriteLn('sign-in');
  CheckEq(McpSignInLabel('failed', True, ''), 'Needs sign-in', 'needs');
  CheckEq(McpSignInLabel('failed', True, 'pending'), 'Signing in', 'pending');
  CheckEq(McpSignInLabel('failed', True, 'done'), 'Sign-in expired', 'expired');
  CheckEq(McpSignInLabel('ready', False, 'done'), 'Signed in', 'signed in');
  CheckEq(McpSignInLabel('failed', False, ''), '', 'a plain failure');
  CheckEq(McpSignInLabel('ready', False, ''), '', 'a server without sign-in');
  Check(McpSignInWanted('failed', True), 'wanted');
  Check(not McpSignInWanted('connecting', True), 'not while connecting');
  Check(Pos('The last sign-in didn''t finish: denied',
    McpSignInNote('n', 'failed', True, 'failed', 'denied')) > 0, 'failed note');
  Check(Pos('paste it below', McpSignInNote('n', 'failed', True, 'pending', '')) > 0, 'pending note');
  CheckEq(McpSignInNote('n', 'ready', False, 'done', ''), '', 'no note when signed in');
  CheckEq(McpApplyStatusText(200, ''), 'MCP servers loaded; config.json taken up as it is', 'apply ok');
  CheckEq(McpApplyStatusText(409, 'busy'), 'MCP servers loaded; config.json not taken up: busy', 'apply refused');
  CheckEq(McpApplyStatusText(500, ''), 'MCP servers loaded; config.json not taken up (HTTP 500)', 'apply HTTP');
  Check(McpToolMatches('gh__search', 'Search issues', 'ISSUE'), 'search by description');
  Check(McpToolMatches('gh__search', '', ' sea '), 'search by name');
  Check(not McpToolMatches('gh__search', 'x', 'zzz'), 'no match');
end;

procedure TestPresets;
var
  Path, T, Long: string;
  Names: TPresetNames;
  Replaced: Boolean;
  Ini: TIniFile;
  B: TBytes;
  i: Integer;
begin
  WriteLn('presets');
  Path := GetTempDir + 'studio_presets_test_' + IntToStr(GetProcessID) + '.ini';
  DeleteFile(Path);
  try
    CheckEq(PresetNameProblem(''), 'Give the preset a name.', 'empty name');
    Check(PresetNameProblem('a=b') <> '', '= refused');
    Check(PresetNameProblem(';x') <> '', '; first refused');
    Check(PresetNameProblem('[x') <> '', '[ first refused');
    Check(PresetNameProblem(' x') <> '', 'space first refused');
    Check(PresetNameProblem('a#2') <> '', '# refused');
    Check(PresetNameProblem('a'#10'b') <> '', 'two lines refused');
    Check(PresetNameProblem(StringOfChar('x', 81)) <> '', 'too long refused');
    CheckEq(PresetNameProblem('Code review (strict)'), '', 'a good name');

    CheckEq(PresetSave(Path, 'Reviewer', 'Be strict.'#10'Line 2 ' + #$C3#$A9, Replaced), '', 'saved');
    Check(not Replaced, 'new');
    CheckEq(PresetSave(Path, 'alpha', 'A', Replaced), '', 'saved another');
    Names := PresetNames(Path);
    CheckEq(IntToStr(Length(Names)), '2', 'two');
    CheckEq(Names[0] + ',' + Names[1], 'alpha,Reviewer', 'sorted without case');
    Check(PresetRead(Path, 'reviewer', T) and (T = 'Be strict.'#10'Line 2 ' + #$C3#$A9),
      'read back, any case, lines and UTF-8 kept');
    CheckEq(PresetSave(Path, 'REVIEWER', 'New', Replaced), '', 'saved in another case');
    Check(Replaced, 'replaced');
    Names := PresetNames(Path);
    CheckEq(IntToStr(Length(Names)) + ':' + Names[1], '2:REVIEWER', 'one preset, the new spelling');
    Check(PresetSave(Path, 'a=b', 'x', Replaced) <> '', 'a bad name is not saved');

    { long: in parts, and a shorter save drops them }
    Long := '';
    for i := 1 to 400 do
      Long := Long + 'Line ' + IntToStr(i) + ' of a long system prompt.'#10;
    CheckEq(PresetSave(Path, 'long', Long, Replaced), '', 'long saved');
    Ini := TIniFile.Create(Path);
    try
      Check(Length(Ini.ReadString(PRESETS_SECTION, 'long', '')) = PRESET_CHUNK, 'first part at the chunk size');
      Check(Ini.ValueExists(PRESETS_PARTS_SECTION, 'long#2'), 'second part');
    finally
      Ini.Free;
    end;
    Check(PresetRead(Path, 'long', T) and (T = Long), 'long read back whole');
    CheckEq(PresetSave(Path, 'long', 'short', Replaced), '', 'shorter');
    Ini := TIniFile.Create(Path);
    try
      Check(not Ini.ValueExists(PRESETS_PARTS_SECTION, 'long#2'), 'old parts gone');
    finally
      Ini.Free;
    end;
    Check(PresetRead(Path, 'long', T) and (T = 'short'), 'short read back');

    { rename }
    CheckEq(PresetSave(Path, 'long', Long, Replaced), '', 'long again');
    CheckEq(PresetRename(Path, 'long', 'Big one'), '', 'renamed');
    Check(PresetRead(Path, 'Big one', T) and (T = Long), 'text and parts moved');
    Check(not PresetRead(Path, 'long', T), 'old name gone');
    Ini := TIniFile.Create(Path);
    try
      Check(not Ini.ValueExists(PRESETS_PARTS_SECTION, 'long#2'), 'old parts gone after rename');
    finally
      Ini.Free;
    end;
    CheckEq(PresetRename(Path, 'big one', 'BIG ONE'), '', 'a rename of case only');
    Check(PresetFind(Path, 'big one') = 'BIG ONE', 'new spelling');
    Check(PresetRename(Path, 'BIG ONE', 'alpha') <> '', 'onto another refused');
    Check(PresetRename(Path, 'nope', 'x') <> '', 'missing refused');
    Check(PresetRename(Path, 'alpha', 'a=') <> '', 'bad new name refused');
    CheckEq(PresetRename(Path, 'alpha', 'alpha'), 'It is already called "alpha".', 'same name');

    { delete }
    Check(PresetDelete(Path, 'big one'), 'deleted');
    Check(not PresetDelete(Path, 'big one'), 'twice: nothing');
    Ini := TIniFile.Create(Path);
    try
      Check(not Ini.ValueExists(PRESETS_PARTS_SECTION, 'BIG ONE#2'), 'its parts gone');
      { an older Studio's value, and one written by hand }
      Ini.WriteString(PRESETS_SECTION, 'old', 'SGVsbG8gd29ybGQ=');
      Ini.WriteString(PRESETS_SECTION, 'hand', 'just text!');
    finally
      Ini.Free;
    end;
    Check(PresetRead(Path, 'old', T) and (T = 'Hello world'), 'an old value reads');
    Check(PresetRead(Path, 'hand', T) and (T = 'just text!'), 'a hand-written value is itself');
    Names := PresetNames(Path);
    CheckEq(IntToStr(Length(Names)), '4', 'alpha, hand, old, REVIEWER');

    CheckEq(Base64EncodeBytes(Utf8BytesOf('')), '', 'b64 empty');
    CheckEq(Base64EncodeBytes(Utf8BytesOf('f')), 'Zg==', 'b64 1');
    CheckEq(Base64EncodeBytes(Utf8BytesOf('fo')), 'Zm8=', 'b64 2');
    CheckEq(Base64EncodeBytes(Utf8BytesOf('foobar')), 'Zm9vYmFy', 'b64 6');
    Check(Base64DecodeText('Zm9v'#13#10'YmE=', B) and (StringOfUtf8(B) = 'fooba'), 'b64 decode, breaks skipped');
    Check(Base64DecodeText('Zm9vYmE', B) and (StringOfUtf8(B) = 'fooba'), 'b64 without padding');
    Check(Base64DecodeText('-_8=', B) and (Length(B) = 2) and (B[0] = $FB) and (B[1] = $FF), 'url alphabet');
    Check(not Base64DecodeText('Zm9v!', B), 'bad char');
    Check(not Base64DecodeText('Zg==Zg', B), 'data after padding');
    Check(not Base64DecodeText('Z', B), 'a lone char');
  finally
    DeleteFile(Path);
  end;
end;

begin
  TestJson;
  TestSchemaForm;
  TestRoundTrip;
  TestResult;
  TestSignIn;
  TestPresets;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('studio_mcp_presets_tests: OK');
end.
