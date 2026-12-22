(* The request bodies every provider builds for one fixed tool-using
   conversation with NO thinking level -- included by thinking_tests.pas,
   which compares them with thinking_default_golden.txt. That file is what
   this same include printed when compiled against main before the
   "thinking" setting existed, so the comparison is the proof that the
   default level sends, byte for byte, what was sent before.

   Only names that existed then are used here (the 5-argument
   BuildRequest, BuildOAIRequest, Gemini's BuildRequest,
   BuildRelayRequestBody), so the include still compiles there:
   scripts/gen-thinking-golden.sh regenerates the golden from any ref. *)

procedure DefaultConversation(out Msgs: TMessageArray; out Tools: TToolDefinitionArray);
begin
  SetLength(Msgs, 6);
  Msgs[0] := MakeMessage(mrUser, 'What is in notes.txt?');
  Msgs[1] := MakeMessage(mrAssistant, 'It says hello.');
  Msgs[2] := MakeMessage(mrUser, 'Add a line and show it.');
  Msgs[3] := MakeMessage(mrAssistant, 'Let me write it.');
  SetLength(Msgs[3].ToolCalls, 2);
  Msgs[3].ToolCalls[0].Id := 'call_1';
  Msgs[3].ToolCalls[0].Kind := 'function';
  Msgs[3].ToolCalls[0].Func.Name := 'write_file';
  Msgs[3].ToolCalls[0].Func.Arguments := '{"path":"notes.txt","content":"hello\nworld"}';
  Msgs[3].ToolCalls[0].ProviderSignature := 'SIG_A';
  Msgs[3].ToolCalls[1].Id := 'call_2';
  Msgs[3].ToolCalls[1].Kind := 'function';
  Msgs[3].ToolCalls[1].Func.Name := 'read_file';
  Msgs[3].ToolCalls[1].Func.Arguments := '{"path":"notes.txt"}';
  Msgs[3].ToolCalls[1].ProviderSignature := '';
  Msgs[4] := MakeMessage(mrTool, 'wrote 11 bytes');
  Msgs[4].ToolCallId := 'call_1';
  Msgs[4].Name := 'write_file';
  Msgs[5] := MakeMessage(mrTool, 'hello' + #10 + 'world');
  Msgs[5].ToolCallId := 'call_2';
  Msgs[5].Name := 'read_file';
  SetLength(Tools, 2);
  Tools[0].Name := 'write_file';
  Tools[0].Description := 'Write a file.';
  Tools[0].Schema := '{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}';
  Tools[1].Name := 'read_file';
  Tools[1].Description := 'Read a file.';
  Tools[1].Schema := '{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}';
end;

function DefaultBodies(const Msgs: TMessageArray; const Tools: TToolDefinitionArray;
                       const Opts: TChatOptions): string;
var
  AT: TAnthropicServerTools;
  GT: TGeminiServerTools;
  O: TChatOptions;
  NoTools: TToolDefinitionArray;
begin
  SetLength(NoTools, 0);
  AT := NoAnthropicServerTools;
  AT.WebSearch := True;
  GT := NoGeminiServerTools;
  GT.GoogleSearch := True;
  O := Opts;
  Result :=
    'anthropic claude-sonnet-4-5' + #10 +
      PasClaw.Providers.Anthropic.BuildRequest(Msgs, Tools, 'claude-sonnet-4-5', O, NoAnthropicServerTools) + #10 +
    'anthropic claude-opus-4-8 server-tools' + #10 +
      PasClaw.Providers.Anthropic.BuildRequest(Msgs, Tools, 'claude-opus-4-8', O, AT) + #10 +
    'anthropic no-tools' + #10 +
      PasClaw.Providers.Anthropic.BuildRequest(Msgs, NoTools, 'claude-fable-5-2', O, NoAnthropicServerTools) + #10 +
    'openai gpt-5-mini' + #10 +
      BuildOAIRequest(Msgs, Tools, 'gpt-5-mini', O, NoOpenAIServerTools) + #10 +
    'openai o3' + #10 +
      BuildOAIRequest(Msgs, NoTools, 'o3', O, NoOpenAIServerTools) + #10 +
    'gemini gemini-2.5-flash' + #10 +
      PasClaw.Providers.Gemini.BuildRequest(Msgs, Tools, 'gemini-2.5-flash', O, NoGeminiServerTools) + #10 +
    'gemini gemini-3-pro-preview google-search' + #10 +
      PasClaw.Providers.Gemini.BuildRequest(Msgs, Tools, 'gemini-3-pro-preview', O, GT) + #10 +
    'relay' + #10 +
      BuildRelayRequestBody(Msgs, Tools, 'some-model', O, 'req-1') + #10;
  { and with the options a chat sets: a cap, a temperature, a cache key }
  O.MaxTokens := 3000;
  O.Temperature := 0.5;
  O.CacheKey := 'sess-1';
  O.ToolChoice := 'auto';
  Result := Result +
    'anthropic options' + #10 +
      PasClaw.Providers.Anthropic.BuildRequest(Msgs, Tools, 'claude-opus-4-7', O, NoAnthropicServerTools) + #10 +
    'openai options' + #10 +
      BuildOAIRequest(Msgs, Tools, 'gpt-5.1', O, NoOpenAIServerTools) + #10 +
    'gemini options' + #10 +
      PasClaw.Providers.Gemini.BuildRequest(Msgs, Tools, 'gemini-3-flash-preview', O, NoGeminiServerTools) + #10 +
    'relay options' + #10 +
      BuildRelayRequestBody(Msgs, Tools, 'some-model', O, 'req-2') + #10;
end;
