program utf8_slice_tests;
(*
  Half a character must never reach a model request.

  A real run: the model called tool_output_get {handle: tc000001,
  offset: 1900, len: 13000}; the slice ended after the bytes E2 89 of
  `≤` (E2 89 A4), Anthropic answered 400 "The request body is not valid
  JSON: invalid unicode code point" and the tool loop stopped the turn.

  Pins:
    - PasClaw.Utils: Utf8CharStart, Utf8SafeTail, Utf8Scrub (U+FFFD for
      every ill-formed sequence, well-formed text untouched);
    - tool_output_get slices start and end on character boundaries, say
      which offset they used and the next one, and paging through a body
      by the reported next offsets gives back every byte exactly once;
    - the truncation notice's head and tail are whole characters;
    - every provider's request encoder (Anthropic, OpenAI, Gemini, Relay)
      sends valid UTF-8 when a message or tool result holds a broken
      character -- the byte becomes U+FFFD, the rest of the text stays.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils,
  PasClaw.Utils,
  PasClaw.Tools.OutputCache,
  PasClaw.Providers.Types,
  PasClaw.Providers.Anthropic,
  PasClaw.Providers.OpenAI,
  PasClaw.Providers.Gemini,
  PasClaw.Providers.Relay;

var
  Failures: Integer = 0;
  Checks:   Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  Inc(Checks);
  if not Cond then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Msg);
  end;
end;

function B(const S: string): string;
{ The bytes, tagged UTF-8 like text that came from a tool. }
begin
  Result := S;
  UniqueString(Result);
  if Result <> '' then SetCodePage(RawByteString(Result), CP_UTF8, False);
end;

function Bytes_(const A: array of Byte): string;
var
  i: Integer;
begin
  SetLength(Result, Length(A));
  for i := 0 to High(A) do Result[i + 1] := Chr(A[i]);
end;

function ValidUtf8(const S: string): Boolean;
var
  Bytes: TBytes;
begin
  SetLength(Bytes, Length(S));
  if Length(S) > 0 then Move(S[1], Bytes[0], Length(S));
  Result := BytesAreValidUTF8(Bytes);
end;

var
  { Built from byte values at run time, so no source code page can turn
    them into something else. }
  LE, FFFD, EMOJI, CUT: string;   { ≤, U+FFFD, a 4-byte emoji, ≤ without its last byte }

procedure TestCharStart;
var
  S: string;
begin
  S := B('a' + LE + 'b');      { a=1, E2=2, 89=3, A4=4, b=5 }
  Check(Utf8CharStart(S, 1) = 1, 'char start: ASCII is its own start');
  Check(Utf8CharStart(S, 2) = 2, 'char start: a lead byte is its own start');
  Check(Utf8CharStart(S, 3) = 2, 'char start: 2nd byte of ≤ backs to its lead');
  Check(Utf8CharStart(S, 4) = 2, 'char start: 3rd byte of ≤ backs to its lead');
  Check(Utf8CharStart(S, 5) = 5, 'char start: byte after ≤ is a boundary');
  Check(Utf8CharStart(S, 6) = 6, 'char start: past the end is the end');
  Check(Utf8CharStart(S, 0) = 1, 'char start: before the start is 1');
  S := B('ab' + Bytes_([$89, $A4]) + 'c');   { stray continuation bytes after ASCII }
  Check(Utf8CharStart(S, 4) = 4, 'char start: a stray continuation byte does not walk into ASCII');
  S := B(EMOJI);
  Check(Utf8CharStart(S, 4) = 1, 'char start: 4th byte of a 4-byte char backs 3');
end;

procedure TestSafeTail;
var
  S: string;
begin
  S := B('xy' + LE + 'z');      { 6 bytes }
  Check(Utf8SafeTail(S, 2) = 'z', 'tail: 2 bytes into ≤ moves past it');
  Check(Utf8SafeTail(S, 4) = B(LE + 'z'), 'tail: a cut on the lead keeps the whole ≤');
  Check(Utf8SafeTail(S, 100) = S, 'tail: longer than S is S');
  Check(Utf8SafeTail(S, 0) = '', 'tail: zero is empty');
end;

procedure TestScrub;
var
  S, R: string;
