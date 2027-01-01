(*
  PasClaw.Cmd.Relay -- `pasclaw relay` worker client.

  Opens a long-lived SSE GET to a remote PasClaw gateway's
  /v1/relay/poll endpoint, pulls inference requests off the wire,
  dispatches each one through the locally-configured ILLMProvider, and
  POSTs the result back to /v1/relay/respond/<id>.

  This is the client side of the relay protocol -- the inverse of
  PasClaw.Providers.Relay (which enqueues requests on the gateway's
  in-process queue waiting for a worker to pick them up). A worker is
  just a PasClaw instance that has a real LLM behind it (Claude API
  key, local llama.cpp, whatever) lending that capacity to a separate
  gateway machine that doesn't.

  V1 scope -- intentionally thin:
    * Single-threaded. One SSE GET, one dispatch at a time. Slow
      models back-pressure the wire; queue accumulates on the
      gateway side, no data loss.
    * No tool execution on the worker. The gateway-side PasClaw owns
      the agent loop and dispatches tool calls; the worker is just
      "Provider.Chat() in a loop". Workers that run tools would
      double-dispatch.
    * Reconnect on drop with exponential backoff (1s -> 30s cap).
    * Bearer auth via PASCLAW_RELAY_TOKEN (preferred -- scoped to
      /v1/relay/* only), PASCLAW_GATEWAY_TOKEN (main token, back-
      compat), or --gateway-token flag.

  Usage:
    pasclaw relay [flags]

    --gateway-url URL    Remote PasClaw gateway base URL (e.g.
                         http://192.168.1.10:8888). Falls back to
                         PASCLAW_GATEWAY_URL env var.
    --gateway-token TOK  Bearer token for the gateway. Falls back to
                         PASCLAW_RELAY_TOKEN env (preferred -- the
                         scoped per-process credential printed at
                         pasclaw serve startup) then to
                         PASCLAW_GATEWAY_TOKEN env (main token, for
                         back-compat with pre-scoped-token setups).
    --provider NAME      PasClaw provider to forward jobs through.
                         Defaults to the configured default provider.
                         Must not itself be a relay provider (refuses
                         on detection -- would loop forever).
    --model NAME         Capability the worker advertises (the model id
                         the gateway-side queue matches against).
                         Defaults to the provider's default model. Pass
                         '' (empty) for wildcard -- accept any model.
    --worker-id ID       Worker identity for the gateway's status
                         panel. Defaults to "<host>-<pid>".

  See docs/providers-relay.md for the wire protocol.
*)
unit PasClaw.Cmd.Relay;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  PasClaw.Providers.Types;

function Cmd_Relay_Run(const Argv: array of string): Integer;

(* Exposed for test coverage of the worker-side response envelope.
   Returns the JSON the worker POSTs to /v1/relay/respond/<id>. Any
   non-2xx upstream status (and the StatusCode=-1 socket-failure
   sentinel) becomes an "error" field so the gateway's DecodeResponse
   flips the relay response into the retryable-failure path -- without
   this, a 429/5xx upstream surfaced as the assistant's reply text
   and bypassed Cfg.Fallbacks. Codex P2 review on PR #323. *)
function BuildRelayWorkerResponseJSON(const R: TLLMResponse): string;

implementation

uses
  SysUtils, Classes, SyncObjs,
  DateUtils,        { MilliSecondsBetween -- the FPC+Delphi-portable
                      way to measure elapsed milliseconds. FPC ships
                      SysUtils.GetTickCount64; dcc64 errors E2003 on
                      that identifier. See the timing block in
                      DispatchEvent for the elapsed-ms pattern this
                      replaces. }
{$IFDEF FPC}
  {$IFDEF UNIX}cthreads,{$ENDIF}
{$ENDIF}
{$IF Defined(PASCLAW_NETHTTP) and not Defined(FPC)}
  System.Net.HttpClient, System.Net.URLClient,
{$ELSE}
  IdHTTP, {$IFNDEF FREEPASCALOS}IdSSLOpenSSL,{$ENDIF} IdException, IdExceptionCore,
  {$IF DEFINED(FPC) AND DEFINED(LINUX)}IdSSL, PasClaw.Net.TLS,{$IFEND}
{$IFEND}
  PasClaw.CliUI, PasClaw.Logger, PasClaw.Utils,
  PasClaw.JSON, PasClaw.Config,
  PasClaw.Providers.Intf, PasClaw.Providers.Factory,
  PasClaw.Providers.HTTP, PasClaw.Relay.FileWorker,
  PasClaw.Gateway.RelayQueue  { RelayWorkerReadTimeoutMs: four missed gateway pings }
  {$IFNDEF FPC}{$IFDEF MSWINDOWS}, Winapi.Windows{$ENDIF}
                {$IFDEF POSIX}, Posix.Unistd{$ENDIF}{$ENDIF};

type
  TWorkerCtx = record
    GatewayURL: string;
    Token:      string;
    WorkerId:   string;
    Caps:       string;
    Provider:   ILLMProvider;
    (* Set by --dir: requests go to files in a directory and an outside
       agent (or a person) writes the answers, instead of Provider. *)
    Files:      TRelayFileWorker;
  end;
  PWorkerCtx = ^TWorkerCtx;

  (* TSSEStream: Indy writes response body bytes here as they arrive.
     We accumulate, scan for the SSE event delimiter (blank line --
     #10#10 or #13#10#13#10), and call Ctx.Provider.Chat() for each
     completed `data:` envelope. Dispatch is synchronous inside Write
     so the SSE socket back-pressures naturally. The destination
     stream isn't used for Read/Seek; we override them as no-ops since
     Indy never calls them on a GET destination. *)
  TSSEStream = class(TStream)
  private
    FBuf:   string;
    FCtx:   PWorkerCtx;
    procedure ProcessFrame(const Frame: string);
  public
    constructor Create(Ctx: PWorkerCtx);
    function Write(const Buffer; Count: Longint): Longint; override;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Seek(Offset: Longint; Origin: Word): Longint; override;
  end;

function EnvOr(const EnvName, FlagValue: string): string;
begin
  if FlagValue <> '' then Result := FlagValue
  else                    Result := SysUtils.GetEnvironmentVariable(EnvName);
end;

function CurrentProcessID: Int64;
{ Cross-compiler PID lookup. FPC ships SysUtils.GetProcessID;
  Delphi dcc64 doesn't (E2003) and routes through the platform RTL
  instead -- Winapi.Windows.GetCurrentProcessId on Windows,
  Posix.Unistd.getpid on POSIX. Same shim PasClaw.Tools.RPC's
  CurrentProcessID uses; lifted into this unit to avoid a cross-
  unit import just for the worker-id default. }
begin
  {$IFDEF FPC}
  Result := GetProcessID;
  {$ELSE}{$IFDEF MSWINDOWS}
  Result := GetCurrentProcessId;
  {$ELSE}
  Result := getpid;
  {$ENDIF}{$ENDIF}
end;

function HostName: string;
begin
  Result := SysUtils.GetEnvironmentVariable('HOSTNAME');
  if Result = '' then Result := SysUtils.GetEnvironmentVariable('COMPUTERNAME');
  if Result = '' then Result := 'worker';
end;

function StripTrailingSlash(const URL: string): string;
begin
  Result := URL;
  while (Result <> '') and (Result[Length(Result)] = '/') do
    SetLength(Result, Length(Result) - 1);
end;

function DecodeMessages(MArr: TJsonArray): TMessageArray;
{ Round-trip the OpenAI-shape message fields BuildRelayRequestBody now
  emits: role + content + optional name + tool_call_id + tool_calls.
  Without these, a multi-turn relayed session that fires a tool call
  loses the tool-call/result correlation on its second turn and the
  forwarded Provider.Chat() fails with "missing tool_call_id" (OpenAI)
  / "tool_use_id not found" (Anthropic) / similar elsewhere. Codex P1
  review on PR #323.

  The tool_calls decode is inlined rather than split into a helper
  because TMessage.ToolCalls is declared as an inline
  `array of TToolCall` (not the TToolCallArray alias) and dcc64
  enforces strict named-type matching on dynamic-array assignment --
  a helper returning TToolCallArray would E2010 at the call site.
  Inlining sidesteps the mismatch without forcing the TMessage
  record's field declaration to change. }
var
  i, j: Integer;
  Obj, TCObj, FObj: TJsonObject;
  TCArr: TJsonArray;
begin
  SetLength(Result, 0);
  if MArr = nil then Exit;
  SetLength(Result, MArr.Count);
  for i := 0 to MArr.Count - 1 do
  begin
    Obj := MArr.ItemObject(i);
    if Obj = nil then Continue;
    Result[i].Role       := MsgRoleFromString(Obj.GetStr('role', 'user'));
    Result[i].Content    := Obj.GetStr('content', '');
    Result[i].Name       := Obj.GetStr('name', '');
    Result[i].ToolCallId := Obj.GetStr('tool_call_id', '');
    Result[i].ReasoningCarry := Obj.GetStr('reasoning_carry', '');
    TCArr := Obj.ChildArray('tool_calls');
    if TCArr = nil then Continue;
    SetLength(Result[i].ToolCalls, TCArr.Count);
    for j := 0 to TCArr.Count - 1 do
    begin
      TCObj := TCArr.ItemObject(j);
      if TCObj = nil then Continue;
      Result[i].ToolCalls[j].Id   := TCObj.GetStr('id', '');
      Result[i].ToolCalls[j].Kind := TCObj.GetStr('type', 'function');
      { Round-trip the Gemini-3 thoughtSignature -- BuildRelayRequestBody
        emits it as `provider_signature` next to each tool_call when
        non-empty. Empty for non-Gemini callers, in which case the
        getter returns ''. }
      Result[i].ToolCalls[j].ProviderSignature :=
        TCObj.GetStr('provider_signature', '');
      FObj := TCObj.ChildObject('function');
      if FObj <> nil then
      begin
        Result[i].ToolCalls[j].Func.Name      := FObj.GetStr('name', '');
        Result[i].ToolCalls[j].Func.Arguments := FObj.GetStr('arguments', '{}');
      end;
    end;
  end;
end;

function DecodeTools(TArr: TJsonArray): TToolDefinitionArray;
var
  i: Integer;
  Obj: TJsonObject;
begin
  SetLength(Result, 0);
  if TArr = nil then Exit;
  SetLength(Result, TArr.Count);
  for i := 0 to TArr.Count - 1 do
  begin
    Obj := TArr.ItemObject(i);
    if Obj = nil then Continue;
    Result[i].Name        := Obj.GetStr('name',        '');
    Result[i].Description := Obj.GetStr('description', '');
    { Schema is JSON; the envelope ships it as a string-containing-JSON
      under the parameters key (see BuildRelayRequestBody). Forward as-is
      -- the provider's request builder expects a JSON schema string. }
    Result[i].Schema      := Obj.GetStr('parameters',  '{}');
  end;
end;

function DecodeOptions(OObj: TJsonObject; const SessionId: string): TChatOptions;
var
  TempStr: string;
begin
  Result := DefaultChatOptions;
  if OObj <> nil then
  begin
    Result.MaxTokens    := Integer(OObj.GetInt('max_tokens', Result.MaxTokens));
    Result.SystemPrompt := OObj.GetStr('system_prompt', '');
    TempStr := OObj.GetStr('temperature', '');
    if TempStr <> '' then
      Result.Temperature := StrToFloatDef(TempStr, 0);
    { Round-trip tool_choice through the worker -- the local
      provider's request builder uses it to force a tool call or
      pin a specific tool name. BuildRelayRequestBody emits this
      when non-empty (Codex P2 review on PR #333). }
    Result.ToolChoice := OObj.GetStr('tool_choice', '');
    { Restore the privacy flag so the worker's own provider honours it.
      Absent => False, i.e. no constraint, which is what an older gateway
      that never sent the field meant. }
    Result.DisableServerTools := OObj.GetBool('disable_server_tools', False);
    { The gateway's thinking level, for the local provider to map. Absent
      (an older gateway, or the default level) sends nothing, as before. }
    Result.ThinkingLevel := NormalizeThinkingLevel(OObj.GetStr('thinking_level', ''));
  end;
  { Thread the envelope's session_id back into Options.CacheKey so the
    locally-configured provider's own prompt caching aligns with the
    gateway-side session. Empty for one-shot turns. }
  Result.CacheKey := SessionId;
end;

function EncodeToolCalls(const Calls: array of TToolCall): TJsonArray;
{ Open-array parameter rather than `const Calls: TToolCallArray`
  because the call site passes TLLMResponse.ToolCalls, which is
  declared as inline `array of TToolCall` (not the named alias).
  dcc64 enforces strict named-type matching on dynamic-array
  assignments / parameter passing and refused the named-vs-inline
  pairing with E2010. FPC accepted it. Open-array parameters accept
  both shapes on both compilers. }
var
  i: Integer;
  Obj, FObj: TJsonObject;
begin
  Result := TJsonArray.Create;
  for i := 0 to High(Calls) do
  begin
    Obj := TJsonObject.Create;
    Obj.PutStr('id',   Calls[i].Id);
    Obj.PutStr('type', Calls[i].Kind);
    FObj := TJsonObject.Create;
    FObj.PutStr('name',      Calls[i].Func.Name);
    FObj.PutStr('arguments', Calls[i].Func.Arguments);
    Obj.PutObject('function', FObj);
    { Emit provider_signature from the worker's local provider so the
      gateway side can stash it on TLLMResponse.ToolCalls[i] and feed
      it back in next turn's request envelope (BuildRelayRequestBody).
      Gemini 3+ returns this on the assistant's functionCall part and
      400s the follow-up if it's dropped. Only emitted when
      non-empty -- other providers (including Gemini 2.x) leave it
      blank and the field is omitted from the wire. }
    if Calls[i].ProviderSignature <> '' then
      Obj.PutStr('provider_signature', Calls[i].ProviderSignature);
    Result.AddObject(Obj);
  end;
end;

function ResponseIsError(const R: TLLMResponse): Boolean; inline;
{ Any non-success outcome the worker should surface as a relay error
  rather than a "valid LLM reply." StatusCode = -1 is the pre-HTTP /
  socket / TLS failure path other providers use (network unreachable,
  DNS, etc.). StatusCode in [200..299] is a successful HTTP exchange.
  Anything else -- 4xx / 5xx returned by the upstream provider --
  must NOT be encoded as a normal completion: the gateway-side
  TRelayProvider.DecodeResponse reads `error` to flip StatusCode to
  -1, which is what triggers the agent loop's fallback-walk over
  Cfg.Fallbacks. Without this, a worker forwarding to a 429-rate-
  limited OpenAI key would surface the upstream error JSON to the
  agent as if it were the assistant's reply, killing fallback. Codex
  P2 review on PR #323. }
begin
  if R.StatusCode = -1 then Exit(True);
  if R.StatusCode = 0  then Exit(False);  { older providers that don't populate -- treat as success }
  Result := (R.StatusCode < 200) or (R.StatusCode >= 300);
end;

function BuildRelayWorkerResponseJSON(const R: TLLMResponse): string;
var
  Root, Usage: TJsonObject;
  TCArr: TJsonArray;
  ErrText: string;
begin
  Root := TJsonObject.Create;
  try
    if ResponseIsError(R) then
    begin
      if R.StatusCode = -1 then
        ErrText := R.Content
      else
        ErrText := Format('upstream HTTP %d: %s', [R.StatusCode, R.Content]);
      Root.PutStr('error', ErrText);
    end
    else
    begin
      Root.PutStr('content',       R.Content);
      Root.PutStr('finish_reason', R.FinishReason);
      Usage := TJsonObject.Create;
      Usage.PutInt('prompt_tokens',     R.Usage.InputTokens);
      Usage.PutInt('completion_tokens', R.Usage.OutputTokens);
      Root.PutObject('usage', Usage);
      if Length(R.ToolCalls) > 0 then
      begin
        TCArr := EncodeToolCalls(R.ToolCalls);
        Root.PutArray('tool_calls', TCArr);
      end;
      { What the model thought, to show, and the reasoning the provider
        wants back with the tool results. Only when there is any. }
      if R.Thinking <> '' then Root.PutStr('thinking', R.Thinking);
      if R.ReasoningCarry <> '' then Root.PutStr('reasoning_carry', R.ReasoningCarry);
    end;
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

procedure PostResponse(const Ctx: TWorkerCtx; const ReqId, BodyJSON: string);
var
  Hdrs: array of THeaderPair;
  Resp: THTTPResult;
  URL: string;
begin
  URL := StripTrailingSlash(Ctx.GatewayURL) + '/v1/relay/respond/' + ReqId;
  { Authorization header skipped entirely when no token configured --
    matches the gateway's unauth'd mode (Cfg.Gateway.Token empty). }
  if Ctx.Token <> '' then
  begin
    SetLength(Hdrs, 1);
    Hdrs[0] := MakeHeader('Authorization', 'Bearer ' + Ctx.Token);
  end
  else
    SetLength(Hdrs, 0);
  Resp := PostJSON(URL, BodyJSON, Hdrs, 60);
  if (Resp.StatusCode < 200) or (Resp.StatusCode >= 300) then
    LogWarn('relay worker: respond POST for %s got HTTP %d: %s',
            [ReqId, Resp.StatusCode, Resp.ErrorMsg + Resp.Body]);
end;

(* --dir: hand the request to the files and post what comes back. Blocks
   until a valid response is in place, the way a slow model would. *)
procedure DispatchToFiles(const Ctx: TWorkerCtx; const Data: string);
var
  ReqId, Body: string;
  N: Integer;
begin
  if not Ctx.Files.Handle(Data, ReqId, N, Body) then
  begin
    LogWarn('relay worker: dropped an event that is not a request envelope');
    Exit;
  end;
  if N = 0 then
    { a next-prompt suggestion, answered empty: no --suggestions }
    LogInfo('relay worker: %s is a suggestion; answered empty (no --suggestions)', [ReqId])
  else
  begin
    LogInfo('relay worker: %s answered from resp-%d', [ReqId, N]);
    PrintLn(Format('  req-%d answered; waiting for the next request', [N]));
  end;
  PostResponse(Ctx, ReqId, Body);
end;

procedure DispatchEvent(const Ctx: TWorkerCtx; const Data: string);
var
  Env: TJsonObject;
  ReqId, Model, SessionId: string;
  Msgs:  TMessageArray;
  Tools: TToolDefinitionArray;
  Opts:  TChatOptions;
  Resp:  TLLMResponse;
  RespJSON: string;
  StartTime: TDateTime;
begin
  if Ctx.Files <> nil then
  begin
    DispatchToFiles(Ctx, Data);
    Exit;
  end;
  Env := TJsonObject.Parse(Data);
  if Env = nil then
  begin
    LogWarn('relay worker: dropped event with unparseable JSON');
    Exit;
  end;
  try
    ReqId     := Env.GetStr('id',         '');
    Model     := Env.GetStr('model',      '');
    SessionId := Env.GetStr('session_id', '');
    Msgs      := DecodeMessages(Env.ChildArray('messages'));
    Tools     := DecodeTools   (Env.ChildArray('tools'));
    Opts      := DecodeOptions (Env.ChildObject('options'), SessionId);
  finally
    Env.Free;
  end;

  if ReqId = '' then
  begin
    LogWarn('relay worker: dropped event with empty id');
    Exit;
  end;

  LogInfo('relay worker: dispatching %s (model=%s, %d msgs, %d tools)',
          [ReqId, Model, Length(Msgs), Length(Tools)]);
  StartTime := Now;
  try
    Resp := Ctx.Provider.Chat(Msgs, Tools, Model, Opts);
  except
    on E: Exception do
    begin
      LogWarn('relay worker: provider Chat raised for %s: %s', [ReqId, E.Message]);
      FillChar(Resp, SizeOf(Resp), 0);
      Resp.StatusCode := -1;
      Resp.Content    := '[worker error: ' + E.Message + ']';
    end;
  end;
  LogInfo('relay worker: completed %s in %dms (status=%d, %d in / %d out)',
          [ReqId, MilliSecondsBetween(Now, StartTime), Resp.StatusCode,
           Resp.Usage.InputTokens, Resp.Usage.OutputTokens]);

  RespJSON := BuildRelayWorkerResponseJSON(Resp);
  PostResponse(Ctx, ReqId, RespJSON);
end;

{ ----- TSSEStream ----- }

constructor TSSEStream.Create(Ctx: PWorkerCtx);
begin
  inherited Create;
  FCtx := Ctx;
  FBuf := '';
end;

function TSSEStream.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TSSEStream.Seek(Offset: Longint; Origin: Word): Longint;
begin
  Result := 0;
end;

procedure TSSEStream.ProcessFrame(const Frame: string);
var
  Lines: TStringList;
  i: Integer;
  Line, DataAcc: string;
begin
  { An SSE frame may contain several `data:` lines that the receiver
    must join with newlines (per the EventSource spec). PasClaw's
    gateway emits a single `data:` line per event, but we follow the
    spec to be safe with future protocol additions. }
  DataAcc := '';
  Lines := TStringList.Create;
  try
    Lines.Text := Frame;
    for i := 0 to Lines.Count - 1 do
    begin
      Line := Lines[i];
      if Copy(Line, 1, 5) = 'data:' then
      begin
        if DataAcc <> '' then DataAcc := DataAcc + #10;
        DataAcc := DataAcc + Trim(Copy(Line, 6, MaxInt));
      end;
    end;
  finally
    Lines.Free;
  end;
  if DataAcc <> '' then
    DispatchEvent(FCtx^, DataAcc);
end;

function TSSEStream.Write(const Buffer; Count: Longint): Longint;
var
  Chunk: AnsiString;
  P: Integer;
  Frame: string;
begin
  Result := Count;
  if Count <= 0 then Exit;
  SetLength(Chunk, Count);
  Move(Buffer, Chunk[1], Count);
  FBuf := FBuf + string(Chunk);

  { Drain complete frames. SSE delimiter is a blank line: #10#10 (LF
    only) or #13#10#13#10 (CRLF). Normalise CRLF -> LF for the scan
    so we don't have to special-case both. }
  FBuf := StringReplace(FBuf, #13#10, #10, [rfReplaceAll]);
  repeat
    P := Pos(#10#10, FBuf);
    if P = 0 then Break;
    Frame := Copy(FBuf, 1, P - 1);
    Delete(FBuf, 1, P + 1);
    ProcessFrame(Frame);
  until False;
end;

{ ----- worker loop ----- }

function OpenSSEAndPump(const Ctx: TWorkerCtx; out ErrMsg: string): Boolean;
{$IF Defined(PASCLAW_NETHTTP) and not Defined(FPC)}
(* TNetHTTPClient path -- Delphi-only, opt-in via -DPASCLAW_NETHTTP for
   builds that need to skip OpenSSL DLL shipping (Windows SChannel /
   macOS Secure Transport / Linux libcurl handle TLS instead).

   Shape mirrors the Indy branch below: build a custom destination
   stream, kick off a GET that writes body bytes into it as they
   arrive, and let the inline TSSEStream.Write parse + dispatch each
   `data:` event synchronously. THTTPClient.Get(URL, Stream, Headers)
   blocks until the server closes the connection or raises on
   disconnect / read error -- same lifecycle the Indy version
   relies on. Outer Run loop handles reconnect on either path.

   The original V1 left this branch as an error stub so anyone
   running `pasclaw relay` on a -DPASCLAW_NETHTTP build hit an
   immediate "rebuild without the define" message; that defeated the
   point of the OpenSSL-free path. *)
var
  Client: THTTPClient;
  Stream: TSSEStream;
  URL:    string;
  Hdrs:   TNetHeaders;
  Resp:   IHTTPResponse;
begin
  Result := False;
  ErrMsg := '';
  URL := StripTrailingSlash(Ctx.GatewayURL) + '/v1/relay/poll';

  Client := THTTPClient.Create;
  try
    { Connection timeout is bounded (15 s) so a dead gateway surfaces
      promptly via the reconnect loop. ResponseTimeout = 0 means "no
      timeout" -- required for SSE long-polling where idle periods
      between events can be arbitrarily long. }
    Client.ConnectionTimeout := 15 * 1000;
    Client.ResponseTimeout   := 0;
    Client.HandleRedirects   := True;
    Client.UserAgent         := 'PasClaw-relay-worker/0.1';
    Client.Accept            := 'text/event-stream';

    { Build headers array dynamically. TNetHeaders is `array of
      TNetHeader`. Authorization omitted when no token (matches the
      gateway's unauth'd mode); X-Relay-Capabilities omitted when
      empty so the gateway sees the same "wildcard worker" signal
      it gets from the Indy path. X-Relay-Worker-Id is always
      required by the gateway. }
    SetLength(Hdrs, 0);
    if Ctx.Token <> '' then
      Hdrs := Hdrs + [TNetHeader.Create('Authorization', 'Bearer ' + Ctx.Token)];
    Hdrs := Hdrs + [TNetHeader.Create('X-Relay-Worker-Id', Ctx.WorkerId)];
    if Ctx.Caps <> '' then
      Hdrs := Hdrs + [TNetHeader.Create('X-Relay-Capabilities', Ctx.Caps)];

    Stream := TSSEStream.Create(@Ctx);
    try
      try
        (* Capture the response so we can inspect StatusCode.
           THTTPClient.Get does NOT raise on non-2xx (unlike Indy's
           TIdHTTP.Get, which raises EIdHTTPProtocolException by
           default). The gateway's /v1/relay/poll handler returns
           plain JSON for 401 (bad / missing token), 400 (missing
           worker id) and 503 (relay queue not initialised); without
           checking StatusCode here, every one of those reads as
           "server closed cleanly" -> outer loop resets backoff to
           1s -> worker spins forever hammering the gateway with the
           same bad request. Codex P2 review on PR #330. *)
        Resp := Client.Get(URL, Stream, Hdrs);
        if (Resp = nil) or (Resp.StatusCode < 200) or (Resp.StatusCode >= 300) then
        begin
          if Resp <> nil then
            ErrMsg := Format('HTTP %d %s', [Resp.StatusCode, Resp.StatusText])
          else
            ErrMsg := 'no response from gateway';
          Result := False;
        end
        else
          { 2xx + stream closed = clean disconnect, outer loop
            reconnects with backoff reset. }
          Result := True;
      except
        on E: Exception do
        begin
          ErrMsg := E.Message;
          Result := False;
        end;
      end;
    finally
      Stream.Free;
    end;
  finally
    Client.Free;
  end;
end;
{$ELSE}
var
  Http: TIdHTTP;
  Stream: TSSEStream;
  {$IFNDEF FREEPASCALOS}
  {$IF DEFINED(FPC) AND DEFINED(LINUX)}
  SSL: TIdSSLIOHandlerSocketBase;
  {$ELSE}
  SSL: TIdSSLIOHandlerSocketOpenSSL;
  {$IFEND}
  SSLErr: string;
  {$ENDIF}
  URL: string;
begin
  Result := False;
  ErrMsg := '';
  URL := StripTrailingSlash(Ctx.GatewayURL) + '/v1/relay/poll';

  Http := TIdHTTP.Create(nil);
  try
    Http.ConnectTimeout := 15 * 1000;
    { Long-poll: idle time between events can be arbitrary, but the
      gateway writes a `: ping` comment every RelayHeartbeatMs, so a
      read that waits RelayWorkerReadTimeoutMs (four missed pings) means
      the gateway is gone without having closed the socket (asleep,
      NAT mapping dropped). The outer Run loop catches the timeout and
      reconnects. Answering a request happens inside the stream's
      Write callback, not in a read, so a slow answer never trips it. }
    Http.ReadTimeout    := RelayWorkerReadTimeoutMs;
    Http.HandleRedirects := True;
    Http.Request.UserAgent := 'PasClaw-relay-worker/0.1';
    Http.Request.Accept    := 'text/event-stream';
    if Ctx.Token <> '' then
      Http.Request.CustomHeaders.AddValue('Authorization',
                                           'Bearer ' + Ctx.Token);
    Http.Request.CustomHeaders.AddValue('X-Relay-Worker-Id', Ctx.WorkerId);
    if Ctx.Caps <> '' then
      Http.Request.CustomHeaders.AddValue('X-Relay-Capabilities', Ctx.Caps);

    if (Length(URL) >= 8) and SameText(Copy(URL, 1, 8), 'https://') then
    begin
      {$IFDEF FREEPASCALOS}
      { Indy's TLS is OpenSSL, which FreePascalOS does not have. }
      ErrMsg := 'an https gateway is not available on FreePascalOS (Indy''s TLS ' +
                'needs OpenSSL); reach it over http, e.g. through an SSH tunnel';
      Exit;
      {$ELSE}
      {$IF DEFINED(FPC) AND DEFINED(LINUX)}
      { TaurusTLS on OpenSSL 3/4, or Indy's handler on 1.0.2 -- not
        libcurl: this long poll is Indy's own connection. }
      SSL := NewTLSClientIOHandler(Http, SSLErr);
      if SSLErr <> '' then
      begin
        ErrMsg := SSLErr;
        Exit;
      end;
      Http.IOHandler := SSL;
      {$ELSE}
      if not EnsureOpenSSL(SSLErr) then
      begin
        ErrMsg := SSLErr;
        Exit;
      end;
      SSL := TIdSSLIOHandlerSocketOpenSSL.Create(Http);
      SSL.SSLOptions.Method      := sslvTLSv1_2;
      SSL.SSLOptions.SSLVersions := [sslvTLSv1_2];
      Http.IOHandler := SSL;
      {$IFEND}
      {$ENDIF}
    end;

    Stream := TSSEStream.Create(@Ctx);
    try
      try
        Http.Get(URL, Stream);
        { Get returned without an exception -> server closed cleanly.
          Outer loop will reconnect. }
        Result := True;
      except
        on E: Exception do
        begin
          ErrMsg := E.Message;
          Result := False;
        end;
      end;
    finally
      Stream.Free;
    end;
  finally
    Http.Free;
  end;
end;
{$IFEND}

procedure RunWorkerLoop(const Ctx: TWorkerCtx);
var
  BackoffSec, Attempt: Integer;
  ErrMsg: string;
begin
  BackoffSec := 1;
  Attempt    := 0;
  while True do
  begin
    Inc(Attempt);
    LogInfo('relay worker: connecting to %s (attempt %d, id=%s, caps=%s)',
            [Ctx.GatewayURL, Attempt, Ctx.WorkerId, Ctx.Caps]);

    if OpenSSEAndPump(Ctx, ErrMsg) then
    begin
      LogInfo('relay worker: SSE stream closed cleanly; reconnecting');
      BackoffSec := 1;
    end
    else
    begin
      LogWarn('relay worker: SSE error: %s', [ErrMsg]);
    end;

    LogInfo('relay worker: reconnecting in %ds', [BackoffSec]);
    Sleep(BackoffSec * 1000);
    BackoffSec := BackoffSec * 2;
    if BackoffSec > 30 then BackoffSec := 30;
  end;
end;

{ ----- CLI ----- }

procedure PrintRelayHelp;
begin
  PrintLn('Usage: pasclaw relay [flags]');
  PrintLn('');
  PrintLn('Connects to a remote PasClaw gateway''s /v1/relay/poll, pulls inference');
  PrintLn('requests, and forwards them through the locally-configured provider.');
  PrintLn('');
  PrintLn('Flags:');
  PrintLn('  --gateway-url URL      Remote gateway base URL (or PASCLAW_GATEWAY_URL)');
  PrintLn('  --gateway-token TOK    Bearer token       (or PASCLAW_RELAY_TOKEN /');
  PrintLn('                                              PASCLAW_GATEWAY_TOKEN env)');
  PrintLn('  --provider NAME        Provider to forward to (default: configured default)');
  PrintLn('  --model NAME           Capability to advertise (default: provider default;');
  PrintLn('                         pass empty string for wildcard)');
  PrintLn('  --worker-id ID         Worker identity (default: <host>-<pid>)');
  PrintLn('  --dir DIR              File worker: no provider. Each request is written');
  PrintLn('                         to DIR/req-N.json (+ req-N.delta.md, what is new);');
  PrintLn('                         an outside agent or a person writes DIR/resp-N.json');
  PrintLn('                         or DIR/resp-N.txt (write under another name, then');
  PrintLn('                         rename), and the worker posts it. A bad answer gets');
  PrintLn('                         DIR/resp-N.error.txt. No API key needed. With --dir,');
  PrintLn('                         --model defaults to wildcard. Formats:');
  PrintLn('                         docs/providers-relay.md, "File worker".');
  PrintLn('  --suggestions          With --dir: write next-prompt suggestion requests');
  PrintLn('                         (options.kind "suggestion") to files too. Without');
  PrintLn('                         it they are answered empty at once.');
  PrintLn('  -h, --help             Show this help');
end;

function ResolveProvider(Cfg: TConfig; const ProviderName: string;
                          out Provider: ILLMProvider; out ErrMsg: string;
                          out ResolvedKind, ResolvedName: string): Boolean;
var
  EffName: string;
  i: Integer;
begin
  Result := False;
  Provider := nil;
  EffName := ProviderName;
  if EffName = '' then EffName := Cfg.DefaultProvider;
  if EffName = '' then
  begin
    ErrMsg := 'no provider configured -- run `pasclaw onboard` or pass --provider';
    Exit;
  end;

  ResolvedName := EffName;
  ResolvedKind := '';
  for i := 0 to High(Cfg.Providers) do
    if SameText(Cfg.Providers[i].Name, EffName) then
    begin
      ResolvedKind := NormalizeProviderKind(Cfg.Providers[i].Kind);
      if ResolvedKind = '' then
        ResolvedKind := NormalizeProviderKind(Cfg.Providers[i].Name);
      Break;
    end;

  { Refuse a relay-on-relay loop. If the worker forwarded to a relay
    provider, the request would be re-enqueued back into the same
    gateway's queue and immediately polled back -- infinite loop. }
  if ResolvedKind = 'relay' then
  begin
    ErrMsg := 'provider "' + EffName + '" is itself a relay provider -- ' +
              'refusing to forward (would loop). Pass --provider with a real ' +
              'LLM-backed provider (anthropic / openai / gemini / ...).';
    Exit;
  end;

  Result := NewProviderFromConfig(Cfg, EffName, Provider, ErrMsg);
end;

function GetArgValue(const Argv: array of string; const Flag: string;
                      out Value: string): Boolean;
var
  i: Integer;
begin
  Result := False;
  Value := '';
  for i := 0 to High(Argv) - 1 do
    if Argv[i] = Flag then
    begin
      Value := Argv[i + 1];
      Result := True;
      Exit;
    end;
end;

function HasFlag(const Argv: array of string; const Flag: string): Boolean;
var
  i: Integer;
begin
  for i := 0 to High(Argv) do
    if Argv[i] = Flag then Exit(True);
  Result := False;
end;

function DefaultWorkerId(const Arg: string): string;
begin
  if Arg <> '' then Result := Arg
  else Result := HostName + '-' + IntToStr(CurrentProcessID);
end;

(* `pasclaw relay --dir DIR`: no provider and no config; the answers come
   from files. Caps is --model's value, or the wildcard. *)
function RunFileWorker(var Ctx: TWorkerCtx; const Dir, ModelArg,
  WorkerIdArg: string; Suggestions: Boolean): Integer;
begin
  Ctx.Provider := nil;
  Ctx.Caps := ModelArg;
  Ctx.WorkerId := DefaultWorkerId(WorkerIdArg);
  try
    Ctx.Files := TRelayFileWorker.Create(ExpandFileName(Dir));
    Ctx.Files.Suggestions := Suggestions;
  except
    on E: Exception do
    begin
      PrintErr(FormatCLIError('cannot use --dir ' + Dir + ': ' + E.Message,
                              'pasclaw relay'));
      Exit(1);
    end;
  end;
  try
    PrintLn(Ansi.Bold + 'pasclaw relay file worker' + Ansi.Reset);
    PrintLn('  gateway        : ' + Ctx.GatewayURL);
    PrintLn('  directory      : ' + Ctx.Files.Dir);
    if Ctx.Caps = '' then
      PrintLn('  advertised caps: (wildcard -- accepting any model)')
    else
      PrintLn('  advertised caps: ' + Ctx.Caps);
    PrintLn('  worker id      : ' + Ctx.WorkerId);
    if Suggestions then
      PrintLn('  suggestions    : written to files like any request')
    else
      PrintLn('  suggestions    : answered empty (pass --suggestions to write them)');
    PrintLn('');
    PrintLn('Each request is written to req-N.json and req-N.delta.md (N in LATEST).');
    PrintLn('Answer with resp-N.json or resp-N.txt, written under another name and');
    PrintLn('renamed into place. A bad answer gets resp-N.error.txt. Ctrl-C to stop.');
    RunWorkerLoop(Ctx);   { blocks forever; exits via Ctrl-C }
    Result := 0;
  finally
    FreeAndNil(Ctx.Files);
  end;
end;

function Cmd_Relay_Run(const Argv: array of string): Integer;
var
  Cfg: TConfig;
  Ctx: TWorkerCtx;
  ProviderName, ModelArg, WorkerIdArg, ErrMsg, DirArg: string;
  ModelExplicit: Boolean;
  ResolvedKind, ResolvedName: string;
begin
  if HasFlag(Argv, '-h') or HasFlag(Argv, '--help') then
  begin
    PrintRelayHelp;
    Exit(0);
  end;

  GetArgValue(Argv, '--gateway-url',   Ctx.GatewayURL);
  GetArgValue(Argv, '--gateway-token', Ctx.Token);
  GetArgValue(Argv, '--provider',      ProviderName);
  ModelExplicit := GetArgValue(Argv, '--model',    ModelArg);
  GetArgValue(Argv, '--worker-id',     WorkerIdArg);
  GetArgValue(Argv, '--dir',           DirArg);
  Ctx.Files := nil;

  Ctx.GatewayURL := EnvOr('PASCLAW_GATEWAY_URL',   Ctx.GatewayURL);
  (* Token resolution: --gateway-token wins, then the new
     PASCLAW_RELAY_TOKEN env (the scoped credential printed at
     `pasclaw serve` startup -- preferred for least-privilege
     workers), then PASCLAW_GATEWAY_TOKEN for back-compat with
     existing setups that use the main gateway token. Both
     credentials are accepted by /v1/relay/* server-side (dual-
     token rule); the choice of env var is just which credential
     the operator hands the worker. *)
  Ctx.Token := EnvOr('PASCLAW_RELAY_TOKEN', Ctx.Token);
  Ctx.Token := EnvOr('PASCLAW_GATEWAY_TOKEN', Ctx.Token);

  if Ctx.GatewayURL = '' then
  begin
    PrintErr(FormatCLIError(
      'missing --gateway-url (or PASCLAW_GATEWAY_URL env)',
      'pasclaw relay'));
    Exit(1);
  end;
  { Token deliberately not required -- the gateway accepts unauth'd
    connections when it has no token (the historical pre-PR-#246
    shape), and forcing the worker to supply a token against an
    unauth'd gateway turned a working pairing into a CLI rejection.
    Header / query-param emission below skips Authorization entirely
    when Ctx.Token = '' so the wire stays clean for both sides. One
    limit on the gateway's side: with no token it answers localhost and
    IP addresses, but a domain name only when it is in the gateway's
    gateway.allowed_hosts (PasClaw.Gateway.Auth.LocalRequestRefusal) --
    so a --gateway-url naming the host by DNS needs that, or a token. }

  if DirArg <> '' then
  begin
    Result := RunFileWorker(Ctx, DirArg, ModelArg, WorkerIdArg,
                            HasFlag(Argv, '--suggestions'));
    Exit;
  end;

  Cfg := LoadConfig;
  try
    if not ResolveProvider(Cfg, ProviderName, Ctx.Provider, ErrMsg,
                            ResolvedKind, ResolvedName) then
    begin
      PrintErr(FormatCLIError(ErrMsg, 'pasclaw relay'));
      Exit(1);
    end;

    if ModelExplicit then
      Ctx.Caps := ModelArg
    else
      Ctx.Caps := Ctx.Provider.GetDefaultModel;

    Ctx.WorkerId := DefaultWorkerId(WorkerIdArg);

    PrintLn(Ansi.Bold + 'pasclaw relay worker' + Ansi.Reset);
    PrintLn('  gateway        : ' + Ctx.GatewayURL);
    PrintLn('  provider       : ' + ResolvedName + ' (kind=' + ResolvedKind + ')');
    if Ctx.Caps = '' then
      PrintLn('  advertised caps: (wildcard -- accepting any model)')
    else
      PrintLn('  advertised caps: ' + Ctx.Caps);
    PrintLn('  worker id      : ' + Ctx.WorkerId);
    PrintLn('');
    PrintLn('Polling for jobs. Ctrl-C to stop.');

    RunWorkerLoop(Ctx);   { blocks forever; exits via Ctrl-C }
    Result := 0;
  finally
    Cfg.Free;
  end;
end;

end.
