program suggest_clients_tests;
(*
  The next-prompt guess in the native clients and the terminal, without a
  network: make test-suggest-clients.

    - TComposerSuggest (PasClaw.Client.Suggest), the Studio / FMX desktop
      composer's rules: only the latest fetch, for the chat still open, an
      empty box and no turn running, is shown; Tab / Right in the empty box
      take it; Up hides it and stays history's; typing hides it as "not
      taken"; a new turn hides it without a word.
    - ParseSuggestReply and SuggestEnabledInConfig.
    - The terminal's local guess (PasClaw.Agent.SuggestLocal) against a
      fake provider: the "recent" request (the instruction as the system
      prompt, one user message with the marker, thinking off, 60 tokens,
      no tools, the suggestion kind), the answer cleaned; nothing asked of
      the relay, or when the history does not end in a reply; '' for a
      refusal, an exception or a tool call.
    - The wait: a slow call is given up after WaitMs, and at once when
      Stop says so (a key is waiting); a fast one is waited for.
    - TerminalSuggestion asks nothing when stdin is not a terminal, or it
      is turned off.
    - The line editor records whether Tab / Right took the ghost.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, DateUtils,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Relay,
  PasClaw.Agent.Suggest,
  PasClaw.Agent.SuggestLocal,
  PasClaw.Client.Suggest,
  PasClaw.LineEdit;

var
  Failures: Integer = 0;

procedure Chk(Cond: Boolean; const What: string);
begin
  if Cond then WriteLn('  ok: ' + What)
  else
  begin
    WriteLn('FAIL: ' + What);
    Inc(Failures);
  end;
end;

type
  TFakeMode = (fmAnswer, fmRefuse, fmRaise, fmTool, fmSlow);

  TFakeProvider = class(TInterfacedObject, ILLMProvider)
  public
    Mode: TFakeMode;
    Answer: string;
    Calls: Integer;
    LastMsgs: TMessageArray;
    LastTools: Integer;
    LastModel: string;
    LastOpts: TChatOptions;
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

  { the relay, as IsRelayProvider tells it }
  TFakeRelay = class(TFakeProvider, IRelayProvider);

function TFakeProvider.Chat(const Messages: array of TMessage; const Tools: array of TToolDefinition;
  const Model: string; const Options: TChatOptions): TLLMResponse;
var
  i: Integer;
begin
  Inc(Calls);
  SetLength(LastMsgs, Length(Messages));
  for i := 0 to High(Messages) do LastMsgs[i] := Messages[i];
  LastTools := Length(Tools);
  LastModel := Model;
  LastOpts := Options;
  Result := Default(TLLMResponse);
  Result.StatusCode := 200;
  case Mode of
    fmAnswer: Result.Content := Answer;
    fmRefuse: begin Result.StatusCode := 429; Result.Content := 'rate limited'; end;
    fmRaise:  raise Exception.Create('connection refused');
    fmTool:
      begin
        SetLength(Result.ToolCalls, 1);
        Result.ToolCalls[0].Id := 't1';
        Result.ToolCalls[0].Func.Name := 'shell_exec';
        Result.Content := 'run it';
      end;
    fmSlow:
      begin
        Sleep(1500);
        Result.Content := Answer;
      end;
  end;
end;

function TFakeProvider.GetDefaultModel: string; begin Result := 'm'; end;
function TFakeProvider.GetName: string; begin Result := 'fake'; end;
function TFakeProvider.SupportsThinking: Boolean; begin Result := False; end;
function TFakeProvider.SupportsNativeSearch: Boolean; begin Result := False; end;
function TFakeProvider.SupportsStreaming: Boolean; begin Result := False; end;
function TFakeProvider.ChatStream(const Messages: array of TMessage; const Tools: array of TToolDefinition;
  const Model: string; const Options: TChatOptions; OnChunk: TStreamCallback): TLLMResponse;
begin
  Result := Chat(Messages, Tools, Model, Options);
end;

function StopNow: Boolean;
begin
  Result := True;
end;

function Chat2: TMessageArray;
begin
  Result := nil;
  SetLength(Result, 4);
  Result[0] := MakeMessage(mrUser, 'add a search box');
  Result[1] := MakeMessage(mrAssistant, 'Added it.');
  Result[2] := MakeMessage(mrUser, 'make it blue');
  Result[3] := MakeMessage(mrAssistant, 'The search box is blue now. Want tests?');
end;

procedure TestComposer;
var
  C: TComposerSuggest;
  T1, T2: Integer;
  Fb, Sid, Taken: string;
begin
  WriteLn('-- the composer''s rules (TComposerSuggest)');
  C := TComposerSuggest.Create;
  try
    T1 := C.Start('s1');
    Chk(C.Fetching and not C.Showing, 'a fetch starts with nothing shown');
    T2 := C.Start('s1');
    Chk(not C.Arrive(T1, 's1', 'old guess', 's1', True, False), 'an older fetch''s answer is dropped');
    Chk(C.Arrive(T2, 's1', '  run the tests  ', 's1', True, False) and (C.Text = 'run the tests'),
      'the latest fetch''s answer is shown, trimmed');
    Chk(C.Session = 's1', '...for its session');

    Chk(C.Key(SuggestKeyTab, '', False) = skaAccept, 'Tab in the empty box takes it');
    Chk(C.Key(SuggestKeyRight, '', False) = skaAccept, 'Right in the empty box takes it');
    Chk(C.Key(SuggestKeyTab, 'x', False) = skaPass, 'Tab with text in the box is the box''s');
    Chk(C.Key(SuggestKeyTab, '', True) = skaPass, 'Shift/Ctrl+Tab is not taken');
    Chk(C.Key(13, '', False) = skaPass, 'Enter is not a key here (the empty box sends nothing)');
    Chk(C.Showing, '...and the guess stays');
    Taken := C.Take(Sid);
    Chk((Taken = 'run the tests') and (Sid = 's1') and not C.Showing,
      'Take gives the text and the session to tell "taken", and hides it');

    T1 := C.Start('s1');
    C.Arrive(T1, 's1', 'guess', 's1', True, False);
    Chk(C.Key(SuggestKeyUp, '', False) = skaHide, 'Up over a guess hides it');
    Chk(not C.Showing, '...and the key goes on to the history');
    Chk(C.Key(SuggestKeyUp, '', False) = skaPass, 'Up with no guess is history''s alone');

    T1 := C.Start('s1');
    C.Arrive(T1, 's1', 'guess', 's1', True, False);
    Chk(C.Changed('g', Fb) and (Fb = 's1') and not C.Showing,
      'typing hides it, to be told "not taken"');
    Chk(not C.Changed('gu', Fb) and (Fb = ''), 'more typing has nothing left to hide');
    Chk(not C.Changed('', Fb), 'an emptied box does not bring it back');

    T1 := C.Start('s1');
    Chk(C.Changed('typed early', Fb) and (Fb = '') and not C.Fetching,
      'typing while it is fetched abandons the fetch, nothing to tell');
    Chk(not C.Arrive(T1, 's1', 'late', 's1', True, False), '...and its answer is dropped');

    T1 := C.Start('s1');
    C.Arrive(T1, 's1', 'guess', 's1', True, False);
    C.Hide(False, Fb);
    Chk((Fb = '') and not C.Showing, 'a new turn hides it without a word');

    T1 := C.Start('s1');
    Chk(not C.Arrive(T1, 's1', 'guess', 's2', True, False), 'another chat opened meanwhile: not shown');
    T1 := C.Start('s1');
    Chk(not C.Arrive(T1, 's1', 'guess', 's1', False, False), 'the box has text: not shown');
    T1 := C.Start('s1');
    Chk(not C.Arrive(T1, 's1', 'guess', 's1', True, True), 'a turn is running: not shown');
    T1 := C.Start('s1');
    Chk(not C.Arrive(T1, 's1', '   ', 's1', True, False) and not C.Fetching, 'no text: nothing shown');
  finally
    C.Free;
  end;
end;

(* Codex review on #827: a composer closed and opened again gets a new
   TComposerSuggest; an answer still on its way to the old one must not
   pass for the new one's first fetch. *)
procedure TestReopenedComposer;
var
  Old, New_: TComposerSuggest;
  TOld, TNew: Integer;
begin
  Old := TComposerSuggest.Create;
  TOld := Old.Start('chat-1');
  Old.Free;                                  { the window closed }
  New_ := TComposerSuggest.Create;           { ...and opened again }
  try
    TNew := New_.Start('chat-1');
    Chk(TNew <> TOld, 'a new composer''s first ticket is not the closed one''s');
    Chk(not New_.Arrive(TOld, 'chat-1', 'from before', 'chat-1', True, False),
      'the closed composer''s answer is not taken by the new one');
    Chk(New_.Fetching, '...and the new one''s own fetch is still awaited');
    Chk(not New_.Arrive(TNew, 'chat-1', 'old chat''s guess', 'chat-2', True, False),
      'an answer for a session the window no longer holds is dropped');
  finally
    New_.Free;
  end;
end;

procedure TestParse;
var
  Skipped: string;
begin
  WriteLn('-- the route''s answer and the config');
  Chk((ParseSuggestReply('{"suggestion":"run it","context":"recent","messages":2}', Skipped) = 'run it')
      and (Skipped = ''), 'a guess');
  Chk((ParseSuggestReply('{"suggestion":"","context":"","messages":0,"skipped":"disabled"}', Skipped) = '')
      and (Skipped = 'disabled'), 'none, and why');
  Chk((ParseSuggestReply('{}', Skipped) = '') and (Skipped = 'no suggestion'), 'none, no reason given');
  Chk(SuggestEnabledInConfig('{}'), 'enabled when the config says nothing');
  Chk(SuggestEnabledInConfig('{"prompt_suggestions":{"enabled":true}}'), 'enabled');
  Chk(not SuggestEnabledInConfig('{"prompt_suggestions":{"enabled":false}}'), 'turned off');
  Chk(SuggestEnabledInConfig('not json'), 'a body that does not parse: the default');
end;

procedure TestLocal;
var
  F: TFakeProvider;
  P: ILLMProvider;
  R: TFakeRelay;
  RP: ILLMProvider;
  M: TMessageArray;
  S: string;
begin
  WriteLn('-- the terminal''s local guess (LocalSuggestion)');
  F := TFakeProvider.Create;
  P := F;
  F.Answer := '"User: yes, add the tests"';
  M := Chat2;
  S := LocalSuggestion(P, 'm', M, 10);
  Chk(S = 'yes, add the tests', 'the answer, cleaned (quotes and "User:" off): ' + S);
  Chk(F.Calls = 1, 'one call');
  Chk(F.LastOpts.SystemPrompt = SuggestInstruction, 'the instruction is the system prompt');
  Chk((Length(F.LastMsgs) = 1) and (F.LastMsgs[0].Role = mrUser) and
      (Pos(SuggestRequestMark, F.LastMsgs[0].Content) = 1),
      'one user message, the marker first -- not the whole session');
  Chk((Pos('- add a search box', F.LastMsgs[0].Content) > 0) and
      (Pos('- make it blue', F.LastMsgs[0].Content) > 0) and
      (Pos('The search box is blue now. Want tests?', F.LastMsgs[0].Content) > 0),
      'it carries the recent prompts and the last reply');
  Chk((F.LastOpts.MaxTokens = SuggestMaxOutputTokens) and (SuggestMaxOutputTokens = 60),
      'at most 60 tokens');
  Chk(F.LastOpts.ThinkingLevel = 'off', 'thinking off');
  Chk(F.LastTools = 0, 'no tools');
  Chk(F.LastOpts.Kind = SuggestKind, 'the suggestion kind');
  Chk(F.LastModel = 'm', 'on the chat''s own model');

  S := LocalSuggestion(P, 'm', M, 0);
  Chk(Pos('(none)', F.LastMsgs[0].Content) > 0, 'history 0: no earlier prompts');

  F.Calls := 0;
  SetLength(M, 3);
  Chk((LocalSuggestion(P, 'm', M, 10) = '') and (F.Calls = 0),
    'the history ends in a user message: nothing asked');
  M := Chat2;
  F.Mode := fmRefuse;
  Chk(LocalSuggestion(P, 'm', M, 10) = '', 'a refusal: no guess');
  F.Mode := fmRaise;
  Chk(LocalSuggestion(P, 'm', M, 10) = '', 'an exception: no guess');
  F.Mode := fmTool;
  Chk(LocalSuggestion(P, 'm', M, 10) = '', 'a reply that wants a tool: no guess');
  F.Mode := fmAnswer;
  F.Answer := '...';
  Chk(LocalSuggestion(P, 'm', M, 10) = '', 'nothing but punctuation: no guess');
  Chk(LocalSuggestion(nil, 'm', M, 10) = '', 'no provider: no guess');

  R := TFakeRelay.Create;
  RP := R;
  R.Answer := 'go on';
  Chk(IsRelayProvider(RP), 'the fake relay is the relay');
  Chk((LocalSuggestion(RP, 'm', M, 10) = '') and (R.Calls = 0), 'the relay is never asked');
  Chk((LocalSuggestionWithin(RP, 'm', M, 10, 1000, nil) = '') and (R.Calls = 0),
    '...nor through the wait');
end;

procedure TestWait;
var
  F: TFakeProvider;
  P: ILLMProvider;
  M: TMessageArray;
  S: string;
  T0: TDateTime;
  Ms: Int64;
begin
  WriteLn('-- the wait (LocalSuggestionWithin)');
  F := TFakeProvider.Create;
  P := F;
  M := Chat2;
  F.Answer := 'ship it';
  Chk(LocalSuggestionWithin(P, 'm', M, 10, 3000, nil) = 'ship it', 'a fast call is waited for');

  F.Mode := fmSlow;
  T0 := Now;
  S := LocalSuggestionWithin(P, 'm', M, 10, 200, nil);
  Ms := MilliSecondsBetween(Now, T0);
  Chk((S = '') and (Ms < 1000), Format('a slow call is given up after WaitMs (%d ms)', [Ms]));

  T0 := Now;
  S := LocalSuggestionWithin(P, 'm', M, 10, 5000, StopNow);
  Ms := MilliSecondsBetween(Now, T0);
  Chk((S = '') and (Ms < 500), Format('a key waiting gives up at once (%d ms)', [Ms]));
  { the abandoned calls end by themselves; let them, before the process does }
  Sleep(1700);

  F.Mode := fmAnswer;
  F.Calls := 0;
  if not InputIsTerminal then
    Chk((TerminalSuggestion(True, P, 'm', M, 10) = '') and (F.Calls = 0),
      'stdin not a terminal (a pipe, a test): nothing asked')
  else
    WriteLn('  skip: stdin is a terminal here (run with </dev/null)');
  Chk((TerminalSuggestion(False, P, 'm', M, 10) = '') and (F.Calls = 0),
    'prompt_suggestions.enabled off: nothing asked');
end;

procedure TestLineEditor;
var
  Ed: TLineEditor;
begin
  WriteLn('-- the line editor''s ghost');
  Ed := TLineEditor.Create(nil);
  try
    Ed.Start('> ');
    Ed.Suggestion := 'run the tests';
    Ed.Feed(MakeKey(lkTab));
    Chk((Ed.Text = 'run the tests') and Ed.SuggestionTaken, 'Tab takes it, and says so');
    Ed.Start('> ');
    Chk(not Ed.SuggestionTaken, 'a new line starts untaken');
    Ed.Suggestion := 'run the tests';
    Ed.Feed(MakeKey(lkRight));
    Chk((Ed.Text = 'run the tests') and Ed.SuggestionTaken, 'Right takes it, and says so');
    Ed.Start('> ');
    Ed.Suggestion := 'run the tests';
    Ed.Feed(CharKey(Ord('n')));
    Ed.Feed(MakeKey(lkTab));
    Chk((Ed.Text = 'n') and not Ed.SuggestionTaken, 'typed over: not taken, Tab does nothing');
  finally
    Ed.Free;
  end;
end;

begin
  TestComposer;
  TestParse;
  TestReopenedComposer;
  TestLocal;
  TestWait;
  TestLineEditor;
  if Failures > 0 then
  begin
    WriteLn(Format('suggest_clients_tests: %d failure(s)', [Failures]));
    Halt(1);
  end;
  WriteLn('suggest_clients_tests: all checks passed');
end.
