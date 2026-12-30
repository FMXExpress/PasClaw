program readtrack_tests;
(*
  Covers what a turn of the tool loop does with reads it already showed,
  the read-streak note, and sandbox.protected_paths:

    * ReadTrack spans: a repeat read of covered, unchanged lines gets the
      note; a range not covered, a changed file, "force":true, or an earlier
      message no longer in the history (compacted, pruned) gets the text.
      A write_file whose content is in the history, and an edit_file's
      "now reads" snippet, count as shown; an elided write does not.
    * ShellLooksReadOnly / StreakEffect: which calls count toward the
      streak and which reset it.
    * In RunToolLoop: the repeat-read note, the read after the model's own
      write, the live history keeping an earlier read and the write's
      content whole for the rest of the turn while the saved history stubs
      and elides them, the streak note once per turn and only where the
      turn can write, and the switches that turn both off.
    * PathIsProtected / GlobMatchPath, and CanWritePath refusing a
      protected file through write_file, edit_file and apply_patch.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils,
  PasClaw.Utils,
  PasClaw.Config,
  PasClaw.Agent.Mode,
  PasClaw.Providers.Intf,
  PasClaw.Providers.Types,
  PasClaw.Tools.Types,
  PasClaw.Tools.Registry,
  PasClaw.Tools.Sandbox,
  PasClaw.Tools.FS,
  PasClaw.Tools.ReadTrack,
  PasClaw.Tools.ToolLoop;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok: ' + Msg)
  else
  begin
    WriteLn('FAIL: ' + Msg);
    Inc(Failures);
  end;
end;

type
  TScripted = class(TInterfacedObject, ILLMProvider)
  public
    Script: array of TLLMResponse;
    Seen:   array of TMessageArray;   { the messages of every call }
    procedure AddToolRound(const Calls: array of TToolCall);
    procedure AddStop(const Text: string);
    function Chat(const Messages: array of TMessage;
                  const Tools:    array of TToolDefinition;
                  const Model:    string;
                  const Options:  TChatOptions): TLLMResponse;
    function ChatStream(const Messages: array of TMessage;
                        const Tools:    array of TToolDefinition;
                        const Model:    string;
                        const Options:  TChatOptions;
                        OnChunk: TStreamCallback): TLLMResponse;
    function GetDefaultModel: string;
    function GetName: string;
    function SupportsThinking: Boolean;
    function SupportsNativeSearch: Boolean;
    function SupportsStreaming: Boolean;
  end;

procedure TScripted.AddToolRound(const Calls: array of TToolCall);
var
  R: TLLMResponse;
  i: Integer;
begin
  R := Default(TLLMResponse);
  R.StatusCode := 200;
  R.FinishReason := 'tool_calls';
  SetLength(R.ToolCalls, Length(Calls));
  for i := 0 to High(Calls) do R.ToolCalls[i] := Calls[i];
  SetLength(Script, Length(Script) + 1);
  Script[High(Script)] := R;
end;

procedure TScripted.AddStop(const Text: string);
var
  R: TLLMResponse;
begin
  R := Default(TLLMResponse);
  R.StatusCode := 200;
  R.FinishReason := 'stop';
  R.Content := Text;
  SetLength(Script, Length(Script) + 1);
  Script[High(Script)] := R;
end;

function TScripted.Chat(const Messages: array of TMessage;
                        const Tools:    array of TToolDefinition;
                        const Model:    string;
                        const Options:  TChatOptions): TLLMResponse;
var
  Idx, i, k: Integer;
begin
  SetLength(Seen, Length(Seen) + 1);
  SetLength(Seen[High(Seen)], Length(Messages));
  for i := 0 to High(Messages) do
  begin
    Seen[High(Seen)][i] := Messages[i];
    { a deep copy of the calls: the loop may rewrite its own later }
    Seen[High(Seen)][i].ToolCalls := Copy(Messages[i].ToolCalls, 0, Length(Messages[i].ToolCalls));
    for k := 0 to High(Seen[High(Seen)][i].ToolCalls) do
      Seen[High(Seen)][i].ToolCalls[k].Func.Arguments :=
        Messages[i].ToolCalls[k].Func.Arguments + '';
  end;
  Idx := High(Seen);
  if Idx > High(Script) then Idx := High(Script);
  Result := Script[Idx];
end;

function TScripted.ChatStream(const Messages: array of TMessage;
                              const Tools:    array of TToolDefinition;
                              const Model:    string;
                              const Options:  TChatOptions;
                              OnChunk: TStreamCallback): TLLMResponse;
begin
  Result := Chat(Messages, Tools, Model, Options);
end;

function TScripted.GetDefaultModel: string;      begin Result := 'scripted'; end;
function TScripted.GetName: string;              begin Result := 'scripted'; end;
function TScripted.SupportsThinking: Boolean;     begin Result := False; end;
function TScripted.SupportsNativeSearch: Boolean; begin Result := False; end;
function TScripted.SupportsStreaming: Boolean;    begin Result := False; end;

var
  CallSeq: Integer = 0;

function MkCall(const Name, ArgsJSON: string): TToolCall;
begin
  Inc(CallSeq);
  Result := Default(TToolCall);
  Result.Id := Format('c%d_%s', [CallSeq, Name]);
  Result.Kind := 'function';
  Result.Func.Name := Name;
  Result.Func.Arguments := ArgsJSON;
end;

var
  WsDir: string;

function J(const S: string): string;
{ a JSON string literal }
var
  i: Integer;
begin
  Result := '"';
  for i := 1 to Length(S) do
    case S[i] of
      '"': Result := Result + '\"';
      '\': Result := Result + '\\';
      #10: Result := Result + '\n';
    else
      Result := Result + S[i];
    end;
  Result := Result + '"';
end;

function WsFile(const Name: string): string;
begin
  Result := WsDir + PathDelim + Name;
end;

function Lines(N: Integer; const Tag: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 1 to N do Result := Result + Format('%s line %d', [Tag, i]) + #10;
end;

function BaseCfg(P: TScripted; Reg: TToolRegistry): TToolLoopConfig;
begin
  Result := Default(TToolLoopConfig);
  Result.Provider      := P;
  Result.Registry      := Reg;
  Result.Model         := 'scripted';
  Result.MaxIterations := 30;
  Result.Options       := DefaultChatOptions;
  Result.Options.SystemPrompt := 'BASE';
  Result.Parallel      := False;
  Result.Mode          := pmBuild;
  Result.DisableProgressLedger := True;
end;

{ The tool result for CallId in a message list, '' when absent. }
function ResultOf(const Msgs: TMessageArray; const CallId: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(Msgs) do
    if (Msgs[i].Role = mrTool) and (Msgs[i].ToolCallId = CallId) then
      Exit(Msgs[i].Content);
end;

function ArgsOf(const Msgs: TMessageArray; const CallId: string): string;
var
  i, k: Integer;
begin
  Result := '';
  for i := 0 to High(Msgs) do
    for k := 0 to High(Msgs[i].ToolCalls) do
      if Msgs[i].ToolCalls[k].Id = CallId then
        Exit(Msgs[i].ToolCalls[k].Func.Arguments);
end;

function ToolMsg(const CallId, Content: string): TMessage;
begin
  Result := MakeMessage(mrTool, Content);
  Result.ToolCallId := CallId;
end;

{ ---- ReadTrack, by itself ---- }

procedure TestSpans;
var
  T: TReadTracker;
  Hist: TMessageArray;
  Reg: TToolRegistry;
  F, Err, Full, Slice, Slice2, Stub, Args: string;
begin
  WriteLn('ReadTrack spans');
  Reg := TToolRegistry.Create;
  try
    RegisterFSTools(Reg, True);
    F := WsFile('spans.txt');
    WriteFileText(F, Lines(40, 'a'));
    Full := Reg.RunTool('read_file', '{"path":' + J(F) + '}', Err);
    ReadTrackClear(T);
    SetLength(Hist, 1);
    Hist[0] := ToolMsg('r1', Full);
    ReadTrackNoteRead(T, 'r1', '{"path":' + J(F) + '}', Full, 1);
    Check(Length(T.Spans) = 1, 'a whole-file read is a span');

    Check(ReadTrackCheck(T, Hist, '{"path":' + J(F) + '}', Full, 4, Stub)
          and (Pos('unchanged since your read 3 call(s) ago (lines 1-40)', Stub) > 0),
          'the same read again gets the note, with how many calls ago');
    Slice := Reg.RunTool('read_file', '{"path":' + J(F) + ',"start_line":5,"end_line":9}', Err);
    Check(ReadTrackCheck(T, Hist, '{"path":' + J(F) + ',"start_line":5,"end_line":9}',
          Slice, 2, Stub) and (Pos('(lines 5-9)', Stub) > 0),
          'a range inside the earlier read gets the note');
    Check(not ReadTrackCheck(T, Hist, '{"path":' + J(F) + ',"start_line":5,"end_line":9,"force":true}',
          Slice, 2, Stub), '"force":true gets the text');

    { only a slice was shown: a wider read is not covered }
    ReadTrackClear(T);
    Hist[0] := ToolMsg('r2', Slice);
    ReadTrackNoteRead(T, 'r2', '{"path":' + J(F) + ',"start_line":5,"end_line":9}', Slice, 1);
    Slice2 := Reg.RunTool('read_file', '{"path":' + J(F) + ',"start_line":6,"end_line":8}', Err);
    Check(ReadTrackCheck(T, Hist, '{"path":' + J(F) + ',"start_line":6,"end_line":8}', Slice2, 2, Stub),
          'lines 6-8 are inside the 5-9 slice');
    Slice2 := Reg.RunTool('read_file', '{"path":' + J(F) + ',"start_line":8,"end_line":12}', Err);
    Check(not ReadTrackCheck(T, Hist, '{"path":' + J(F) + ',"start_line":8,"end_line":12}', Slice2, 2, Stub),
          'lines 8-12 reach past the slice: the text');
    Check(not ReadTrackCheck(T, Hist, '{"path":' + J(F) + '}', Full, 2, Stub),
          'the whole file was never shown: the text');

    { two slices together cover a range neither covers alone }
    SetLength(Hist, 2);
    Slice2 := Reg.RunTool('read_file', '{"path":' + J(F) + ',"start_line":10,"end_line":20}', Err);
    Hist[1] := ToolMsg('r3', Slice2);
    ReadTrackNoteRead(T, 'r3', '{"path":' + J(F) + ',"start_line":10,"end_line":20}', Slice2, 2);
    Slice2 := Reg.RunTool('read_file', '{"path":' + J(F) + ',"start_line":7,"end_line":14}', Err);
    Check(ReadTrackCheck(T, Hist, '{"path":' + J(F) + ',"start_line":7,"end_line":14}', Slice2, 3, Stub),
          'two earlier slices together cover lines 7-14');

    { the file changed: nothing is covered }
    WriteFileText(F, Lines(40, 'b'));
    Slice2 := Reg.RunTool('read_file', '{"path":' + J(F) + ',"start_line":6,"end_line":8}', Err);
    Check(not ReadTrackCheck(T, Hist, '{"path":' + J(F) + ',"start_line":6,"end_line":8}', Slice2, 4, Stub),
          'after the file changed (by anything), the text');

    { the earlier message is gone or changed: nothing is covered }
    WriteFileText(F, Lines(40, 'a'));
    Slice2 := Reg.RunTool('read_file', '{"path":' + J(F) + ',"start_line":6,"end_line":8}', Err);
    Hist[0] := ToolMsg('r2', '[superseded read_file ...]');
    Check(not ReadTrackCheck(T, Hist, '{"path":' + J(F) + ',"start_line":6,"end_line":8}', Slice2, 4, Stub),
          'the earlier result was rewritten (stubbed, pruned): the text');
    SetLength(Hist, 0);
    Check(not ReadTrackCheck(T, Hist, '{"path":' + J(F) + ',"start_line":12,"end_line":13}', Slice2, 4, Stub),
          'the earlier result is no longer in the history (compacted): the text');

    { a capped result is not a span }
    ReadTrackClear(T);
    ReadTrackNoteRead(T, 'r4', '{"path":' + J(F) + '}', '[tool output truncated ...]', 1);
    Check(Length(T.Spans) = 0, 'a capped read result is not a span');

    { write_file: its content in the history is the file }
    ReadTrackClear(T);
    F := WsFile('wrote.txt');
    Args := '{"path":' + J(F) + ',"content":' + J(Lines(12, 'w')) + '}';
    Reg.RunTool('write_file', Args, Err);
    SetLength(Hist, 1);
    Hist[0] := MakeMessage(mrAssistant, '');
    SetLength(Hist[0].ToolCalls, 1);
    Hist[0].ToolCalls[0] := Default(TToolCall);
    Hist[0].ToolCalls[0].Id := 'w1';
    Hist[0].ToolCalls[0].Func.Name := 'write_file';
    Hist[0].ToolCalls[0].Func.Arguments := Args;
    ReadTrackNoteWrite(T, 'w1', Args, Args, 1);
    Full := Reg.RunTool('read_file', '{"path":' + J(F) + '}', Err);
    Check(ReadTrackCheck(T, Hist, '{"path":' + J(F) + '}', Full, 2, Stub)
          and (Pos('unchanged since you wrote it with write_file 1 call(s) ago (12 lines)', Stub) > 0),
          'reading back its own write gets the note, with the line count');
    ReadTrackClear(T);
    ReadTrackNoteWrite(T, 'w1', Args, '{"path":"x","content":"<elided: 900 bytes>"}', 1);
    Check(Length(T.Spans) = 0, 'a write elided from the history is not a span');

    { edit_file: its "now reads" snippet }
    ReadTrackClear(T);
    Full := Reg.RunTool('edit_file', '{"path":' + J(F) + ',"old_text":"w line 6\n","new_text":"W LINE 6\n"}', Err);
    SetLength(Hist, 1);
    Hist[0] := ToolMsg('e1', Full);
    ReadTrackNoteEdit(T, 'e1', '{"path":' + J(F) + '}', Full, 1);
    Slice := Reg.RunTool('read_file', '{"path":' + J(F) + ',"start_line":4,"end_line":8}', Err);
    Check(ReadTrackCheck(T, Hist, '{"path":' + J(F) + ',"start_line":4,"end_line":8}', Slice, 2, Stub)
          and (Pos('edit_file', Stub) > 0),
          'lines the edit result showed get the note (' + Copy(Full, 1, 60) + ')');
    Slice := Reg.RunTool('read_file', '{"path":' + J(F) + ',"start_line":1,"end_line":12}', Err);
    Check(not ReadTrackCheck(T, Hist, '{"path":' + J(F) + ',"start_line":1,"end_line":12}', Slice, 2, Stub),
          'lines the edit result did not show: the text');
  finally
    Reg.Free;
  end;
end;

procedure TestShellReadOnly;
begin
  WriteLn('ShellLooksReadOnly / StreakEffect');
  Check(ShellLooksReadOnly('sed -n 40,80p src/a.php'), 'sed -n is a read');
  Check(ShellLooksReadOnly('grep -n "function \|const " src/a.php | head -20'), 'grep | head is a read');
  Check(ShellLooksReadOnly('find . -type f -not -path ''./storage/*'' | xargs wc -l | sort -n | tail -50'),
        'find | xargs wc | sort | tail is a read');
  Check(ShellLooksReadOnly('cat tests/run.sh; ls storage 2>/dev/null'), 'cat; ls with 2>/dev/null is a read');
  Check(ShellLooksReadOnly('. ./.env.local; grep -c x a.txt 2>&1'), 'sourcing .env then grep is a read');
  Check(ShellLooksReadOnly('php -l src/a.php'), 'php -l (lint) is a read');
  Check(ShellLooksReadOnly('git diff --stat'), 'git diff is a read');
  Check(not ShellLooksReadOnly('sed -i s/a/b/ x.php'), 'sed -i writes');
  Check(not ShellLooksReadOnly('grep x a > out.txt'), '> into a file writes');
  Check(not ShellLooksReadOnly('cat a | tee b'), 'tee writes');
  Check(not ShellLooksReadOnly('find . -name "*.tmp" -delete'), 'find -delete writes');
  Check(not ShellLooksReadOnly('echo $(rm -rf x)'), '$( ) runs something else');
  Check(not ShellLooksReadOnly('php tests/p3_test.php'), 'running a program is not a read');
  Check(not ShellLooksReadOnly('sh tests/run.sh'), 'running the tests is not a read');
  Check(not ShellLooksReadOnly('git commit -m x'), 'git commit is not a read');
  Check(not ShellLooksReadOnly('. ./setup.sh; ls'), 'sourcing a script is not a read');
  Check(not ShellLooksReadOnly(''), 'an empty command is not a read');
  Check(StreakEffect('read_file', '{}', False) = seCount, 'read_file counts');
  Check(StreakEffect('code_outline', '{}', False) = seCount, 'code_outline counts');
  Check(StreakEffect('shell_exec', '{"command":"sed -n 1,5p a"}', True) = seCount,
        'a reading shell command counts');
  Check(StreakEffect('shell_exec', '{"command":"php t.php"}', True) = seReset,
        'a running shell command resets');
  Check(StreakEffect('edit_file', '{}', True) = seReset, 'edit_file resets');
  Check(StreakEffect('execute_code', '{}', False) = seReset, 'execute_code resets');
  Check(StreakEffect('todo_write', '{}', False) = seNeutral, 'todo_write leaves it');
end;

procedure TestGlobs;
var
  W: string;
begin
  WriteLn('protected_paths matching');
  W := WsDir;
  Check(GlobMatchPath('tests/*_test.php', 'tests/p1_test.php'), '* within a folder');
  Check(not GlobMatchPath('tests/*.php', 'tests/sub/a.php'), '* does not cross a folder');
  Check(GlobMatchPath('tests/**/*.php', 'tests/sub/a.php'), '** crosses folders');
  Check(GlobMatchPath('**/*.lock', 'a.lock'), '**/ matches no folder too');
  Check(GlobMatchPath('p?_test.php', 'p1_test.php'), '? is one character');
  Check(not GlobMatchPath('p?_test.php', 'p10_test.php'), '? is only one character');
  Check(PathIsProtected(W + PathDelim + 'tests' + PathDelim + 'p1_test.php', W, ['tests/p1_test.php']),
        'a relative pattern matches the path in the workspace');
  Check(not PathIsProtected(W + PathDelim + 'other' + PathDelim + 'tests' + PathDelim + 'p1_test.php',
        W, ['tests/p1_test.php']), 'a relative pattern is anchored at the workspace');
  Check(PathIsProtected(W + PathDelim + 'deep' + PathDelim + 'composer.lock', W, ['*.lock']),
        'a pattern without / matches the file name anywhere');
  Check(PathIsProtected(W + PathDelim + 'x.txt', W, [W + '/x.txt']), 'an absolute pattern');
  Check(not PathIsProtected(W + PathDelim + 'x.txt', W, []), 'no patterns: nothing protected');
end;

procedure TestProtectedWrites;
var
  Reg: TToolRegistry;
  Pol: TSandboxPolicy;
  Err, F, Out_: string;
begin
  WriteLn('protected_paths in the file tools');
  F := WsFile('tests' + PathDelim + 'p1_test.php');
  ForceDirectories(ExtractFilePath(F));
  WriteFileText(F, 'original' + #10);
  Pol := Default(TSandboxPolicy);
  Pol.RestrictToWorkspace := False;
  SetLength(Pol.ProtectedPaths, 1);
  Pol.ProtectedPaths[0] := 'tests/p1_test.php';
  ConfigureSandbox(Pol, WsDir);
  Reg := TToolRegistry.Create;
  try
    RegisterFSTools(Reg, True);
    Out_ := Reg.RunTool('write_file', '{"path":"tests/p1_test.php","content":"weakened"}', Err);
    Check((Pos('protected by the operator', Err) > 0) and (Pos('say so in your reply', Err) > 0),
          'write_file is refused: ' + Err);
    Reg.RunTool('edit_file', '{"path":"tests/p1_test.php","old_text":"original","new_text":"x"}', Err);
    Check(Pos('protected by the operator', Err) > 0, 'edit_file is refused');
    Reg.RunTool('append_file', '{"path":"tests/p1_test.php","content":"x"}', Err);
    Check(Pos('protected by the operator', Err) > 0, 'append_file is refused');
    Reg.RunTool('apply_patch', '{"patch":"*** Begin Patch\n*** Delete File: tests/p1_test.php\n*** End Patch"}', Err);
    Check(Pos('protected by the operator', Err) > 0, 'apply_patch delete is refused: ' + Err);
    Check(ReadFileText(F) = 'original' + #10, 'the file is unchanged');
    Reg.RunTool('write_file', '{"path":"tests/p3_test.php","content":"new"}', Err);
    Check(Err = '', 'another file in the folder is not protected');
  finally
    Reg.Free;
    Pol := Default(TSandboxPolicy);
    Pol.RestrictToWorkspace := False;
    ConfigureSandbox(Pol, WsDir);
  end;
end;

{ ---- review fixes: the loop's workspace, a capped edit snippet ---- }

procedure TestReviewFixes;
var
  T: TReadTracker;
  Hist: TMessageArray;
  Reg: TToolRegistry;
  Wt, F, Err, Slice, Full, Capped, Stub, Args: string;
  P, Q: Integer;
begin
  WriteLn('ReadTrack review fixes');
  Reg := TToolRegistry.Create;
  try
    RegisterFSTools(Reg, True);
    (* A loop with its own workspace (a subagent in a worktree): a relative
       path is that workspace's file. The parent has a file of the same
       name and line count, which must not stand in for it. *)
    Wt := WsFile('wt');
    ForceDirectories(Wt);
    WriteFileText(WsFile('rel.txt'), Lines(10, 'parent'));
    F := Wt + PathDelim + 'rel.txt';
    WriteFileText(F, Lines(10, 'tree'));
    ReadTrackClear(T);
    T.Workspace := Wt;
    Args := '{"path":"rel.txt","start_line":2,"end_line":4}';
    Slice := Reg.RunTool('read_file', '{"path":' + J(F) + ',"start_line":2,"end_line":4}', Err);
    SetLength(Hist, 1);
    Hist[0] := ToolMsg('ws1', Slice);
    ReadTrackNoteRead(T, 'ws1', Args, Slice, 1);
    Check((Length(T.Spans) = 1) and (T.Spans[0].Path = ExpandFileName(F)),
          'a relative path is keyed in the loop''s workspace, not the parent''s');
    Check(ReadTrackCheck(T, Hist, Args, Slice, 2, Stub),
          'the same read in that workspace gets the note');
    WriteFileText(F, Lines(10, 'TREE'));   { same line count, new text }
    Slice := Reg.RunTool('read_file', '{"path":' + J(F) + ',"start_line":2,"end_line":4}', Err);
    Check(not ReadTrackCheck(T, Hist, Args, Slice, 3, Stub),
          'after the workspace''s file changed, the text (the unchanged parent file does not hide it)');

    (* An edit result over the output cap keeps its head and tail: the
       "now reads (lines A-B)" header can survive with lines under it gone.
       Only a snippet whose every line is in the history is a span. *)
    F := WsFile('capped.txt');
    WriteFileText(F, Lines(12, 'c'));
    Full := Reg.RunTool('edit_file', '{"path":' + J(F) + ',"old_text":"c line 6\n","new_text":"C LINE 6\n"}', Err);
    P := Pos('now reads (lines ', Full);
    Check(P > 0, 'precondition: the edit result has a snippet');
    { header and the first line, then the cut, then the last line }
    Q := P + Pos(#10, Copy(Full, P, MaxInt));
    Q := Q + Pos(#10, Copy(Full, Q, MaxInt));
    Capped := Copy(Full, 1, Q - 1) + '[tool output truncated: 900 of 1200 bytes ...]' + #10 +
              Copy(Full, LastDelimiter(#10, Full) + 1, MaxInt);
    ReadTrackClear(T);
    ReadTrackNoteEdit(T, 'c1', '{"path":' + J(F) + '}', Capped, 1);
    Check(Length(T.Spans) = 0, 'a snippet cut short by the output cap is not a span');
    ReadTrackClear(T);
    ReadTrackNoteEdit(T, 'c2', '{"path":' + J(F) + '}', Full, 1);
    Check(Length(T.Spans) = 1, 'the whole snippet is a span');
  finally
    Reg.Free;
  end;
end;

{ ---- in the loop ---- }

procedure TestLoop;
var
  P: TScripted;
  Reg: TToolRegistry;
  Cfg: TToolLoopConfig;
  Msgs: TMessageArray;
  Loop: TToolLoopResult;
  W1, R1, R2, R3, Ed, R4: TToolCall;
  Big, F, G: string;
begin
  WriteLn('RunToolLoop: repeat reads and the live history');
  F := WsFile('loop.php');
  G := WsFile('seen.txt');
  WriteFileText(G, Lines(300, 'g'));
  if FileExists(F) then DeleteFile(F);
  Big := Lines(200, 'x');   { ~2.6 KB: over the saved-history elide size }
  Reg := TToolRegistry.Create;
  try
    RegisterFSTools(Reg, True);
    P := TScripted.Create;
    Cfg := BaseCfg(P, Reg);
    R1 := MkCall('read_file', '{"path":' + J(G) + '}');
    W1 := MkCall('write_file', '{"path":' + J(F) + ',"content":' + J(Big) + '}');
    R2 := MkCall('read_file', '{"path":' + J(F) + ',"start_line":10,"end_line":30}');
    R3 := MkCall('read_file', '{"path":' + J(G) + ',"start_line":100,"end_line":120}');
    Ed := MkCall('edit_file', '{"path":' + J(F) + ',"old_text":"x line 50\n","new_text":"y line 50\n"}');
    R4 := MkCall('read_file', '{"path":' + J(F) + ',"start_line":10,"end_line":30}');
    P.AddToolRound([R1]);
    P.AddToolRound([W1]);
    P.AddToolRound([R2]);
    P.AddToolRound([R3]);
    P.AddToolRound([Ed]);
    P.AddToolRound([R4]);
    P.AddStop('done');
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, 'build loop.php');
    Check(RunToolLoop(Cfg, Msgs, Loop), 'loop ran');
    Check(Length(P.Seen) = 7, Format('7 provider calls (got %d)', [Length(P.Seen)]));
    Check(Pos('unchanged since you wrote it', ResultOf(P.Seen[3], R2.Id)) > 0,
          'reading back its own write gets the note: ' + Copy(ResultOf(P.Seen[3], R2.Id), 1, 90));
    Check((Pos('x line 199', ArgsOf(P.Seen[3], W1.Id)) > 0)
          and (Pos('<elided:', ArgsOf(P.Seen[3], W1.Id)) = 0),
          'the next call still carries the whole content it wrote');
    Check(Pos('unchanged since your read', ResultOf(P.Seen[4], R3.Id)) > 0,
          'a range of a file read whole earlier gets the note');
    Check(Pos('x line 10', ResultOf(P.Seen[6], R4.Id)) > 0,
          'after an edit changed the file, the read gets the text');
    { the saved history: the write's content elided, the read before the
      write... there is none of loop.php; the whole read of seen.txt stays }
    Check(Pos('<elided:', ArgsOf(Loop.FinalMessages, W1.Id)) > 0,
          'the saved history elides the big write');
    Check(Pos('g line 300', ResultOf(Loop.FinalMessages, R1.Id)) > 0,
          'a read nothing wrote over stays whole in the saved history');
  finally
    Reg.Free;
  end;
end;

procedure TestStaleReadKeptLive;
var
  P: TScripted;
  Reg: TToolRegistry;
  Cfg: TToolLoopConfig;
  Msgs: TMessageArray;
  Loop: TToolLoopResult;
  R1, E1: TToolCall;
  F: string;
begin
  WriteLn('RunToolLoop: a read before an edit');
  F := WsFile('stale.php');
  WriteFileText(F, Lines(60, 's'));
  Reg := TToolRegistry.Create;
  try
    RegisterFSTools(Reg, True);
    P := TScripted.Create;
    Cfg := BaseCfg(P, Reg);
    R1 := MkCall('read_file', '{"path":' + J(F) + '}');
    E1 := MkCall('edit_file', '{"path":' + J(F) + ',"old_text":"s line 7\n","new_text":"S LINE 7\n"}');
    P.AddToolRound([R1]);
    P.AddToolRound([E1]);
    P.AddToolRound([MkCall('list_dir', '{"path":' + J(WsDir) + '}')]);
    P.AddStop('done');
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, 'edit stale.php');
    Check(RunToolLoop(Cfg, Msgs, Loop), 'loop ran');
    Check(Pos('s line 60', ResultOf(P.Seen[2], R1.Id)) > 0,
          'the turn''s later calls still see the read (no mid-turn rewrite: the cache holds)');
    Check(Pos('s line 60', ResultOf(P.Seen[3], R1.Id)) > 0, 'and the call after that');
    Check(Pos('superseded read_file', ResultOf(Loop.FinalMessages, R1.Id)) > 0,
          'the saved history stubs it');
  finally
    Reg.Free;
  end;
end;

function CountNotes(const Msgs: TMessageArray): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(Msgs) do
    if (Msgs[i].Role = mrTool) and (Pos('read-only calls in a row', Msgs[i].Content) > 0) then
      Inc(Result);
end;

procedure RunStreak(Mode: TPasClawMode; NudgeAfter, Reads: Integer; WriteAt: Integer;
  out Loop: TToolLoopResult; Disable: Boolean = False);
var
  P: TScripted;
  Reg: TToolRegistry;
  Cfg: TToolLoopConfig;
  Msgs: TMessageArray;
  i: Integer;
  F: string;
begin
  F := WsFile('streak.txt');
  WriteFileText(F, Lines(30, 'k'));
  Reg := TToolRegistry.Create;
  try
    RegisterFSTools(Reg, True);
    P := TScripted.Create;
    Cfg := BaseCfg(P, Reg);
    Cfg.Mode := Mode;
    Cfg.ReadStreakNudgeAfter := NudgeAfter;
    Cfg.DisableRepeatReadSkip := Disable;
    Cfg.MaxIterations := Reads + 3;
    for i := 1 to Reads do
    begin
      if i = WriteAt then
        P.AddToolRound([MkCall('write_file', '{"path":' + J(WsFile('out.txt')) + ',"content":"o"}')])
      else
        P.AddToolRound([MkCall('read_file', Format('{"path":%s,"start_line":%d,"end_line":%d}',
          [J(F), i, i]))]);
    end;
    P.AddStop('done');
    SetLength(Msgs, 1);
    Msgs[0] := MakeMessage(mrUser, 'explore and build');
    RunToolLoop(Cfg, Msgs, Loop);
  finally
    Reg.Free;
  end;
end;

procedure TestStreak;
var
  Loop: TToolLoopResult;
  i, At: Integer;
begin
  WriteLn('RunToolLoop: the read-streak note');
  RunStreak(pmBuild, 4, 9, 0, Loop);
  Check(CountNotes(Loop.FinalMessages) = 1, Format('one note in a 9-read turn at K=4 (got %d)',
        [CountNotes(Loop.FinalMessages)]));
  At := 0;
  for i := 0 to High(Loop.FinalMessages) do
    if (Loop.FinalMessages[i].Role = mrTool) and
       (Pos('read-only calls in a row', Loop.FinalMessages[i].Content) > 0) then
      At := i;
  Check((At > 0) and (Pos('k line 4', Loop.FinalMessages[At].Content) > 0)
        and (Pos('made 4 read-only', Loop.FinalMessages[At].Content) > 0),
        'it is on the 4th read''s result, after its text');
  RunStreak(pmBuild, 4, 7, 3, Loop);
  Check(CountNotes(Loop.FinalMessages) = 1, 'a write resets the run: reads 4-7 make it');
  RunStreak(pmBuild, 4, 6, 3, Loop);
  Check(CountNotes(Loop.FinalMessages) = 0, 'a write at 3 of 6: no run of 4, no note');
  RunStreak(pmPlan, 4, 9, 0, Loop);
  Check(CountNotes(Loop.FinalMessages) = 0, 'plan mode: no note');
  RunStreak(pmBuild, -1, 9, 0, Loop);
  Check(CountNotes(Loop.FinalMessages) = 0, 'ReadStreakNudgeAfter < 0: off');
  SetReadStreakNudgeDefault(0);
  RunStreak(pmBuild, 0, 12, 0, Loop);
  Check(CountNotes(Loop.FinalMessages) = 0, 'read_streak_nudge 0 in config: off');
  SetReadStreakNudgeDefault(10);
  RunStreak(pmBuild, 0, 12, 0, Loop);
  Check(CountNotes(Loop.FinalMessages) = 1, 'the default, 10, fires in a 12-read turn');
  RunStreak(pmBuild, 0, 9, 0, Loop);
  Check(CountNotes(Loop.FinalMessages) = 0, 'and not in a 9-read one');
end;

procedure TestSkipSwitch;
var
  P: TScripted;
  Reg: TToolRegistry;
  Cfg: TToolLoopConfig;
  Msgs: TMessageArray;
  Loop: TToolLoopResult;
  R1, R2: TToolCall;
  F: string;
  Pass: Integer;
begin
  WriteLn('RunToolLoop: switching the repeat-read skip off');
  F := WsFile('twice.txt');
  WriteFileText(F, Lines(10, 't'));
  for Pass := 1 to 2 do
  begin
    Reg := TToolRegistry.Create;
    try
      RegisterFSTools(Reg, True);
      P := TScripted.Create;
      Cfg := BaseCfg(P, Reg);
      if Pass = 1 then Cfg.DisableRepeatReadSkip := True
      else SetRepeatReadSkipEnabled(False);
      R1 := MkCall('read_file', '{"path":' + J(F) + '}');
      R2 := MkCall('read_file', '{"path":' + J(F) + '}');
      P.AddToolRound([R1]);
      P.AddToolRound([R2]);
      P.AddStop('done');
      SetLength(Msgs, 1);
      Msgs[0] := MakeMessage(mrUser, 'read twice');
      RunToolLoop(Cfg, Msgs, Loop);
      if Pass = 1 then
        Check(Pos('t line 10', ResultOf(Loop.FinalMessages, R2.Id)) > 0,
              'DisableRepeatReadSkip: the second read gets the text')
      else
        Check(Pos('t line 10', ResultOf(Loop.FinalMessages, R2.Id)) > 0,
              'repeat_read_skip false in config: the second read gets the text');
    finally
      Reg.Free;
    end;
  end;
  SetRepeatReadSkipEnabled(True);
end;

procedure TestConfigRoundTrip;
var
  C, D: TConfig;
begin
  WriteLn('config keys');
  C := TConfig.Create;
  D := TConfig.Create;
  try
    Check(C.RepeatReadSkip and (C.ReadStreakNudge = 10), 'defaults: on, 10');
    Check((Pos('repeat_read_skip', C.ToJSON) = 0) and (Pos('read_streak_nudge', C.ToJSON) = 0),
          'defaults are not written');
    C.RepeatReadSkip := False;
    C.ReadStreakNudge := 6;
    SetLength(C.Sandbox.ProtectedPaths, 2);
    C.Sandbox.ProtectedPaths[0] := 'tests/p1_test.php';
    C.Sandbox.ProtectedPaths[1] := '*.lock';
    D.FromJSON(C.ToJSON);
    Check((not D.RepeatReadSkip) and (D.ReadStreakNudge = 6), 'repeat_read_skip and read_streak_nudge round-trip');
    Check((Length(D.Sandbox.ProtectedPaths) = 2) and (D.Sandbox.ProtectedPaths[1] = '*.lock'),
          'sandbox.protected_paths round-trips');
  finally
    C.Free;
    D.Free;
  end;
end;

var
  Pol: TSandboxPolicy;
begin
  WsDir := ExcludeTrailingPathDelimiter(ExpandFileName(
    IncludeTrailingPathDelimiter(GetTempDir) + 'pcreadtrack' + IntToStr(GetProcessID)));
  ForceDirectories(WsDir);
  Pol := Default(TSandboxPolicy);
  Pol.RestrictToWorkspace := False;
  ConfigureSandbox(Pol, WsDir);

  TestSpans;
  TestReviewFixes;
  TestShellReadOnly;
  TestGlobs;
  TestProtectedWrites;
  TestLoop;
  TestStaleReadKeptLive;
  TestStreak;
  TestSkipSwitch;
  TestConfigRoundTrip;

  DeleteFile(WsFile('spans.txt')); DeleteFile(WsFile('wrote.txt'));
  DeleteFile(WsFile('loop.php')); DeleteFile(WsFile('seen.txt'));
  DeleteFile(WsFile('stale.php')); DeleteFile(WsFile('streak.txt'));
  DeleteFile(WsFile('out.txt')); DeleteFile(WsFile('twice.txt'));
  DeleteFile(WsFile('tests' + PathDelim + 'p1_test.php'));
  DeleteFile(WsFile('tests' + PathDelim + 'p3_test.php'));
  RemoveDir(WsFile('tests'));
  RemoveDir(WsDir);
  if Failures > 0 then
  begin
    WriteLn(Format('%d FAILED', [Failures]));
    Halt(1);
  end;
  WriteLn('PASS');
end.
