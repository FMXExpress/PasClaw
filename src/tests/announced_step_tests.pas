program announced_step_tests;
(*
  A reply that only announces its next step, mid-task, with no tool call.

  Seen live: a long build turn ended on the assistant text "Now the
  phase-1 HTTP test." -- no tool call, the turn over, the work undone.
  The loop now answers such a reply once with AnnouncedStepNudgeText and
  goes on.

  Pinned here:
    - AnnouncesNextStep: the line from the run and its cousins are
      announcements; final answers, questions, long or multi-sentence
      replies, "Let me know ..." and "Now the tests pass." are not;
    - the loop: after tool results, an announcement gets ONE nudge (as a
      user message, the announcement kept as the assistant's line), the
      model's next reply goes on with the work, and the turn ends on the
      real answer;
    - a second announcement in the same turn ends the turn as before (the
      nudge is once per turn, so it can never loop);
    - no nudge for: an announcement before any tool ran, plan mode, the
      opt-out switch, a reply that is a real answer.

  No network: the provider is a small ILLMProvider in this file.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.Agent.Mode,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.ToolLoop;

const
  ANNOUNCE = 'Now the phase-1 HTTP test.';
  FINAL    = 'Phase 1 is in place and its HTTP test passes.';

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if not Cond then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Msg);
  end;
end;

procedure CheckEq(Got, Want: Int64; const Msg: string);
begin
  Check(Got = Want, Format('%s (got %d, want %d)', [Msg, Got, Want]));
end;

type
  (* Plays a script: 'T' = call a tool, anything else = that text, no tool.
     Records the last message of each call. *)
  TScriptProvider = class(TInterfacedObject, ILLMProvider)
  public
    Script: array of string;
    Calls: Integer;
    LastMsgs: array of string;
    LastRoles: array of TMsgRole;
    function Chat(const Messages: array of TMessage;
                  const Tools: array of TToolDefinition;
                  const Model: string;
                  const Options: TChatOptions): TLLMResponse;
    function GetDefaultModel: string;
    function GetName: string;
    function SupportsThinking: Boolean;
    function SupportsNativeSearch: Boolean;
    function SupportsStreaming: Boolean;
    function ChatStream(const Messages: array of TMessage;
                        const Tools: array of TToolDefinition;
                        const Model: string;
                        const Options: TChatOptions;
                        OnChunk: TStreamCallback): TLLMResponse;
  end;

function TScriptProvider.GetDefaultModel: string; begin Result := 'fake'; end;
function TScriptProvider.GetName: string;         begin Result := 'fake'; end;
function TScriptProvider.SupportsThinking: Boolean;     begin Result := False; end;
function TScriptProvider.SupportsNativeSearch: Boolean; begin Result := False; end;
function TScriptProvider.SupportsStreaming: Boolean;    begin Result := False; end;

function TScriptProvider.Chat(const Messages: array of TMessage;
                              const Tools: array of TToolDefinition;
                              const Model: string;
                              const Options: TChatOptions): TLLMResponse;
var
  Step: string;
begin
  Inc(Calls);
  SetLength(LastMsgs, Calls);
  SetLength(LastRoles, Calls);
  if Length(Messages) > 0 then
  begin
    LastMsgs[Calls - 1]  := Messages[High(Messages)].Content;
    LastRoles[Calls - 1] := Messages[High(Messages)].Role;
  end;
  Result := Default(TLLMResponse);
  Result.StatusCode := 200;
  Result.Usage.InputTokens  := 10;
  Result.Usage.OutputTokens := 2;
  if Calls <= Length(Script) then Step := Script[Calls - 1] else Step := 'out of script';
  if (Step = 'T') and (Options.ToolChoice <> 'none') then
  begin
    Result.Content := '';
    SetLength(Result.ToolCalls, 1);
    Result.ToolCalls[0].Id             := 'c' + IntToStr(Calls);
    Result.ToolCalls[0].Kind           := 'function';
    Result.ToolCalls[0].Func.Name      := 'fake_note';
    Result.ToolCalls[0].Func.Arguments := '{}';
    Result.FinishReason := 'tool_calls';
  end
  else
  begin
    Result.Content := Step;
    Result.FinishReason := 'end_turn';
  end;
end;

function TScriptProvider.ChatStream(const Messages: array of TMessage;
                                    const Tools: array of TToolDefinition;
                                    const Model: string;
                                    const Options: TChatOptions;
                                    OnChunk: TStreamCallback): TLLMResponse;
begin
  Result := Chat(Messages, Tools, Model, Options);
end;

var
  GToolRuns: Integer = 0;

function HandleFakeNote(const A: string; out E: string): string;
begin
  E := '';
  Inc(GToolRuns);
  Result := 'noted';
end;

function MakeRegistry: TToolRegistry;
var
  T: TTool;
begin
  Result := TToolRegistry.Create;
  T := Default(TTool);
  T.Name        := 'fake_note';
  T.Description := 'write a note';
  T.Schema      := '{"type":"object"}';
  T.Handler     := HandleFakeNote;
  T.Category    := tcReadOnly;
  Result.Register(T);
end;

function Run(const Script: array of string; Mode: TPasClawMode; OptOut: Boolean;
             out Prov: TScriptProvider; out Loop: TToolLoopResult;
             EndOnToolResult: Boolean = False): Boolean;
var
  Reg: TToolRegistry;
  IProv: ILLMProvider;
  Cfg: TToolLoopConfig;
  Msgs: array of TMessage;
  i: Integer;
begin
  Prov := TScriptProvider.Create;
  Prov._AddRef;   { read after the loop's own reference is gone }
  SetLength(Prov.Script, Length(Script));
  for i := 0 to High(Script) do Prov.Script[i] := Script[i];
  GToolRuns := 0;
  Reg := MakeRegistry;
  IProv := Prov;
  try
    Cfg := Default(TToolLoopConfig);
    Cfg.Provider      := IProv;
    Cfg.Registry      := Reg;
    Cfg.Model         := 'fake';
    Cfg.MaxIterations := 20;
    Cfg.Mode          := Mode;
    Cfg.DisableAnnouncedStepNudge := OptOut;
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, 'build phase 1');
    if EndOnToolResult then
    begin
      { an earlier turn's history that ends on a tool result }
      SetLength(Msgs, 3);
      Msgs[1] := MakeMessage(mrAssistant, '');
      SetLength(Msgs[1].ToolCalls, 1);
      Msgs[1].ToolCalls[0].Id := 'old1';
      Msgs[1].ToolCalls[0].Kind := 'function';
      Msgs[1].ToolCalls[0].Func.Name := 'fake_note';
      Msgs[1].ToolCalls[0].Func.Arguments := '{}';
      Msgs[2] := MakeMessage(mrTool, 'noted');
      Msgs[2].ToolCallId := 'old1';
      Msgs[2].Name := 'fake_note';
    end;
    Result := RunToolLoop(Cfg, Msgs, Loop);
  finally
    Reg.Free;
  end;
end;

procedure TestClassifier;
begin
  Check(AnnouncesNextStep(ANNOUNCE), 'the line from the run is an announcement');
  Check(AnnouncesNextStep('  Now the phase-1 HTTP test.  '), 'surrounding space is fine');
  Check(AnnouncesNextStep('Let me run the tests:'), 'Let me ... : is one');
  Check(AnnouncesNextStep('Next, the gateway route.'), 'Next, ... is one');
  Check(AnnouncesNextStep('I''ll write the migration next.'), 'I''ll ... is one');
  Check(AnnouncesNextStep('Now let me update the README...'), 'an ellipsis ends one');
  Check(AnnouncesNextStep('Let''s check the build.'), 'Let''s ... is one');

  Check(not AnnouncesNextStep(FINAL), 'a final answer is not');
  Check(not AnnouncesNextStep('Now the tests pass.'), 'a line that says it passes is not');
  Check(not AnnouncesNextStep('Now everything is done.'), 'done is not');
  Check(not AnnouncesNextStep('Let me know if you want the phase-2 part too.'), 'Let me know is not');
  Check(not AnnouncesNextStep('Now, shall I run the tests?'), 'a question is not');
  Check(not AnnouncesNextStep('Now the HTTP test. It covers both routes.'), 'two sentences are not');
  Check(not AnnouncesNextStep('Now the phase-1 HTTP test'), 'no end mark is not');
  Check(not AnnouncesNextStep('Now the test.' + #10 + 'Details follow.'), 'more than one line is not');
  Check(not AnnouncesNextStep('Now ' + StringOfChar('x', 200) + '.'), 'a long reply is not');
  Check(not AnnouncesNextStep('The HTTP test is next.'), 'no announcing opener is not');
  Check(not AnnouncesNextStep(''), 'empty is not');
end;

procedure TestNudgedOnce;
var
  Prov: TScriptProvider;
  Loop: TToolLoopResult;
begin
  { tool, tool, announce -> nudge -> tool, final }
  Check(Run(['T', 'T', ANNOUNCE, 'T', FINAL], pmBuild, False, Prov, Loop), 'nudge: turn runs');
  CheckEq(Prov.Calls, 5, 'nudge: the model was asked again after the announcement');
  Check(Prov.LastRoles[3] = mrUser, 'nudge: the call after it ends on a user message');
  Check(Pos(AnnouncedStepNudgeText, Prov.LastMsgs[3]) > 0, 'nudge: and it is the nudge, word for word: ' + Prov.LastMsgs[3]);
  Check(Loop.Content = FINAL, 'nudge: the turn ends on the real answer');
  CheckEq(GToolRuns, 3, 'nudge: the announced step ran');
end;

procedure TestOncePerTurn;
var
  Prov: TScriptProvider;
  Loop: TToolLoopResult;
begin
  Check(Run(['T', ANNOUNCE, 'T', 'Now the phase-2 HTTP test.'], pmBuild, False, Prov, Loop),
        'once: turn runs');
  CheckEq(Prov.Calls, 4, 'once: a second announcement is not nudged');
  Check(Loop.Content = 'Now the phase-2 HTTP test.', 'once: and ends the turn as before');
end;

procedure TestNoNudge;
var
  Prov: TScriptProvider;
  Loop: TToolLoopResult;
begin
  Check(Run([ANNOUNCE], pmBuild, False, Prov, Loop), 'first: turn runs');
  CheckEq(Prov.Calls, 1, 'first: before any tool ran it is the answer');

  Check(Run([ANNOUNCE], pmBuild, False, Prov, Loop, True), 'carried: turn runs');
  CheckEq(Prov.Calls, 1, 'carried: tool results from an earlier turn are not this turn''s work');

  Check(Run(['T', ANNOUNCE], pmPlan, False, Prov, Loop), 'plan: turn runs');
  CheckEq(Prov.Calls, 2, 'plan: no nudge in plan mode');

  Check(Run(['T', ANNOUNCE], pmBuild, True, Prov, Loop), 'off: turn runs');
  CheckEq(Prov.Calls, 2, 'off: the switch turns it off');
  Check(Loop.Content = ANNOUNCE, 'off: the reply is the answer, as before');

  Check(Run(['T', FINAL], pmBuild, False, Prov, Loop), 'final: turn runs');
  CheckEq(Prov.Calls, 2, 'final: a real answer ends the turn');
end;

begin
  TestClassifier;
  TestNudgedOnce;
  TestOncePerTurn;
  TestNoNudge;
  if Failures > 0 then
  begin
    WriteLn(Format('announced_step_tests: %d failure(s)', [Failures]));
    Halt(1);
  end;
  WriteLn('announced_step_tests: OK');
end.
