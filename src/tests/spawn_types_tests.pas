program spawn_types_tests;
(*
  The `type` argument of spawn / spawn_background (PasClaw.Agent.SpawnTypes):

    - parsing, the BUILD line, the build loop's prompt and tools, the
      project folder (inside the workspace, created), the claude argv
      (keys by name only, the prompt, the mount, --resume) and reading a
      claude result (answer + session; a missing image or login explained);
    - spawn_types in config.json, both ways;
    - the schema: `type` offered with its enum, `agent` no longer required,
      claude and `resume` only where claude is available;
    - the build loop on a scripted provider: PasClaw re-runs the answer's
      BUILD command; a failure goes back to the model with the output, and
      the answer stands once it passes; no BUILD line is asked for; "BUILD:
      none" is taken at its word; verify_rounds 0 re-runs nothing;
    - as a background job: the build check's report on the result, and a
      follow-up that continues a build loop (its spec is the job's, not a
      configured agent's) with a check of its own;
    - claude through a fake `docker` on PATH (the make target puts one
      there): a background job's answer and session, a follow-up that
      resumes the session, `spawn` waiting on it, the inline path, a cancel
      that kills the run and removes its container, and a missing image.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  SysUtils, Classes, DateUtils,
  PasClaw.Config,
  PasClaw.JSON,
  PasClaw.Utils,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Types,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.Sandbox,
  PasClaw.Tools.Shell,
  PasClaw.Permissions,
  PasClaw.Agent.SpawnTypes,
  PasClaw.Agent.Subagent,
  PasClaw.Agent.SubagentBg;

var
  GCalls: Integer;
  GMode: Integer;          { 0 fail then fix; 1 never a BUILD line; 2 BUILD: none }
  GProjDir: string;
  GLastUser: string;
  GSystem: string;
  GTools: string;
  Root: string;            { the workspace for this run }
  FakeBin: string;         { where the make target's PATH finds our `docker` }

type
  TScriptProvider = class(TInterfacedObject, ILLMProvider)
  public
    function Chat(const Messages: array of TMessage; const Tools: array of TToolDefinition;
                  const Model: string; const Options: TChatOptions): TLLMResponse;
    function GetDefaultModel: string;
    function GetName: string;
    function SupportsThinking: Boolean;
    function SupportsNativeSearch: Boolean;
    function SupportsStreaming: Boolean;
    function ChatStream(const Messages: array of TMessage; const Tools: array of TToolDefinition;
                        const Model: string; const Options: TChatOptions;
                        OnChunk: TStreamCallback): TLLMResponse;
  end;

function TScriptProvider.Chat(const Messages: array of TMessage; const Tools: array of TToolDefinition;
  const Model: string; const Options: TChatOptions): TLLMResponse;
var
  i: Integer;
begin
  Inc(GCalls);
  GSystem := Options.SystemPrompt;
  GLastUser := '';
  for i := High(Messages) downto 0 do
    if Messages[i].Role = mrUser then
    begin
      GLastUser := Messages[i].Content;
      Break;
    end;
  GTools := ',';
  for i := 0 to High(Tools) do GTools := GTools + Tools[i].Name + ',';
  Result := Default(TLLMResponse);
  Result.StatusCode := 200;
  Result.FinishReason := 'stop';
  case GMode of
    0: if GCalls = 1 then
         Result.Content := 'built it'#10'BUILD: test -f ok.txt'
       else
       begin
         WriteFileText(IncludeTrailingPathDelimiter(GProjDir) + 'ok.txt', 'x');
         Result.Content := 'fixed the missing file'#10'**BUILD:** `test -f ok.txt`';
       end;
    1: Result.Content := 'all done, trust me';
    2: Result.Content := 'there is no compiler here'#10'BUILD: none';
  end;
end;
function TScriptProvider.GetDefaultModel: string; begin Result := 'fake'; end;
function TScriptProvider.GetName: string; begin Result := 'script'; end;
function TScriptProvider.SupportsThinking: Boolean; begin Result := False; end;
function TScriptProvider.SupportsNativeSearch: Boolean; begin Result := False; end;
function TScriptProvider.SupportsStreaming: Boolean; begin Result := False; end;
function TScriptProvider.ChatStream(const Messages: array of TMessage; const Tools: array of TToolDefinition;
  const Model: string; const Options: TChatOptions; OnChunk: TStreamCallback): TLLMResponse;
begin Result := Chat(Messages, Tools, Model, Options); end;

procedure Fail_(const Msg: string); begin WriteLn('FAIL: ' + Msg); Halt(1); end;
procedure AssertTrue(Cond: Boolean; const Msg: string); begin if not Cond then Fail_(Msg); end;
procedure AssertEqS(const Got, Want, Msg: string);
begin if Got <> Want then Fail_(Msg + ' (got "' + Got + '", want "' + Want + '")'); end;
procedure AssertEqI(Got, Want: Integer; const Msg: string);
begin if Got <> Want then Fail_(Format('%s (got %d, want %d)', [Msg, Got, Want])); end;
procedure AssertContains(const Hay, Needle, Msg: string);
begin if Pos(Needle, Hay) = 0 then Fail_(Msg + ' -- "' + Needle + '" not in: ' + Hay); end;
procedure AssertLacks(const Hay, Needle, Msg: string);
begin if Pos(Needle, Hay) > 0 then Fail_(Msg + ' -- "' + Needle + '" found in: ' + Hay); end;

function NoopHandler(const ArgsJSON: string; out ErrMsg: string): string;
begin ErrMsg := ''; Result := 'ok'; end;

procedure AddPlain(Reg: TToolRegistry; const Name: string);
var T: TTool;
begin
  FillChar(T, SizeOf(T), 0);
  T.Name := Name; T.Description := Name; T.Schema := '{}';
  T.Handler := NoopHandler; T.Category := tcReadOnly;
  Reg.Register(T);
end;

function MakeParent: TToolRegistry;
begin
  Result := TToolRegistry.Create;
  AddPlain(Result, 'read_file');
  AddPlain(Result, 'write_file');
  RegisterShellTool(Result);       { the real one: the build check runs it }
  AddPlain(Result, 'web_fetch');   { not one of the build loop's }
end;

function MakeCtx(Reg: TToolRegistry; Cfg: TConfig): TSubagentContext;
begin
  Result := Default(TSubagentContext);
  Result.Provider       := TScriptProvider.Create;
  Result.ParentRegistry := Reg;
  Result.DefaultModel   := 'fake';
  Result.Cfg            := Cfg;
end;

function MakeSpecs: TSubagentSpecArray;
begin
  SetLength(Result, 1);
  Result[0].Name := 'general-purpose';
  Result[0].Tools := ['*'];
end;

function ExtractHandle(const Body: string): string;
var
  P, Q: Integer;
begin
  Result := '';
  P := Pos('handle=', Body);
  if P = 0 then Exit;
  P := P + Length('handle=');
  Q := P;
  while (Q <= Length(Body)) and CharInSet(Body[Q], ['0'..'9', 'a'..'z', '-']) do Inc(Q);
  Result := Copy(Body, P, Q - P);
end;

function WaitInfo(Coord: TBackgroundSpawnCoordinator; const Handle: string): TBgJobInfo;
var
  Deadline: TDateTime;
begin
  Deadline := IncSecond(Now, 20);
  repeat
    if Coord.GetInfo(Handle, Result) and (Result.FinishedAt <> 0) then Exit;
    Sleep(20);
  until Now >= Deadline;
  Fail_('job ' + Handle + ' never finished');
end;

function ReadText(const Path: string): string;
var L: TStringList;
begin
  Result := '';
  if not FileExists(Path) then Exit;
  L := TStringList.Create;
  try
    L.LoadFromFile(Path);
    Result := L.Text;
  finally
    L.Free;
  end;
end;

{ ---- pure parts ---- }

procedure TestParse;
var T: TSpawnType;
begin
  AssertTrue(ParseSpawnType('', T) and (T = stDefault), '"" is default');
  AssertTrue(ParseSpawnType('default', T) and (T = stDefault), 'default');
  AssertTrue(ParseSpawnType(' SweetConsole ', T) and (T = stBuild), 'sweetconsole, any case');
  AssertTrue(ParseSpawnType('claude', T) and (T = stClaude), 'claude');
  AssertTrue(not ParseSpawnType('codex', T), 'an unknown type is refused');
  WriteLn('  ok: types parse');
end;

procedure TestExtractBuild;
begin
  AssertEqS(ExtractBuildCommand('done'#10'BUILD: make all'), 'make all', 'plain line');
  AssertEqS(ExtractBuildCommand('x'#10'**BUILD:** `fpc -Mdelphi app.dpr`'#10), 'fpc -Mdelphi app.dpr',
            'markdown and backticks come off');
  AssertEqS(ExtractBuildCommand('BUILD: old'#10'more'#10'build: "go build ./..."'), 'go build ./...',
            'the last BUILD line wins, quotes come off');
  AssertEqS(ExtractBuildCommand('- BUILD: none'), 'none', 'none is a command word');
  AssertEqS(ExtractBuildCommand('I built it with make'), '', 'no BUILD line');
  WriteLn('  ok: the BUILD line');
end;

procedure TestPromptAndSpec;
var
  P: string;
  Reg: TToolRegistry;
  Spec: TSubagentSpec;
  Cfg: TConfig;
  i: Integer;
  Names: string;
begin
  P := BuildLoopSystemPrompt('/w/proj');
  AssertContains(P, '/w/proj', 'the folder is named');
  AssertContains(P, 'NO upper bound', 'the loop does not stop early');
  AssertContains(P, 'CLAUDE.md', 'the project memo');
  AssertContains(P, 'BUILD: <the command', 'the BUILD line asked for');
  AssertContains(P, 'build again', 'rebuild after every edit');
  Reg := MakeParent;
  Cfg := TConfig.Create;
  try
    Cfg.SpawnBuild.MaxIter := 33;
    Spec := BuildLoopSpec(Cfg, Reg, '/w/proj');
    AssertEqS(Spec.Name, 'sweetconsole', 'spec name');
    AssertEqI(Spec.MaxIter, 33, 'max_iter from config');
    Names := ',';
    for i := 0 to High(Spec.Tools) do Names := Names + Spec.Tools[i] + ',';
    AssertEqS(Names, ',read_file,write_file,shell_exec,', 'its tools: the build ones the parent has');
  finally
    Cfg.Free;
    Reg.Free;
  end;
  WriteLn('  ok: build loop prompt and spec');
end;

procedure TestResolveDir;
var
  D, Err: string;
begin
  AssertTrue(ResolveSpawnDir(Root, '', True, D, Err), 'empty dir: ' + Err);
  AssertEqS(D, ExcludeTrailingPathDelimiter(Root), 'empty dir is the base');
  AssertTrue(ResolveSpawnDir(Root, 'apps/one', True, D, Err), 'nested: ' + Err);
  AssertEqS(D, IncludeTrailingPathDelimiter(Root) + 'apps' + PathDelim + 'one', 'nested path');
  AssertTrue(DirectoryExists(D), 'created');
  AssertTrue(not ResolveSpawnDir(Root, '../outside', True, D, Err), 'outside refused');
  AssertContains(Err, 'must be inside', 'why');
  AssertTrue(not ResolveSpawnDir(Root, 'nope', False, D, Err), 'missing, not created');
  WriteLn('  ok: the project folder stays inside the base');
end;

procedure TestClaudeArgv;
var
  R: TClaudeRun;
  A: TStringList;
  i: Integer;
  All: string;
begin
  R := Default(TClaudeRun);
  R.Base := '/w';
  R.Dir := '/w/proj';
  R.Prompt := '--fix the tests';
  R.Model := 'sonnet';
  R.Resume := 'sess-9';
  R.ContainerName := 'pasclaw-claude-x1';
  R.HomeDir := '/h/claude-code';
  R.Cfg := ClaudeSpawnConfig(nil);
  SetLength(R.Cfg.Env, 1);
  R.Cfg.Env[0] := 'GITHUB_TOKEN';
  A := TStringList.Create;
  try
    BuildClaudeArgv(R, A);
    All := #10;
    for i := 0 to A.Count - 1 do All := All + A[i] + #10;
    AssertEqS(A[0], 'run', 'docker run');
    AssertContains(All, #10'--rm'#10, 'removed when done');
    AssertContains(All, #10'--name'#10'pasclaw-claude-x1'#10, 'named, so a kill can remove it');
    AssertContains(All, #10'-v'#10'/w:/w'#10, 'the base mounted at its own path');
    AssertContains(All, #10'-v'#10'/h/claude-code:/claude-home'#10, 'a HOME that keeps logins and sessions');
    AssertContains(All, #10'-e'#10'ANTHROPIC_API_KEY'#10, 'the key passed by name');
    AssertContains(All, #10'-e'#10'CLAUDE_CODE_OAUTH_TOKEN'#10, 'the token passed by name');
    AssertContains(All, #10'-e'#10'GITHUB_TOKEN'#10, 'extra env by name');
    AssertContains(All, #10'-w'#10'/w/proj'#10, 'works in the folder');
    AssertContains(All, #10'pasclaw/claude-code'#10'claude'#10'-p'#10, 'image, then claude -p');
    AssertContains(All, #10' --fix the tests'#10, 'a leading dash cannot read as an option');
    AssertContains(All, #10'--output-format'#10'json'#10, 'json result');
    AssertContains(All, #10'--dangerously-skip-permissions'#10, 'free inside the container');
    AssertContains(All, #10'--model'#10'sonnet'#10, 'the model');
    AssertContains(All, #10'--resume'#10'sess-9'#10, 'the session to continue');
    {$IFDEF UNIX}
    AssertContains(All, #10'-u'#10 + IntToStr(FpGetuid) + ':', 'runs as us');
    {$ENDIF}
    for i := 0 to A.Count - 1 do
      AssertTrue(Pos('ANTHROPIC_API_KEY=', A[i]) = 0, 'no key value on the command line');
  finally
    A.Free;
  end;
  WriteLn('  ok: the claude argv');
end;

procedure TestClaudeResult;
var
  Failed: Boolean;
  Sid, T: string;
begin
  T := ClaudeResultText('npm notice'#10 +
    '{"type":"result","subtype":"success","is_error":false,"result":"All 12 tests pass.",' +
    '"session_id":"abc-1","num_turns":7,"total_cost_usd":0.25}'#10, 0, 'img', Failed, Sid);
  AssertTrue(not Failed, 'success');
  AssertEqS(Sid, 'abc-1', 'session id');
  AssertContains(T, 'All 12 tests pass.', 'the answer');
  AssertContains(T, '7 turn(s)', 'turns');
  AssertContains(T, '$0.2500', 'cost');
  AssertContains(T, 'resume:"abc-1"', 'how to continue');

  T := ClaudeResultText('{"type":"result","subtype":"error_max_turns","is_error":false,' +
    '"session_id":"abc-2","num_turns":5}', 1, 'img', Failed, Sid);
  AssertTrue(Failed, 'a stop at max turns is not an answer');
  AssertContains(T, 'error_max_turns', 'says why');

  T := ClaudeResultText('{"type":"result","subtype":"success","is_error":true,' +
    '"result":"Invalid API key · Please run /login","session_id":""}', 1, 'img', Failed, Sid);
  AssertTrue(Failed, 'an error result');
  AssertContains(T, 'ANTHROPIC_API_KEY', 'the login hint');

  T := ClaudeResultText('Unable to find image ''pasclaw/claude-code:latest'' locally'#10 +
    'docker: Error response from daemon: pull access denied', 125, 'pasclaw/claude-code', Failed, Sid);
  AssertTrue(Failed, 'no result');
  AssertContains(T, 'exit 125', 'the exit code');
  AssertContains(T, 'docker build -t pasclaw/claude-code docker/claude-code', 'how to build the image');
  WriteLn('  ok: reading a claude result');
end;

procedure TestConfigRoundTrip;
var
  A, B: TConfig;
  J: string;
begin
  A := TConfig.Create;
  B := TConfig.Create;
  try
    J := A.ToJSON;
    AssertLacks(J, 'spawn_types', 'defaults are not written');
    A.SpawnBuild.VerifyRounds := 5;
    A.SpawnClaude.Image := 'me/claude';
    A.SpawnClaude.MaxTurns := 40;
    SetLength(A.SpawnClaude.Env, 1);
    A.SpawnClaude.Env[0] := 'GH_TOKEN';
    J := A.ToJSON;
    AssertContains(J, '"spawn_types"', 'written when changed');
    B.FromJSON(J);
    AssertEqI(B.SpawnBuild.VerifyRounds, 5, 'verify_rounds');
    AssertEqI(B.SpawnBuild.MaxIter, 80, 'max_iter default kept');
    AssertEqS(B.SpawnClaude.Image, 'me/claude', 'image');
    AssertEqI(B.SpawnClaude.MaxTurns, 40, 'max_turns');
    AssertEqI(B.SpawnClaude.TimeoutMins, 30, 'timeout default kept');
    AssertTrue((Length(B.SpawnClaude.Env) = 1) and (B.SpawnClaude.Env[0] = 'GH_TOKEN'), 'env');
    B.FromJSON('{"spawn_types":{"claude":{"enabled":false}}}');
    AssertTrue(not B.SpawnClaude.Enabled, 'claude off');
  finally
    A.Free;
    B.Free;
  end;
  WriteLn('  ok: spawn_types in config.json');
end;

procedure TestSchemaAndRefusals;
var
  Reg: TToolRegistry;
  Cfg: TConfig;
  Tool: TSpawnTool;
  S, Err, R: string;
  O, P, T: TJsonObject;
begin
  Reg := MakeParent;
  Cfg := TConfig.Create;
  Cfg.SpawnClaude.Enabled := False;
  Tool := TSpawnTool.Create(MakeCtx(Reg, Cfg), MakeSpecs);
  try
    S := Tool.Schema;
    O := TJsonObject.Parse(S);
    try
      P := O.ChildObject('properties');
      try
        AssertTrue(P.Has('type'), 'type offered');
        AssertTrue(P.Has('dir'), 'dir offered');
        AssertTrue(not P.Has('resume'), 'claude off: no resume');
        T := P.ChildObject('type');
        try
          AssertContains(T.GetRaw('enum'), '"sweetconsole"', 'sweetconsole in the enum');
          AssertLacks(T.GetRaw('enum'), '"claude"', 'claude off: not in the enum');
        finally
          T.Free;
        end;
      finally
        P.Free;
      end;
      AssertEqS(StringReplace(O.GetRaw('required'), ' ', '', [rfReplaceAll]), '["prompt"]',
                'agent no longer required');
    finally
      O.Free;
    end;
    AssertContains(Tool.Description, 'sweetconsole', 'the description says what the types are');

    R := Tool.Run('{"type":"claude","prompt":"x"}', Err);
    AssertContains(Err, 'not available', 'claude off is refused');
    R := Tool.Run('{"type":"codex","prompt":"x"}', Err);
    AssertContains(Err, 'unknown type', 'unknown type refused');
    R := Tool.Run('{"type":"sweetconsole","prompt":"x","resume":"s"}', Err);
    AssertContains(Err, 'resume is for type "claude"', 'resume only for claude');
    R := Tool.Run('{"type":"sweetconsole","prompt":"x","dir":"../out"}', Err);
    AssertContains(Err, 'must be inside', 'a folder outside the workspace refused');
    R := Tool.Run('{"prompt":"x"}', Err);
    AssertContains(Err, 'agent name required', 'a default spawn still needs its agent');
    R := Tool.Run('{"type":"sweetconsole"}', Err);
    AssertContains(Err, 'prompt required', 'a typed spawn needs a prompt');
  finally
    Tool.Free;
    Reg.Free;
    Cfg.Free;
  end;
  WriteLn('  ok: schema and refusals');
end;

{ ---- the build loop, inline (no coordinator on the registry) ---- }

function RunBuild(Cfg: TConfig; Mode: Integer; const Dir: string; out Err: string): string;
var
  Reg: TToolRegistry;
  Tool: TSpawnTool;
begin
  GCalls := 0;
  GMode := Mode;
  GProjDir := IncludeTrailingPathDelimiter(Root) + Dir;
  DeleteFile(IncludeTrailingPathDelimiter(GProjDir) + 'ok.txt');
  Reg := MakeParent;
  Tool := TSpawnTool.Create(MakeCtx(Reg, Cfg), MakeSpecs);
  try
    Result := Tool.Run('{"type":"sweetconsole","prompt":"make a tool","dir":"' + Dir + '"}', Err);
  finally
    Tool.Free;
    Reg.Free;
  end;
end;

procedure TestBuildLoopInline;
var
  Cfg: TConfig;
  R, Err: string;
begin
  Cfg := TConfig.Create;
  try
    R := RunBuild(Cfg, 0, 'p0', Err);
    AssertEqS(Err, '', 'no error');
    AssertEqI(GCalls, 2, 'the failed re-run went back to the model once');
    AssertContains(GLastUser, 'FAILED', 'the model was told the build failed');
    AssertContains(GLastUser, 'check 1 of 3', 'and which check it was');
    AssertContains(GLastUser, '$ test -f ok.txt', 'and the command');
    AssertContains(GSystem, GProjDir, 'the prompt names the folder');
    AssertContains(GTools, ',shell_exec,', 'it can build');
    AssertLacks(GTools, ',web_fetch,', 'and has only the build tools');
    AssertContains(R, 'fixed the missing file', 'the answer');
    AssertContains(R, 'PasClaw re-ran the build -- `test -f ok.txt` -- and it passed', 'what PasClaw saw');
    AssertTrue(DirectoryExists(GProjDir), 'the folder was made');

    R := RunBuild(Cfg, 1, 'p1', Err);
    AssertEqI(GCalls, 4, 'no BUILD line: asked three times, then the answer stands');
    AssertContains(GLastUser, 'BUILD: <command>', 'what was asked for');
    AssertContains(R, 'named no BUILD command', 'the result says nothing was re-run');

    R := RunBuild(Cfg, 2, 'p2', Err);
    AssertEqI(GCalls, 1, 'BUILD: none is taken at its word');
    AssertContains(R, 'could not build', 'and reported');

    Cfg.SpawnBuild.VerifyRounds := 0;
    R := RunBuild(Cfg, 0, 'p3', Err);
    AssertEqI(GCalls, 1, 'verify_rounds 0: nothing re-run');
    AssertLacks(R, 'PasClaw re-ran', 'and no report');
  finally
    Cfg.Free;
  end;
  WriteLn('  ok: the build loop re-runs the BUILD command and hands failures back');
end;

{ ---- the build loop as a job, and its follow-up ---- }

procedure TestBuildCheckGated;
{ The BUILD command runs as a shell_exec call the loop makes: a rule that
  denies shell_exec, or asks with nobody to ask, stops it -- and the model
  is not sent back to find another command. }
var
  Cfg: TConfig;
  R, Err: string;
begin
  Cfg := TConfig.Create;
  try
    SetPermissionRules(ParsePermissionRules(
      '[{"tool":"shell_exec","resource":"test *","effect":"deny"}]', 'test'));
    R := RunBuild(Cfg, 0, 'g1', Err);
    AssertEqI(GCalls, 1, 'a denied BUILD command is not handed back');
    AssertContains(R, 'PasClaw did not re-run the build', 'and the result says so');
    AssertTrue(not FileExists(IncludeTrailingPathDelimiter(GProjDir) + 'ok.txt'), 'nothing ran');

    SetPermissionRules(ParsePermissionRules(
      '[{"tool":"shell_exec","effect":"ask"}]', 'test'));
    R := RunBuild(Cfg, 0, 'g2', Err);
    AssertEqI(GCalls, 1, 'an ask with nobody to answer it does not run either');
    AssertContains(R, 'PasClaw did not re-run the build', 'reported');
  finally
    SetPermissionRules(nil);
    Cfg.Free;
  end;
  WriteLn('  ok: the BUILD re-run meets the permission rules');
end;

procedure TestClaudeGitMount;
{ A claude run in a linked worktree: its .git file points into the main
  repository's .git, outside the mount -- that directory is mounted too. }
var
  Main, Wt, GitWt: string;
  R: TClaudeRun;
  A: TStringList;
  All: string;
  i: Integer;
begin
  Main := IncludeTrailingPathDelimiter(Root) + 'repo';
  Wt := IncludeTrailingPathDelimiter(Root) + 'repo-worktrees' + PathDelim + 'feat';
  GitWt := Main + PathDelim + '.git' + PathDelim + 'worktrees' + PathDelim + 'feat';
  ForceDirectories(GitWt);
  ForceDirectories(Wt);
  WriteFileText(Wt + PathDelim + '.git', 'gitdir: ' + GitWt + #10);
  WriteFileText(GitWt + PathDelim + 'commondir', '../..' + #10);
  {$IFDEF MSWINDOWS}
  AssertEqS(ClaudeGitMount(Wt, Wt), '', 'not on Windows');
  {$ELSE}
  AssertEqS(ClaudeGitMount(Wt, Wt), Main + PathDelim + '.git', 'the main .git, through commondir');
  AssertEqS(ClaudeGitMount(Main, Main), '', 'a plain checkout: its .git is in the mount already');
  ForceDirectories(Main + PathDelim + 'sub');
  AssertEqS(ClaudeGitMount(Main + PathDelim + 'sub', Main + PathDelim + 'sub'),
            Main + PathDelim + '.git', 'a base below the root: the .git above it');
  AssertEqS(ClaudeGitMount(Root + PathDelim + 'apps', Root + PathDelim + 'apps'), '', 'no repository: nothing');
  R := Default(TClaudeRun);
  R.Base := Wt; R.Dir := Wt; R.Prompt := 'x'; R.ContainerName := 'c'; R.HomeDir := '/h';
  R.Cfg := ClaudeSpawnConfig(nil);
  A := TStringList.Create;
  try
    BuildClaudeArgv(R, A);
    All := #10;
    for i := 0 to A.Count - 1 do All := All + A[i] + #10;
    AssertContains(All, #10'-v'#10 + Main + PathDelim + '.git:' + Main + PathDelim + '.git'#10,
                   'the worktree''s git metadata is mounted at its own path');
  finally
    A.Free;
  end;
  {$ENDIF}
  WriteLn('  ok: a claude run in a worktree gets its git metadata');
end;

procedure TestBuildBackground;
var
  Reg: TToolRegistry;
  Cfg: TConfig;
  Coord: TBackgroundSpawnCoordinator;
  Out_, Err, H, H2, Msg: string;
  Info: TBgJobInfo;
  Outcome: TBgContinueOutcome;
begin
  Reg := MakeParent;
  Cfg := TConfig.Create;
  Coord := TBackgroundSpawnCoordinator.Create(MakeCtx(Reg, Cfg), MakeSpecs);
  try
    GCalls := 0;
    GMode := 0;
    GProjDir := IncludeTrailingPathDelimiter(Root) + 'bg';
    Out_ := Coord.HandleSpawnBackground('{"type":"sweetconsole","prompt":"make it","dir":"bg"}', Err);
    AssertEqS(Err, '', 'started');
    AssertContains(Out_, 'It works in ' + GProjDir, 'says where');
    H := ExtractHandle(Out_);
    Info := WaitInfo(Coord, H);
    AssertEqS(Info.State, 'done', 'done');
    AssertEqS(Info.AgentName, 'sweetconsole', 'named for its type');
    AssertContains(Info.ResultText, 'and it passed', 'the check''s report on the job''s result');
    AssertEqI(GCalls, 2, 'one failure handed back');

    { A follow-up: the spec is the job's own (there is no configured agent
      named sweetconsole), and it gets a check of its own. }
    GCalls := 0;
    DeleteFile(IncludeTrailingPathDelimiter(GProjDir) + 'ok.txt');
    Outcome := Coord.ContinueJob(H, 'now add a flag', H2, Msg);
    AssertTrue(Outcome = bmoStarted, 'a build loop can be continued: ' + Msg);
    Info := WaitInfo(Coord, H2);
    AssertEqS(Info.State, 'done', 'follow-up done');
    AssertEqI(GCalls, 2, 'the follow-up''s answer was checked too');
    AssertContains(Info.ResultText, 'and it passed', 'and reported');
  finally
    Coord.Free;
    Reg.Free;
    Cfg.Free;
  end;
  WriteLn('  ok: a build loop job, and a follow-up to it');
end;

{ ---- claude through a fake docker ---- }

procedure WriteFakeDocker;
var
  Script: string;
begin
  Script :=
    '#!/bin/sh'#10 +
    'D="$(dirname "$0")"'#10 +
    '{ echo "---"; for a in "$@"; do echo "$a"; done; } >> "$D/args.log"'#10 +
    'if [ "$1" = "rm" ]; then exit 0; fi'#10 +
    'if [ -f "$D/mode-sleep" ]; then sleep 30; fi'#10 +
    'if [ -f "$D/mode-fail" ]; then'#10 +
    '  echo "Unable to find image ''pasclaw/claude-code:latest'' locally"'#10 +
    '  echo "docker: Error response from daemon: pull access denied for pasclaw/claude-code"'#10 +
    '  exit 125'#10 +
    'fi'#10 +
    'echo "npm notice: noise"'#10 +
    'echo ''{"type":"result","subtype":"success","is_error":false,"result":"claude says hi","session_id":"sess-123","num_turns":2,"total_cost_usd":0.0123}'''#10;
  ForceDirectories(FakeBin);
  WriteFileText(IncludeTrailingPathDelimiter(FakeBin) + 'docker', Script);
  {$IFDEF UNIX}
  FpChmod(IncludeTrailingPathDelimiter(FakeBin) + 'docker', &755);
  {$ENDIF}
end;

procedure SetMode(const M: string);
begin
  DeleteFile(IncludeTrailingPathDelimiter(FakeBin) + 'mode-sleep');
  DeleteFile(IncludeTrailingPathDelimiter(FakeBin) + 'mode-fail');
  if M <> '' then WriteFileText(IncludeTrailingPathDelimiter(FakeBin) + 'mode-' + M, 'x');
  DeleteFile(IncludeTrailingPathDelimiter(FakeBin) + 'args.log');
end;

function ArgsLog: string;
begin
  Result := ReadText(IncludeTrailingPathDelimiter(FakeBin) + 'args.log');
end;

procedure TestClaude;
var
  Reg: TToolRegistry;
  Cfg: TConfig;
  Coord: TBackgroundSpawnCoordinator;
  Tool: TSpawnTool;
  Out_, Err, H, H2, Msg, A: string;
  Info: TBgJobInfo;
  Deadline: TDateTime;
  Outcome: TBgContinueOutcome;
begin
  if FakeBin = '' then
  begin
    WriteLn('  skip: claude (no SPAWN_TYPES_BIN -- run through make test-spawn-types)');
    Exit;
  end;
  WriteFakeDocker;
  AssertTrue(ClaudeSpawnAvailable(nil), 'the fake docker is on PATH');

  Reg := MakeParent;
  Cfg := TConfig.Create;
  Coord := RegisterBackgroundSpawnTools(Reg, MakeCtx(Reg, Cfg), MakeSpecs);
  try
    { background }
    SetMode('');
    Out_ := Coord.HandleSpawnBackground('{"type":"claude","prompt":"hello there","dir":"cproj"}', Err);
    AssertEqS(Err, '', 'claude started');
    H := ExtractHandle(Out_);
    Info := WaitInfo(Coord, H);
    AssertEqS(Info.State, 'done', 'claude done: ' + Info.ErrMsg);
    AssertEqS(Info.Kind, 'subagent', 'shown as a subagent');
    AssertEqS(Info.AgentName, 'claude', 'named claude');
    AssertContains(Info.ResultText, 'claude says hi', 'its answer');
    AssertContains(Info.ResultText, 'sess-123', 'its session');
    A := ArgsLog;
    AssertContains(A, #10'-p'#10'hello there'#10, 'the prompt');
    AssertContains(A, #10'-w'#10 + IncludeTrailingPathDelimiter(Root) + 'cproj'#10, 'in its folder');
    AssertContains(A, #10'--dangerously-skip-permissions'#10, 'skip permissions');
    AssertTrue(DirectoryExists(IncludeTrailingPathDelimiter(Root) + 'cproj'), 'folder made');
    AssertTrue(Coord.GetInfo(H, Info), 'still listed');

    { a follow-up resumes its session }
    SetMode('');
    Outcome := Coord.ContinueJob(H, 'and now the tests', H2, Msg);
    AssertTrue(Outcome = bmoStarted, 'claude follow-up: ' + Msg);
    Info := WaitInfo(Coord, H2);
    AssertEqS(Info.State, 'done', 'follow-up done');
    A := ArgsLog;
    AssertContains(A, #10'--resume'#10'sess-123'#10, 'the follow-up resumes the session');
    AssertContains(A, #10'and now the tests'#10, 'with the new message');

    { spawn waits on it (the foreground path through the coordinator) }
    Tool := RegisterSpawnTool(Reg, MakeCtx(Reg, Cfg), MakeSpecs);
    SetMode('');
    Out_ := Reg.RunTool('spawn', '{"type":"claude","prompt":"fg run","resume":"sess-0"}', Err);
    AssertEqS(Err, '', 'foreground claude');
    AssertContains(Out_, 'claude says hi', 'the call''s result');
    AssertContains(ArgsLog, #10'--resume'#10'sess-0'#10, 'resume passed through');
    AssertTrue(Tool <> nil, 'tool');

    { a cancel kills the run and removes its container }
    SetMode('sleep');
    Out_ := Coord.HandleSpawnBackground('{"type":"claude","prompt":"slow"}', Err);
    H := ExtractHandle(Out_);
    Deadline := IncSecond(Now, 5);
    while (Pos('slow', ArgsLog) = 0) and (Now < Deadline) do Sleep(20);
    AssertTrue(Coord.CancelJob(H, Msg) = bcoKilled, 'a claude run is killed: ' + Msg);
    Info := WaitInfo(Coord, H);
    AssertEqS(Info.State, 'cancelled', 'cancelled');
    A := ArgsLog;
    AssertContains(A, '---'#10'rm'#10'-f'#10'pasclaw-claude-', 'its container removed');

    { a missing image says how to build it }
    SetMode('fail');
    Out_ := Coord.HandleSpawnBackground('{"type":"claude","prompt":"x"}', Err);
    Info := WaitInfo(Coord, ExtractHandle(Out_));
    AssertEqS(Info.State, 'failed', 'failed');
    AssertContains(Info.ErrMsg, 'docker build -t pasclaw/claude-code docker/claude-code', 'the hint');
  finally
    Coord := nil;   { owned by the module list (RegisterBackgroundSpawnTools) }
    Cfg.Free;
  end;
  SetMode('');

  { inline: a registry with no coordinator }
  Reg := MakeParent;
  Cfg := TConfig.Create;
  Tool := TSpawnTool.Create(MakeCtx(Reg, Cfg), MakeSpecs);
  try
    Out_ := Tool.Run('{"type":"claude","prompt":"inline please","dir":"cin"}', Err);
    AssertEqS(Err, '', 'inline claude');
    AssertContains(Out_, 'claude says hi', 'inline answer');
    AssertContains(ArgsLog, #10'inline please'#10, 'inline prompt');
    SetMode('fail');
    Out_ := Tool.Run('{"type":"claude","prompt":"x"}', Err);
    AssertContains(Err, 'docker build -t', 'inline failure is the call''s error');
  finally
    Tool.Free;
    Reg.Free;
    Cfg.Free;
  end;
  SetMode('');
  WriteLn('  ok: claude in docker: job, follow-up, foreground, inline, cancel, missing image');
end;

var
  Pol: TSandboxPolicy;
begin
  Root := ExcludeTrailingPathDelimiter(ExpandFileName(GetTempDir)) + PathDelim +
          'spawn-types-' + IntToStr(GetProcessID);
  ForceDirectories(Root);
  Pol := Default(TSandboxPolicy);
  Pol.ShellDenyEnabled := True;
  ConfigureSandbox(Pol, Root);
  FakeBin := GetEnvironmentVariable('SPAWN_TYPES_BIN');

  WriteLn('spawn_types_tests:');
  TestParse;
  TestExtractBuild;
  TestPromptAndSpec;
  TestResolveDir;
  TestClaudeArgv;
  TestClaudeResult;
  TestConfigRoundTrip;
  TestSchemaAndRefusals;
  TestBuildLoopInline;
  TestBuildCheckGated;
  TestClaudeGitMount;
  TestBuildBackground;
  TestClaude;
  WriteLn('spawn_types_tests: all passed');
end.
