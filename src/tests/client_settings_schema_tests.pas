(*
  client_settings_schema_tests -- Studio's Settings without the UI
  (PasClaw.Client.SettingsSchema): the table generated from the web's
  SET_SECTIONS, reading config.json by dotted path, the editor text a field
  shows and the JSON it turns back into, the merge a Save sends (only what
  changed; every other key, masked secrets included, as it came), the line
  a save's answer comes to, and the search. And the lists Studio edits on
  its own pages (PasClaw.Client.SettingsLists): the fallback chain, the
  named subagents, the channels and the sounds' preview.
*)
program client_settings_schema_tests;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes,
  PasClaw.JSON,
  PasClaw.Client.SettingsSchema,
  PasClaw.Client.SettingsLists;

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
    begin
      Check(SS_FIELDS[I].Note <> '', SS_FIELDS[I].Path + ': says which card covers it');
      Check(SS_FIELDS[I].Card <> '', SS_FIELDS[I].Path + ': names the card a search keeps');
    end;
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
  for I := 0 to SS_FIELD_COUNT - 1 do
    Check(Copy(SS_FIELDS[I].Target, 1, 4) <> 'web:',
      SS_FIELDS[I].Path + ': no row sends Studio to the browser');
  Check(SS_FIELDS[F('fallbacks')].Where = swEditor, 'the chain has its editor');
  Eq(SS_FIELDS[F('fallbacks')].Card, 'fallbacks', 'which editor');
  Eq(SS_FIELDS[F('subagents')].Card, 'subagents', 'the subagents'' editor');
  Eq(SS_FIELDS[F('channels')].Card, 'channels', 'the channels'' editor');
  Eq(SS_FIELDS[F('$sounds')].Card, 'sounds', 'the sounds'' preview');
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
    Eq(SsValueText(Root, F('shell_backend_docker.image')), 'python:3.12-slim-bookworm', 'a text default');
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

procedure TestInFlight;
{ a save on its way: changes made meanwhile survive its answer }
var
  E, Snap: TSsEdits;
  C: TSsConfig;
begin
  E := TSsEdits.Create;
  C := TSsConfig.Create;
  try
    E.Put('gateway.port', '8090');
    E.Put('sounds.volume', '70');
    Snap := E.Snapshot;
    try
      Check(Snap.Count = 2, 'the snapshot carries what is changed');
      { while the save is on its way }
      E.Put('sounds.volume', '80');        { changed again }
      E.Put('gateway.log_level', 'warn');  { a new change }
      Check(Snap.TextOf('sounds.volume') = '70', 'the snapshot is not touched by later edits');
      Check(not Snap.Has('gateway.log_level'), 'nor gets new ones');
      E.Settle(Snap);
    finally
      Snap.Free;
    end;
    Check(not E.Has('gateway.port'), 'a key saved as it is now is settled');
    Check(E.Has('sounds.volume') and (E.TextOf('sounds.volume') = '80'),
      'a key changed again since stays, with its newer value');
    Check(E.Has('gateway.log_level'), 'a key changed during the save stays');
    Check(E.Count = 2, 'and nothing else');
    E.Settle(nil);
    Check(E.Count = 2, 'Settle(nil) changes nothing');
    { the file read again: a key it now says is no longer a change }
    Check(C.Load('{"sounds":{"volume":80},"gateway":{"port":8090}}'), 'reloaded');
    E.Prune(C);
    Check(not E.Has('sounds.volume'), 'a change the file now says is pruned');
    Check(E.Has('gateway.log_level'), 'a real change is kept');
    E.Put('zz.unknown', 'x');
    E.Prune(C);
    Check(not E.Has('zz.unknown'), 'a key the schema has no row for is pruned');
  finally
    E.Free;
    C.Free;
  end;
end;

procedure TestBarText;
var
  E: TSsEdits;