begin
  S := B('ok ' + LE + ' ' + EMOJI + ' done');
  R := Utf8Scrub(S);
  Check(R = S, 'scrub: well-formed text is unchanged');

  R := Utf8Scrub(B('x ' + CUT));
  Check(R = B('x ' + FFFD), 'scrub: a cut ≤ at the end is one U+FFFD');
  Check(ValidUtf8(R), 'scrub: result is valid UTF-8 (cut at end)');

  R := Utf8Scrub(B(CUT + 'abc'));
  Check(R = B(FFFD + 'abc'), 'scrub: a cut ≤ before ASCII is one U+FFFD and the ASCII stays');

  R := Utf8Scrub(B('a' + Bytes_([$A4]) + 'b'));
  Check(R = B('a' + FFFD + 'b'), 'scrub: a stray continuation byte is one U+FFFD');

  R := Utf8Scrub(B(Bytes_([$C0, $AF])));
  Check(ValidUtf8(R) and (Pos(Chr($C0), R) = 0), 'scrub: overlong C0 AF is replaced');

  R := Utf8Scrub(B(Bytes_([$ED, $A0, $80])));
  Check(ValidUtf8(R), 'scrub: an encoded surrogate is replaced');

  R := Utf8Scrub(B(Bytes_([$F4, $90, $80, $80])));
  Check(ValidUtf8(R), 'scrub: past U+10FFFF is replaced');

  R := Utf8Scrub(B(Bytes_([$FF]) + LE));
  Check(R = B(FFFD + LE), 'scrub: a bad byte before a good ≤ keeps the ≤');
  Check(Utf8Scrub('') = '', 'scrub: empty stays empty');
end;

function HandleOf(const Notice: string): string;
var
  P: Integer;
begin
  P := Pos('handle=', Notice);
  Result := Copy(Notice, P + Length('handle='), MaxInt);
  Result := Copy(Result, 1, Pos(']', Result) - 1);
end;

procedure TestStashSlice;
var
  Body, Notice, Handle, Bytes, Err, Joined, Shown: string;
  Trunc: Boolean;
  Start, Next, Total, Off, i: Integer;
begin
  ClearOutputCache;
  { 1900 ASCII bytes, then a run of ≤ (3 bytes each). Offset 1900+1 is
    the second byte of the first ≤, and a len of 13000 ends mid-≤. }
  Body := B(StringOfChar('x', 1900));
  for i := 1 to 6000 do Body := Body + B(LE);
  Notice := StashAndMaybeTruncate(Body, 4096, Trunc);
  Check(Trunc, 'stash: body over the cap is stashed');
  Check(ValidUtf8(Notice), 'stash: the truncation notice (head + tail) is valid UTF-8');
  Handle := HandleOf(Notice);

  { The run's own call: offset 1900 is the lead of the first ≤ here, so
    use 1901 (inside it) and a len that ends inside a ≤. }
  Check(FetchStashedOutput(Handle, 1901, 13000, Bytes, Start, Next, Total, Err),
        'slice: fetch succeeds');
  Check(Start = 1900, 'slice: a start inside ≤ moves back to its lead (got ' + IntToStr(Start) + ')');
  Check(ValidUtf8(Bytes), 'slice: bytes are valid UTF-8');
  Check((Next - Start) = Length(Bytes), 'slice: next = start + length');
  Check(Next <= 1901 + 13000, 'slice: never longer than asked past the asked end');
  Check((Next - 1900) mod 3 = 0, 'slice: ends on a ≤ boundary');
  Check(Total = Length(Body), 'slice: total is the body length');

  Shown := FormatStashSlice(Handle, Bytes, 1901, Start, Next, Total);
  Check(Pos('offset 1901 moved to 1900', Shown) > 0, 'shown: says the offset moved');
  Check(Pos('next offset=' + IntToStr(Next), Shown) > 0, 'shown: names the next offset');
  Check(ValidUtf8(Shown), 'shown: valid UTF-8');

  { len smaller than the character at the start: one whole ≤, not nothing }
  Check(FetchStashedOutput(Handle, 1901, 1, Bytes, Start, Next, Total, Err), 'tiny: fetch succeeds');
  Check(Bytes = B(LE), 'tiny: a len inside one character gives that character');

  { paging by the reported next offset reproduces the body exactly }
  Joined := '';
  Off := 0;
  i := 0;
  while Off < Length(Body) do
  begin
    Check(FetchStashedOutput(Handle, Off, 1000, Bytes, Start, Next, Total, Err), 'page: fetch');
    Check(Start = Off, 'page: a reported next offset is used as is');
    Check(ValidUtf8(Bytes), 'page: every page is valid UTF-8');
    Joined := Joined + Bytes;
    if Next <= Off then Break;
    Off := Next;
    Inc(i);
    if i > 100 then Break;
  end;
  Check(Joined = Body, 'page: pages joined give the body back byte for byte');

  { the last page says it is the end; a whole-body fetch has no note }
  Check(FetchStashedOutput(Handle, Length(Body) - 10, -1, Bytes, Start, Next, Total, Err), 'end: fetch');
  Check(Pos('end of output', FormatStashSlice(Handle, Bytes, Length(Body) - 10, Start, Next, Total)) > 0,
        'end: last slice says end of output');
  Check(FetchStashedOutput(Handle, 0, -1, Bytes, Start, Next, Total, Err), 'whole: fetch');
  Check(FormatStashSlice(Handle, Bytes, 0, Start, Next, Total) = Body, 'whole: no note on the whole body');
