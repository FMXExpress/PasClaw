program relay_file_worker_tests;
(*
  `pasclaw relay --dir`: the parser and validator for the answers an outside
  agent writes (resp-N.json and the resp-N.txt marker format), and the
  req-N.delta.md it reads. Pure functions, no gateway; the end-to-end run is
  src/tests/relay_file_worker_e2e.py.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
uses
  SysUtils, Classes, PasClaw.JSON, PasClaw.Relay.FileWorker;

var
  Fails: Integer = 0;
  Tools, NoTools: TStringList;

procedure Chk(Cond: Boolean; const What: string);
begin
  if not Cond then begin WriteLn('FAIL: ', What); Inc(Fails); end;
end;

function Parse(const Text: string; IsJSON: Boolean; out Body, Err: string;
  T: TStrings = nil): Boolean;
begin
  if T = nil then T := Tools;
  Result := ParseFileResponse(Text, IsJSON, T, 'call_t', Body, Err);
end;

(* tool_calls[I] of a respond body: name and arguments. *)
procedure CallOf(const Body: string; I: Integer; out Id, Name, Args: string);
var
  Root, C, F: TJsonObject;
  A: TJsonArray;
begin
  Id := ''; Name := ''; Args := '';
  Root := TJsonObject.Parse(Body);
  try
    A := Root.ChildArray('tool_calls');
    if (A = nil) or (I >= A.Count) then begin A.Free; Exit; end;
    C := A.ItemObject(I);
    F := C.ChildObject('function');
    Id := C.GetStr('id', '');
    Name := F.GetStr('name', '');
    Args := F.GetStr('arguments', '');
    F.Free; C.Free; A.Free;
  finally
    Root.Free;
  end;
end;

function CallCount(const Body: string): Integer;
var
  Root: TJsonObject;
  A: TJsonArray;
begin
  Root := TJsonObject.Parse(Body);
  try
    A := Root.ChildArray('tool_calls');
    if A = nil then Exit(0);
    Result := A.Count;
    A.Free;
  finally
    Root.Free;
  end;
end;

function ArgStr(const Args, Key: string): string;
var
  O: TJsonObject;
begin
  O := TJsonObject.Parse(Args);
  try Result := O.GetStr(Key, '<absent>'); finally O.Free; end;
end;

function ArgRaw(const Args, Key: string): string;
var
  O: TJsonObject;
begin
  O := TJsonObject.Parse(Args);
  try Result := O.GetRaw(Key, '<absent>'); finally O.Free; end;
end;

procedure TestMarkers;
var
  Body, Err, Id, Name, Args: string;
begin
  { Plain text, no markers: the reply. }
  Chk(Parse('Paris.' + #10, False, Body, Err), 'plain text accepted: ' + Err);
  Chk(JsonReadStr(Body, 'content') = 'Paris.', 'plain text is the content');
  Chk(JsonReadStr(Body, 'finish_reason') = 'stop', 'text-only finish_reason stop');
  Chk(CallCount(Body) = 0, 'no calls in a text reply');

  { Content plus a call with a multi-line string arg and a JSON arg. }
  Chk(Parse('@@@content'#10'Listing it.'#10 +
            '@@@call shell_exec'#10 +
            '@@@arg command'#10'ls -la'#10'echo "a\b" $HOME'#10 +
            '@@@argj timeout'#10'30'#10 +
            '@@@argj opts'#10'{"x": [1, 2]}'#10, False, Body, Err),
      'content + call accepted: ' + Err);
  Chk(JsonReadStr(Body, 'content') = 'Listing it.', 'content kept: ' + Body);
  Chk(JsonReadStr(Body, 'finish_reason') = 'tool_calls', 'finish_reason tool_calls');
  Chk(CallCount(Body) = 1, 'one call');
  CallOf(Body, 0, Id, Name, Args);
  Chk(Name = 'shell_exec', 'call name');
  Chk(Id = 'call_t_0', 'generated call id: ' + Id);
  Chk(ArgStr(Args, 'command') = 'ls -la'#10'echo "a\b" $HOME',
      'string arg verbatim, no escaping, no trailing newline: ' + Args);
  Chk(ArgRaw(Args, 'timeout') = '30', 'argj number: ' + Args);
  Chk(Pos('[1', ArgRaw(Args, 'opts')) > 0, 'argj object: ' + Args);

  { An empty line before the next marker keeps one trailing newline;
    CRLF files read the same as LF. }
  Chk(Parse('@@@call fs_write'#13#10'@@@arg text'#13#10'one'#13#10#13#10 +
            '@@@arg path'#13#10'a.txt'#13#10, False, Body, Err), 'CRLF accepted: ' + Err);
  CallOf(Body, 0, Id, Name, Args);
  Chk(ArgStr(Args, 'text') = 'one'#10, 'empty line keeps a newline: [' + ArgStr(Args, 'text') + ']');
  Chk(ArgStr(Args, 'path') = 'a.txt', 'CRLF stripped from the value');

  { Two calls, @@@end, then more reply text. }
  Chk(Parse('@@@call fs_read'#10'@@@arg path'#10'a'#10'@@@end'#10 +
            '@@@call fs_read'#10'@@@arg path'#10'b'#10'@@@end'#10'Reading both.'#10,
            False, Body, Err), 'two calls accepted: ' + Err);
  Chk(CallCount(Body) = 2, 'two calls');
  CallOf(Body, 1, Id, Name, Args);
  Chk((Id = 'call_t_1') and (ArgStr(Args, 'path') = 'b'), 'second call: ' + Id + ' ' + Args);
  Chk(JsonReadStr(Body, 'content') = 'Reading both.', 'text after @@@end is content');

  (* A call with no arguments sends {}. *)
  Chk(Parse('@@@call fs_read'#10, False, Body, Err), 'bare call accepted: ' + Err);
  CallOf(Body, 0, Id, Name, Args);
  Chk(Args = '{}', 'no args is {}: ' + Args);

  { Refusals, each saying why. }
  Chk(not Parse('', False, Body, Err), 'empty file refused');
  Chk(Pos('empty', Err) > 0, 'empty: ' + Err);
  Chk(not Parse('@@@call nosuch'#10, False, Body, Err), 'unknown tool refused');
  Chk((Pos('nosuch', Err) > 0) and (Pos('shell_exec', Err) > 0),
      'unknown tool names the offered ones: ' + Err);
  Chk(not Parse('@@@call fs_read'#10, False, Body, Err, NoTools), 'call with no tools refused');
  Chk(Pos('no tools', Err) > 0, 'no tools: ' + Err);
  Chk(not Parse('@@@arg path'#10'x'#10, False, Body, Err), 'arg before call refused');
  Chk(Pos('line 1', Err) > 0, 'arg before call has a line number: ' + Err);
  Chk(not Parse('@@@call fs_read'#10'@@@argj n'#10'not json'#10, False, Body, Err),
      'bad argj refused');
  Chk((Pos('line 2', Err) > 0) and (Pos('@@@arg', Err) > 0), 'bad argj: ' + Err);
  (* Trailing members or values after the argument are refused, not cut off. *)
  Chk(not Parse('@@@call fs_read'#10'@@@argj o'#10'{"path":"a"},"extra":0'#10, False, Body, Err),
      'argj with a trailing member refused');
  Chk(not Parse('@@@call fs_read'#10'@@@argj o'#10'{"path":"a"},1'#10, False, Body, Err),
      'argj with a trailing value refused');
  Chk(not Parse('@@@call fs_read'#10'@@@arg p'#10'a'#10'@@@arg p'#10'b'#10, False, Body, Err),
      'duplicate arg refused');
  Chk(not Parse('@@@calls fs_read'#10, False, Body, Err), 'unknown marker refused');
  Chk(Pos('unknown marker', Err) > 0, 'unknown marker: ' + Err);
  Chk(not Parse('@@@call'#10, False, Body, Err), 'call without a name refused');
  Chk(not Parse('@@@call fs_read'#10'stray text'#10, False, Body, Err),
      'text in a call outside an arg refused');
  Chk(Pos('line 2', Err) > 0, 'stray text line: ' + Err);
  Chk(not Parse('@@@call Shell_Exec'#10, False, Body, Err), 'tool names are case-sensitive');
end;

procedure TestJSON;
var
  Body, Err, Id, Name, Args: string;
begin
  Chk(Parse('{"content":"Hi"}', True, Body, Err), 'json text accepted: ' + Err);
  Chk((JsonReadStr(Body, 'content') = 'Hi') and (JsonReadStr(Body, 'finish_reason') = 'stop'),
      'json text body: ' + Body);

  { OpenAI shape, arguments as a string. Its id is kept. }
  Chk(Parse('{"content":"","tool_calls":[{"id":"c9","type":"function","function":' +
            '{"name":"fs_read","arguments":"{\"path\":\"x\"}"}}]}', True, Body, Err),
      'openai shape accepted: ' + Err);
  CallOf(Body, 0, Id, Name, Args);
  Chk((Id = 'c9') and (Name = 'fs_read') and (ArgStr(Args, 'path') = 'x'),
      'openai shape call: ' + Id + ' ' + Name + ' ' + Args);
  Chk(JsonReadStr(Body, 'finish_reason') = 'tool_calls', 'json finish_reason tool_calls');

  { A string arguments value with trailing members is refused. }
  Chk(not Parse('{"tool_calls":[{"name":"fs_read","arguments":' +
                '"{\"path\":\"a\"},\"extra\":0"}]}', True, Body, Err),
      'json arguments string with a trailing member refused');

  { Short shape, arguments as an object, no id. }
  Chk(Parse('{"tool_calls":[{"name":"shell_exec","arguments":{"command":"ls"}}]}',
            True, Body, Err), 'short shape accepted: ' + Err);
  CallOf(Body, 0, Id, Name, Args);
  Chk((Id = 'call_t_0') and (ArgStr(Args, 'command') = 'ls'), 'short shape: ' + Id + ' ' + Args);

  { usage passes through; an error passes through untouched. }
  Chk(Parse('{"content":"ok","usage":{"prompt_tokens":3,"completion_tokens":1}}',
            True, Body, Err), 'usage accepted');
  Chk(Pos('"prompt_tokens"', Body) > 0, 'usage kept: ' + Body);
  Chk(Parse('{"error":"gave up"}', True, Body, Err), 'error accepted');
  Chk((JsonReadStr(Body, 'error') = 'gave up') and (Pos('content', Body) = 0),
      'error body: ' + Body);

  Chk(not Parse('{"content": "unterminated', True, Body, Err), 'broken json refused');
  Chk(Pos('marker format', Err) > 0, 'broken json points at the txt format: ' + Err);
  Chk(not Parse('[1,2]', True, Body, Err), 'non-object refused');
  Chk(not Parse('{}', True, Body, Err), 'empty object refused');
  Chk(not Parse('{"content":5}', True, Body, Err), 'non-string content refused');
  Chk(not Parse('{"tool_calls":{}}', True, Body, Err), 'non-array tool_calls refused');
  Chk(not Parse('{"tool_calls":[{"arguments":{}}]}', True, Body, Err), 'nameless call refused');
  Chk(not Parse('{"tool_calls":[{"name":"nosuch"}]}', True, Body, Err), 'unknown tool refused');
  Chk(not Parse('{"tool_calls":[{"name":"fs_read","arguments":"[1]"}]}', True, Body, Err),
      'non-object arguments refused');
  Chk(Pos('arguments', Err) > 0, 'arguments error: ' + Err);
  Chk(not Parse('{"tool_calls":[{"name":"fs_read","arguments":"{oops"}]}', True, Body, Err),
      'unparseable arguments string refused');
end;

function Env(const Id: string; const MsgsJSON: string): string;
begin
  Result := '{"id":"' + Id + '","model":"m","messages":[' + MsgsJSON + '],' +
            '"tools":[{"name":"shell_exec","description":"d","parameters":"{}"},' +
            '{"name":"fs_read","description":"d","parameters":"{}"}],' +
            '"options":{"max_tokens":100,"system_prompt":"SYSTEM PROMPT"}}';
end;

procedure TestDelta;
const
  M1 = '{"role":"system","content":"SYSTEM PROMPT"},{"role":"user","content":"list files"}';
  M2 = ',{"role":"assistant","content":"","tool_calls":[{"id":"c1","type":"function",' +
       '"function":{"name":"shell_exec","arguments":"{}"}}]},' +
       '{"role":"tool","tool_call_id":"c1","content":"';
var
  Prev: TStringList;
  D, Big: string;
begin
  Prev := TStringList.Create;
  try
    D := BuildRelayDelta(Env('r1', M1), 1, Prev);
    Chk(Pos('# req-1', D) = 1, 'delta heading: ' + D);
    Chk(Pos('tools: shell_exec, fs_read', D) > 0, 'delta lists the tools');
    Chk(Pos('first request', D) > 0, 'first request says so');
    Chk(Pos('list files', D) > 0, 'user text shown');
    Chk(Pos('### system (13 chars', D) > 0, 'system message counted: ' + D);
    Chk(Pos('SYSTEM PROMPT'#10, D) = 0, 'system prompt text not repeated in the delta');
    Chk(Prev.Count = 2, 'prev messages kept');

    Big := StringOfChar('x', FileWorkerDeltaCap + 500);
    D := BuildRelayDelta(Env('r2', M1 + M2 + 'TOOLHEAD' + Big + 'TOOLTAIL"}'), 2, Prev);
    Chk(Pos('list files', D) = 0, 'old messages not repeated: ' + Copy(D, 1, 400));
    Chk(Pos('first request', D) = 0, 'not called first');
    Chk(Pos('### assistant (0 chars, calls: shell_exec)', D) > 0, 'assistant calls shown');
    Chk(Pos(Format('### tool shell_exec [c1] (%d chars)', [FileWorkerDeltaCap + 516]), D) > 0,
        'tool result named and counted in full');
    Chk((Pos('TOOLHEAD', D) > 0) and (Pos('TOOLTAIL', D) > 0), 'head and tail kept');
    Chk(Pos('chars cut here', D) > 0, 'cut marked');
    Chk(Length(D) < FileWorkerDeltaCap + 1500, 'big result cut');
    Chk(Pos('resp-2.json or resp-2.txt', D) > 0, 'says where to answer');

    { A rewritten history (compaction) shows everything again. }
    D := BuildRelayDelta(Env('r3', '{"role":"user","content":"summary of before"}'), 3, Prev);
    Chk(Pos('history was rewritten', D) > 0, 'rewrite noticed');
    Chk(Pos('summary of before', D) > 0, 'rewritten history shown');
  finally
    Prev.Free;
  end;
end;

procedure RemoveTree(const Dir: string);
var
  SR: TSearchRec;
begin
  if FindFirst(IncludeTrailingPathDelimiter(Dir) + '*', faAnyFile, SR) = 0 then
  try
    repeat
      if (SR.Attr and faDirectory) = 0 then
        DeleteFile(IncludeTrailingPathDelimiter(Dir) + SR.Name);
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
  RemoveDir(Dir);
end;

procedure TestWorkerFiles;
var
  Dir, ReqId, Body: string;
  W: TRelayFileWorker;
  N: Integer;
  Stop: Boolean;
  F: TStringList;
begin
  { Per process and new: a rerun must not find this run's files. }
  Dir := IncludeTrailingPathDelimiter(GetTempDir) + 'pasclaw-fw-unit-' +
         IntToStr(GetProcessID) + '-' + IntToStr(Random(1000000));
  RemoveTree(Dir);
  ForceDirectories(Dir);
  F := TStringList.Create;
  try
    { Numbering continues after what is already there. }
    F.Text := '{}';
    F.SaveToFile(Dir + PathDelim + 'req-7.json');
    F.Text := 'Hello.';
    F.SaveToFile(Dir + PathDelim + 'resp-8.txt');
    W := TRelayFileWorker.Create(Dir);
    try
      W.PollMs := 10;
      W.TimeoutMs := 3000;   { a wrong number fails here instead of hanging }
      Chk(W.Handle(Env('rX', '{"role":"user","content":"hi"}'), ReqId, N, Body), 'handle ok');
      Chk(N = 8, 'numbered after req-7: ' + IntToStr(N));
      Chk(ReqId = 'rX', 'request id');
      Chk(JsonReadStr(Body, 'content') = 'Hello.', 'answer read: ' + Body);
      Chk(FileExists(Dir + PathDelim + 'req-8.json'), 'req-8.json written');
      Chk(FileExists(Dir + PathDelim + 'req-8.delta.md'), 'req-8.delta.md written');
      F.LoadFromFile(Dir + PathDelim + 'LATEST');
      Chk(Trim(F.Text) = '8', 'LATEST is 8');

      { A bad answer is set aside with an error file; Aborted ends the wait. }
      F.Text := '@@@call nosuch';
      F.SaveToFile(Dir + PathDelim + 'resp-9.txt');
      Stop := True;
      Chk(not W.Handle(Env('rY', '{"role":"user","content":"hi"}'), ReqId, N, Body, @Stop),
          'bad answer not accepted');
      Chk(FileExists(Dir + PathDelim + 'resp-9.error.txt'), 'error file written');
      Chk(FileExists(Dir + PathDelim + 'resp-9.txt.rejected'), 'bad answer set aside');
      Chk(not FileExists(Dir + PathDelim + 'resp-9.txt'), 'bad answer moved');
      { Fixed: the same request (redelivered) keeps its number and is answered;
        the error file goes. }
      F.Text := '{"content":"fixed"}';
      F.SaveToFile(Dir + PathDelim + 'resp-9.json');
      Chk(W.Handle(Env('rY', '{"role":"user","content":"hi"}'), ReqId, N, Body), 'fixed accepted');
      Chk(N = 9, 'redelivered request keeps its number');
      Chk(JsonReadStr(Body, 'content') = 'fixed', 'fixed answer');
      Chk(not FileExists(Dir + PathDelim + 'resp-9.error.txt'), 'error file removed');
    finally
      W.Free;
    end;
  finally
    F.Free;
    RemoveTree(Dir);
  end;
end;


function SuggEnv(const Id: string): string;
begin
  Result := '{"id":"' + Id + '","model":"m","messages":[{"role":"user",' +
            '"content":"[next-prompt suggestion request] guess"}],"tools":[],' +
            '"options":{"max_tokens":60,"system_prompt":"Predict","kind":"suggestion"}}';
end;

(* A next-prompt suggestion (options.kind "suggestion"): without
   --suggestions (Suggestions off) it is answered empty at once and no file
   is written; with it, it is written like any request -- and the next
   turn's delta is still taken against that turn's previous request. *)
procedure TestSuggestions;
var
  Dir, ReqId, Body: string;
  W: TRelayFileWorker;
  N: Integer;
  F: TStringList;
  SR: TSearchRec;
  Count: Integer;
begin
  Chk(IsSuggestionEnvelope(SuggEnv('s1')), 'a suggestion envelope is one');
  Chk(not IsSuggestionEnvelope(Env('r1', '{"role":"user","content":"hi"}')),
      'an ordinary envelope is not');
  Dir := IncludeTrailingPathDelimiter(GetTempDir) + 'pasclaw-fw-sugg-' +
         IntToStr(GetProcessID) + '-' + IntToStr(Random(1000000));
  RemoveTree(Dir);
  ForceDirectories(Dir);
  F := TStringList.Create;
  try
    W := TRelayFileWorker.Create(Dir);
    try
      W.PollMs := 10;
      W.TimeoutMs := 3000;
      Chk(W.Handle(SuggEnv('s1'), ReqId, N, Body), 'skipped suggestion handled');
      Chk(N = 0, 'no number for a skipped suggestion');
      Chk(Body = FileWorkerSkippedSuggestionBody, 'answered empty: ' + Body);
      Chk(JsonReadStr(Body, 'content') = '', 'an empty content');
      Count := 0;
      if FindFirst(IncludeTrailingPathDelimiter(Dir) + '*', faAnyFile, SR) = 0 then
      try
        repeat
          if (SR.Attr and faDirectory) = 0 then Inc(Count);
        until FindNext(SR) <> 0;
      finally
        FindClose(SR);
      end;
      Chk(Count = 0, 'nothing written without --suggestions: ' + IntToStr(Count));

      W.Suggestions := True;
      F.Text := 'run the tests';
      F.SaveToFile(Dir + PathDelim + 'resp-1.txt');
      Chk(W.Handle(SuggEnv('s2'), ReqId, N, Body), 'written suggestion answered');
      Chk(N = 1, 'with --suggestions it is req-1');
      Chk(FileExists(Dir + PathDelim + 'req-1.json'), 'req-1.json written');
      Chk(FileExists(Dir + PathDelim + 'req-1.delta.md'), 'req-1.delta.md written');
      Chk(JsonReadStr(Body, 'content') = 'run the tests', 'its answer: ' + Body);
    finally
      W.Free;
    end;
  finally
    F.Free;
    RemoveTree(Dir);
  end;
end;

begin
  Randomize;
  Tools := TStringList.Create;
  Tools.CaseSensitive := True;
  Tools.Add('shell_exec');
  Tools.Add('fs_read');
  Tools.Add('fs_write');
  NoTools := TStringList.Create;
  try
    TestMarkers;
    TestJSON;
    TestDelta;
    TestWorkerFiles;
    TestSuggestions;
  finally
    Tools.Free;
    NoTools.Free;
  end;
  if Fails > 0 then
  begin
    WriteLn(Format('relay_file_worker_tests: %d failure(s)', [Fails]));
    Halt(1);
  end;
  WriteLn('relay_file_worker_tests: OK');
end.