begin
  E := TSsEdits.Create;
  try
    Eq(SsBarText(False, E, 'Saved.', False), 'Saved.', 'nothing changed: the note');
    Eq(SsBarText(False, E, '', False), '', 'nothing at all');
    E.Put('gateway.port', '8090');
    Eq(SsBarText(False, E, 'Saved.', False), 'Not saved yet: Port.', 'a change wins over an old note');
    Eq(SsBarText(True, E, 'x', True), 'Saving...', 'saving wins');
    Eq(SsBarText(False, E, 'Not saved: HTTP 401.', True),
      'Not saved: HTTP 401. The change is kept: Save to try again.',
      'a failed save''s reason wins over the change count');
    E.Put('sounds.volume', '75');
    Eq(SsBarText(False, E, 'Not saved: no answer.', True),
      'Not saved: no answer. The 2 changes are kept: Save to try again.', 'two kept');
    Eq(SsBarText(False, E, '', True), '2 changes not saved yet: Port, Volume.',
      'an empty error note does not hide the changes');
    E.Clear;
    Eq(SsBarText(False, E, 'Could not read the settings: x', True), 'Could not read the settings: x',
      'an error with no changes');
    Eq(SsPendingText(nil), '', 'no edits');
  finally
    E.Free;
  end;
end;

procedure TestCardsForQuery;
var
  K: TSsStrings;

  function Has(const Key: string): Boolean;
  var
    I: Integer;
  begin
    Result := False;
    for I := 0 to High(K) do
      if K[I] = Key then
        Result := True;
  end;

begin
  Check(Length(SsCardsForQuery('')) = 0, 'no search: no cards kept');
  K := SsCardsForQuery('tts.engine');
  Check(Has('voice-tts'), 'tts.engine keeps the Reading aloud card');
  Check(not Has('voice-stt'), 'and not the Dictation card');
  K := SsCardsForQuery('default_model');
  Check(Has('providers-main') and (Length(K) = 1), 'default_model keeps the Main model card only');
  K := SsCardsForQuery('speech to text');
  Check(Has('voice-stt'), 'a label''s words find the Dictation card');
  K := SsCardsForQuery('easy');
  Check(Has('providers-second'), 'the auto-router keeps the Second model card');
  K := SsCardsForQuery('gateway.port');
  Check(Length(K) = 0, 'a field drawn from the schema keeps no card');
  K := SsCardsForQuery('voice');
  Check(Length(K) = Length(SsCardsForQuery('voice')), 'stable');
  Check(Has('voice-tts'), 'voice keeps Reading aloud');
  K := SsCardsForQuery('wyoming');
  Check(Has('voice-tts') and Has('voice-stt'), 'a key on both cards keeps both, once each');
  Check(Length(K) = 2, 'no duplicates');
end;

procedure TestListFields;
var
  Fs: TSlFields;
  Vals, Caps: TSlStrings;
  I: Integer;
begin
  Fs := SlFields('subagents');
  Check(Length(Fs) = 6, 'a subagent has the web''s six fields');
  Eq(Fs[0].Key, 'name', 'name first');
  Check(Fs[0].Required, 'and needed');
  Eq(Fs[1].Key, 'model', 'then the model');
  Check(Fs[1].Kind = slModel, 'a model picker');
  Check(Fs[3].Kind = slTextArea, 'the system prompt is a text area');
  Check(Fs[4].Kind = slList, 'the tools a list');
  Eq(Fs[4].AddCaption, 'Add a tool', 'its add button');
  Check(Fs[5].Kind = slNum, 'the iteration cap a number');
  Eq(Fs[5].Hint, '0 means the default (4).', 'its line');
  Fs := SlFields('channels');
  Check(Length(Fs) = 3, 'a channel has three');
  Check(Fs[2].Kind = slSecret, 'the target is a secret');
  SlSelectOptions(Fs[1], Vals, Caps);
  Check(Length(Vals) = 6, 'six kinds');
  Eq(Vals[0], 'discord', 'discord first');
  Eq(Caps[3], 'Generic webhook', 'a kind''s caption');
  Eq(SlNoun('channels'), 'channel', 'what one is called');
  Check(Length(SlFields('nothing')) = 0, 'no fields for an unknown list');
  Check(Pos('"kind":"discord"', SlNewItem('channels')) > 0, 'a new channel is a Discord one');
  Check(SlSoundKindCount = 7, 'seven sounds');
  for I := 0 to SlSoundKindCount - 1 do
    Check(SlSoundSample(SlSoundKinds[I]) <> '', SlSoundKinds[I] + ' has words for Droid');
  Eq(SlSoundSample('background'), 'The background job is finished.', 'the web''s sample');
  Eq(SlSoundCaption('question'), 'needs you', 'question''s button');
  Eq(SlSoundCaption('done'), 'done', 'the others by name');
