(*
  client_settings_schema_tests -- Studio's Settings without the UI
  (PasClaw.Client.SettingsSchema): the table generated from the web's
  SET_SECTIONS, reading config.json by dotted path, the editor text a field
  shows and the JSON it turns back into, the merge a Save sends (only what
  changed; every other key, masked secrets included, as it came), the line
  a save's answer comes to, and the search.
*)
program client_settings_schema_tests;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes,
  PasClaw.JSON,
  PasClaw.Client.SettingsSchema;

var
  Failures: Integer = 0;
  Checks: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  Inc(Checks);
  if not Cond then
  begin
    Inc(Failures);
    WriteLn('  FAIL: ', Msg);
  end;
end;

procedure Eq(const Got, Want, Msg: string);
begin
  Check(Got = Want, Msg + ': got <' + Got + '>, want <' + Want + '>');
end;

function Tight(const S: string): string;
{ JSON text without the spaces one JSON library puts in and another not }
var
  I: Integer;
  InStr: Boolean;
begin
  Result := '';
  InStr := False;
  for I := 1 to Length(S) do
  begin
    if (S[I] = '"') and ((I = 1) or (S[I - 1] <> '\')) then
      InStr := not InStr;
    if InStr or (S[I] <> ' ') then
      Result := Result + S[I];
  end;
end;

procedure EqJ(const Got, Want, Msg: string);
begin
  Eq(Tight(Got), Want, Msg);
end;

function F(const Path: string): Integer;
begin
  Result := SsFindField(Path);
  Check(Result >= 0, 'field ' + Path + ' is in the schema');
  if Result < 0 then
    Result := 0;
end;

procedure TestTable;
var
  I, G, Generic: Integer;
  Vals, Caps: TSsStrings;
begin
  Check(SS_FIELD_COUNT > 150, 'the schema carries the web''s fields');
  Generic := 0;
  for I := 0 to SS_FIELD_COUNT - 1 do
  begin
    G := SS_FIELDS[I].Group;
    Check((G >= 0) and (G < SS_GROUP_COUNT), SS_FIELDS[I].Path + ' has a group');
    Check(SS_FIELDS[I].Caption <> '', SS_FIELDS[I].Path + ' has a label');
    if SS_FIELDS[I].Where = swGeneric then
    begin
      Inc(Generic);
      Check(not (SS_FIELDS[I].Kind in [sfCards, sfFallbacks, sfAction]),
        SS_FIELDS[I].Path + ': a generic row has a control');
    end;
    if SS_FIELDS[I].Where = swLink then
      Check((SS_FIELDS[I].Target <> '') and (SS_FIELDS[I].Button <> ''),
        SS_FIELDS[I].Path + ': a link row has a target and a button');
    if SS_FIELDS[I].Where = swSpecial then
      Check(SS_FIELDS[I].Note <> '', SS_FIELDS[I].Path + ': says which card covers it');
    if SS_FIELDS[I].Kind = sfSelect then
    begin
      SsOptions(I, Vals, Caps);
      Check(Length(Vals) > 0, SS_FIELDS[I].Path + ' has choices');
      Check(Length(Vals) = Length(Caps), SS_FIELDS[I].Path + ' has a caption per choice');
    end;
  end;
  Check(Generic > 100, 'most fields are drawn from the schema');
  for I := 0 to SS_GROUP_COUNT - 1 do
    Check((SS_GROUPS[I].Section >= 0) and (SS_GROUPS[I].Section < SS_SECTION_COUNT),
      'group ' + SS_GROUPS[I].Title + ' has a section');
  Check(SS_SECTIONS[SsFindSection('voice')].Page = 'Voice', 'voice lands on the Voice page');
  Check(SS_FIELDS[F('tts.engine')].Where = swSpecial, 'the Voice card covers tts.engine');
  Check(SS_FIELDS[F('crons')].Where = swLink, 'crons opens the Cron tab');
  Eq(SS_FIELDS[F('crons')].Target, 'tab:Cron', 'crons'' target');
  Check(SS_FIELDS[F('computer_use.quiet_ms')].Where = swGeneric, 'computer_use.quiet_ms is drawn');
  Eq(SS_FIELDS[F('computer_use.quiet_ms')].Units, 'ms', 'its unit');
  Eq(SS_FIELDS[F('computer_use.quiet_ms')].MaxV, '60000', 'its limit');
  SsOptions(F('execute_code.default_lang'), Vals, Caps);
  Check((Length(Vals) > 2) and (Vals[0] = 'auto'), 'the code languages start at Automatic');
  Check(SS_FIELDS[F('diagnostics.otel.sampleRate')].Kind = sfNum, 'sampleRate is a number');
  Check(sffFloat in SS_FIELDS[F('diagnostics.otel.sampleRate')].Flags, 'with a fraction');
end;

procedure TestPaths;
var
  Root: TJsonObject;
begin
  Root := TJsonObject.Parse('{"a":{"b":{"c":5}},"s":"x","top":true}');
  try
    Eq(SsGetRaw(Root, 'a.b.c'), '5', 'a nested number');
    Eq(SsGetRaw(Root, 's'), '"x"', 'a top-level string');
    Eq(SsGetRaw(Root, 'a.x.c'), '', 'a path that is not there');
    Eq(SsGetRaw(Root, 's.deeper'), '', 'through a string');
    SsSetRaw(Root, 'a.b.d', '"new"');
    Eq(SsGetRaw(Root, 'a.b.d'), '"new"', 'set beside an existing key');
    Eq(SsGetRaw(Root, 'a.b.c'), '5', 'and the neighbour is kept');
    SsSetRaw(Root, 'n.m.k', '[1,2]');
    EqJ(SsGetRaw(Root, 'n.m.k'), '[1,2]', 'set makes the objects on the way');
    SsSetRaw(Root, 'a.b.c', '');
    Eq(SsGetRaw(Root, 'a.b.c'), '', 'Raw '''' takes the key out');
    SsSetRaw(Root, 'gone.x', '');
    Eq(SsGetRaw(Root, 'gone'), '', 'taking out under a missing key makes nothing');
    SsSetRaw(Root, 's', 'false');
    Eq(SsGetRaw(Root, 's'), 'false', 'a value replaced by another type');
  finally
    Root.Free;
  end;
end;

procedure TestText;
var
  Root: TJsonObject;
  Raw, Err: string;
begin
  Root := TJsonObject.Parse('{"computer_use":{"quiet_ms":1500},' +
    '"sandbox":{"allow_read_paths":["^/a","^/b"]},"web_search":{"api_key":"\u2022\u2022\u2022"},' +
    '"gateway":{"port":9000}}');
  try
    Eq(SsValueText(Root, F('computer_use.quiet_ms')), '1500', 'a number from the file');
    Eq(SsValueText(Root, F('computer_use.max_image_edge')), '1568', 'a number left out: the default');
    Eq(SsValueText(Root, F('computer_use.enabled')), 'false', 'a bool left out: the default');
    Eq(SsValueText(Root, F('shell_backend_docker.image')), 'debian:bookworm-slim', 'a text default');
    Eq(SsValueText(Root, F('sandbox.allow_read_paths')), '^/a'#10'^/b', 'a list, a line per item');
    Eq(SsValueText(Root, F('sandbox.allow_write_paths')), '', 'an empty list');
    Check(SsValueText(Root, F('web_search.api_key')) <> '', 'a masked secret shows its mask');
    Eq(SsValueText(Root, F('diagnostics.otel.sampleRate')), '1', 'a float default');

    Check(SsTextToRaw(F('gateway.port'), '8089', Raw, Err), 'a port');
    Eq(Raw, '8089', 'as JSON');
    Check(not SsTextToRaw(F('gateway.port'), '70000', Raw, Err), 'a port out of range is refused');
    Eq(Err, 'at most 65535', 'with the reason');
    Check(not SsTextToRaw(F('gateway.port'), '80.5', Raw, Err), 'a fraction where a whole number goes');
    Check(not SsTextToRaw(F('gateway.port'), 'abc', Raw, Err), 'not a number');
    Check(SsTextToRaw(F('diagnostics.otel.sampleRate'), '0.25', Raw, Err), 'a fraction');
    Eq(Raw, '0.25', 'as JSON');
    Check(SsTextToRaw(F('sandbox.allow_read_paths'), ' ^/x '#13#10#10'^/y', Raw, Err), 'a list');
    EqJ(Raw, '["^/x","^/y"]', 'trimmed, empty lines dropped');
    Check(SsTextToRaw(F('shell_backend_docker.image'), 'a "quoted" \ image', Raw, Err), 'text');
    Eq(Raw, '"a \"quoted\" \\ image"', 'escaped');
    Check(not SsTextToRaw(F('gateway.bind_addr'), '  ', Raw, Err), 'a required text left empty');
    Check(SsTextToRaw(F('permissions'), '[ {"tool":"fs_*","action":"allow"} ]', Raw, Err), 'JSON');
    Check(Pos('"fs_*"', Raw) > 0, 'kept');
    Check(not SsTextToRaw(F('permissions'), '[ {"tool": ', Raw, Err), 'broken JSON is refused');
    Check(SsTextToRaw(F('auto_router.weights'), '', Raw, Err) and (Raw = ''),
      'an emptied JSON block is taken out');
    Check(not SsTextToRaw(F('diagnostics.otel.headers'), '[1]', Raw, Err), 'headers must be an object');
    Check(not SsTextToRaw(F('crons'), '[]', Raw, Err), 'a card list is not edited here');

    Check(not SsChanged(Root, F('computer_use.max_image_edge'), '1568'), 'the default is no change');
    Check(not SsChanged(Root, F('computer_use.quiet_ms'), '1500.0'), 'the same number written another way');
    Check(SsChanged(Root, F('computer_use.quiet_ms'), '1600'), 'another number');
    Check(not SsChanged(Root, F('sandbox.allow_read_paths'), '^/a'#13#10'^/b'#13#10), 'the same list');
  finally
    Root.Free;
  end;
end;

procedure TestMerge;
const
  FILE_JSON =
    '{"default_provider":"anthropic","providers":[{"name":"anthropic","api_key":"\u2022\u2022\u2022"}],' +
    '"unknown_key":{"keep":[1,2,3]},"computer_use":{"enabled":true},"tts":{"engine":"darian"}}';
var
  E: TSsEdits;
  Merged, Err: string;
  O: TJsonObject;
begin
  E := TSsEdits.Create;
  try
    E.Put('computer_use.quiet_ms', '2000');
    E.Put('gateway.port', '8090');
    E.Put('gateway.port', '8091');        { the last edit wins }
    E.Put('computer_use.max_image_edge', '1568');   { the default: not written }
    E.Put('sounds.on_reply', 'false');
    E.Put('allow_senders', 'telegram:1'#10'slack:U2');
    Check(E.Count = 5, 'one entry per path');
    Check(E.Has('gateway.port') and (E.TextOf('gateway.port') = '8091'), 'Put replaces');
    Check(E.Apply(FILE_JSON, Merged, Err), 'the merge: ' + Err);
    O := TJsonObject.Parse(Merged);
    try
      Eq(SsGetRaw(O, 'computer_use.quiet_ms'), '2000', 'a new key in an existing block');
      Eq(SsGetRaw(O, 'computer_use.enabled'), 'true', 'its neighbour kept');
      Eq(SsGetRaw(O, 'gateway.port'), '8091', 'a new block');
      Eq(SsGetRaw(O, 'computer_use.max_image_edge'), '', 'a default left out of the file');
      Eq(SsGetRaw(O, 'sounds.on_reply'), 'false', 'a bool');
      EqJ(SsGetRaw(O, 'allow_senders'), '["telegram:1","slack:U2"]', 'a list');
      EqJ(SsGetRaw(O, 'unknown_key'), '{"keep":[1,2,3]}', 'a key the schema has no row for');
      Check(Pos('anthropic', SsGetRaw(O, 'providers')) > 0, 'the providers kept');
      Check(Pos('\u2022', LowerCase(Merged)) + Pos(#$E2#$80#$A2, Merged) > 0,
        'the masked key goes back as its mask');
      Eq(SsGetRaw(O, 'tts.engine'), '"darian"', 'a key no edit touched');
    finally
      O.Free;
    end;
    E.Drop('gateway.port');
    Check(not E.Has('gateway.port'), 'Drop');
    E.Put('gateway.port', '0');
    Check(not E.Apply(FILE_JSON, Merged, Err), 'a refused value stops the merge');
    Check(Pos('Port', Err) = 1, 'naming the field: ' + Err);
    E.Clear;
    Check(not E.Apply('not json', Merged, Err), 'a file that is not JSON');
  finally
    E.Free;
  end;
end;

procedure TestNote;
begin
  Eq(SsSaveNote('{"saved":true,"applied":true,"note":"x","applied_now":["tts.engine","sounds.on_reply"],' +
    '"after_restart":["gateway.port"]}'),
    'Saved. Applied now: Voice engine, When a reply is done. After the gateway restarts: Port.',
    'both lists, by label');
  Eq(SsSaveNote('{"saved":true,"applied_now":["computer_use.enabled"],"after_restart":[]}'),
    'Saved and applied now: See the screen.', 'only live');
  Eq(SsSaveNote('{"saved":true,"applied_now":[],"after_restart":["shell_timeout_sec","zz.unknown"]}'),
    'Saved. After the gateway restarts: Command time limit, zz.unknown.', 'only later, an unknown key by path');
  Eq(SsSaveNote('{"saved":true,"applied_now":[],"after_restart":[]}'),
    'Saved; nothing changed in config.json.', 'nothing');
  Eq(SsSaveNote('{"saved":true,"note":"provider applied"}'), 'Saved: provider applied',
    'an older gateway''s note');
  Eq(SsLabelOf('diagnostics.otel.headers.x-key'), 'Headers', 'a key under a field''s block');
end;

procedure TestConfig;
var
  C: TSsConfig;
  N: TSsStrings;
begin
  C := TSsConfig.Create;
  try
    Check(not C.Load('nope'), 'not JSON');
    Check(not C.Loaded, 'and nothing loaded');
    Check(C.Load('{"providers":[{"name":"anthropic"},{"name":"local"},{"x":1}],' +
      '"channels":[{"name":"ops","kind":"slack"}],"gateway":{"port":9000}}'), 'loaded');
    N := C.Names('providers', 'name');
    Check((Length(N) = 2) and (N[0] = 'anthropic') and (N[1] = 'local'), 'the providers'' names');
    N := C.Names('channels', 'name');
    Check((Length(N) = 1) and (N[0] = 'ops'), 'the channels'' names');
    N := C.Names('crons', 'id');
    Check(Length(N) = 0, 'no such list');
    Eq(C.ValueText(F('gateway.port')), '9000', 'a value');
    Check(C.Changed(F('gateway.port'), '9001'), 'a change');
    Check(not C.Changed(F('gateway.port'), '9000'), 'not a change');
    Eq(C.Raw('gateway.port'), '9000', 'raw');
  finally
    C.Free;
  end;
end;

procedure TestSearch;
begin
  Check(SsFieldMatches(F('computer_use.quiet_ms'), ''), 'an empty search matches all');
  Check(SsFieldMatches(F('computer_use.quiet_ms'), 'MOUSE wait'), 'words of the label, any case');
  Check(SsFieldMatches(F('computer_use.quiet_ms'), 'quiet_ms'), 'the path');
  Check(SsFieldMatches(F('gateway.port'), 'security'), 'the section title');
  Check(not SsFieldMatches(F('gateway.port'), 'mouse'), 'not another field''s words');
end;

begin
  TestTable;
  TestPaths;
  TestText;
  TestMerge;
  TestNote;
  TestConfig;
  TestSearch;
  if Failures > 0 then
  begin
    WriteLn('client_settings_schema_tests: ', Failures, ' of ', Checks, ' failed');
    Halt(1);
  end;
  WriteLn('client_settings_schema_tests: ', Checks, ' checks passed');
end.
