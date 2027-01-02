program config_profile_tests;
(*
  PR #291: configuration profile machinery.

  Coverage:
    - Built-in catalogue: ListAvailableProfiles returns the five
      built-ins, each with a non-empty description.
    - LookupProfile + ResolveProfileBodies handle the base case,
      inheritance, and the error paths (unknown name, cycle).
    - max-build inherits low-token; both layers come back in the
      right order (parent first, child last).
    - User profile at $PASCLAW_HOME/profiles/<name>.json shadows a
      built-in with the same name.
    - ExtractProfileField pulls the "profile" key out of a config.json
      blob; returns '' on absent / malformed input.
    - End-to-end LoadConfig(name) applies the profile fields, and an
      operator config.json value wins over the profile value.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  SysUtils,
  PasClaw.Config,
  PasClaw.Config.Profile,
  PasClaw.Config.Guide,
  PasClaw.Providers.Catalog,
  PasClaw.Utils;

procedure Fail_(const Msg: string);
begin WriteLn('FAIL: ' + Msg); Halt(1); end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin if not Cond then Fail_(Msg); end;

procedure AssertEqS(const Got, Want, Msg: string);
begin if Got <> Want then Fail_(Msg + ' (got "' + Got + '", want "' + Want + '")'); end;

procedure AssertEqI(Got, Want: Integer; const Msg: string);
begin if Got <> Want then Fail_(Msg + ' (got ' + IntToStr(Got) + ', want ' + IntToStr(Want) + ')'); end;

var
  Home: string;

procedure TestCatalogue;
var
  Profiles: TProfileSpecArray;
  i: Integer;
  HaveStock, HaveBaseline, HaveLowToken, HaveSecurity, HaveMaxBuild, HaveAllOn: Boolean;
begin
  Profiles := ListAvailableProfiles(Home);
  AssertTrue(Length(Profiles) >= 6, 'at least six built-ins');
  HaveStock := False; HaveBaseline := False; HaveLowToken := False;
  HaveSecurity := False; HaveMaxBuild := False; HaveAllOn := False;
  for i := 0 to High(Profiles) do
  begin
    AssertTrue(Profiles[i].Description <> '', 'profile "' + Profiles[i].Name + '" has a description');
    if Profiles[i].Name = 'stock'     then HaveStock     := True;
    if Profiles[i].Name = 'baseline'  then HaveBaseline  := True;
    if Profiles[i].Name = 'low-token' then HaveLowToken  := True;
    if Profiles[i].Name = 'security'  then HaveSecurity  := True;
    if Profiles[i].Name = 'max-build' then HaveMaxBuild  := True;
    if Profiles[i].Name = 'all-on'    then HaveAllOn     := True;
  end;
  AssertTrue(HaveStock,    'stock present');
  AssertTrue(HaveBaseline, 'baseline present');
  AssertTrue(HaveLowToken, 'low-token present');
  AssertTrue(HaveSecurity, 'security present');
  AssertTrue(HaveMaxBuild, 'max-build present');
  AssertTrue(HaveAllOn,    'all-on present');
  AssertTrue(IsBuiltinProfile('stock'),    'stock is built-in');
  AssertTrue(IsBuiltinProfile('baseline'), 'baseline is built-in');
  AssertTrue(not IsBuiltinProfile('not-a-real-one'), 'unknown is not built-in');
end;

(* PR #291 follow-up: `stock` mirrors TConfig.Create defaults so
   applying it is a no-op. The drift test: load a fresh TConfig, snap
   the relevant booleans/ints, then apply `stock`, then compare. They
   must match -- a divergence means the stock profile and
   TConfig.Create have drifted. *)
procedure TestStockMatchesDefaults;
var
  Fresh, Stocked: TConfig;
begin
  Fresh   := TConfig.Create;
  Stocked := LoadConfig('stock');
  try
    AssertTrue(Fresh.VaultToolsEnabled    = Stocked.VaultToolsEnabled,    'stock: vault_tools_enabled');
    AssertTrue(Fresh.WebFetchEnabled      = Stocked.WebFetchEnabled,      'stock: web_fetch_enabled');
    AssertTrue(Fresh.VectorSearchEnabled  = Stocked.VectorSearchEnabled,  'stock: vector_search_enabled');
    AssertTrue(Fresh.RenderMarkdown       = Stocked.RenderMarkdown,       'stock: render_markdown');
    AssertTrue(Fresh.PromptwareEnabled    = Stocked.PromptwareEnabled,    'stock: promptware_enabled');
    AssertTrue(Fresh.CondenseReversible   = Stocked.CondenseReversible,   'stock: condense_reversible');
    AssertTrue(Fresh.HashlineEnabled      = Stocked.HashlineEnabled,      'stock: hashline_enabled');
    AssertTrue(Fresh.ToolOutputCap        = Stocked.ToolOutputCap,        'stock: tool_output_cap');
    AssertTrue(Fresh.OrientTaskAware      = Stocked.OrientTaskAware,      'stock: orient_task_aware');
    AssertTrue(Fresh.StatsCollectionEnabled = Stocked.StatsCollectionEnabled, 'stock: stats_collection_enabled');
    AssertTrue(Fresh.CheckpointsEnabled   = Stocked.CheckpointsEnabled,   'stock: checkpoints_enabled');
    AssertTrue(Fresh.SelfImprovingSkills.SelfManage =
               Stocked.SelfImprovingSkills.SelfManage,
               'stock: self_improving_skills.self_manage');
    AssertTrue(Fresh.SelfImprovingSkills.ProgressiveDisclosure =
               Stocked.SelfImprovingSkills.ProgressiveDisclosure,
               'stock: self_improving_skills.progressive_disclosure');
    AssertTrue(Fresh.SelfImprovingSkills.AutoApprove =
               Stocked.SelfImprovingSkills.AutoApprove,
               'stock: self_improving_skills.auto_approve');
    AssertTrue(Fresh.SelfImprovingSkills.Distiller.Enabled =
               Stocked.SelfImprovingSkills.Distiller.Enabled,
               'stock: self_improving_skills.distiller.enabled');
    AssertTrue(Fresh.AutoRouter.Enabled   = Stocked.AutoRouter.Enabled,   'stock: auto_router.enabled');
    AssertTrue(Fresh.PromptCache.Enabled  = Stocked.PromptCache.Enabled,  'stock: prompt_cache.enabled');
    AssertTrue(Fresh.Sandbox.RestrictToWorkspace =
               Stocked.Sandbox.RestrictToWorkspace,
               'stock: sandbox.restrict_to_workspace');
    AssertTrue(Fresh.Sandbox.ShellDenyEnabled =
               Stocked.Sandbox.ShellDenyEnabled,
               'stock: sandbox.shell_deny_enabled');
    AssertTrue(Fresh.Sandbox.BlockPrivateNetworks =
               Stocked.Sandbox.BlockPrivateNetworks,
               'stock: sandbox.block_private_networks');
  finally
    Stocked.Free;
    Fresh.Free;
  end;
end;

procedure TestResolveSingleLayer;
var
  Bodies: TProfileBodyArray;
  Err: string;
begin
  AssertTrue(ResolveProfileBodies(Home, 'low-token', Bodies, Err),
             'resolve low-token: ' + Err);
  AssertEqI(Length(Bodies), 1, 'low-token has one layer');
  AssertTrue(Pos('"condense_reversible":true', Bodies[0]) > 0,
             'low-token body contains condense_reversible');
end;

procedure TestResolveInherits;
var
  Bodies: TProfileBodyArray;
  Err: string;
begin
  { max-build _inherits low-token. Resolution order is parent first,
    so Bodies[0] should be low-token and Bodies[1] should be max-build. }
  AssertTrue(ResolveProfileBodies(Home, 'max-build', Bodies, Err),
             'resolve max-build: ' + Err);
  AssertEqI(Length(Bodies), 2, 'max-build has two layers');
  AssertTrue(Pos('"_description":"Minimise tokens', Bodies[0]) > 0,
             'first layer is low-token (the parent)');
  AssertTrue(Pos('"_description":"Best settings', Bodies[1]) > 0,
             'second layer is max-build itself');

  { all-on _inherits max-build, which itself _inherits low-token.
    So three layers in transitive order: low-token, max-build, all-on. }
  AssertTrue(ResolveProfileBodies(Home, 'all-on', Bodies, Err),
             'resolve all-on: ' + Err);
  AssertEqI(Length(Bodies), 3, 'all-on resolves three layers');
end;

procedure TestUnknownProfile;
var
  Bodies: TProfileBodyArray;
  Err: string;
begin
  AssertTrue(not ResolveProfileBodies(Home, 'not-a-real-one', Bodies, Err),
             'unknown profile rejected');
  AssertTrue(Pos('not found', Err) > 0, 'error message mentions not found');
end;

procedure TestUserProfileShadowsBuiltin;
var
  Bodies: TProfileBodyArray;
  Err, ProfilesDir: string;
  Spec: TProfileSpec;
  Body: string;
begin
  ProfilesDir := JoinPath(Home, 'profiles');
  EnsureDir(ProfilesDir);
  { Write a user "low-token" that sets a distinctive field so we can
    confirm it WINS over the built-in. }
  WriteFileText(JoinPath(ProfilesDir, 'low-token.json'),
    '{"_description":"USER override low-token","tool_output_cap":4242}');
  try
    AssertTrue(LookupProfile(Home, 'low-token', Spec, Body),
               'lookup low-token after user shadow');
    AssertTrue(Pos('USER override', Body) > 0, 'user body wins');
    AssertEqS(Spec.Source, JoinPath(ProfilesDir, 'low-token.json'),
              'source is the user file path');
  finally
    DeleteFile(JoinPath(ProfilesDir, 'low-token.json'));
  end;
end;

(* The fast-model table.

   Not a capability probe -- no API answers "which of your models is
   cheapest" -- so it is a table, and a table goes stale. What must hold is
   the SHAPE: a provider we know returns something, one we do not returns
   empty so the caller keeps the model it already had rather than being
   handed a guess that does not exist on that account. *)
procedure TestFastModelCatalog;
begin
  AssertTrue(FastModelFor('gemini') <> '', 'gemini has a fast model');
  AssertTrue(Pos('lite', LowerCase(FastModelFor('gemini'))) > 0,
             'and it is a lite one');
  AssertTrue(FastModelFor('anthropic') <> '', 'anthropic has one');
  AssertTrue(FastModelFor('openai') <> '', 'openai has one');
  AssertTrue(FastModelFor('GEMINI') = FastModelFor('gemini'),
             'the lookup is case-insensitive');
  AssertTrue(FastModelFor('  gemini  ') = FastModelFor('gemini'),
             'and tolerates surrounding space');
  { A proxy whose model names are the upstream's cannot be guessed at. }
  AssertEqS(FastModelFor('litellm'), '', 'a proxy gets no guess');
  AssertEqS(FastModelFor('ollama'), '', 'nor does a local server');
  AssertEqS(FastModelFor(''), '', 'nor does an unnamed provider');
  AssertEqS(FastModelFor('nonesuch'), '', 'nor an unknown one');
end;

procedure TestExtractProfileField;
begin
  AssertEqS(ExtractProfileField('{"profile":"low-token"}'),
            'low-token', 'extract profile field');
  AssertEqS(ExtractProfileField('{"other":"x"}'),
            '', 'absent returns empty');
  AssertEqS(ExtractProfileField(''), '', 'empty body returns empty');
  AssertEqS(ExtractProfileField('not-json'), '', 'malformed returns empty');
end;

(* One resolver owns the precedence chain, so LoadConfig and any caller
   asking "what did this process resolve" cannot drift apart. *)
procedure TestResolveProfileNamePrecedence;
const
  Bound = '{"active_workspace":"workspace2",' +
          '"workspace_profiles":{"workspace2":"security"},' +
          '"profile":"low-token"}';
begin
  AssertEqS(ResolveProfileName(Bound, 'stock'), 'stock',
            'an explicit --profile beats every other layer');
  AssertEqS(ResolveProfileName(Bound, ''), 'security',
            'the active workspace''s binding beats the global field');
  AssertEqS(ResolveProfileName('{"profile":"low-token"}', ''), 'low-token',
            'with no binding, the global field applies');
  AssertEqS(ResolveProfileName('{}', ''), '',
            'nothing named anywhere resolves to no profile');
  AssertEqS(ResolveProfileName('', ''), '',
            'no config file at all resolves to no profile');
end;

procedure TestLoadConfigAppliesProfile;
var
  CfgPath: string;
  C: TConfig;
begin
  { Write a config.json with NO profile field and ONE explicit
    override: condense_reversible=false (matches the post-PR-#289
    default). Then call LoadConfig with --profile low-token. The
    profile sets condense_reversible=true, tool_output_cap=8192.
    The config.json has no condense_reversible field (since it
    matches the default and our ToJSON suppresses it). After load:
      tool_output_cap should be 8192 (profile value, no override)
      orient_task_aware should stay False (no profile enables it any
        more -- it's CLI-only via --orient)
    Then write an explicit operator value and prove it wins. }
  CfgPath := JoinPath(Home, 'config.json');

  { Case 1: profile only, no operator overrides. }
  WriteFileText(CfgPath, '{}');
  C := LoadConfig('low-token');
  try
    AssertTrue(C.CondenseReversible, 'profile sets CondenseReversible');
    AssertTrue(C.ToolOutputCap = 8192, 'profile sets ToolOutputCap=8192');
    AssertTrue(not C.OrientTaskAware, 'no profile enables orient (CLI-only via --orient)');
  finally
    C.Free;
  end;

  { Case 2: operator config.json wins over profile. }
  WriteFileText(CfgPath, '{"tool_output_cap":2048}');
  C := LoadConfig('low-token');
  try
    AssertTrue(C.CondenseReversible, 'profile still applies (no override)');
    if C.ToolOutputCap <> 2048 then
      Fail_('operator wins over profile (got cap=' + IntToStr(C.ToolOutputCap) + ', want 2048)');
  finally
    C.Free;
  end;

  { Case 3: config.json "profile" field is honoured when no CLI flag. }
  WriteFileText(CfgPath, '{"profile":"low-token"}');
  C := LoadConfig('');
  try
    AssertTrue(C.CondenseReversible, 'config.json "profile" field is read');
    AssertTrue(C.ToolOutputCap = 8192, 'config.json profile applies');
  finally
    C.Free;
  end;
end;

procedure TestLoadConfigInheritsChain;
var
  CfgPath: string;
  C: TConfig;
begin
  CfgPath := JoinPath(Home, 'config.json');
  WriteFileText(CfgPath, '{}');
  C := LoadConfig('max-build');
  try
    { max-build inherits low-token, then overrides tool_output_cap to 16384. }
    AssertTrue(C.ToolOutputCap = 16384, 'max-build override wins over parent');
    AssertTrue(not C.OrientTaskAware, 'orient stays off through the inherit chain (CLI-only)');
    AssertTrue(C.WebFetchEnabled, 'max-build sets WebFetchEnabled');
    AssertTrue(C.SelfImprovingSkills.SelfManage,
               'max-build sets self_manage on top of progressive_disclosure from parent');
    AssertTrue(C.SelfImprovingSkills.ProgressiveDisclosure,
               'progressive_disclosure inherited from low-token');
  finally
    C.Free;
  end;
end;

(* Codex P2 #1: --profile / PASCLAW_PROFILE must work even when
   config.json doesn't exist. *)
procedure TestProfileWithoutConfigFile;
var
  CfgPath: string;
  C: TConfig;
begin
  CfgPath := JoinPath(Home, 'config.json');
  if FileExists(CfgPath) then DeleteFile(CfgPath);
  AssertTrue(not FileExists(CfgPath), 'config.json removed before test');

  C := LoadConfig('low-token');
  try
    AssertTrue(C.CondenseReversible, 'profile applied without config.json');
    AssertTrue(C.ToolOutputCap = 8192, 'tool_output_cap set from profile alone');
  finally
    C.Free;
  end;
end;

(* PR #314 review P1/P2: every default flipped in this PR must
   round-trip its opt-OUT through SaveConfig + LoadConfig. The old
   ToJSON gates only emitted explicit-on for default-off toggles
   (and vice versa); after the flips, a fresh-default value would
   skip emission so an opt-OUT (= match the OLD default) would
   silently revert to the NEW default on the next LoadConfig. Fixed
   in this PR's ToJSON updates. This test pins the round-trip honest
   for every flipped toggle.

   Asymmetric: we test the OPT-OUT path (the one that breaks the
   review-comment scenarios). The opt-IN path (default value) is
   tested by TestStockMatchesDefaults. *)
procedure TestOptOutsPersistAcrossRoundTrip;
var
  Saved, Loaded: TConfig;
begin
  Saved := LoadConfig('');  { TConfig.Create defaults via no-profile path }
  try
    { Flip every toggle whose default moved in PR #314 to its
      OPPOSITE value, so the resulting SaveConfig has to emit the
      opt-out and the next LoadConfig has to read it back. }
    Saved.VaultToolsEnabled                     := True;   { default False -> opt-in }
    Saved.WebFetchEnabled                       := False;  { default True  -> opt-out }
    Saved.StatsCollectionEnabled                := False;  { default True  -> opt-out }
    Saved.CheckpointsEnabled                    := False;  { default True  -> opt-out }
    Saved.CheckpointsKeepLast                   := 16;     { default 32    -> custom }
    Saved.OrientTaskAware                       := True;   { default False -> opt-in (orient default reverted to off) }
    Saved.HashlineEnabled                       := False;  { default True  -> opt-out }
    Saved.PromptCache.TTL                       := '5m';   { default '1h'  -> non-default }
    Saved.AutoRouter.Enabled                    := False;  { default True  -> opt-out }
    Saved.SelfImprovingSkills.Distiller.Enabled := False;  { default True  -> opt-out }
    SaveConfig(Saved);
  finally
    Saved.Free;
  end;

  Loaded := LoadConfig('');
  try
    AssertTrue(Loaded.VaultToolsEnabled,
               'vault_tools_enabled opt-in persisted');
    AssertTrue(not Loaded.WebFetchEnabled,
               'web_fetch_enabled opt-out persisted');
    AssertTrue(not Loaded.StatsCollectionEnabled,
               'stats_collection_enabled opt-out persisted');
    AssertTrue(not Loaded.CheckpointsEnabled,
               'checkpoints_enabled opt-out persisted');
    AssertEqI(Loaded.CheckpointsKeepLast, 16,
              'checkpoints_keep_last custom value persisted');
    AssertTrue(Loaded.OrientTaskAware,
               'orient_task_aware opt-in persisted');
    AssertTrue(not Loaded.HashlineEnabled,
               'hashline_enabled opt-out persisted');
    AssertEqS(Loaded.PromptCache.TTL, '5m',
              'prompt_cache.ttl custom value persisted');
    AssertTrue(not Loaded.AutoRouter.Enabled,
               'auto_router.enabled opt-out persisted');
    AssertTrue(not Loaded.SelfImprovingSkills.Distiller.Enabled,
               'distiller.enabled opt-out persisted');
  finally
    Loaded.Free;
  end;
end;

(* Codex P2 #2: SaveConfig must preserve the persisted profile field
   so mutating commands (auth login, model set, ...) don't drop it. *)
procedure TestSaveConfigPreservesProfile;
var
  C, C2: TConfig;
  CfgPath: string;
begin
  CfgPath := JoinPath(Home, 'config.json');
  WriteFileText(CfgPath, '{}');

  { Stamp "profile": "low-token" via the TConfig field + SaveConfig
    (same path `pasclaw profile use` writes through). }
  C := LoadConfig('');
  try
    C.Profile := 'low-token';
    SaveConfig(C);
  finally
    C.Free;
  end;

  { Simulate a config-mutating command: load, edit something
    unrelated, save again. The profile field must survive. }
  C := LoadConfig('');
  try
    AssertEqS(C.Profile, 'low-token', 'persisted profile read back');
    C.DefaultModel := 'claude-opus-4-7';
    SaveConfig(C);
  finally
    C.Free;
  end;

  { Final load: profile is still there. }
  C2 := LoadConfig('');
  try
    AssertEqS(C2.Profile, 'low-token', 'profile survives SaveConfig');
    AssertEqS(C2.DefaultModel, 'claude-opus-4-7', 'unrelated edit persisted');
    AssertTrue(C2.CondenseReversible,
               'profile actually applied on the persisted-field path');
  finally
    C2.Free;
  end;
end;

(* A file PasClaw saved holds no section at its defaults: config.json wins
   over a profile, so a sandbox or auto_router block written whole (every
   field at its default) kept the security profile's sandbox and
   baseline's router switch from ever applying. A field the operator did
   change is still written, and still wins. *)
procedure TestSavedFileLeavesProfileSections;
var
  C: TConfig;
  CfgPath, Body: string;
begin
  CfgPath := JoinPath(Home, 'config.json');
  C := TConfig.Create;
  try
    C.Profile := 'security';
    SaveConfig(C);
  finally
    C.Free;
  end;
  Body := ReadFileText(CfgPath);
  AssertTrue(Pos('"sandbox"', Body) = 0, 'no sandbox block at the defaults: ' + Body);
  AssertTrue(Pos('"auto_router"', Body) = 0, 'no auto_router block at the defaults: ' + Body);
  C := LoadConfig('');
  try
    AssertTrue(C.Sandbox.RestrictToWorkspace, 'security: restrict_to_workspace applies over a saved file');
    AssertTrue(C.Sandbox.ShellDenyEnabled, 'security: shell deny on');
  finally
    C.Free;
  end;

  C := TConfig.Create;
  try
    C.Profile := 'baseline';
    SaveConfig(C);
  finally
    C.Free;
  end;
  C := LoadConfig('');
  try
    AssertTrue(not C.AutoRouter.Enabled, 'baseline: the router stays off over a saved file');
  finally
    C.Free;
  end;

  { An operator's own value is written and wins over the profile. }
  C := TConfig.Create;
  try
    C.Profile := 'security';
    C.Sandbox.BlockPrivateNetworks := False;
    C.Sandbox.Workspace := '/srv/ws';
    SetLength(C.Sandbox.AllowReadPaths, 1);
    C.Sandbox.AllowReadPaths[0] := '/opt/docs';
    C.AutoRouter.EasyProvider := 'cheap';
    C.AutoRouter.EasyModel := 'mini';
    SaveConfig(C);
  finally
    C.Free;
  end;
  C := LoadConfig('');
  try
    AssertTrue(C.Sandbox.RestrictToWorkspace, 'security still applies the fields the file leaves out');
    AssertTrue(not C.Sandbox.BlockPrivateNetworks, 'the file''s block_private_networks: false wins');
    AssertEqS(C.Sandbox.Workspace, '/srv/ws', 'sandbox.workspace round-trips');
    AssertEqI(Length(C.Sandbox.AllowReadPaths), 1, 'allow_read_paths round-trips');
    AssertEqS(C.AutoRouter.EasyModel, 'mini', 'auto_router.easy_model round-trips');
    AssertTrue(C.AutoRouter.Enabled, 'auto_router.enabled stays at its default');
  finally
    C.Free;
  end;
  WriteFileText(CfgPath, '{}');
end;

(* Codex P2 #3: a user file at $HOME/profiles/low-token.json whose
   _inherits contains "low-token" should resolve to (built-in low-token
   layer, then user's overrides) -- not a cycle error. *)
procedure TestSelfShadowInherit;
var
  ProfilesDir, UserFile: string;
  Bodies: TProfileBodyArray;
  Err: string;
begin
  ProfilesDir := JoinPath(Home, 'profiles');
  EnsureDir(ProfilesDir);
  UserFile := JoinPath(ProfilesDir, 'low-token.json');
  WriteFileText(UserFile,
    '{"_description":"USER fork of low-token, smaller cap",' +
    '"_inherits":["low-token"],' +
    '"tool_output_cap":4096}');
  try
    AssertTrue(ResolveProfileBodies(Home, 'low-token', Bodies, Err),
               'self-shadow resolves: ' + Err);
    AssertEqI(Length(Bodies), 2, 'two layers: built-in then user override');
    AssertTrue(Pos('"_description":"Minimise tokens', Bodies[0]) > 0,
               'first layer is the built-in low-token');
    AssertTrue(Pos('USER fork of low-token', Bodies[1]) > 0,
               'second layer is the user file');
  finally
    DeleteFile(UserFile);
  end;
end;

(* PR #292 Stage D-prep: the diff command relies on profiles producing
   different TConfig states. This test checks the contract from the
   TConfig side -- if two profiles do diverge on at least one tracked
   field, that divergence shows up post-apply. (DoDiff's own table
   layout is exercised by smoke; the field-level divergence is the
   logical invariant under test.) *)
procedure TestDiffMaterial;
var
  CfgA, CfgB: TConfig;
begin
  WriteFileText(JoinPath(Home, 'config.json'), '{}');
  CfgA := LoadConfig('baseline');
  CfgB := LoadConfig('max-build');
  try
    AssertTrue((CfgA.VaultToolsEnabled <> CfgB.VaultToolsEnabled) or
               (CfgA.WebFetchEnabled   <> CfgB.WebFetchEnabled) or
               (CfgA.CondenseReversible <> CfgB.CondenseReversible) or
               (CfgA.ToolOutputCap     <> CfgB.ToolOutputCap),
               'baseline vs max-build differ on at least one tracked field');
  finally
    CfgA.Free; CfgB.Free;
  end;

  { stock vs the baseline of TConfig.Create should be a no-op. }
  CfgA := LoadConfig('stock');
  CfgB := LoadConfig('');
  try
    AssertTrue(CfgA.VaultToolsEnabled  = CfgB.VaultToolsEnabled,  'stock vs no-profile: vault');
    AssertTrue(CfgA.CondenseReversible = CfgB.CondenseReversible, 'stock vs no-profile: condense');
    AssertTrue(CfgA.ToolOutputCap      = CfgB.ToolOutputCap,      'stock vs no-profile: cap');
  finally
    CfgA.Free; CfgB.Free;
  end;
end;

(* Phase 2 db tools: the config.json "database" array is kept verbatim in
   TConfig.DatabaseJSON and re-emitted on save, so a hand-edited list of
   connections survives a mutating command's save/load round-trip. *)
procedure TestDatabaseSection;
var
  CfgPath: string;
  C: TConfig;
begin
  CfgPath := JoinPath(Home, 'config.json');

  { Case 1: a "database" section loads into DatabaseJSON. }
  WriteFileText(CfgPath,
    '{"database":[{"name":"app","driver":"sqlite","database":"app.db","mode":"readonly"}]}');
  C := LoadConfig('');
  try
    AssertTrue(Pos('"app"', C.DatabaseJSON) > 0, 'database section loaded into DatabaseJSON');
    AssertTrue(Pos('sqlite', C.DatabaseJSON) > 0, 'driver present in DatabaseJSON');
  finally
    C.Free;
  end;

  { Case 2: absent section -> empty DatabaseJSON. }
  WriteFileText(CfgPath, '{}');
  C := LoadConfig('');
  try
    AssertEqS(C.DatabaseJSON, '', 'no database section -> empty');
  finally
    C.Free;
  end;

  { Case 3: round-trip -- a mutating SaveConfig must not drop the section. }
  WriteFileText(CfgPath,
    '{"database":[{"name":"reports","driver":"postgres","database":"rpt","mode":"readwrite"}]}');
  C := LoadConfig('');
  try
    C.DefaultModel := 'claude-opus-4-8';   { an unrelated mutation }
    SaveConfig(C);
  finally
    C.Free;
  end;
  C := LoadConfig('');
  try
    AssertTrue(Pos('"reports"', C.DatabaseJSON) > 0, 'database section survives save/load');
    AssertTrue(Pos('postgres', C.DatabaseJSON) > 0, 'driver survives save/load');
  finally
    C.Free;
  end;

  { Case 4: an env-expanded secret must NOT be materialized into config.json on
    save. SaveConfig/ToJSON persists the PRE-expansion section (DatabaseRawJSON,
    with the env-marker placeholder), never the runtime DatabaseJSON (with the
    resolved secret). Tested in-memory so it doesn't depend on the parent
    process having an env var set. }
  WriteFileText(CfgPath, '{}');
  C := LoadConfig('');
  try
    C.DatabaseJSON    := '[{"name":"app","driver":"postgres","password":"REAL-SECRET"}]';
    C.DatabaseRawJSON := '[{"name":"app","driver":"postgres","password":"${DB_PW}"}]';
    SaveConfig(C);
  finally
    C.Free;
  end;
  AssertTrue(Pos('REAL-SECRET', ReadFileText(CfgPath)) = 0,
             'expanded secret is NOT written to config.json');
  AssertTrue(Pos('${DB_PW}', ReadFileText(CfgPath)) > 0,
             'placeholder IS preserved in config.json');

  { Case 5: LoadConfig captures the raw section verbatim, incl. an (unset) env
    marker -- so the placeholder is what would persist. }
  WriteFileText(CfgPath,
    '{"database":[{"name":"app","driver":"postgres","password":"${PASCLAW_UNSET_DB_PW}"}]}');
  C := LoadConfig('');
  try
    AssertTrue(Pos('${PASCLAW_UNSET_DB_PW}', C.DatabaseRawJSON) > 0,
               'raw section keeps the placeholder');
  finally
    C.Free;
  end;
end;

procedure TestResolvedProfileNameReported;
{ TConfig.ProfileName tells a caller what THIS process resolved, so the
  session store can stamp it and a UI can display it without re-walking
  the precedence chain. Set only when the profile's layers actually
  applied -- an unknown name falls back to defaults, and reporting it as
  active would make the session stamp a lie. }
var
  CfgPath: string;
  C: TConfig;
begin
  CfgPath := JoinPath(Home, 'config.json');
  WriteFileText(CfgPath, '{}');

  C := LoadConfig('low-token');
  try
    AssertTrue(C.ProfileName = 'low-token', 'applied profile is reported');
  finally
    C.Free;
  end;

  C := LoadConfig('');
  try
    AssertTrue(C.ProfileName = '', 'no profile => empty name');
  finally
    C.Free;
  end;

  C := LoadConfig('no-such-profile-anywhere');
  try
    AssertTrue(C.ProfileName = '',
               'unresolvable profile is not reported as active');
  finally
    C.Free;
  end;

  { A profile named by config.json rather than the CLI reports the same. }
  WriteFileText(CfgPath, '{"profile":"low-token"}');
  C := LoadConfig('');
  try
    AssertTrue(C.ProfileName = 'low-token',
               'profile from config.json is reported too');
  finally
    C.Free;
  end;
  WriteFileText(CfgPath, '{}');
end;

(* relay-build: low-token underneath, then the settings a long relay
   build wants -- one model, checkpoints, no web/vault, nothing the agent
   was not asked for (no agent-authored skills, no distiller). *)
procedure TestRelayBuildProfile;
var
  CfgPath: string;
  C: TConfig;
  Bodies: TProfileBodyArray;
  Err: string;
begin
  AssertTrue(ResolveProfileBodies(Home, 'relay-build', Bodies, Err),
             'resolve relay-build: ' + Err);
  AssertEqI(Length(Bodies), 2, 'relay-build inherits low-token');
  CfgPath := JoinPath(Home, 'config.json');
  WriteFileText(CfgPath, '{}');
  C := LoadConfig('relay-build');
  try
    AssertTrue(C.ToolOutputCap = 8192, 'output cap from low-token');
    AssertTrue(C.CondenseReversible, 'condenser from low-token');
    AssertTrue(C.SelfImprovingSkills.ProgressiveDisclosure,
               'progressive disclosure from low-token');
    AssertTrue(not C.AutoRouter.Enabled, 'auto-router off: one model');
    AssertEqS(C.Thinking, 'off', 'thinking off');
    AssertEqI(C.MaxIterations, 200, 'long build turns');
    AssertEqI(C.RelayWaitTimeoutMs, 3600000, 'one-hour relay wait');
    AssertTrue(C.CheckpointsEnabled, 'checkpoints on');
    AssertTrue(not C.WebFetchEnabled, 'no web_fetch');
    AssertTrue(not C.VaultToolsEnabled, 'no vault');
    AssertTrue(not C.SelfImprovingSkills.SelfManage, 'no agent-authored skills');
    AssertTrue(not C.SelfImprovingSkills.AutoApprove, 'nothing auto-approved');
    AssertTrue(not C.SelfImprovingSkills.Distiller.Enabled, 'no skill distiller');
  finally
    C.Free;
  end;
  { The operator's config.json still wins over the profile. }
  WriteFileText(CfgPath, '{"max_iterations":40}');
  C := LoadConfig('relay-build');
  try
    AssertEqI(C.MaxIterations, 40, 'config.json overrides relay-build');
  finally
    C.Free;
  end;
  WriteFileText(CfgPath, '{}');
end;

(* guided: the guide layer on and nothing else -- every built-in detector
   as a rule, the evidence gate, the self-review with one repair -- so a
   stock-against-guided bench compares exactly that. *)
procedure TestGuidedProfile;
var
  CfgPath: string;
  C, S: TConfig;
  Bodies: TProfileBodyArray;
  Err: string;
  D: TGuideDetector;
  i: Integer;
  Seen: Boolean;
begin
  AssertTrue(IsBuiltinProfile('guided'), 'guided is built-in');
  AssertTrue(ResolveProfileBodies(Home, 'guided', Bodies, Err), 'resolve guided: ' + Err);
  AssertEqI(Length(Bodies), 1, 'guided inherits nothing');
  CfgPath := JoinPath(Home, 'config.json');
  WriteFileText(CfgPath, '{}');
  C := LoadConfig('guided');
  S := TConfig.Create;
  try
    AssertTrue(C.Guide.Enabled, 'guide on');
    AssertTrue(C.Guide.FinishGate = gfgEvidence, 'evidence gate');
    AssertEqI(C.Guide.GateMaxNudges, 1, 'one gate nudge');
    AssertTrue(C.Guide.SelfReview, 'self-review on');
    AssertEqI(C.Guide.MaxRepairs, 1, 'one repair');
    for D := Low(TGuideDetector) to High(TGuideDetector) do
    begin
      Seen := False;
      for i := 0 to High(C.Guide.Rules) do
        if C.Guide.Rules[i].When = D then Seen := True;
      AssertTrue(Seen, 'guided has a rule for ' + GuideDetectorName(D));
    end;
    { nothing else moves: the rest is stock }
    AssertEqI(C.MaxIterations, S.MaxIterations, 'max_iterations as stock');
    AssertTrue(C.AutoRouter.Enabled = S.AutoRouter.Enabled, 'auto-router as stock');
    AssertEqI(C.ToolOutputCap, S.ToolOutputCap, 'output cap as stock');
    AssertTrue(C.WebFetchEnabled = S.WebFetchEnabled, 'web_fetch as stock');
  finally
    S.Free;
    C.Free;
  end;
  C := LoadConfig('');
  try
    AssertTrue(not C.Guide.Enabled, 'no profile: the guide is off');
  finally
    C.Free;
  end;
  { config.json still wins over the profile }
  WriteFileText(CfgPath, '{"guide":{"finish_gate":"requirements","self_review":{"enabled":false}}}');
  C := LoadConfig('guided');
  try
    AssertTrue(C.Guide.FinishGate = gfgRequirements, 'config.json overrides the gate');
    AssertTrue(not C.Guide.SelfReview, 'and the review');
    AssertTrue(Length(C.Guide.Rules) >= 6, 'the rules stay the profile''s');
  finally
    C.Free;
  end;
  (* Codex review on #828: a save must keep config.json's own override.
     Writing only what differs from the defaults dropped
     self_review.enabled:false (false IS the default), so the profile
     turned the review back on at the next load. *)
  WriteFileText(CfgPath, '{"profile":"guided","guide":{"self_review":{"enabled":false}}}');
  C := LoadConfig('');
  try
    AssertTrue(not C.Guide.SelfReview, 'the file turns the review off');
    SaveConfig(C);
  finally
    C.Free;
  end;
  C := LoadConfig('');
  try
    AssertTrue(C.Guide.Enabled, 'after a save the profile still applies');
    AssertTrue(not C.Guide.SelfReview, 'after a save the review stays off');
  finally
    C.Free;
  end;
  { ...and a save under a profile does not bake the profile into the file }
  WriteFileText(CfgPath, '{"profile":"guided"}');
  C := LoadConfig('');
  try
    SaveConfig(C);
  finally
    C.Free;
  end;
  AssertTrue(Pos('"guide"', ReadFileText(CfgPath)) = 0,
             'the profile''s guide is not written into config.json');
  WriteFileText(CfgPath, '{}');
end;

begin
  { PASCLAW_HOME is set by the Makefile target before launching --
    fpc doesn't ship fpSetenv on every supported version and setting
    the env from Pascal mid-process is unreliable across libc/FPC
    runtime boundaries. Read it back here. }
  Home := GetEnvironmentVariable('PASCLAW_HOME');
  if Home = '' then
  begin
    WriteLn('FAIL: test must be invoked with PASCLAW_HOME set ' +
            '(see Makefile target test-config-profile)');
    Halt(1);
  end;
  EnsureDir(Home);
  try
    TestCatalogue;
    TestStockMatchesDefaults;
    TestResolveSingleLayer;
    TestResolveInherits;
    TestUnknownProfile;
    TestUserProfileShadowsBuiltin;
    TestFastModelCatalog;
    TestExtractProfileField;
    TestResolveProfileNamePrecedence;
    TestLoadConfigAppliesProfile;
    TestLoadConfigInheritsChain;
    TestProfileWithoutConfigFile;
    TestSaveConfigPreservesProfile;
    TestOptOutsPersistAcrossRoundTrip;
    TestSavedFileLeavesProfileSections;
    TestSelfShadowInherit;
    TestDiffMaterial;
    TestDatabaseSection;
    TestResolvedProfileNameReported;
    TestRelayBuildProfile;
    TestGuidedProfile;
    WriteLn('ok - config profile tests passed');
  finally
    try RemoveDir(JoinPath(Home, 'profiles')); except end;
    try DeleteFile(JoinPath(Home, 'config.json')); except end;
    try RemoveDir(Home); except end;
  end;
end.