end;

procedure TestListChecks;
const
  BASE = '[{"name":"ops","kind":"slack","target":"' + SlMask + '"},' +
    '{"name":"dev","kind":"discord","target":"' + SlMask + '"}]';
begin
  Eq(SlCheckList('channels', BASE, [0, 1], BASE), '', 'the file as it is');
  Eq(SlCheckList('channels', 'nope', [0, 1], BASE), 'the list did not come out as JSON',
    'not JSON');
  Eq(SlCheckList('channels', '[{"name":"ops","kind":"slack","target":"' + SlMask + '"},' +
    '{"name":"","kind":"discord","target":"x"}]', [0, -1], BASE),
    'Give the channel a name.', 'a new one without a name');
  Eq(SlCheckList('channels', '[{"name":"ops","kind":"slack","target":"' + SlMask + '"},' +
    '{"name":" ops ","kind":"discord","target":"x"}]', [0, -1], BASE),
    'Another channel is already called "ops".', 'a new one with a name taken');
  Eq(SlCheckList('channels', '[{"name":"ops2","kind":"slack","target":"' + SlMask + '"}]',
    [0], BASE),
    'The saved target belongs to "ops". Enter it again to rename, or keep the old name.',
    'a rename cannot keep a masked secret');
  Eq(SlCheckList('channels', '[{"name":"ops2","kind":"slack","target":"https://x"}]',
    [0], BASE), '', 'a rename with the secret typed again');
  Eq(SlCheckList('channels', '[{"name":"dev","kind":"slack","target":"https://x"},' +
    '{"name":"dev","kind":"discord","target":"' + SlMask + '"}]', [0, 1], BASE),
    'Another channel is already called "dev".', 'a rename onto another''s name');
  Eq(SlCheckList('channels', '[{"name":"dev","kind":"discord","target":"' + SlMask + '"}]',
    [1], BASE), '', 'one removed: the other keeps its secret');
  Eq(SlCheckList('subagents', '[{"name":"rev","model":""}]', [-1], '[]'), '',
    'a subagent needs only a name');
  Eq(SlCheckList('subagents', '[{"name":"","model":""}]', [-1], '[]'),
    'Give the subagent a name.', 'its name');
end;

procedure TestFallbacks;
var
  Root: TJsonObject;
  P, M: TSlStrings;
  T: string;
  E: TSsEdits;
  Merged, Err: string;
