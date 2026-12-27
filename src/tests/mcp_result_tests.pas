program mcp_result_tests;
(*
  Pins PasClaw.MCP.Result.ParseToolCallResult -- the shared parse both MCP
  clients now use. The point of the refactor: the raw `result` object survives
  as ResultJSON (structuredContent / image URLs / non-text blocks), which the
  old text-only flattening dropped, so a workflow can chain one tool's output
  into the next. A text-only result's text stays byte-identical; each other
  block adds a line saying what it was; an isError result is an error. And
  CapToolResultBlobs, which bounds what the gateway's /mcp passes on.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  SysUtils,
  PasClaw.MCP.Result;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Why: string);
begin
  if not Cond then begin WriteLn('FAIL: ', Why); Inc(Failures); end;
end;

procedure TestTextOnly;
var Text, JSON, Err: string; Ok: Boolean;
begin
  Ok := ParseToolCallResult(
    '{"jsonrpc":"2.0","id":1,"result":{"content":[' +
    '{"type":"text","text":"line one"},{"type":"text","text":"line two"}]}}',
    Text, JSON, Err);
  Check(Ok, 'text-only: succeeds');
  Check(Pos('line one', Text) > 0, 'text-only: first block kept');
  Check(Pos('line two', Text) > 0, 'text-only: second block kept');
  Check(Pos('content', JSON) > 0, 'text-only: ResultJSON is the whole result object');
  Check(Err = '', 'text-only: no error');
end;

procedure TestStructuredSurvives;
{ The core win: an image URL that lives ONLY in structuredContent / a non-text
  block must reach the caller via ResultJSON even though ResultText is empty. }
var Text, JSON, Err: string; Ok: Boolean;
begin
  Ok := ParseToolCallResult(
    '{"jsonrpc":"2.0","id":1,"result":{' +
    '"content":[{"type":"image","url":"https://x/out.png"}],' +
    '"structuredContent":{"output":["https://x/final.png"]}}}',
    Text, JSON, Err);
  Check(Ok, 'structured: succeeds even with no text block');
  Check(Text = '[image: https://x/out.png]', 'structured: an image block is named in the text: ' + Text);
  Check(Pos('structuredContent', JSON) > 0, 'structured: structuredContent survives in ResultJSON');
  Check(Pos('https://x/final.png', JSON) > 0, 'structured: output URL survives');
  Check(Pos('https://x/out.png', JSON) > 0, 'structured: image-block URL survives');
end;

procedure TestJsonRpcError;
var Text, JSON, Err: string; Ok: Boolean;
begin
  Ok := ParseToolCallResult(
    '{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"nope"}}',
    Text, JSON, Err);
  Check(not Ok, 'jsonrpc-error: returns False');
  Check(Err <> '', 'jsonrpc-error: sets ErrMsg');
end;

procedure TestIsErrorNoText;
var Text, JSON, Err: string; Ok: Boolean;
begin
  Ok := ParseToolCallResult(
    '{"jsonrpc":"2.0","id":1,"result":{"content":[],"isError":true}}',
    Text, JSON, Err);
  Check(not Ok, 'isError-no-text: returns False');
  Check(Err <> '', 'isError-no-text: sets ErrMsg');
end;

procedure TestUnparseable;
var Text, JSON, Err: string; Ok: Boolean;
begin
  Ok := ParseToolCallResult('not json at all', Text, JSON, Err);
  Check(not Ok, 'unparseable: returns False');
  Check(Err <> '', 'unparseable: sets ErrMsg');
end;

const
  PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNg+M/AAAADAQEAnBjSsAAAAABJRU5ErkJggg==';

procedure TestEveryBlockNamed;
{ What the model reads of a result with a block of every kind: each text as
  it came, then a line per other block, in order. }
var Text, JSON, Err: string; Ok: Boolean;
begin
  Ok := ParseToolCallResult(
    '{"jsonrpc":"2.0","id":1,"result":{"content":[' +
    '{"type":"text","text":"Found 2"},' +
    '{"type":"image","data":"' + PNG + '","mimeType":"image/png"},' +
    '{"type":"audio","data":"AAAA","mimeType":"audio/wav"},' +
    '{"type":"resource","resource":{"uri":"file:///notes.txt","mimeType":"text/plain","text":"the notes"}},' +
    '{"type":"resource","resource":{"uri":"file:///a.bin","mimeType":"application/octet-stream","blob":"AAAAAAAA"}},' +
    '{"type":"resource_link","uri":"https://example.com/item/1","name":"item 1","description":"the first item"}]}}',
    Text, JSON, Err);
  Check(Ok, 'every block: succeeds');
  Check(Text = 'Found 2' + sLineBreak +
               '[image: image/png, 72 bytes; not shown as text]' + sLineBreak +
               '[audio: audio/wav, 3 bytes; not shown as text]' + sLineBreak +
               '[resource: file:///notes.txt]' + sLineBreak + 'the notes' + sLineBreak +
               '[resource: file:///a.bin, application/octet-stream, 6 bytes; not shown as text]' + sLineBreak +
               '[link: item 1 https://example.com/item/1] the first item',
        'every block: each named in order: [' + StringReplace(Text, sLineBreak, '|', [rfReplaceAll]) + ']');
  Check(Pos(PNG, JSON) > 0, 'every block: the image data is in ResultJSON');