end;

procedure TestStashHeadTail;
var
  Body, Notice: string;
  Trunc: Boolean;
  i: Integer;
begin
  ClearOutputCache;
  Body := '';
  for i := 1 to 3000 do Body := Body + B(LE);      { 9000 bytes, cuts land mid-char }
  Notice := StashAndMaybeTruncate(Body, 2000, Trunc, 1001, 500);
  Check(Trunc, 'head/tail: truncated');
  Check(ValidUtf8(Notice), 'head/tail: head 1001 / tail 500 bytes into ≤s stay whole characters');
end;

function BadMessages: TMessageArray;
begin
  SetLength(Result, 3);
  Result[0] := MakeMessage(mrUser, B('read it ' + LE));
  Result[1] := MakeMessage(mrAssistant, '');
  SetLength(Result[1].ToolCalls, 1);
  Result[1].ToolCalls[0].Id := 'call_1';
  Result[1].ToolCalls[0].Kind := 'function';
  Result[1].ToolCalls[0].Func.Name := 'tool_output_get';
  Result[1].ToolCalls[0].Func.Arguments := '{"handle":"tc000001","offset":1900,"len":13000}';
  Result[2] := MakeMessage(mrTool, B('a <= b written a ' + LE + ' b, then cut ' + CUT));
  Result[2].ToolCallId := 'call_1';
  Result[2].Name := 'tool_output_get';
end;

procedure CheckBody(const Who, Body: string);
begin
  Check(Body <> '', Who + ': body built');
  Check(ValidUtf8(Body), Who + ': request body is valid UTF-8');
  Check(Pos(B(FFFD), Body) > 0, Who + ': the cut character became U+FFFD');
  Check(Pos(B('written a ' + LE + ' b'), Body) > 0, Who + ': the whole ≤ before it is kept');
end;

procedure TestProviders;
var
  Msgs: TMessageArray;
  NoTools: TToolDefinitionArray;
  Opts: TChatOptions;
begin
  Msgs := BadMessages;
  SetLength(NoTools, 0);
  Opts := DefaultChatOptions;
  CheckBody('anthropic', PasClaw.Providers.Anthropic.BuildRequest(Msgs, NoTools,
            'claude-opus-4-7', Opts, NoAnthropicServerTools));
  CheckBody('openai', BuildOAIRequest(Msgs, NoTools, 'gpt-4o', Opts, NoOpenAIServerTools));
  CheckBody('gemini', PasClaw.Providers.Gemini.BuildRequest(Msgs, NoTools,
            'gemini-2.5-flash', Opts));
  CheckBody('relay', BuildRelayRequestBody(Msgs, NoTools, 'any', Opts, 'req-1'));
end;

begin
  LE    := Bytes_([$E2, $89, $A4]);
  FFFD  := Bytes_([$EF, $BF, $BD]);
  EMOJI := Bytes_([$F0, $9F, $98, $80]);
  CUT   := Bytes_([$E2, $89]);
  TestCharStart;
  TestSafeTail;
  TestScrub;
  TestStashSlice;
  TestStashHeadTail;
  TestProviders;
  WriteLn(Format('utf8_slice_tests: %d checks, %d failures', [Checks, Failures]));
  if Failures > 0 then Halt(1);
  WriteLn('OK');
end.