begin
  Root := TJsonObject.Parse('{"fallbacks":["openai","gemini"],"fallback_models":["gpt-x"]}');
  try
    T := SlFallbacksText(Root);
    SlFallbacksRows(T, P, M);
    Check(Length(P) = 2, 'two steps');
    Eq(P[1], 'gemini', 'in order');
    Eq(M[0], 'gpt-x', 'a step''s model');
    Eq(M[1], '', 'a step with none');
    Eq(SsValueText(Root, F('fallbacks')), T, 'the schema shows the chain as its editor does');
  finally
    Root.Free;
  end;
  Eq(SlCheckFallbacks(SlFallbacksFrom(['openai', ''], ['', ''])),
    'Choose a provider for every fallback.', 'a step with no provider');
  Eq(SlCheckFallbacks(SlFallbacksFrom(['openai'], [''])), '', 'a whole chain');
  Eq(SlCheckFallbacks('nope'), 'the chain did not come out as JSON', 'not JSON');

  Root := TJsonObject.Parse('{"a":1}');
  try
    SlFallbacksApply(Root, SlFallbacksFrom([], []));
    Check(not Root.Has('fallbacks'), 'an empty chain is not written where there was none');
    Check(not Root.Has('fallback_models'), 'nor its models');
    SlFallbacksApply(Root, SlFallbacksFrom(['openai'], ['']));
    EqJ(SsGetRaw(Root, 'fallbacks'), '["openai"]', 'a step written');
    Check(not Root.Has('fallback_models'), 'no models: none written');
    SlFallbacksApply(Root, SlFallbacksFrom(['openai', 'gemini'], ['', 'g-2']));
    EqJ(SsGetRaw(Root, 'fallback_models'), '["","g-2"]', 'a model: all written, by step');
    SlFallbacksApply(Root, SlFallbacksFrom([], []));
    EqJ(SsGetRaw(Root, 'fallbacks'), '[]', 'emptied: kept as an empty list');
    EqJ(SsGetRaw(Root, 'fallback_models'), '[]', 'its models too, as the file had them');
  finally
    Root.Free;
  end;

  E := TSsEdits.Create;
  try
    E.Put('fallbacks', SlFallbacksFrom(['gemini'], ['g-3']));
    { as Studio's editor writes it (Delphi's ToJSON escapes the mask) }
    E.Put('channels', '[{"name":"ops","kind":"slack","target":"\u2022\u2022\u2022"},' +
      '{"name":"new","kind":"discord","target":"https://d"}]');
    Check(E.Apply('{"fallbacks":["openai"],"channels":[{"name":"ops","kind":"slack",' +
      '"target":"\u2022\u2022\u2022"}],"x":2}', Merged, Err), 'lists merge: ' + Err);
    Root := TJsonObject.Parse(Merged);
    try
      EqJ(SsGetRaw(Root, 'fallbacks'), '["gemini"]', 'the chain saved');
      EqJ(SsGetRaw(Root, 'fallback_models'), '["g-3"]', 'with its models');
      Check(Pos('"new"', SsGetRaw(Root, 'channels')) > 0, 'a channel added');
      (* the saved one goes back as its mask, and the gateway puts the
         value back by the name. How the mask's bytes survive re-encoding
         is Delphi's here (FPC on a C locale turns non-ASCII into "?", see
         json_utf8_roundtrip_tests), so only that the entry keeps a target *)
      Check(Pos('"name" : "ops", "kind" : "slack", "target" : "', Merged) > 0,
        'the saved channel keeps its target: ' + Merged);
      Eq(SsGetRaw(Root, 'x'), '2', 'the rest kept');
    finally
      Root.Free;
    end;
    E.Put('fallbacks', SlFallbacksFrom([''], ['']));
    Check(not E.Apply('{}', Merged, Err), 'a step with no provider is refused');
    Check(Pos('Choose a provider for every fallback.', Err) > 0, 'in the web''s words: ' + Err);
    E.Put('fallbacks', SlFallbacksFrom([], []));
    E.Put('channels', '{"not":"a list"}');
    Check(not E.Apply('{}', Merged, Err), 'a list must be a list');
  finally
    E.Free;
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
  TestInFlight;
  TestBarText;
  TestCardsForQuery;
  TestSearch;
  TestListFields;
  TestListChecks;
  TestFallbacks;
  if Failures > 0 then
  begin
    WriteLn('client_settings_schema_tests: ', Failures, ' of ', Checks, ' failed');
    Halt(1);
  end;
  WriteLn('client_settings_schema_tests: ', Checks, ' checks passed');
end.