end;

procedure TestIsErrorWithText;
{ A tool's own error with text: the error, its text the message -- not an
  answer like any other. }
var Text, JSON, Err: string; Ok: Boolean;
begin
  Ok := ParseToolCallResult(
    '{"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"the backend is down"}]}}',
    Text, JSON, Err);
  Check(not Ok, 'isError-with-text: returns False');
  Check(Err = 'the backend is down', 'isError-with-text: its text is the error: ' + Err);
  Check(Pos('"isError"', JSON) > 0, 'isError-with-text: ResultJSON keeps it');
  Ok := ParseToolCallResultObject('{"isError":true,"content":[{"type":"text","text":"nope"}]}', Text, Err);
  Check((not Ok) and (Err = 'nope'), 'isError-with-text: the bare result object too');
end;

procedure TestSizeText;
begin
  Check(MCPSizeText(68) = '68 bytes', 'size: bytes');
  Check(MCPSizeText(3174) = '3.1 KB', 'size: KB ' + MCPSizeText(3174));
  Check(MCPSizeText(6 * 1024 * 1024 + 1000) = '6.0 MB', 'size: MB ' + MCPSizeText(6 * 1024 * 1024 + 1000));
end;

function Blob(N: Integer): string;
begin
  Result := StringOfChar('A', N);
end;

procedure TestCapUnderIsUnchanged;
var R, Big: string;
begin
  R := '{"content":[{"type":"image","data":"' + PNG + '","mimeType":"image/png"}],"isError":false}';
  Check(CapToolResultBlobs(R, 100, 1000) = R, 'cap: a small result comes back as it was');
  { long text is never cut, and no blob is over: unchanged }
  Big := '{"content":[{"type":"text","text":"' + Blob(5000) + '"}]}';
  Check(CapToolResultBlobs(Big, 100, 1000) = Big, 'cap: text is never cut');
  Check(CapToolResultBlobs('not json' + Blob(500), 100, 1000) = 'not json' + Blob(500), 'cap: not an object -> as it came');
end;

procedure TestCapOverBlock;
var R, Out: string;
begin
  R := '{"content":[{"type":"text","text":"before"},' +
       '{"type":"image","data":"' + Blob(400) + '","mimeType":"image/png"},' +
       '{"type":"resource","resource":{"uri":"file:///big.bin","mimeType":"application/zip","blob":"' + Blob(400) + '"}},' +
       '{"type":"resource_link","uri":"https://example.com/x","name":"x"}],' +
       '"structuredContent":{"n":1},"isError":true}';
  Out := CapToolResultBlobs(R, 200, 100000);
  Check(Pos(Blob(400), Out) = 0, 'cap: an over-size block''s data is left out');
  Check(Pos('"before"', Out) > 0, 'cap: the text before it stays');
  Check(Pos('[image (image/png, 300 bytes) left out: larger than the 150 bytes this route passes on for one block]', Out) > 0,
        'cap: the image says what was left out and why: ' + Copy(Out, 1, 600));
  Check(Pos('[resource file:///big.bin (application/zip, 300 bytes) left out', Out) > 0, 'cap: the resource too, by its URI');
  Check(Pos('pasclaw/omitted', Out) > 0, 'cap: _meta names what was left out');
  Check(Pos('https://example.com/x', Out) > 0, 'cap: the resource link stays');
  Check(Pos('structuredContent', Out) > 0, 'cap: structuredContent stays');
  Check(Pos('"isError"', Out) > 0, 'cap: isError stays');
  Check(Pos('"before"', Out) < Pos('left out', Out), 'cap: blocks keep their order');
end;

procedure TestCapOverTotal;
var R, Out: string;
begin
  { three of 150 under a total of 400: the first two pass, the third does not }
  R := '{"content":[{"type":"image","data":"' + Blob(150) + 'B","mimeType":"image/png"},' +
       '{"type":"image","data":"' + Blob(150) + 'C","mimeType":"image/png"},' +
       '{"type":"image","data":"' + Blob(150) + 'D","mimeType":"image/png"}]}';
  Out := CapToolResultBlobs(R, 200, 400);
  Check((Pos(Blob(150) + 'B', Out) > 0) and (Pos(Blob(150) + 'C', Out) > 0), 'cap total: the first two pass');
  Check(Pos(Blob(150) + 'D', Out) = 0, 'cap total: the third is left out');
  Check(Pos('past the 300 bytes this route passes on for one result', Out) > 0, 'cap total: and says why: ' + Copy(Out, 1, 900));
end;

begin
  TestTextOnly;
  TestStructuredSurvives;
  TestJsonRpcError;
  TestIsErrorNoText;
  TestUnparseable;
  TestEveryBlockNamed;
  TestIsErrorWithText;
  TestSizeText;
  TestCapUnderIsUnchanged;
  TestCapOverBlock;
  TestCapOverTotal;

  if Failures = 0 then WriteLn('mcp_result_tests: OK')
  else begin WriteLn('mcp_result_tests: ', Failures, ' failure(s)'); Halt(1); end;
end.
