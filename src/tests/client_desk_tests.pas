(*
  client_desk_tests -- the parts of the FMX desktop that are not FMX
  (PasClaw.Client.Desk).

  Tool lines in a chat: the live view, the settled reply and a reopened
  conversation all show the gateway's one short line per call and per
  result, and never a call's arguments as JSON. Where a remembered window
  goes on the desktop there is now. Esc pressed twice.

  Each check was verified to fail with the code it tests taken out.
*)
program client_desk_tests;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  SysUtils, Classes,
  PasClaw.Client.Desk;

const
  { the gateway's glyphs, as its lines carry them (UTF-8 here) }
  GCall = #$E2#$8F#$BA;
  GRes  = #$E2#$8E#$BF;
  GErr  = #$E2#$9C#$97;

var
  Failures: Integer = 0;

procedure Fail(const Msg: string);
begin
  Inc(Failures);
  WriteLn('  FAIL: ', Msg);
end;

procedure Eq(const Got, Want, What: string);
begin
  if Got <> Want then
    Fail(What + ': got "' + Got + '", want "' + Want + '"');
end;

procedure EqInt(Got, Want: Integer; const What: string);
begin
  if Got <> Want then
    Fail(Format('%s: got %d, want %d', [What, Got, Want]));
end;

procedure Yes(Cond: Boolean; const What: string);
begin
  if not Cond then Fail(What);
end;

function Show(const P: TDeskParts): string;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to High(P) do
  begin
    if I > 0 then Result := Result + ' | ';
    Result := Result + P[I].Role + ':' + P[I].Text;
  end;
end;

procedure TestToolLine;
var
  K: TDeskLineKind;
begin
  Eq(DeskToolLine(GCall + ' write_file(notes/todo.md)', K), '* write_file(notes/todo.md)', 'a call');
  Yes(K = dlTool, 'a call is a tool line');
  Eq(DeskToolLine('  ' + GRes + ' wrote 79 bytes to workspace/notes/todo.md', K),
     '  wrote 79 bytes to workspace/notes/todo.md', 'a result, under its call');
  Yes(K = dlTool, 'a result is a tool line');
  Eq(DeskToolLine('  ' + GRes + ' ' + GErr + ' no such file', K), '  ! no such file', 'a failure');
  Yes(K = dlToolErr, 'a failure is an error line');
  Eq(DeskToolLine('  an ordinary line  ', K), '  an ordinary line  ', 'any other line is left alone');
  Yes(K = dlText, 'and is text');
  Eq(DeskToolLine('', K), '', 'an empty line');
  Yes(K = dlText, 'an empty line is text');
  { a glyph in the middle of a sentence is the model's own }
  Eq(DeskToolLine('press ' + GCall + ' to record', K), 'press ' + GCall + ' to record', 'a glyph mid-line');
  Yes(K = dlText, 'a glyph mid-line is text');
end;

procedure TestLive;
begin
  Eq(DeskLiveText('Hello there'), 'Hello there', 'words pass through');
  Eq(DeskLiveText(''), '', 'nothing');
  Eq(DeskLiveText(' two  spaces'#10), ' two  spaces'#10, 'spacing and line ends are kept');
  { the gateway's two pieces, exactly as NoteToolCall and NoteToolResult write them }
  Eq(DeskLiveText(#10 + GCall + ' list_dir(notes)' + #10), #10'  * list_dir(notes)'#10, 'a call, live');
  Eq(DeskLiveText('  ' + GRes + ' - todo.md 79' + #10), '    - todo.md 79'#10, 'a result, live');
  Eq(DeskLiveText('  ' + GRes + ' ' + GErr + ' refused' + #10), '    ! refused'#10, 'a failure, live');
  Eq(DeskLiveText('done.'#10 + GCall + ' a(b)'#10'  ' + GRes + ' ok'#10'next'),
     'done.'#10'  * a(b)'#10'    ok'#10'next', 'tool lines among words');
  Yes(Pos('{', DeskLiveText(#10 + GCall + ' write_file(notes/todo.md)' + #10)) = 0, 'no JSON in a live call');
end;

procedure TestReply;
var
  P: TDeskParts;
begin
  P := DeskReplyParts('Looking.'#10#10 + GCall + ' list_dir(notes)'#10'  ' + GRes + ' - todo.md 79'#10 +
                      GCall + ' read_file(x)'#10'  ' + GRes + ' ' + GErr + ' no such file'#10#10 +
                      'It has **one** file.'#10'And that is all.');
  Eq(Show(P), 'assistant:Looking. | tool:* list_dir(notes) | tool:  - todo.md 79 | ' +
              'tool:* read_file(x) | toolerr:  ! no such file | ' +
              'assistant:It has **one** file.'#10'And that is all.', 'a reply in order');
  EqInt(Length(DeskReplyParts('')), 0, 'an empty reply has no parts');
  EqInt(Length(DeskReplyParts(#10#10'  '#10)), 0, 'a blank reply has no parts');
  P := DeskReplyParts('just words');
  Eq(Show(P), 'assistant:just words', 'a reply with no tools is one part');
  P := DeskReplyParts(#10 + GCall + ' a()'#10);
  Eq(Show(P), 'tool:* a()', 'a reply of one call has no empty text around it');
  { a stopped turn: the call with no result yet }
  P := DeskReplyParts('On it.'#10 + GCall + ' shell_exec(make)');
  Eq(Show(P), 'assistant:On it. | tool:* shell_exec(make)', 'a call with no result');
end;

procedure TestHistory;
const
  Hist =
    '[{"role":"system","content":"be brief"},' +
    '{"role":"user","content":"tidy my notes"},' +
    '{"role":"assistant","content":"","tool_calls":[{"id":"t0","name":"write_file",' +
      '"args":"{\"path\": \"notes/todo.md\", \"content\": \"# Todo\\n\\n- buy milk\\n\"}",' +
      '"line":"\u23fa write_file(notes/todo.md)"}]},' +
    '{"role":"tool","content":"wrote 79 bytes to /home/x/workspace/notes/todo.md","tool_call_id":"t0",' +
      '"line":"  \u23bf wrote 79 bytes to workspace/notes/todo.md"},' +
    '{"role":"assistant","content":"Reading it back.","tool_calls":[' +
      '{"id":"t1","name":"read_file","args":"{\"path\": \"gone.md\"}","line":"\u23fa read_file(gone.md)"},' +
      '{"id":"t2","name":"list_dir","args":"{\"path\": \"notes\", \"depth\": 2}"}]},' +
    '{"role":"tool","content":"ERROR: no such file","tool_call_id":"t1","line":"  \u23bf \u2717 no such file"},' +
    '{"role":"tool","content":"- todo.md  79\n- old.md  12\n","tool_call_id":"t2"},' +
    '{"role":"assistant","content":"Done: one file."}]';
var
  P: TDeskParts;
  S: string;
  I: Integer;
begin
  P := DeskHistoryParts(Hist);
  S := Show(P);
  Eq(S, 'user:tidy my notes | tool:* write_file(notes/todo.md) | ' +
        'tool:  wrote 79 bytes to workspace/notes/todo.md | ' +
        'assistant:Reading it back. | tool:* read_file(gone.md) | ' +
        'tool:* list_dir(path=notes, depth=2) | toolerr:  ! no such file | ' +
        'tool:  - todo.md 79 - old.md 12 | assistant:Done: one file.', 'a stored conversation');
  for I := 0 to High(P) do
    if (P[I].Role = 'tool') or (P[I].Role = 'toolerr') then
      Yes((Pos('{', P[I].Text) = 0) and (Pos('"', P[I].Text) = 0),
          'no JSON in a stored tool line: ' + P[I].Text);
  Yes(Pos('buy milk', S) = 0, 'a call''s content is not in the transcript');
  EqInt(Length(DeskHistoryParts('')), 0, 'nothing stored');
  EqInt(Length(DeskHistoryParts('[]')), 0, 'an empty conversation');
  EqInt(Length(DeskHistoryParts('not json')), 0, 'not JSON is no conversation, not an exception');
  EqInt(Length(DeskHistoryParts('{"role":"user"}')), 0, 'not a list');
end;

procedure TestBrief;
var
  S: string;
begin
  Eq(DeskToolCallBrief('read_file', '{"path":"src/a.pas","offset":0,"all":true}'),
     'read_file(path=src/a.pas, offset=0, all=true)', 'short plain values');
  Eq(DeskToolCallBrief('write_file', '{"path":"a.md","content":"line one\nline two"}'),
     'write_file(path=a.md)', 'a many-lined value is left out');
  Eq(DeskToolCallBrief('execute_code', '{"lang":"bash","code":"' + StringOfChar('x', 200) + '"}'),
     'execute_code(lang=bash)', 'a long value is left out');
  Eq(DeskToolCallBrief('t', '{"tags":["a","b"],"opts":{"k":1},"n":3}'), 't(n=3)', 'lists and objects are left out');
  Eq(DeskToolCallBrief('t', '{}'), 't()', 'no arguments');
  Eq(DeskToolCallBrief('t', ''), 't()', 'no arguments at all');
  Eq(DeskToolCallBrief('t', 'not json'), 't()', 'arguments that are not JSON are not shown');
  S := DeskToolCallBrief('t', '{"a":"' + StringOfChar('a', 40) + '","b":"' + StringOfChar('b', 40) +
       '","c":"' + StringOfChar('c', 40) + '","d":"' + StringOfChar('d', 40) + '"}');
  Yes(Length(S) <= 3 + 120, 'at most 120 characters of arguments: ' + IntToStr(Length(S)));
  Yes(Copy(S, Length(S) - 3, 4) = '...)', 'and it says it was cut: ' + S);
end;

procedure TestBox;
var
  B, Area: TDeskBox;

  procedure Is_(const Got: TDeskBox; X, Y, W, H: Integer; const What: string);
  begin
    Eq(DeskBoxToText(Got), DeskBoxToText(DeskBox(X, Y, W, H)), What);
  end;

begin
  Area := DeskBox(0, 0, 1000, 700);
  Is_(DeskClampBox(DeskBox(396, 276, 640, 400), Area, 120, 60), 360, 276, 640, 400,
      'a window hanging off the right edge is moved onto the desktop');
  Is_(DeskClampBox(DeskBox(100, 100, 300, 200), Area, 120, 60), 100, 100, 300, 200,
      'a window that fits stays where it was left');
  Is_(DeskClampBox(DeskBox(2400, 1500, 640, 504), Area, 120, 60), 360, 196, 640, 504,
      'a place saved on a larger desktop comes back on this one');
  Is_(DeskClampBox(DeskBox(-50, -30, 300, 200), Area, 120, 60), 0, 0, 300, 200,
      'off the top left');
  Is_(DeskClampBox(DeskBox(10, 10, 4000, 3000), Area, 120, 60), 0, 0, 1000, 700,
      'larger than the desktop: the desktop''s size');
  Is_(DeskClampBox(DeskBox(10, 10, 5, 5), Area, 120, 60), 10, 10, 120, 60,
      'smaller than a window can be: the least size');
  Is_(DeskClampBox(DeskBox(50, 40, 300, 200), DeskBox(20, 30, 0, 0), 120, 60), 50, 40, 300, 200,
      'a desktop not laid out yet leaves the window alone');
  Is_(DeskClampBox(DeskBox(0, 0, 300, 200), DeskBox(20, 30, 800, 600), 120, 60), 20, 30, 300, 200,
      'the desktop''s own origin counts');
  Is_(DeskClampBox(DeskBox(700, 500, 300, 200), DeskBox(20, 30, 800, 600), 120, 60), 520, 430, 300, 200,
      'and its far edges');

  Eq(DeskBoxToText(DeskBox(396, 276, 640, 504)), '396,276,640,504', 'a box as text');
  Yes(DeskBoxFromText('396,276,640,504', B) and (B.X = 396) and (B.Y = 276) and (B.W = 640) and (B.H = 504),
      'and back');
  Yes(DeskBoxFromText(' -5 , 7,100, 80 ', B) and (B.X = -5) and (B.Y = 7), 'spaces, and a negative place');
  Yes(not DeskBoxFromText('', B), 'nothing is no box');
  Yes(not DeskBoxFromText('1,2,3', B), 'three numbers are no box');
  Yes(not DeskBoxFromText('1,2,3,4,5', B), 'nor five');
  Yes(not DeskBoxFromText('1,2,x,4', B), 'nor a word');
  Yes(not DeskBoxFromText('1,2,0,40', B), 'nor a box with no width');
  Yes(not DeskBoxFromText('1,2,40,-3', B), 'nor one with no height');
end;

procedure TestMoved;
const
  A = '{"v":1,"client":"fmx","windows":[{"fn":"projects","arg":"","x":24,"y":24,"w":300,"h":400},' +
      '{"fn":"app","arg":"todo-2","x":76,"y":76,"w":640,"h":504}]}';
  B = '{"v":1,"client":"fmx","windows":[{"fn":"projects","arg":"","x":24,"y":24,"w":300,"h":400},' +
      '{"fn":"app","arg":"todo-2","x":448,"y":328,"w":640,"h":504}]}';
  C = '{"v":1,"client":"fmx","windows":[{"fn":"projects","arg":"","x":24,"y":24,"w":300,"h":400}]}';
  Empty = '{"v":1,"client":"fmx","windows":[]}';
begin
  Yes(DeskLayoutMoved(B, B, A), 'a window moved and left there');
  Yes(not DeskLayoutMoved(B, A, A), 'a window still on the move is not saved yet');
  Yes(not DeskLayoutMoved(A, A, A), 'nothing moved');
  Yes(not DeskLayoutMoved(C, C, A), 'a window closed is not a move');
  Yes(not DeskLayoutMoved(A, A, C), 'nor one opened');
  Yes(not DeskLayoutMoved(Empty, Empty, A), 'a desktop emptied for a workspace switch is never a move');
  Yes(not DeskLayoutMoved(A, A, ''), 'nothing saved or restored yet: nothing to compare with');
  Yes(not DeskLayoutMoved('', '', A), 'no layout');
  Yes(DeskLayoutMoved(StringReplace(A, '"y":76', '"y":-12', []), StringReplace(A, '"y":76', '"y":-12', []), A),
      'a window dragged above the top edge is a move');
end;

procedure TestEsc;
var
  Last: Cardinal;
begin
  Last := 0;
  Yes(not DeskEscTwice(Last, 5000), 'one press is not two');
  Yes(DeskEscTwice(Last, 5200), 'a second within a second is');
  Yes(not DeskEscTwice(Last, 5300), 'a third starts over: one press again');
  Yes(DeskEscTwice(Last, 5900), 'and a fourth makes two');
  Last := 0;
  Yes(not DeskEscTwice(Last, 1000), 'first');
  Yes(not DeskEscTwice(Last, 2000), 'a second a whole second later is a first again');
  Yes(DeskEscTwice(Last, 2999), 'just inside a second');
  Last := 0;
  Yes(not DeskEscTwice(Last, 0), 'a press on tick 0 counts as a press');
  Yes(DeskEscTwice(Last, 400), 'so the next one makes two');
  { the tick wraps after 49 days }
  Last := 0;
  Yes(not DeskEscTwice(Last, High(Cardinal) - 100), 'before the wrap');
  Yes(DeskEscTwice(Last, 200), 'across the wrap');
end;

begin
  WriteLn('client_desk_tests');
  TestToolLine;
  TestLive;
  TestReply;
  TestHistory;
  TestBrief;
  TestBox;
  TestMoved;
  TestEsc;
  if Failures = 0 then
    WriteLn('client_desk_tests: all passed')
  else
  begin
    WriteLn('client_desk_tests: ', Failures, ' failure(s)');
    Halt(1);
  end;
end.
