(*
  PasClaw.MCP.Disclosure - progressive-disclosure tool surface for MCP
  tools, modelled on Claude Code's ToolSearch.

  Why
  ===

  PasClaw registers every MCP tool from every configured server into a
  single TToolRegistry, and ToProviderDefs dumps ALL their JSON schemas
  into the per-request `tools` array on every turn. For deployments
  with one or two MCP servers that's cheap; for deployments with the
  GitHub MCP (50+ tools) or several stacked servers, the schemas
  dominate the prompt-cost budget on turns that touch zero MCP tools.

  When Cfg.MCPProgressiveDisclosure is True:

    - MCP tools register with IsDeferred=True (PasClaw.MCP.Bridge).
    - TToolRegistry.ToProviderDefs strips deferred-and-not-revealed
      tools from the provider's tools array (the schemas stay in the
      dispatcher; the model just doesn't see them).
    - PasClaw.Agent.Prompt's tool section grows a "## Deferred Tools"
      block listing the deferred tool NAMES (cheap -- one line each).
      The model knows the tools exist but not how to call them.
    - This unit's tool_search lets the model load schemas on demand:
      one call returns the matching tools' full definitions AND
      reveals them in the registry so the very next ToProviderDefs
      pass (= start of the next iter loop) surfaces them as callable.

  Query shapes (mirrors Claude Code's ToolSearch)
  ===============================================

    select:Name1,Name2,...
      Exact-name fetch. The names are looked up in the deferred set;
      each match is revealed and its schema returned. Unknown names
      are silently dropped (a model with stale tool names from a
      previous session can't wedge the search).

    +required keyword1 keyword2 ...
      The "+required" term MUST appear in the tool name; the remaining
      keywords rank candidate matches. Useful when you know the
      namespace ("+github issue list") but not the exact tool.

    keyword1 keyword2 ...
      Plain keyword search. Each keyword is matched against name AND
      description; tools that hit more distinct keywords rank higher.

  Result format
  =============

  A single text result so the model can read it in one tool_result
  turn without parsing nested JSON. Shape:

    Loaded N tool(s):

    <function>{"name":"server__tool","description":"...","parameters":{...}}</function>
    <function>{"name":"server__other","description":"...","parameters":{...}}</function>

  The <function> envelope mirrors the shape Claude Code uses in its
  ToolSearch result so a model that has seen the Claude Code pattern
  doesn't have to relearn it. Each block carries enough information
  to author a tool_call.

  Revealing & dispatch
  ====================

  Reveal is per-name in the registry's FRevealed set; it's idempotent
  and survives re-registration from the MCP bridge's live-connect pass
  (FRevealed is keyed on name, not TTool identity). RunTool dispatch
  is unchanged -- the dispatcher always finds the tool regardless of
  IsDeferred, so even a misbehaving model that tries to invoke a
  deferred tool BEFORE searching gets the real call (it just had to
  guess the schema). That's "fail open" rather than "fail closed" --
  worth the tradeoff because the alternative is a hard error mid-turn
  that the model can't recover from.

  Naming
  ======

  The tool is `tool_search` (singular `tool_`) so it never collides
  with namespaced MCP tools (which use `<server>__<tool>` -- two
  underscores). Mirrors the convention PasClaw.Skills.Disclosure
  uses for skills_list / skills_view.
*)
unit PasClaw.MCP.Disclosure;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}
  {$CODEPAGE UTF8}
  {$WARN IMPLICIT_STRING_CAST OFF}
  {$WARN IMPLICIT_STRING_CAST_LOSS OFF}
{$ENDIF}

interface

uses
  SysUtils, Classes,
  PasClaw.Config,
  PasClaw.Tools.Registry;

type
  { tool_search is bound to ONE registry: its Search method (registered as the
    tool's HandlerObj) reveals into and searches that exact registry. This is
    what lets a subagent get its own tool_search over its own filtered registry
    -- the old module-global pointer would have revealed into the parent and
    raced with concurrent background spawns. Holds a snapshot of the configured
    MCP servers so an empty deferred set can explain WHY (disabled / not
    loaded) rather than dead-end. }
  TMCPDisclosure = class
  private
    FReg:          TToolRegistry;
    FConfigured:   Integer;
    FDisabledList: string;
    FEnabledList:  string;
    FMCPOff:       Boolean;   { --no-mcp: no client starts in this process }
    function EmptyDeferredMessage: string;
  public
    { MCPStarted False (the --no-mcp path): the configured servers are not
      snapshotted -- none of them will start in this process, so naming
      them as "still connecting" would send the model into a retry loop. }
    constructor Create(AReg: TToolRegistry; const Cfg: TConfig;
                       MCPStarted: Boolean = True);
    { tool_search handler (matches TToolHandlerObj). }
    function Search(const ArgsJSON: string; out ErrMsg: string): string;
  end;

{ Register `code_catalog` on Reg: the model's way to read the code-mode
  servers' tools (name, server, description, argument schema) without
  writing a script. Idempotent per registry. }
procedure RegisterCodeCatalogTool(Reg: TToolRegistry);

{ The "## Deferred Tools" section's code-mode paragraph, on its own, for
  callers that build their own prompt. '' when Reg has no code-mode tools. }
function BuildCodeModeSection(Reg: TToolRegistry): string;

{ Register tool_search into Reg, bound to a fresh TMCPDisclosure. No-op (returns
  nil) when Cfg.MCPProgressiveDisclosure is False. When Primary (the main agent
  / serve / gateway registry) the disclosure is tracked for process lifetime and
  also becomes the registry the no-arg BuildDeferredToolsSection reads for the
  system prompt. When not Primary (a subagent's child registry) the returned
  object is the CALLER's to free once the child loop is done. }
function RegisterMCPDisclosureTools(Reg: TToolRegistry; const Cfg: TConfig;
                                    Primary: Boolean = True): TMCPDisclosure;

(* The --no-mcp entry: tool_search for the BUILT-IN long tail alone, on the
   primary registry (gateway, serve, TUI, `pasclaw agent`).

   With no MCP client in the process, built-in deferral is the only reason
   for the tool, so it is registered only when
   Cfg.BuiltinProgressiveDisclosure is on -- MCPProgressiveDisclosure
   (default on) would otherwise add a schema that defers nothing to every
   request. And the disclosure carries no MCP state: an empty deferred set
   says MCP is off here, never that a configured server is "still
   connecting, retry". (Codex P2 on #615.) nil when not registered. *)
function RegisterBuiltinDisclosureTools(Reg: TToolRegistry;
                                        const Cfg: TConfig): TMCPDisclosure;

{ "## Deferred Tools" section for the system-prompt assembler. The no-arg form
  reads the primary registry (the main agent); the Reg form is for a subagent's
  own filtered registry. Returns '' when there are no deferred tools. }
(* Defer the BUILT-IN long tail behind tool_search, the same way MCP tools
   are deferred.

   Measured on a real gateway turn (writing + compiling a 250-line program):
   34 tool schemas were 24,751 bytes of a 33,206-byte request -- 74% -- while
   the actual conversation was 1,351 bytes. The tools deferred here are
   13,085 of those bytes and are dormant on the overwhelming majority of
   turns: a turn that edits Pascal does not touch db_query, and one that
   answers a question does not spawn a subagent.

   What stays visible is deliberately everything a turn is LIKELY to reach
   for -- file ops, shell, execute_code, memory search, web_fetch,
   todo_write -- plus tool_output_get, which must stay callable because the
   truncation notice hands the model a handle, and making it search for the
   retrieval tool first would be a worse trade than the bytes saved.

   Second measurement (RAG-pipeline bench, 6 turns, identical model
   decisions, bench/ragbench): 19 visible schemas were 15,703 of a
   24,214-byte request. desktop joined the set (PasClaw.Tools.Types.
   ToolIsLongTail), revealed as soon as a desktop connects; memory_write,
   shell_background and memory_fetch were tried in it and put back, since
   a hidden tool is one the model stops choosing rather than one it
   searches for. The same run with --no-mcp had been 228,556 bytes: the
   gateway, serve and TUI only reached this registration through
   ConnectMCPServers, which --no-mcp skipped, so those surfaces carried
   all 36 schemas. Fixed at the three call sites.

   Cost: first use of a deferred tool costs one extra turn (tool_search,
   then call). Benefit: every other turn is ~39% smaller. Same bet MCP
   disclosure already makes, for the same shape of fat. *)
function DeferBuiltinTools(Reg: TToolRegistry): Integer;

function BuildDeferredToolsSection: string; overload;
function BuildDeferredToolsSection(Reg: TToolRegistry): string; overload;

implementation

uses
  PasClaw.Tools.Types,
  PasClaw.Tools.CodeLang,  { the `tool` call form in execute_code's default language }
  PasClaw.JSON,
  PasClaw.Logger;

var
  { The PRIMARY registry (main agent / serve / gateway) -- read by the no-arg
    BuildDeferredToolsSection for the system prompt. Subagent registrations
    don't touch this. }
  GPrimaryReg: TToolRegistry = nil;
  { Owns the process-lifetime (Primary) disclosure objects; freed at
    finalization. Non-primary (subagent) disclosures are owned by their
    caller instead. }
  GDisclosures: TList = nil;

{ ---- query parsing ---- }

function SplitWords(const S: string): TStringArray;
var
  i, n: Integer;
  buf: string;
begin
  SetLength(Result, 0);
  buf := '';
  n := 0;
  for i := 1 to Length(S) do
    if (S[i] = ' ') or (S[i] = #9) or (S[i] = ',') then
    begin
      if buf <> '' then
      begin
        SetLength(Result, n + 1);
        Result[n] := buf;
        Inc(n);
        buf := '';
      end;
    end
    else
      buf := buf + S[i];
  if buf <> '' then
  begin
    SetLength(Result, n + 1);
    Result[n] := buf;
  end;
end;

function StartsWith(const S, Prefix: string): Boolean;
begin
  Result := (Length(S) >= Length(Prefix)) and
            (Copy(S, 1, Length(Prefix)) = Prefix);
end;

{ Score a tool against a list of lowercase keyword tokens. One point
  per distinct keyword that appears as a substring of name OR
  description (case-insensitive). RequiredTerm, when non-empty, MUST
  appear in the name -- otherwise the tool scores 0 regardless of the
  other terms. }
function ScoreTool(const Name, Description: string;
                   const Keywords: TStringArray;
                   const RequiredTerm: string): Integer;
var
  i: Integer;
  NameLow, DescLow, KW: string;
begin
  Result := 0;
  NameLow := LowerCase(Name);
  DescLow := LowerCase(Description);
  if RequiredTerm <> '' then
    if Pos(LowerCase(RequiredTerm), NameLow) = 0 then Exit;
  for i := 0 to High(Keywords) do
  begin
    KW := LowerCase(Keywords[i]);
    if KW = '' then Continue;
    if (Pos(KW, NameLow) > 0) or (Pos(KW, DescLow) > 0) then
      Inc(Result);
  end;
end;

{ ---- result formatting ---- }

function FormatToolBlock(const T: TTool): string;
var
  O: TJsonObject;
  ParamsObj: TJsonObject;
  Schema: string;
begin
  O := TJsonObject.Create;
  try
    O.PutStr('name',        T.Name);
    O.PutStr('description', T.Description);
    Schema := Trim(T.Schema);
    if Schema = '' then
      O.PutStr('parameters', '')
    else
    begin
      ParamsObj := TJsonObject.Parse(Schema);
      if ParamsObj <> nil then
        { PutObject takes ownership and zeroes the var. ParamsObj is no
          longer ours after this call. }
        O.PutObject('parameters', ParamsObj)
      else
        { Schema came in as something other than a JSON object
          (rare, but some MCP servers send a bare string). Pass
          it through as a string so the model still sees SOMETHING
          rather than a silent drop. }
        O.PutStr('parameters', Schema);
    end;
    Result := '<function>' + O.ToJSON + '</function>';
  finally
    O.Free;
  end;
end;

{ Actionable message for an empty deferred set. Progressive disclosure is on
  (tool_search wouldn't be registered otherwise), so "nothing to search" means
  no MCP tool is currently revealed-able -- explain WHY using the configured
  server snapshot, instead of a dead end that reads as "no such capability." }
function TMCPDisclosure.EmptyDeferredMessage: string;
var
  Revealed: Boolean;
begin
  { --no-mcp: whatever config lists, no server starts in this process, so
    neither "configured" nor "still connecting" describes it. }
  if FMCPOff then
  begin
    if (FReg <> nil) and FReg.AnyRevealed then
      Result := 'No remaining deferred tools to load -- the ones there were '
              + 'have been revealed and are active; call the one you need '
              + 'directly by name.'
    else
      Result := 'No deferred tools to load.';
    Exit(Result + ' MCP is off in this process (--no-mcp), so no MCP tools '
                + 'will appear.');
  end;
  if FConfigured = 0 then
    Exit('No MCP tools are configured, so there is nothing to search. '
       + 'Add an MCP server (e.g. `pasclaw mcp add`) to gain external tools.');
  { An empty deferred set after tools were revealed means the MCP tools loaded
    fine and are already active -- not that a server failed. Distinguish the
    two so a follow-up search after revealing the last tool doesn't slander a
    healthy server. }
  Revealed := (FReg <> nil) and FReg.AnyRevealed;
  if Revealed then
    Result := 'No remaining deferred MCP tools to load -- the available MCP '
            + 'tools have already been revealed and are active; call the one '
            + 'you need directly by name.'
  else
    Result := 'No MCP tools are active right now.';
  if FDisabledList <> '' then
    Result := Result + ' Configured but DISABLED: ' + FDisabledList
            + ' -- set "enabled": true for it in mcp_servers in config.json '
            + 'and restart pasclaw to use its tools.';
  { Only warn about not-loaded servers when nothing has been revealed -- if a
    reveal has happened, the enabled servers did load. }
  if (not Revealed) and (FEnabledList <> '') then
    Result := Result + ' Enabled but no tools loaded yet (still connecting, or '
            + 'the server failed to start): ' + FEnabledList
            + ' -- retry tool_search in a moment, or check the logs for an '
            + 'mcp[...] error.';
end;

{ ---- handler ---- }

function TMCPDisclosure.Search(const ArgsJSON: string; out ErrMsg: string): string;
var
  Obj: TJsonObject;
  Query: string;
  MaxResults: Integer;
  DeferredNames: TStringArray;
  Keywords: TStringArray;
  RequiredTerm: string;
  Tokens: TStringArray;
  Matches: array of record
    Name:  string;
    Score: Integer;
  end;
  Tok: string;
  i, j, k, NumMatches, NumResults: Integer;
  T: TTool;
  Sb: TStringBuilder;
  Selected: TStringArray;
  IsSelect: Boolean;
begin
  ErrMsg := '';
  Result := '';
  if FReg = nil then
  begin
    ErrMsg := 'tool_search: registry not initialised';
    Exit;
  end;

  Query := '';
  MaxResults := 5;
  Obj := TJsonObject.Parse(ArgsJSON);
  if Obj <> nil then
  try
    Query := Trim(Obj.GetStr('query', ''));
    MaxResults := Integer(Obj.GetInt('max_results', MaxResults));
  finally
    Obj.Free;
  end;
  if MaxResults < 1 then MaxResults := 1;
  if MaxResults > 50 then MaxResults := 50;

  if Query = '' then
  begin
    ErrMsg := 'tool_search: `query` is required ' +
              '(use "select:Name1,Name2" or keyword search)';
    Exit;
  end;

  DeferredNames := FReg.DeferredNames;
  if Length(DeferredNames) = 0 then
  begin
    Result := EmptyDeferredMessage;
    Exit;
  end;

  IsSelect := StartsWith(LowerCase(Query), 'select:');
  SetLength(Selected, 0);

  if IsSelect then
  begin
    { Exact-name fetch. The "select:" arg form is "select:N1,N2,N3"
      with optional whitespace. Look each name up in the deferred set;
      silently drop unknowns so a stale model can't wedge the call. }
    Tokens := SplitWords(Copy(Query, 8, MaxInt));
    for i := 0 to High(Tokens) do
      for j := 0 to High(DeferredNames) do
        if SameText(Tokens[i], DeferredNames[j]) then
        begin
          SetLength(Selected, Length(Selected) + 1);
          Selected[High(Selected)] := DeferredNames[j];
          Break;
        end;
    NumResults := Length(Selected);
  end
  else
  begin
    { Keyword search. A token beginning with '+' is the required-in-
      name term (drop the leading '+'); remaining tokens are ranked
      keywords. Score each deferred tool and pick the top MaxResults
      by score (ties broken by lexical name order, which is the
      registry's insertion order for MCP tools = server group
      order). }
    Tokens := SplitWords(Query);
    SetLength(Keywords, 0);
    RequiredTerm := '';
    for i := 0 to High(Tokens) do
    begin
      Tok := Tokens[i];
      if (Tok <> '') and (Tok[1] = '+') then
        RequiredTerm := Copy(Tok, 2, MaxInt)
      else
      begin
        SetLength(Keywords, Length(Keywords) + 1);
        Keywords[High(Keywords)] := Tok;
      end;
    end;
    if (Length(Keywords) = 0) and (RequiredTerm = '') then
    begin
      ErrMsg := 'tool_search: query had no usable tokens';
      Exit;
    end;

    SetLength(Matches, Length(DeferredNames));
    NumMatches := 0;
    for i := 0 to High(DeferredNames) do
    begin
      if not FReg.DeferredFind(DeferredNames[i], T) then Continue;
      Matches[NumMatches].Name  := DeferredNames[i];
      Matches[NumMatches].Score := ScoreTool(T.Name, T.Description,
                                              Keywords, RequiredTerm);
      if Matches[NumMatches].Score > 0 then Inc(NumMatches);
    end;
    SetLength(Matches, NumMatches);

    { Simple O(N*MaxResults) selection sort -- N is the deferred-tool
      count, typically tens, never thousands. Avoid pulling in
      generics.Defaults / TList<T> sort for a one-shot ranker. Each
      outer iteration locks in the next-highest scorer at position i. }
    NumResults := NumMatches;
    if NumResults > MaxResults then NumResults := MaxResults;
    for i := 0 to NumResults - 1 do
      for j := i + 1 to NumMatches - 1 do
        if Matches[j].Score > Matches[i].Score then
        begin
          Tok := Matches[i].Name;
          Matches[i].Name  := Matches[j].Name;
          Matches[j].Name  := Tok;
          k := Matches[i].Score;
          Matches[i].Score := Matches[j].Score;
          Matches[j].Score := k;
        end;

    SetLength(Selected, NumResults);
    for i := 0 to NumResults - 1 do
      Selected[i] := Matches[i].Name;
  end;

  if Length(Selected) = 0 then
  begin
    Result := 'No deferred tools matched "' + Query + '".';
    { A select: for a code-mode tool is the one mistake worth correcting
      in the answer: the tool exists, it is just not callable this way. }
    if IsSelect then
    begin
      Tokens := SplitWords(Copy(Query, 8, MaxInt));
      for i := 0 to High(Tokens) do
        if FReg.Find(Tokens[i], T) and T.CodeMode then
          Result := Result + ' "' + T.Name + '" is a code-mode tool: it is ' +
                    'not loaded as a callable tool. Call it from an ' +
                    'execute_code script -- tool ' + T.Name +
                    ' ''<json-args>'' -- or run code_catalog(server="' +
                    Copy(T.Name, 1, Pos('__', T.Name) - 1) + '") for its schema.';
    end;
    Exit;
  end;

  Sb := TStringBuilder.Create;
  try
    Sb.Append('Loaded ');
    Sb.Append(Length(Selected));
    Sb.Append(' tool(s):');
    Sb.AppendLine; Sb.AppendLine;
    for i := 0 to High(Selected) do
    begin
      if not FReg.DeferredFind(Selected[i], T) then
      begin
        { Race: registry pruned the entry between the deferred-names
          snapshot and the lookup. Skip silently rather than fail the
          whole search. }
        Continue;
      end;
      Sb.AppendLine(FormatToolBlock(T));
      FReg.Reveal(Selected[i]);
    end;
    Result := Sb.ToString;
  finally
    Sb.Free;
  end;
  LogInfo('tool_search: revealed %d tool(s) for query "%s"',
          [Length(Selected), Query]);
end;

const
  ToolSearchSchema =
    '{"type":"object","properties":{' +
    '"query":{"type":"string","description":"' +
      '\"select:Name1,Name2\" for exact-name fetch; ' +
      '\"+required keyword1 keyword2\" to require a name substring + rank; ' +
      'plain \"keyword1 keyword2\" for ranked keyword search across name + description.' +
    '"},' +
    '"max_results":{"type":"integer","description":"Maximum tools to return (default 5, max 50). Ignored for select: queries."}' +
    '},"required":["query"]}';

  ToolSearchDesc =
    'Search the deferred MCP tool catalog and load matching tools'' full ' +
    'definitions. Returns name + description + JSON schema for each match in ' +
    '<function>{...}</function> blocks. Tools returned by this call become ' +
    'callable on the next tool-loop iteration -- you do NOT need to call ' +
    'tool_search again to invoke them.';

function DeferBuiltinTools(Reg: TToolRegistry): Integer;
var
  Names: TStringArray;
  T: TTool;
  i: Integer;
begin
  Result := 0;
  if Reg = nil then Exit;
  Names := Reg.Names;
  { The set lives in PasClaw.Tools.Types.ToolIsLongTail: the registry's
    DeferLongTail latch reads the same predicate for tools registered
    after this sweep, so the two paths cannot drift apart (the first cut
    kept a second list here, and shell_background -- registered by the
    background coordinator after disclosure -- stayed visible). }
  for i := 0 to High(Names) do
  begin
    if ToolIsLongTail(Names[i]) then
      begin
        if Reg.Find(Names[i], T) then
        begin
          { RegisterDeferred is authoritative over T.IsDeferred and leaves
            dispatch alone, so a model that calls a deferred tool without
            searching first still gets through -- fail open, as with MCP. }
          Reg.RegisterDeferred(T, True);
          Inc(Result);
        end;
      end;
  end;
  if Result > 0 then
    LogInfo('disclosure: deferred %d built-in tool(s) behind tool_search',
            [Result]);
end;

function CountWithPrefix(const Names: TStringArray; const Prefix: string): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(Names) do
    if Copy(Names[i], 1, Length(Prefix)) = Prefix then Inc(Result);
end;

function BuildCodeModeSection(Reg: TToolRegistry): string;
var
  Names: TStringArray;
  Servers: TStringList;
  i, P: Integer;
  Srv, Eff, Note: string;
  Sb: TStringBuilder;
begin
  Result := '';
  if Reg = nil then Exit;
  Names := Reg.CodeModeNames;
  if Length(Names) = 0 then Exit;
  Servers := TStringList.Create;
  Sb := TStringBuilder.Create;
  try
    Servers.Sorted := True;
    Servers.Duplicates := dupIgnore;
    for i := 0 to High(Names) do
    begin
      P := Pos('__', Names[i]);
      if P > 0 then Servers.Add(Copy(Names[i], 1, P - 1));
    end;
    Sb.AppendLine('### Code-mode MCP servers');
    Sb.AppendLine;
    Sb.Append('These MCP servers'' tools are NOT loaded as callable tools and ');
    Sb.Append('tool_search will not load them. Call them from an `execute_code` ');
    Sb.Append('script, where `tool` is a shell function: ');
    Sb.AppendLine('`tool <server>__<name> ''<json-args>''` prints the result; ');
    Sb.Append('`tool --catalog <server>` prints that server''s tools with their ');
    Sb.AppendLine('argument schemas (or call the `code_catalog` tool first). ');
    Sb.Append('Chain calls and filter inside the script -- with jq, grep, a ');
    Sb.Append('loop -- and print only what you need; the intermediate results ');
    Sb.AppendLine('never have to enter this conversation.');
    { execute_code.default_lang: in a Python or JavaScript script `tool` is
      a function of (name, args), and that is what the model will write. }
    Eff := EffectiveCodeLang(Note);
    if not IsShellCodeLang(Eff) then
    begin
      Sb.Append('execute_code runs ' + Eff + ' here by default, where it is ');
      Sb.AppendLine(CodeLangToolCall(Eff) + '.');
      { local backend under restrict_to_workspace: that language asks }
      if InterpretersGated then
        Sb.AppendLine('A ' + Eff + ' script asks the operator first here ' +
          '(restrict_to_workspace is on); a shell script (`lang`) does not.');
    end;
    Sb.AppendLine;
    for i := 0 to Servers.Count - 1 do
    begin
      Srv := Servers[i];
      Sb.Append('- `');
      Sb.Append(Srv);
      Sb.Append('` (');
      Sb.Append(CountWithPrefix(Names, Srv + '__'));
      Sb.AppendLine(' tools) -- `tool --catalog ' + Srv + '`');
    end;
    Result := Sb.ToString;
  finally
    Sb.Free;
    Servers.Free;
  end;
end;

function BuildDeferredToolsSection(Reg: TToolRegistry): string;
var
  Names: TStringArray;
  Sb: TStringBuilder;
  i: Integer;
  CodeSec: string;
begin
  Result := '';
  if Reg = nil then Exit;
  Names := Reg.DeferredNames;
  CodeSec := BuildCodeModeSection(Reg);
  if (Length(Names) = 0) and (CodeSec = '') then Exit;
  Sb := TStringBuilder.Create;
  try
    Sb.AppendLine('## Deferred Tools');
    Sb.AppendLine;
    if Length(Names) = 0 then
    begin
      Sb.Append(CodeSec);
      Result := Sb.ToString;
      Exit;
    end;
    Sb.Append('You have ');
    Sb.Append(Length(Names));
    Sb.AppendLine(' MCP tool(s) available but not loaded into your callable ' +
                  'tools array (their schemas are withheld to keep the prompt ' +
                  'small). Call `tool_search` to load schemas for the ones ' +
                  'you need before invoking them. Once loaded, the tool ' +
                  'becomes callable on the very next iteration -- you do NOT ' +
                  'need to tool_search again.');
    Sb.AppendLine;
    Sb.AppendLine('Deferred tool names (call tool_search with `select:` or a ' +
                  'keyword query to load):');
    for i := 0 to High(Names) do
    begin
      Sb.Append('- ');
      Sb.AppendLine(Names[i]);
    end;
    if CodeSec <> '' then
    begin
      Sb.AppendLine;
      Sb.Append(CodeSec);
    end;
    Result := Sb.ToString;
  finally
    Sb.Free;
  end;
end;

{ ---- code_catalog ---- }

type
  TCodeCatalog = class
  private
    FReg: TToolRegistry;
  public
    constructor Create(AReg: TToolRegistry);
    function Handle(const ArgsJSON: string; out ErrMsg: string): string;
  end;

var
  GCatalogs: TList = nil;   { process-lifetime, like GDisclosures }

constructor TCodeCatalog.Create(AReg: TToolRegistry);
begin
  inherited Create;
  FReg := AReg;
end;

function TCodeCatalog.Handle(const ArgsJSON: string; out ErrMsg: string): string;
var
  Obj: TJsonObject;
  Server: string;
begin
  ErrMsg := '';
  Server := '';
  try
    Obj := TJsonObject.Parse(ArgsJSON);
  except
    Obj := nil;
  end;
  if Obj <> nil then
  try
    Server := Trim(Obj.GetStr('server', ''));
  finally
    Obj.Free;
  end;
  Result := FReg.CodeModeCatalog(Server);
  if Result = '[]' then
  begin
    if Server = '' then
      Result := '[] (no code-mode MCP tools are loaded -- the servers may still be connecting)'
    else
      Result := '[] (no code-mode tools for server "' + Server + '"; ' +
                'code_catalog with no server lists every one)';
  end
  else
    Result := 'Call each from an execute_code script as: tool <name> ''<json matching schema>''' +
              sLineBreak + Result;
end;

procedure RegisterCodeCatalogTool(Reg: TToolRegistry);
var
  T: TTool;
  Cat: TCodeCatalog;
begin
  if Reg = nil then Exit;
  if Reg.Find('code_catalog', T) then Exit;
  Cat := TCodeCatalog.Create(Reg);
  if GCatalogs = nil then GCatalogs := TList.Create;
  GCatalogs.Add(Cat);
  FillChar(T, SizeOf(T), 0);
  T.Name        := 'code_catalog';
  T.Description := 'List the code-mode MCP servers'' tools: name, server, description ' +
                   'and argument schema. These tools are called from execute_code ' +
                   'scripts as `tool <name> ''<json>''`, never directly. Pass `server` ' +
                   'to narrow to one server.';
  T.Schema      := '{"type":"object","properties":{"server":{"type":"string",' +
                   '"description":"Server name (the part before __). Omit for all."}}}';
  T.Handler     := nil;
  T.HandlerObj  := Cat.Handle;
  T.IsCore      := False;
  T.Category    := tcReadOnly;
  Reg.Register(T);
end;

function BuildDeferredToolsSection: string;
begin
  { No-arg form: the primary (main agent) registry. }
  Result := BuildDeferredToolsSection(GPrimaryReg);
end;

constructor TMCPDisclosure.Create(AReg: TToolRegistry; const Cfg: TConfig;
                                  MCPStarted: Boolean);
var
  i: Integer;
begin
  inherited Create;
  FReg := AReg;
  FMCPOff := not MCPStarted;
  FConfigured   := 0;
  FDisabledList := '';
  FEnabledList  := '';
  if FMCPOff then Exit;
  { Snapshot the configured MCP servers so an empty deferred set can name the
    disabled / not-yet-loaded ones instead of a dead-end message. }
  FConfigured   := Length(Cfg.MCPServers);
  for i := 0 to High(Cfg.MCPServers) do
    if Cfg.MCPServers[i].Enabled then
    begin
      if FEnabledList <> '' then FEnabledList := FEnabledList + ', ';
      FEnabledList := FEnabledList + Cfg.MCPServers[i].Name;
    end
    else
    begin
      if FDisabledList <> '' then FDisabledList := FDisabledList + ', ';
      FDisabledList := FDisabledList + Cfg.MCPServers[i].Name;
    end;
end;

function DoRegisterDisclosure(Reg: TToolRegistry; const Cfg: TConfig;
                              Primary, MCPStarted: Boolean): TMCPDisclosure; forward;

function RegisterMCPDisclosureTools(Reg: TToolRegistry; const Cfg: TConfig;
                                    Primary: Boolean = True): TMCPDisclosure;
begin
  Result := nil;
  if Reg = nil then Exit;
  { EITHER flag needs tool_search: it is the only way to load a deferred
    schema, so gating it on the MCP flag alone would strand deferred
    BUILT-INS behind a tool that was never registered. }
  if (not Cfg.MCPProgressiveDisclosure)
     and (not Cfg.BuiltinProgressiveDisclosure) then Exit;
  Result := DoRegisterDisclosure(Reg, Cfg, Primary, True);
end;

function RegisterBuiltinDisclosureTools(Reg: TToolRegistry;
                                        const Cfg: TConfig): TMCPDisclosure;
begin
  Result := nil;
  if (Reg = nil) or (not Cfg.BuiltinProgressiveDisclosure) then Exit;
  Result := DoRegisterDisclosure(Reg, Cfg, True, False);
end;

function DoRegisterDisclosure(Reg: TToolRegistry; const Cfg: TConfig;
                              Primary, MCPStarted: Boolean): TMCPDisclosure;
var
  T: TTool;
begin
  Result := TMCPDisclosure.Create(Reg, Cfg, MCPStarted);
  if Primary then
  begin
    GPrimaryReg := Reg;
    if GDisclosures = nil then GDisclosures := TList.Create;
    GDisclosures.Add(Result);   { process-lifetime; freed at finalization }
  end;
  { else: the caller (a subagent spawn) owns Result and frees it after its
    child loop finishes. }

  T.Name        := 'tool_search';
  T.Description := ToolSearchDesc;
  T.Schema      := ToolSearchSchema;
  T.Handler     := nil;
  T.HandlerObj  := Result.Search;   { bound to THIS registry's disclosure }
  T.IsCore      := False;
  T.Category    := tcReadOnly;
  { Plain Register defensively zeroes IsDeferred -- the discovery tool
    itself is always visible. }
  Reg.Register(T);

  { Defer the built-in long tail once tool_search exists to reveal it.
    PRIMARY only: a subagent's registry is already narrowed by its own
    tool filter, and its runs are short enough that a reveal turn is a
    worse trade there than the bytes. }
  if Primary and Cfg.BuiltinProgressiveDisclosure then
  begin
    { Latch it on the registry so tools registered LATER (spawn*, which
      comes after MCP setup) are deferred too, then sweep what is already
      in place. }
    Reg.DeferLongTail := True;
    DeferBuiltinTools(Reg);
  end;

  if Primary then
    LogInfo('mcp: progressive-disclosure tool registered (tool_search)');
end;

procedure FreeCatalogs;
var
  i: Integer;
begin
  if GCatalogs = nil then Exit;
  for i := 0 to GCatalogs.Count - 1 do TCodeCatalog(GCatalogs[i]).Free;
  GCatalogs.Free;
  GCatalogs := nil;
end;

procedure FreeDisclosures;
var
  i: Integer;
begin
  FreeCatalogs;
  if GDisclosures = nil then Exit;
  for i := 0 to GDisclosures.Count - 1 do
    TMCPDisclosure(GDisclosures[i]).Free;
  GDisclosures.Free;
  GDisclosures := nil;
end;

initialization
finalization
  FreeDisclosures;
end.
