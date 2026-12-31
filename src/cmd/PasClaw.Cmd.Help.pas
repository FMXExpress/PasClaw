unit PasClaw.Cmd.Help;

(* Help for the commands that do not parse -h / --help themselves.

   Several long-running or side-effecting commands ignored unknown flags,
   so `pasclaw gateway --help` started a real gateway on 8088,
   `pasclaw onboard --help` ran the setup wizard, `pasclaw migrate --help`
   ran the migration and `pasclaw config --help` printed the whole config.
   The root dispatcher asks this unit first: when the command is one of
   these and its arguments ask for help, the help is printed and the
   command is never run. Commands with their own help are not listed here
   and keep handling it themselves. *)

{$IFDEF FPC}{$mode delphi}{$H+}{$ENDIF}

interface

{ True when Argv asks for help: an argument that is exactly -h or --help,
  before any `--`, and not the value of a flag that takes free text
  (-m "--help" is a message, not a request for help). }
function ArgvWantsHelp(const Argv: array of string): Boolean;

{ The help text for Cmd, or '' when Cmd handles its own help. }
function BuiltinCommandHelp(const Cmd: string): string;

implementation

uses
  SysUtils;

const
  NL = sLineBreak;

function IsTextValueFlag(const A: string): Boolean;
begin
  Result := (A = '-m') or (A = '--message') or (A = '--system') or
            (A = '--goal-objective') or (A = '--brief') or (A = '--token') or
            (A = '--model') or (A = '--session') or (A = '--profile');
end;

function ArgvWantsHelp(const Argv: array of string): Boolean;
var
  i: Integer;
begin
  Result := False;
  i := 0;
  while i <= High(Argv) do
  begin
    if Argv[i] = '--' then Exit(False);
    if (Argv[i] = '-h') or (Argv[i] = '--help') then Exit(True);
    if IsTextValueFlag(Argv[i]) then Inc(i, 2) else Inc(i);
  end;
end;

function AgentFlags: string;
begin
  Result :=
    '  -m, --message <text>      One turn, then exit (otherwise interactive)' + NL +
    '  --session <id>            Continue a saved session' + NL +
    '  --model <name>            Model for this run' + NL +
    '  --provider <name>         Provider for this run' + NL +
    '  --mode <build|plan|improve|space>  Agent mode (default build)' + NL +
    '  --plan                    Read-only plan mode' + NL +
    '  --system <text>           Extra system prompt' + NL +
    '  --thinking <level>        Thinking effort' + NL +
    '  --max-tokens <n>          Output token cap' + NL +
    '  --max-iterations <n>      Step limit per turn' + NL +
    '  --advisor [provider:]model  A second model the agent may consult' + NL +
    '  --no-advisor              No advisor, whatever config says' + NL +
    '  --backend <name>          Sandbox backend for this run (e.g. docker)' + NL +
    '  --scenarios <dir>         Held-out checks that judge "done"' + NL +
    '  --attach                  Run the turn on the running gateway' + NL +
    '  --profile <name>          Use a named profile' + NL +
    '  --no-tools, --no-mcp, --no-hashline  Turn those off for this run' + NL +
    '  -q, --quiet               Only the reply on stdout' + NL;
end;

function ServerFlags: string;
begin
  Result :=
    '  --addr <host>             Listen address (default from config)' + NL +
    '  --port <n>                Listen port (default from config, 8088)' + NL +
    '  --max-iter <n>            Step limit per turn; wins over config' + NL +
    '  --mcp-port <n>            Also start an MCP-only listener on this port' + NL +
    '  --mcp-allow-write         Let MCP clients use write tools' + NL +
    '  --no-mcp-ask-agent        Take ask_agent off /mcp (on by default)' + NL +
    '  --profile <name>          Use a named profile' + NL +
    '  --no-tools, --no-mcp, --no-hashline  Turn those off' + NL;
end;

function BuiltinCommandHelp(const Cmd: string): string;
begin
  Result := '';
  if Cmd = 'gateway' then
    Result :=
      'Start the HTTP gateway + web UI (and cron, and any chat channels).' + NL + NL +
      'Usage: pasclaw gateway [flags]' + NL + NL +
      'Flags:' + NL + ServerFlags +
      '  --apps-port <n>           Serve desktop apps on their own port' + NL +
      '  --telegram [--token <t>]  Telegram bot' + NL +
      '  --line, --whatsapp, --matrix, --irc, --email  Other channels (see docs/channels.md)' + NL + NL +
      'See docs/gateway.md and docs/commands.md#gateway.'
  else if Cmd = 'serve' then
    Result :=
      'Start the OpenAI-compatible API server (/v1/chat/completions).' + NL + NL +
      'Usage: pasclaw serve [flags]' + NL + NL +
      'Flags:' + NL + ServerFlags +
      '  -d, --debug               Log every request' + NL + NL +
      'See docs/commands.md#serve.'
  else if Cmd = 'agent' then
    Result :=
      'Chat with the assistant (line by line), or run one turn with -m.' + NL + NL +
      'Usage: pasclaw agent [flags]' + NL + NL +
      'Flags:' + NL + AgentFlags + NL +
      'See docs/commands.md#agent.'
  else if Cmd = 'acp' then
    Result :=
      'Run as an Agent Client Protocol agent over stdin/stdout (Zed and other editors).' + NL + NL +
      'Usage: pasclaw acp [flags]' + NL + NL +
      'Takes the agent flags: --model, --provider, --mode, --max-iterations,' + NL +
      '--system, --no-mcp, --profile, --backend, --advisor / --no-advisor.' + NL + NL +
      'See docs/acp.md.'
  else if Cmd = 'tui' then
    Result :=
      'Chat in the full-screen terminal UI.' + NL + NL +
      'Usage: pasclaw tui [flags]' + NL + NL +
      'Flags:' + NL +
      '  --session <id>            Open a saved session' + NL +
      '  --model <name>, --provider <name>  Model for this run' + NL +
      '  --theme <name>            Colour theme' + NL +
      '  --advisor [provider:]model, --no-advisor' + NL +
      '  --backend <name>, --attach, --profile <name>' + NL +
      '  --no-tools, --no-mcp, --no-hashline' + NL + NL +
      'See docs/commands.md#tui.'
  else if Cmd = 'resume' then
    Result :=
      'Resume a saved session (shorthand for agent --session <id>).' + NL + NL +
      'Usage: pasclaw resume <session-id>' + NL + NL +
      'List sessions with: pasclaw session list'
  else if Cmd = 'onboard' then
    Result :=
      'Initialize config & workspace: the interactive setup wizard.' + NL + NL +
      'Usage: pasclaw onboard' + NL + NL +
      'Re-running keeps keys you have already set. See docs/getting-started.md.'
  else if Cmd = 'config' then
    Result :=
      'View or reset the configuration.' + NL + NL +
      'Usage:' + NL +
      '  pasclaw config            Print the current config JSON' + NL +
      '  pasclaw config path       Print the resolved config path' + NL +
      '  pasclaw config reset      Write a default config' + NL + NL +
      'See docs/configuration.md.'
  else if Cmd = 'migrate' then
    Result :=
      'Migrate data from older versions and re-run store schema upgrades.' + NL + NL +
      'Usage: pasclaw migrate' + NL + NL +
      'Safe to run any time; idempotent.'
  else if Cmd = 'status' then
    Result :=
      'Show provider, model, gateway, MCP, cron and skill status. Read-only.' + NL + NL +
      'Usage: pasclaw status'
  else if Cmd = 'version' then
    Result :=
      'Show version, build commit and compiler.' + NL + NL +
      'Usage: pasclaw version';
end;

end.
