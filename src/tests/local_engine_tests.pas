program local_engine_tests;
(*
  The llama.cpp engine of the Local models tab (docs/local-models.md), as
  far as it can be tried without llama.cpp: Free Pascal on Linux builds the
  engine, and a library made of Pascal functions stands in for the DLLs.

    - Gemma 4's conversation written out; which templates get that renderer;
    - thinking: which templates think, the prompt that switches it off, a
      <think> block cut from an answer;
    - a token that ends inside a UTF-8 character held back;
    - the reply filter: stop words (whole, split over pieces, a false
      start), a <think> block that arrives in pieces, white space;
    - the wrong-build check against libraries that do not exist: the right
      one, an older and a newer record layout, another commit, another
      version, names missing, the same size with other defaults;
    - the engine over the stand-in library: which chat format it takes and
      says it took, the prompt it writes, an answer with its counts, a
      second turn that reads only what is new, a model that cannot forget
      part of what it read, stop words, a character split over two tokens,
      the token limit, cancelling while the prompt is read and while the
      answer is made, a prompt longer than the window, a model that does
      not load, the sampler for temperature 0 and above;
    - the thread count chosen for a processor.

  local_model_win_tests.dpr runs the same engine with the real DLLs.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF FPC}{$IFDEF UNIX}
  cthreads,
  {$ENDIF}{$ENDIF}
  SysUtils, Classes,
  PasClaw.Client.LocalModel,
  PasClaw.Client.LocalModel.Host,
  PasClaw.Client.LocalModel.LlamaApi,
  PasClaw.Client.LocalModel.LlamaChat,
  PasClaw.Client.LocalModel.Llama;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Name: string);
begin
  if not Cond then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Name);
  end;
end;

procedure CheckEq(const Got, Want, Name: string); overload;
begin
  if Got <> Want then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Name);
    WriteLn('  got:  ', StringReplace(Got, #10, '\n', [rfReplaceAll]));
    WriteLn('  want: ', StringReplace(Want, #10, '\n', [rfReplaceAll]));
  end;
end;

procedure CheckEq(Got, Want: Integer; const Name: string); overload;
begin
  if Got <> Want then
  begin
    Inc(Failures);
    WriteLn('FAIL: ', Name, ': got ', Got, ', want ', Want);
  end;
end;

(* Bytes as they are, for UTF-8 written out by hand: a literal with #$C3 in
   it would be converted from the system's code page first. *)
function U8(const Bytes: array of Byte): UTF8String;
begin
  SetLength(Result, Length(Bytes));
  if Length(Bytes) > 0 then Move(Bytes[0], Result[1], Length(Bytes));
end;

function Has(const Hay, Needle: string): Boolean;
begin
  Result := Pos(Needle, Hay) > 0;
end;

function Msgs3: TLocalMsgs;
begin
  SetLength(Result, 3);
  Result[0] := LocalMsg('system', '  Be brief. ');
  Result[1] := LocalMsg('user', 'Hi');
  Result[2] := LocalMsg('assistant', 'Hello.');
end;

function Words(const A: array of string): TLocalStrings;
var
  I: Integer;
begin
  SetLength(Result, Length(A));
  for I := 0 to High(A) do Result[I] := A[I];
end;

type
  TPieces = class
    Text: string;       { the pieces, with | between them }
    Count: Integer;
    OnEach: TNotifyEvent;
    procedure Add(const Piece: string);
  end;

procedure TPieces.Add(const Piece: string);
begin
  if Count > 0 then Text := Text + '|';
  Text := Text + Piece;
  Inc(Count);
  if Assigned(OnEach) then OnEach(Self);
end;

{ ---- the text side ---- }

const
  QWEN35_TEMPLATE = '{%- for m in messages %}<|im_start|>{{ m.role }}...<think>...{% endfor %}';
  CHATML_TEMPLATE = '{% for m in messages %}<|im_start|>{{ m.role }}{% endfor %}';
  GEMMA4_TEMPLATE = '{{ bos_token }}{% for m in messages %}<|turn>{{ m.role }}{% endfor %}';
  HARMONY_TEMPLATE = '<|start|>{{ role }}<|channel|>final<|message|>';
  K2_TEMPLATE = '{{- bos_token }}{{- ''<|ifm|im_start|>system\n'' }}<ifm|think>';

procedure TestRenderers;
var
  M, M2: TLocalMsgs;
begin
  CheckEq(RenderGemma4(Msgs3, True),
    '<|turn>system'#10'Be brief.<turn|>'#10'<|turn>user'#10'Hi<turn|>'#10 +
    '<|turn>model'#10'Hello.<turn|>'#10'<|turn>model'#10,
    'Gemma 4: turns, the text trimmed, assistant as model, the reply opened');
  SetLength(M, 1);
  M[0] := LocalMsg('user', 'Hi');
  CheckEq(RenderGemma4(M, False), '<|turn>user'#10'Hi<turn|>'#10, 'Gemma 4: no reply opened when not asked');
  Check(not Has(RenderGemma4(Msgs3, True), '<bos>'), 'Gemma 4: no <bos>, the tokenizer adds it');
  M[0] := LocalMsg('Tool', 'x');
  Check(Has(RenderGemma4(M, False), '<|turn>user'#10), 'Gemma 4: a role it does not know is the user''s');
  SetLength(M, 0);
  CheckEq(RenderGemma4(M, True), '<|turn>model'#10, 'Gemma 4: no messages, just the opened reply');

  CheckEq(RenderK2Horizon(Msgs3, True),
    '<|ifm|im_start|>system'#10'  Be brief. <|ifm|im_end|><|ifm|im_start|>user'#10'Hi<|ifm|im_end|>' +
    '<|ifm|im_start|>assistant'#10'<ifm|think>'#10'</ifm|think>'#10'Hello.<|ifm|im_end|>' +
    '<|ifm|im_start|>assistant'#10'<ifm|think>'#10'</ifm|think>'#10,
    'K2-Horizon: turns with nothing between them, the text as it is, an empty think block on each answer');
  SetLength(M, 2);
  M[0] := LocalMsg('user', 'Hi');
  M[1] := LocalMsg('assistant', #10#10'Hello.'#10);
  CheckEq(RenderK2Horizon(M, False),
    '<|ifm|im_start|>user'#10'Hi<|ifm|im_end|><|ifm|im_start|>assistant'#10'<ifm|think>'#10'</ifm|think>'#10'Hello.'#10'<|ifm|im_end|>',
    'K2-Horizon: line breaks taken off the front of an answer, and no reply opened when not asked');
  M[0] := LocalMsg('tool', 'x');
  Check(Has(RenderK2Horizon(M, False), '<|ifm|im_start|>user'#10'x'), 'K2-Horizon: a role it does not know is the user''s');
  { the prompt of a second turn begins with all of the first and its answer:
    what the model has read is never read again }
  SetLength(M, 1);
  M[0] := LocalMsg('user', 'Hi');
  SetLength(M, 3);
  M[0] := LocalMsg('user', 'Hi');
  M[1] := LocalMsg('assistant', 'Hello.');
  M[2] := LocalMsg('user', 'And?');
  SetLength(M2, 1);
  M2[0] := M[0];
  Check(Copy(RenderK2Horizon(M, True), 1, Length(RenderK2Horizon(M2, True)) + 6) =
    RenderK2Horizon(M2, True) + 'Hello.', 'K2-Horizon: a second turn''s prompt continues the first and its answer');

  CheckEq(LlamaOwnRenderer(K2_TEMPLATE), LLAMA_FORMAT_K2, 'a template with <|ifm|im_start|> is K2-Horizon''s');
  Check(LlamaReasoningOf(K2_TEMPLATE) = lrNone, 'and its thinking is the renderer''s business');
  Check(LlamaRendersHere(LLAMA_FORMAT_GEMMA4) and LlamaRendersHere(LLAMA_FORMAT_K2) and
    not LlamaRendersHere('chatml') and not LlamaRendersHere(''), 'the formats written out here');
  CheckEq(LlamaRender(LLAMA_FORMAT_K2, M2, True), RenderK2Horizon(M2, True), 'by name: K2-Horizon');
  CheckEq(LlamaRender(LLAMA_FORMAT_GEMMA4, M2, True), RenderGemma4(M2, True), 'by name: Gemma 4');
  CheckEq(LlamaRender('chatml', M2, True), '', 'by name: not one of them');
  Check(LocalChatFormatKnown(LLAMA_FORMAT_K2) and LocalChatFormatKnown(LLAMA_FORMAT_GEMMA4),
    'and both can be named in the settings');
  CheckEq(LlamaOwnRenderer(GEMMA4_TEMPLATE), LLAMA_FORMAT_GEMMA4, 'a template with <|turn> is Gemma 4''s');
  CheckEq(LlamaOwnRenderer(CHATML_TEMPLATE), '', 'chatml is llama.cpp''s to render');
  CheckEq(LlamaOwnRenderer('<start_of_turn>user'), '', 'and so is the older Gemma');
  CheckEq(LlamaOwnRenderer(''), '', 'no template, no renderer');
end;

procedure TestThinking;
const
  OPENED = '<|im_start|>user'#10'Hi<|im_end|>'#10'<|im_start|>assistant'#10;
  HISTORY = '<|im_start|>assistant'#10'Hello.<|im_end|>'#10;
begin
  Check(LlamaReasoningOf(QWEN35_TEMPLATE) = lrThink, 'chatml with <think> in it thinks');
  Check(LlamaReasoningOf(CHATML_TEMPLATE) = lrNone, 'plain chatml does not');
  Check(LlamaReasoningOf('<think> but no chatml') = lrNone, '<think> alone is not the Qwen kind');
  Check(LlamaReasoningOf(HARMONY_TEMPLATE) = lrHarmony, 'gpt-oss has channels');
  Check(LlamaReasoningOf('') = lrNone, 'no template: nothing');

  CheckEq(LlamaThinkingOff(OPENED, lrThink, True), OPENED + '<think>'#10#10'</think>'#10#10,
    'thinking off: an empty think block on the reply being opened');
  CheckEq(LlamaThinkingOff(HISTORY + OPENED, lrThink, True),
    HISTORY + OPENED + '<think>'#10#10'</think>'#10#10, 'and not on the turns of the history');
  CheckEq(LlamaThinkingOff(OPENED, lrThink, False), OPENED, 'no reply opened: left alone');
  CheckEq(LlamaThinkingOff(OPENED + 'x', lrThink, True), OPENED + 'x',
    'a prompt that does not end on the opened turn: left alone');
  CheckEq(LlamaThinkingOff(OPENED, lrNone, True), OPENED, 'a model that does not think: left alone');
  CheckEq(LlamaThinkingOff('<|start|>assistant<|message|>a<|end|><|start|>assistant', lrHarmony, True),
    '<|start|>assistant<|channel|>final<|message|>a<|end|><|start|>assistant<|channel|>final<|message|>',
    'gpt-oss: the final channel on every assistant turn');
  CheckEq(LlamaThinkingOff('<|start|>assistant', lrHarmony, False), '<|start|>assistant',
    'gpt-oss: nothing opened when not asked');

  CheckEq(StripThinking('<think>hm</think>'#10#10'Yes.'), 'Yes.', 'a think block is cut');
  CheckEq(StripThinking('  <think>hm</think>Yes.'), 'Yes.', 'with white space before it');
  CheckEq(StripThinking('<think>hm'), '', 'one that never closed leaves no answer');
  CheckEq(StripThinking('Yes. <think>x</think>'), 'Yes. <think>x</think>', 'one that does not lead stays');
  CheckEq(StripThinking('Yes.'), 'Yes.', 'plain text stays');
  CheckEq(StripThinking(''), '', 'nothing stays nothing');
end;

procedure TestUtf8;
begin
  CheckEq(Utf8Whole(''), 0, 'utf-8: nothing');
  CheckEq(Utf8Whole('abc'), 3, 'utf-8: ASCII is whole');
  CheckEq(Utf8Whole(U8([$C3, $A9])), 2, 'utf-8: a two-byte character');
  CheckEq(Utf8Whole(U8([97, $C3])), 1, 'utf-8: half of one waits');
  CheckEq(Utf8Whole(U8([$C3])), 0, 'utf-8: alone, nothing is whole');
  CheckEq(Utf8Whole(U8([97, $E2, $82])), 1, 'utf-8: two of three bytes wait');
  CheckEq(Utf8Whole(U8([97, $E2])), 1, 'utf-8: one of three');
  CheckEq(Utf8Whole(U8([$E2, $82, $AC])), 3, 'utf-8: three of three');
  CheckEq(Utf8Whole(U8([97, $F0, $9F, $98])), 1, 'utf-8: three of four wait');
  CheckEq(Utf8Whole(U8([97, $F0, $9F])), 1, 'utf-8: two of four');
  CheckEq(Utf8Whole(U8([$F0, $9F, $98])), 0, 'utf-8: three of four alone, nothing is whole');
  CheckEq(Utf8Whole(U8([$F0, $9F, $98, $80])), 4, 'utf-8: four of four');
  CheckEq(Utf8Whole(U8([$F0, $9F, $98, $80, 97])), 5, 'utf-8: a character and a letter');
  CheckEq(Utf8Whole(U8([$C3, $A9, $C3])), 2, 'utf-8: a whole one, then half');
  CheckEq(Utf8Whole(U8([$80, $80])), 2, 'utf-8: bytes that are not text are not waited for');
end;

function Filtered(const Stops: array of string; const Fed: array of string;
  out PiecesHeard: string; out Stopped: Boolean): string;
var
  F: TLocalReplyFilter;
  P: TPieces;
  I: Integer;
begin
  P := TPieces.Create;
  F := TLocalReplyFilter.Create(Words(Stops), P.Add);
  try
    for I := 0 to High(Fed) do F.Feed(Fed[I]);
    F.Finish;
    Result := F.Text;
    PiecesHeard := P.Text;
    Stopped := F.Stopped;
  finally
    F.Free;
    P.Free;
  end;
end;

procedure TestFilter;
var
  Heard: string;
  Stopped: Boolean;
  F: TLocalReplyFilter;
begin
  CheckEq(Filtered([], ['Hello', ' world', '.'], Heard, Stopped), 'Hello world.', 'filter: plain text');
  CheckEq(Heard, 'Hello| world|.', 'filter: each piece handed on as it came');
  Check(not Stopped, 'filter: not stopped');

  CheckEq(Filtered([], [#10#10, '  Hi', ' there ', #10], Heard, Stopped), 'Hi there',
    'filter: white space at the start and the end is not part of the answer');
  CheckEq(Heard, 'Hi| there', 'filter: and is never heard');
  CheckEq(Filtered([], ['a', ' ', ' ', 'b'], Heard, Stopped), 'a  b', 'filter: white space inside stays');
  CheckEq(Heard, 'a|  b', 'filter: held until something follows it');

  CheckEq(Filtered(['STOP'], ['one ', 'two STOP three'], Heard, Stopped), 'one two',
    'filter: a stop word ends the answer, and is not in it');
  Check(Stopped, 'filter: stopped');
  CheckEq(Heard, 'one| two', 'filter: nothing after it is heard');
  CheckEq(Filtered(['STOP'], ['one S', 'TO', 'P two'], Heard, Stopped), 'one',
    'filter: a stop word split over pieces');
  CheckEq(Heard, 'one', 'filter: its start was held back, not heard');
  CheckEq(Filtered(['STOP'], ['one S', 'TO', 'NE'], Heard, Stopped), 'one STONE',
    'filter: a false start is handed on once settled');
  CheckEq(Heard, 'one| STONE', 'filter: in one piece');
  Check(not Stopped, 'filter: and that is no stop');
  CheckEq(Filtered(['STOP'], ['one ST'], Heard, Stopped), 'one ST',
    'filter: what was held at the end is text after all');
  CheckEq(Filtered(['</s>', ', 6'], ['1, 2, 3, 4, 5', ',', ' 6', ', 7'], Heard, Stopped), '1, 2, 3, 4, 5',
    'filter: the first of several stop words');
  CheckEq(Filtered(['b', 'ab'], ['xxab'], Heard, Stopped), 'xx', 'filter: the stop word that begins earliest wins');
  CheckEq(Filtered(['', 'Z'], ['aZb'], Heard, Stopped), 'a', 'filter: an empty stop word is no stop word');
  CheckEq(Filtered(['STOP'], ['STOP'], Heard, Stopped), '', 'filter: nothing but the stop word');
  CheckEq(Heard, '', 'filter: then nothing is heard');

  CheckEq(Filtered([], ['<think>', 'let me see', '</think>', #10#10'Paris', '.'], Heard, Stopped), 'Paris.',
    'filter: a think block is not part of the answer');
  CheckEq(Heard, 'Paris|.', 'filter: and is never heard');
  CheckEq(Filtered([], ['<th', 'ink>x</th', 'ink>', 'Yes'], Heard, Stopped), 'Yes',
    'filter: its markers split over pieces');
  CheckEq(Filtered([], ['<th', 'ree>'], Heard, Stopped), '<three>',
    'filter: what only began like <think> is text');
  CheckEq(Heard, '<three>', 'filter: heard once it is known');
  CheckEq(Filtered([], ['<think>', 'never ends'], Heard, Stopped), '',
    'filter: cut off while thinking, there is no answer');
  CheckEq(Filtered([], ['<'], Heard, Stopped), '<', 'filter: a lone < at the end is text');
  CheckEq(Filtered([], [#10'<think>a</think>b'], Heard, Stopped), 'b', 'filter: white space before the think block');
  CheckEq(Filtered([], ['a <think>b</think>'], Heard, Stopped), 'a <think>b</think>',
    'filter: a think block that does not lead is text');
  CheckEq(Filtered(['</think>'], ['<think>a</think>b'], Heard, Stopped), 'b',
    'filter: a stop word is looked for in the answer, not in the thinking');
  CheckEq(Filtered(['x'], ['<think>x</think>a', 'xb'], Heard, Stopped), 'a',
    'filter: and found after it');

  F := TLocalReplyFilter.Create(Words(['END']), nil);
  try
    F.Feed('a END');
    F.Feed('more');
    F.Finish;
    CheckEq(F.Text, 'a', 'filter: no listener is fine, and nothing is taken after a stop');
  finally
    F.Free;
  end;
end;

{ ---- the wrong-build check ---- }

var
  GFillSize: Integer;        { how many bytes the stand-in fills }
  GFillValue: Byte;

function FillModelRight(Buf: Pointer): Pointer; cdecl;
var
  P: ^TLlamaModelParams;
begin
  P := Buf;
  FillChar(P^, SizeOf(P^), 0);
  P^.n_gpu_layers := -1;
  P^.split_mode := 1;
  P^.use_extra_bufts := True;
  Result := Buf;
end;

function FillContextRight(Buf: Pointer): Pointer; cdecl;
var
  P: ^TLlamaContextParams;
begin
  P := Buf;
  FillChar(P^, SizeOf(P^), 0);
  P^.n_ctx := 512;
  P^.n_batch := 2048;
  P^.n_ubatch := 512;
  P^.n_seq_max := 1;
  P^.n_outputs_max_per_seq := 1;
  P^.n_threads := 4;
  P^.n_threads_batch := 4;
  P^.rope_scaling_type := -1;
  P^.pooling_type := -1;
  P^.attention_type := -1;
  P^.flash_attn_type := -1;
  P^.yarn_ext_factor := -1;
  P^.yarn_attn_factor := -1;
  P^.yarn_beta_fast := -1;
  P^.yarn_beta_slow := -1;
  P^.defrag_thold := -1;
  P^.type_k := 1;
  P^.type_v := 1;
  P^.offload_kqv := True;
  P^.no_perf := True;
  P^.op_offload := True;
  P^.swa_full := True;
  Result := Buf;
end;

(* The model parameters of b4274, the build the Embarcadero bundle carried:
   72 bytes, and at offset 16 a pointer where b11985 has the layer count. *)
function FillModelOld(Buf: Pointer): Pointer; cdecl;
begin
  FillChar(Buf^, 72, 0);
  PInteger(PAnsiChar(Buf) + 8)^ := 999;
  PByte(PAnsiChar(Buf) + 71)^ := 1;
  Result := Buf;
end;

(* A later llama.cpp: the record of b11985 and more after it. *)
function FillModelNewer(Buf: Pointer): Pointer; cdecl;
begin
  FillModelRight(Buf);
  PInt64(PAnsiChar(Buf) + SizeOf(TLlamaModelParams))^ := 7;
  Result := Buf;
end;

function FillContextNewer(Buf: Pointer): Pointer; cdecl;
begin
  FillContextRight(Buf);
  PInt64(PAnsiChar(Buf) + SizeOf(TLlamaContextParams) + 8)^ := 7;
  Result := Buf;
end;

function FillContextOlder(Buf: Pointer): Pointer; cdecl;
var
  Whole: TLlamaContextParams;
begin
  { sixteen bytes shorter: the tail of ours is not written }
  FillContextRight(@Whole);
  Move(Whole, Buf^, SizeOf(Whole) - 16);
  Result := Buf;
end;

(* The right size, other fields: n_gpu_layers 0 where b11985 says -1. *)
function FillModelOtherDefaults(Buf: Pointer): Pointer; cdecl;
begin
  FillModelRight(Buf);
  TLlamaModelParams(Buf^).n_gpu_layers := 0;
  Result := Buf;
end;

function FillContextOtherDefaults(Buf: Pointer): Pointer; cdecl;
begin
  FillContextRight(Buf);
  TLlamaContextParams(Buf^).n_batch := 512;
  Result := Buf;
end;

(* One default at a time moved off its b11985 value: each field the check
   looks at is a place a newer build could have put something else. *)
function FillModelNoExtraBufts(Buf: Pointer): Pointer; cdecl;
begin
  FillModelRight(Buf);
  TLlamaModelParams(Buf^).use_extra_bufts := False;
  Result := Buf;
end;

function FillContextNoOffload(Buf: Pointer): Pointer; cdecl;
begin
  FillContextRight(Buf);
  TLlamaContextParams(Buf^).offload_kqv := False;
  Result := Buf;
end;

function FillContextOtherTypeK(Buf: Pointer): Pointer; cdecl;
begin
  FillContextRight(Buf);
  TLlamaContextParams(Buf^).type_k := 0;
  Result := Buf;
end;

function FillContextOtherTypeV(Buf: Pointer): Pointer; cdecl;
begin
  FillContextRight(Buf);
  TLlamaContextParams(Buf^).type_v := 0;
  Result := Buf;
end;

function FillContextSwappedFlags(Buf: Pointer): Pointer; cdecl;
begin
  FillContextRight(Buf);
  { a flag added before embeddings would shift the five that follow }
  TLlamaContextParams(Buf^).embeddings := True;
  TLlamaContextParams(Buf^).kv_unified := True;
  Result := Buf;
end;

function FillSized(Buf: Pointer): Pointer; cdecl;
begin
  FillChar(Buf^, GFillSize, GFillValue);
  Result := Buf;
end;

function FillHuge(Buf: Pointer): Pointer; cdecl;
begin
  FillChar(Buf^, 4000, 1);
  Result := Buf;
end;

(* As llama.cpp has them: functions that return the record. On x86-64 that
   is the same call as a TLlamaFillProc. *)
function RealModelDefaults: TLlamaModelParams; cdecl;
begin
  FillModelRight(@Result);
end;

function RealContextDefaults: TLlamaContextParams; cdecl;
begin
  FillContextRight(@Result);
end;

function GoodFacts: TLlamaBuildFacts;
begin
  Result.Missing := '';
  Result.Commit := '6d194531e';
  Result.Version := '0.8.0-dev';
  Result.ModelFill := FillModelRight;
  Result.ContextFill := FillContextRight;
end;

procedure TestBuildGuard;
var
  F: TLlamaBuildFacts;
  Why, Msg: string;
  I: Integer;
  Api: TLlamaApi;
  Fill: TLlamaFillProc;
begin
  Check(LlamaRequiredCount >= 30, 'the engine names the functions it needs');
  Check(LlamaRequiredName(0) <> '', 'by name');
  CheckEq(LlamaRequiredName(-1), '', 'no name before the first');
  CheckEq(LlamaRequiredName(LlamaRequiredCount), '', 'nor after the last');
  Why := '';
  for I := 0 to LlamaRequiredCount - 1 do
  begin
    Check(Copy(LlamaRequiredName(I), 1, 6) = 'llama_', LlamaRequiredName(I) + ' is a llama.dll name');
    Why := Why + LlamaRequiredName(I) + ' ';
  end;
  Check(Has(Why, 'llama_version ') and Has(Why, 'llama_memory_seq_rm ') and
    Has(Why, 'llama_init_from_model '), 'among them the ones the old build lacks');

  { how much a function writes }
  GFillValue := 0;
  GFillSize := 72;
  CheckEq(LlamaFillExtent(FillSized, 512), 72, 'extent: 72 bytes written are seen as 72');
  GFillSize := 1;
  CheckEq(LlamaFillExtent(FillSized, 512), 1, 'extent: one byte');
  GFillSize := 0;
  CheckEq(LlamaFillExtent(FillSized, 512), 0, 'extent: nothing written');
  GFillSize := 80;
  GFillValue := $A5;
  CheckEq(LlamaFillExtent(FillSized, 512), 80, 'extent: bytes that equal the first marker still count');
  GFillValue := $5A;
  CheckEq(LlamaFillExtent(FillSized, 512), 80, 'extent: and the second');
  GFillValue := 0;
  GFillSize := 512;
  CheckEq(LlamaFillExtent(FillSized, 512), -1, 'extent: written to the end of what is looked at');
  CheckEq(LlamaFillExtent(FillHuge, 512), -1, 'extent: and well past it, without harm');
  CheckEq(LlamaFillExtent(nil, 512), 0, 'extent: no function');
  CheckEq(LlamaFillExtent(FillSized, 0), 0, 'extent: no room');
  {$IF Defined(CPUX64) or Defined(CPUX86_64)}
  { the trick itself: a C-style function returning the record, called as a fill }
  Api.model_default_params := RealModelDefaults;
  Api.context_default_params := RealContextDefaults;
  Move(Api.model_default_params, Fill, SizeOf(Pointer));
  I := LlamaFillExtent(Fill, 512);
  Check((I >= 78) and (I <= SizeOf(TLlamaModelParams)), 'extent: a function returning the model record: ' + IntToStr(I));
  Move(Api.context_default_params, Fill, SizeOf(Pointer));
  CheckEq(LlamaFillExtent(Fill, 512), SizeOf(TLlamaContextParams),
    'extent: a function returning the context record');
  F := GoodFacts;
  Move(Api.model_default_params, F.ModelFill, SizeOf(Pointer));
  Move(Api.context_default_params, F.ContextFill, SizeOf(Pointer));
  CheckEq(LlamaVerifyBuild(F), '', 'and such a library passes');
  {$IFEND}

  CheckEq(LlamaVerifyBuild(GoodFacts), '', 'the right build passes');
  F := GoodFacts;
  F.Version := '0.8.0';
  CheckEq(LlamaVerifyBuild(F), '', 'with the plain version too');
  F := GoodFacts;
  F.Commit := LLAMA_TAG_COMMIT;
  CheckEq(LlamaVerifyBuild(F), '', 'and the whole commit');
  F := GoodFacts;
  F.Commit := '6D19453';
  CheckEq(LlamaVerifyBuild(F), '', 'seven digits of it, in capitals');
  F := GoodFacts;
  F.Commit := 'unknown';
  CheckEq(LlamaVerifyBuild(F), '', 'a build that does not know its commit is judged by the rest');
  F := GoodFacts;
  F.Commit := '';
  CheckEq(LlamaVerifyBuild(F), '', 'and so is one that does not say');

  F := GoodFacts;
  F.Missing := 'llama_version llama_memory_seq_rm';
  Why := LlamaVerifyBuild(F);
  CheckEq(Why, 'it lacks llama_version llama_memory_seq_rm', 'names missing: said, and nothing is called');
  F.ModelFill := nil;
  F.ContextFill := nil;
  CheckEq(LlamaVerifyBuild(F), Why, 'even with no functions to call');

  F := GoodFacts;
  F.Commit := 'abcdef012345';
  Why := LlamaVerifyBuild(F);
  Check(Has(Why, 'commit abcdef012') and Has(Why, '6d194531e'), 'another commit: ' + Why);
  F := GoodFacts;
  F.Commit := '6d194531f';
  Check(LlamaVerifyBuild(F) <> '', 'a commit one digit off');
  F := GoodFacts;
  F.Version := '0.9.0';
  Why := LlamaVerifyBuild(F);
  Check(Has(Why, 'version 0.9.0') and Has(Why, '0.8.0'), 'a later version: ' + Why);
  F.Version := '0.8.01';
  Check(LlamaVerifyBuild(F) <> '', 'a version that only starts the same');
  F.Version := '0.7.0-dev';
  Check(Has(LlamaVerifyBuild(F), '0.7.0-dev'), 'an earlier version');
  F.Version := '';
  Check(Has(LlamaVerifyBuild(F), 'version unknown'), 'no version at all');

  {$IF Defined(CPUX64) or Defined(CPUX86_64)}
  F := GoodFacts;
  F.ModelFill := FillModelOld;
  Why := LlamaVerifyBuild(F);
  Check(Has(Why, 'model parameters are 72 bytes') and Has(Why, 'has 80'), 'the old, smaller record: ' + Why);
  F := GoodFacts;
  F.ModelFill := FillModelNewer;
  Why := LlamaVerifyBuild(F);
  Check(Has(Why, 'model parameters are 88 bytes'), 'a newer, larger record: ' + Why);
  F := GoodFacts;
  F.ModelFill := FillHuge;
  Check(Has(LlamaVerifyBuild(F), 'model parameters are more than'), 'one far larger');
  F := GoodFacts;
  F.ContextFill := FillContextNewer;
  Why := LlamaVerifyBuild(F);
  Check(Has(Why, 'context parameters are 184 bytes') and Has(Why, 'has 168'), 'a larger context record: ' + Why);
  F := GoodFacts;
  F.ContextFill := FillContextOlder;
  Why := LlamaVerifyBuild(F);
  Check(Has(Why, 'context parameters are 1') and Has(Why, 'has 168') and not Has(Why, 'are 168'),
    'a smaller context record: ' + Why);
  F := GoodFacts;
  F.ModelFill := FillModelOtherDefaults;
  CheckEq(LlamaVerifyBuild(F), 'its default model parameters are not those of ' + LLAMA_TAG,
    'the same size with other defaults');
  F := GoodFacts;
  F.ContextFill := FillContextOtherDefaults;
  CheckEq(LlamaVerifyBuild(F), 'its default context parameters are not those of ' + LLAMA_TAG,
    'the same for the context');
  F := GoodFacts;
  F.ContextFill := FillContextSwappedFlags;
  Check(LlamaVerifyBuild(F) <> '', 'flags shifted by one');
  F := GoodFacts;
  F.ModelFill := FillModelNoExtraBufts;
  CheckEq(LlamaVerifyBuild(F), 'its default model parameters are not those of ' + LLAMA_TAG,
    'one model flag with another default');
  F := GoodFacts;
  F.ContextFill := FillContextNoOffload;
  CheckEq(LlamaVerifyBuild(F), 'its default context parameters are not those of ' + LLAMA_TAG,
    'one context flag with another default');
  F := GoodFacts;
  F.ContextFill := FillContextOtherTypeK;
  Check(LlamaVerifyBuild(F) <> '', 'another type for the keys');
  F := GoodFacts;
  F.ContextFill := FillContextOtherTypeV;
  Check(LlamaVerifyBuild(F) <> '', 'another type for the values');
  F := GoodFacts;
  F.ModelFill := nil;
  CheckEq(LlamaVerifyBuild(F), '', 'no function to probe: judged by commit and version');
  {$IFEND}

  Msg := LlamaWrongBuildMessage('C:\dlls', 'it lacks llama_version');
  Check(Has(Msg, 'C:\dlls') and Has(Msg, 'it lacks llama_version'), 'the message says where and why');
  Check(Has(Msg, 'llama-b11985-bin-win-cpu-x64.zip') and
    Has(Msg, 'https://github.com/ggml-org/llama.cpp/releases/tag/b11985'), 'which zip, from where');
  Check(Has(Msg, 'exactly') and Has(Msg, 'replace every DLL'), 'and what to do with it');
  Check(Has(Msg, LOCAL_DLL_ZIP) and Has(Msg, LOCAL_DLL_RELEASES_URL), 'the same zip and page the tab names');
end;

{ ---- the engine over a library made of Pascal ---- }

const
  TOK_BOS = 256;
  TOK_EOG = 257;

var
  { what the stand-in model is }
  GTemplate: UTF8String;           { '' = the file has none }
  GReply: UTF8String;              { what it will say, a token per byte }
  GReplyAt: Integer;
  GCanForget: Boolean = True;      { llama_memory_seq_rm works }
  GTemplateWritesBos: Boolean;
  GFailModel, GFailContext: Boolean;
  GFailDecodeAt: Integer = -1;     { the decode call that fails (from 0), -1 none }
  GRaiseAtDecode: Integer = -1;    { the decode call that raises, as a crash in the library does }
  GRaiseText: string;
  { what was asked of it }
  GDecoded: array of Integer;      { every token read, in order }
  GDecodeCalls: Integer;
  GClears, GRemoves, GRemoveFrom: Integer;
  GSamplers: string;
  GLoadedPath: string;
  GLoadedGpu: Integer;
  GCtxParams: TLlamaContextParams;
  GApplied: string;                { the template or name last applied }
  GModelsFreed, GContextsFreed, GSamplersFreed: Integer;
  GCancelAtDecode: Integer = -1;   { cancel the engine at this decode call }
  GEngine: TLocalEngine;

procedure FBackendInit; cdecl;
begin
end;

procedure FLogSet(Callback: TLlamaLogCallback; UserData: Pointer); cdecl;
begin
end;

function FSamplerChainDefaults: TLlamaSamplerChainParams; cdecl;
begin
  Result.no_perf := True;
end;

function FModelLoad(Path: PAnsiChar; Params: TLlamaModelParams): PLlamaModel; cdecl;
begin
  GLoadedPath := string(AnsiString(Path));
  GLoadedGpu := Params.n_gpu_layers;
  if GFailModel then Result := nil else Result := Pointer(1);
end;

procedure FModelFree(Model: PLlamaModel); cdecl;
begin
  Inc(GModelsFreed);
end;

function FInitFromModel(Model: PLlamaModel; Params: TLlamaContextParams): PLlamaContext; cdecl;
begin
  GCtxParams := Params;
  if GFailContext then Result := nil else Result := Pointer(2);
end;

procedure FFree(Ctx: PLlamaContext); cdecl;
begin
  Inc(GContextsFreed);
end;

function FNCtx(Ctx: PLlamaContext): UInt32; cdecl;
begin
  Result := GCtxParams.n_ctx;
end;

function FNBatch(Ctx: PLlamaContext): UInt32; cdecl;
begin
  Result := GCtxParams.n_batch;
end;

function FGetVocab(Model: PLlamaModel): PLlamaVocab; cdecl;
begin
  Result := Pointer(3);
end;

function FChatTemplate(Model: PLlamaModel; Name: PAnsiChar): PAnsiChar; cdecl;
begin
  if GTemplate = '' then Result := nil else Result := PAnsiChar(GTemplate);
end;

function FIsEog(Vocab: PLlamaVocab; Token: TLlamaToken): Boolean; cdecl;
begin
  Result := Token = TOK_EOG;
end;

function FBos(Vocab: PLlamaVocab): TLlamaToken; cdecl;
begin
  Result := TOK_BOS;
end;

(* Knows chatml (by name, or a template with <|im_start|> in it), "plain"
   and "gemma"; anything else is a template it cannot render. *)
function FApplyTemplate(Tmpl: PAnsiChar; Chat: PLlamaChatMessage; NMsg: TLlamaSize;
  AddAss: Boolean; Buf: PAnsiChar; Len: Int32): Int32; cdecl;
var
  T, Out_: AnsiString;
  I: Integer;
  M: PLlamaChatMessage;
begin
  T := AnsiString(Tmpl);
  GApplied := string(T);
  Out_ := '';
  if GTemplateWritesBos then Out_ := '<s>';
  M := Chat;
  if (T = 'chatml') or (Pos('<|im_start|>', string(T)) > 0) then
  begin
    for I := 0 to Integer(NMsg) - 1 do
    begin
      Out_ := Out_ + '<|im_start|>' + AnsiString(M^.role) + #10 + AnsiString(M^.content) + '<|im_end|>' + #10;
      Inc(M);
    end;
    if AddAss then Out_ := Out_ + '<|im_start|>assistant' + #10;
  end
  else if (T = 'plain') or (T = 'gemma') then
  begin
    for I := 0 to Integer(NMsg) - 1 do
    begin
      Out_ := Out_ + '[' + AnsiString(M^.role) + ']' + AnsiString(M^.content);
      Inc(M);
    end;
    if AddAss then Out_ := Out_ + '[assistant]';
  end
  else
    Exit(-1);
  Result := Length(Out_);
  if Result <= Len then Move(PAnsiChar(Out_)^, Buf^, Result);
end;

(* A token per byte; <s> at the start of a text read with special tokens is
   the start token, and one is put there when asked. *)
function FTokenize(Vocab: PLlamaVocab; Text: PAnsiChar; TextLen: Int32; Tokens: PLlamaToken;
  NTokensMax: Int32; AddSpecial, ParseSpecial: Boolean): Int32; cdecl;
var
  Toks: array of Integer;
  I, N: Integer;

  procedure Add(T: Integer);
  begin
    SetLength(Toks, N + 1);
    Toks[N] := T;
    Inc(N);
  end;

begin
  N := 0;
  I := 0;
  if AddSpecial then Add(TOK_BOS);
  if ParseSpecial and (TextLen >= 3) and (Text[0] = '<') and (Text[1] = 's') and (Text[2] = '>') then
  begin
    Add(TOK_BOS);
    I := 3;
  end;
  while I < TextLen do
  begin
    Add(Byte(Text[I]));
    Inc(I);
  end;
  if N > NTokensMax then Exit(-N);
  for I := 0 to N - 1 do
  begin
    Tokens^ := Toks[I];
    Inc(Tokens);
  end;
  Result := N;
end;

function FTokenToPiece(Vocab: PLlamaVocab; Token: TLlamaToken; Buf: PAnsiChar; Len: Int32;
  LStrip: Int32; Special: Boolean): Int32; cdecl;
begin
  if (Token < 0) or (Token > 255) then Exit(0);
  if Len < 1 then Exit(-1);
  Buf^ := AnsiChar(Token);
  Result := 1;
end;

function FBatchGetOne(Tokens: PLlamaToken; NTokens: Int32): TLlamaBatch; cdecl;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.n_tokens := NTokens;
  Result.token := Tokens;
end;

function FDecode(Ctx: PLlamaContext; Batch: TLlamaBatch): Int32; cdecl;
var
  I, N: Integer;
  P: PLlamaToken;
  Abort: TLlamaAbortCallback;
begin
  if GDecodeCalls = GCancelAtDecode then GEngine.Cancel;
  Inc(GDecodeCalls);
  if GDecodeCalls - 1 = GFailDecodeAt then Exit(1);
  if GDecodeCalls - 1 = GRaiseAtDecode then raise Exception.Create(GRaiseText);
  { as llama.cpp does: ask whether to go on }
  Abort := TLlamaAbortCallback(GCtxParams.abort_callback);
  if Assigned(Abort) and Abort(GCtxParams.abort_callback_data) then Exit(2);
  N := Length(GDecoded);
  SetLength(GDecoded, N + Batch.n_tokens);
  P := Batch.token;
  for I := 0 to Batch.n_tokens - 1 do
  begin
    GDecoded[N + I] := P^;
    Inc(P);
  end;
  Result := 0;
end;

function FGetMemory(Ctx: PLlamaContext): PLlamaMemory; cdecl;
begin
  Result := Pointer(4);
end;

procedure FMemoryClear(Mem: PLlamaMemory; Data: Boolean); cdecl;
begin
  Inc(GClears);
end;

function FMemorySeqRm(Mem: PLlamaMemory; Seq, P0, P1: Int32): Boolean; cdecl;
begin
  Inc(GRemoves);
  GRemoveFrom := P0;
  Result := GCanForget and (Seq = 0) and (P1 = -1);
end;

function FChainInit(Params: TLlamaSamplerChainParams): PLlamaSampler; cdecl;
begin
  GSamplers := '';
  Result := Pointer(5);
end;

procedure FChainAdd(Chain, Smpl: PLlamaSampler); cdecl;
begin
end;

function FGreedy: PLlamaSampler; cdecl;
begin
  GSamplers := GSamplers + 'greedy ';
  Result := Pointer(6);
end;

function FDist(Seed: UInt32): PLlamaSampler; cdecl;
begin
  GSamplers := GSamplers + 'dist ';
  Result := Pointer(6);
end;

function FTemp(Temp: Single): PLlamaSampler; cdecl;
begin
  GSamplers := GSamplers + 'temp=' + IntToStr(Round(Temp * 10) div 10) + '.' + IntToStr(Round(Temp * 10) mod 10) + ' ';
  Result := Pointer(6);
end;

function FTopK(K: Int32): PLlamaSampler; cdecl;
begin
  GSamplers := GSamplers + 'top_k=' + IntToStr(K) + ' ';
  Result := Pointer(6);
end;

function FTopP(P: Single; MinKeep: TLlamaSize): PLlamaSampler; cdecl;
begin
  GSamplers := GSamplers + 'top_p ';
  Result := Pointer(6);
end;

function FMinP(P: Single; MinKeep: TLlamaSize): PLlamaSampler; cdecl;
begin
  GSamplers := GSamplers + 'min_p ';
  Result := Pointer(6);
end;

function FSample(Smpl: PLlamaSampler; Ctx: PLlamaContext; Idx: Int32): TLlamaToken; cdecl;
begin
  if GReplyAt >= Length(GReply) then Exit(TOK_EOG);
  Inc(GReplyAt);
  Result := Byte(GReply[GReplyAt]);
end;

procedure FSamplerFree(Smpl: PLlamaSampler); cdecl;
begin
  Inc(GSamplersFreed);
end;

procedure InstallFake;
begin
  FillChar(Llama, SizeOf(Llama), 0);
  Llama.backend_init := FBackendInit;
  Llama.log_set := FLogSet;
  Llama.model_default_params := RealModelDefaults;
  Llama.context_default_params := RealContextDefaults;
  Llama.sampler_chain_default_params := FSamplerChainDefaults;
  Llama.model_load_from_file := FModelLoad;
  Llama.model_free := FModelFree;
  Llama.init_from_model := FInitFromModel;
  Llama.free := FFree;
  Llama.n_ctx := FNCtx;
  Llama.n_batch := FNBatch;
  Llama.model_get_vocab := FGetVocab;
  Llama.model_chat_template := FChatTemplate;
  Llama.vocab_is_eog := FIsEog;
  Llama.vocab_bos := FBos;
  Llama.chat_apply_template := FApplyTemplate;
  Llama.tokenize := FTokenize;
  Llama.token_to_piece := FTokenToPiece;
  Llama.batch_get_one := FBatchGetOne;
  Llama.decode := FDecode;
  Llama.get_memory := FGetMemory;
  Llama.memory_clear := FMemoryClear;
  Llama.memory_seq_rm := FMemorySeqRm;
  Llama.sampler_chain_init := FChainInit;
  Llama.sampler_chain_add := FChainAdd;
  Llama.sampler_init_greedy := FGreedy;
  Llama.sampler_init_dist := FDist;
  Llama.sampler_init_temp := FTemp;
  Llama.sampler_init_top_k := FTopK;
  Llama.sampler_init_top_p := FTopP;
  Llama.sampler_init_min_p := FMinP;
  Llama.sampler_sample := FSample;
  Llama.sampler_free := FSamplerFree;
  LlamaSetLoadedForTest(True);
end;

procedure Say(const Reply: UTF8String);
begin
  GReply := Reply;
  GReplyAt := 0;
end;

function DecodedText(From: Integer): string;
var
  I: Integer;
begin
  Result := '';
  for I := From to High(GDecoded) do
    if GDecoded[I] = TOK_BOS then Result := Result + '<s>'
    else Result := Result + Chr(GDecoded[I]);
end;

function Opts(const Format: string; NCtx: Integer): TLocalLoadOptions;
begin
  Result.NCtx := NCtx;
  Result.NGpuLayers := 0;
  Result.NThreads := 0;
  Result.ChatFormat := Format;
  Result.DllDir := '';
  Result.EngineLog := False;
end;

function Ask(const Q: string): TLocalMsgs;
begin
  SetLength(Result, 1);
  Result[0] := LocalMsg('user', Q);
end;

type
  TCanceller = class
    Engine: TLocalEngine;
    After: Integer;
    procedure Heard(Sender: TObject);
  end;

procedure TCanceller.Heard(Sender: TObject);
begin
  if TPieces(Sender).Count >= After then Engine.Cancel;
end;

procedure TestEngine(const ModelFile: string);
var
  E: TLocalEngine;
  St: TLocalGenStats;
  Text, Err, Other: string;
  M: TLocalMsgs;
  P: TPieces;
  C: TCanceller;
  N, Calls: Integer;
  Long: string;
begin
  InstallFake;
  E := CreateLlamaEngineUnchecked;
  GEngine := E;
  P := TPieces.Create;
  C := TCanceller.Create;
  try
    Check(Has(E.EngineName, LLAMA_TAG), 'the engine names its build');
    Check(not E.Loaded, 'nothing loaded at first');
    CheckEq(E.CountTokens('abc'), 0, 'no tokens counted with no model');
    Err := '';
    try
      E.Generate(Ask('x'), 8, 0, nil, St);
    except
      on X: ELocalModel do Err := X.Message;
    end;
    Check(Err <> '', 'no answer with no model');
    Err := '';
    try
      E.Load(ModelFile + '.missing', Opts('', 512));
    except
      on X: ELocalModel do Err := X.Message;
    end;
    Check(Has(Err, 'not there'), 'a model file that is not there: ' + Err);

    { --- the model's own template, through llama.cpp --- }
    GTemplate := CHATML_TEMPLATE;
    E.Load(ModelFile, Opts('', 600));
    Check(E.Loaded, 'a model loads');
    CheckEq(GLoadedPath, ModelFile, 'from the path given');
    CheckEq(GLoadedGpu, 0, 'with the GPU layers asked for');
    CheckEq(Integer(GCtxParams.n_ctx), 600, 'the window asked for');
    CheckEq(Integer(GCtxParams.n_batch), 600, 'a batch no larger than the window');
    Check(GCtxParams.n_threads >= 1, 'threads chosen');
    CheckEq(GCtxParams.n_threads, GCtxParams.n_threads_batch, 'the same for reading and writing');
    Check(GCtxParams.abort_callback <> nil, 'llama.cpp can ask whether to stop');
    CheckEq(E.ChatFormatUsed, 'the model''s own template', 'it says which format it took');
    CheckEq(E.CountTokens('abc'), 3, 'tokens are counted, without a start token');
    CheckEq(E.PromptText(Ask('Hi')), '<|im_start|>user'#10'Hi<|im_end|>'#10'<|im_start|>assistant'#10,
      'the prompt is the template''s');
    CheckEq(GApplied, string(CHATML_TEMPLATE), 'llama.cpp was handed the model''s template');

    Say('Paris.');
    Text := E.Generate(Ask('Capital of France?'), 32, 0, P.Add, St);
    CheckEq(Text, 'Paris.', 'an answer');
    CheckEq(P.Text, 'P|a|r|i|s|.', 'heard piece by piece');
    CheckEq(St.FinishReason, 'stop', 'ended by the model');
    CheckEq(St.ReplyTokens, 6, 'its tokens counted');
    N := Length('<|im_start|>user'#10'Capital of France?<|im_end|>'#10'<|im_start|>assistant'#10) + 1;
    CheckEq(St.PromptTokens, N, 'and the prompt''s, start token included');
    CheckEq(St.PromptRead, N, 'all of it read the first time');
    CheckEq(DecodedText(0), '<s><|im_start|>user'#10'Capital of France?<|im_end|>'#10'<|im_start|>assistant'#10'Paris.',
      'what the model read: one start token, the prompt, its own answer');
    CheckEq(GSamplers, 'greedy ', 'temperature 0 takes the likeliest token');
    CheckEq(GSamplersFreed, 1, 'the sampler is freed');
    CheckEq(GClears, 1, 'memory cleared before the first prompt');

    { a second turn: the same start, more after it }
    SetLength(M, 3);
    M[0] := LocalMsg('user', 'Capital of France?');
    M[1] := LocalMsg('assistant', 'Paris.');
    M[2] := LocalMsg('user', 'And Italy?');
    Say('Rome.');
    N := Length(GDecoded);
    Text := E.Generate(M, 32, 0, nil, St);
    CheckEq(Text, 'Rome.', 'a second turn');
    Check(St.PromptRead < St.PromptTokens, 'reads less than its whole prompt');
    CheckEq(St.PromptRead, Length('<|im_end|>'#10'<|im_start|>user'#10'And Italy?<|im_end|>'#10'<|im_start|>assistant'#10),
      'exactly what is new');
    CheckEq(DecodedText(N), '<|im_end|>'#10'<|im_start|>user'#10'And Italy?<|im_end|>'#10'<|im_start|>assistant'#10'Rome.',
      'and that is what the model was given');
    CheckEq(GClears, 1, 'memory is not cleared for it');
    CheckEq(GRemoves, 0, 'nor anything removed: the prompt only grew');

    { the same question again: the answer in memory goes, the prompt stays }
    Say('Rome!');
    N := Length(GDecoded);
    Text := E.Generate(M, 32, 0, nil, St);
    CheckEq(Text, 'Rome!', 'the same prompt again');
    CheckEq(GRemoves, 1, 'the old answer is removed from memory');
    CheckEq(GRemoveFrom, St.PromptTokens - 1, 'from the last token of the prompt on');
    CheckEq(St.PromptRead, 1, 'and that token is read again, for its output');
    CheckEq(DecodedText(N), #10'Rome!', 'nothing else');

    { another conversation: nothing in common but the start }
    Say('Yes.');
    N := Length(GDecoded);
    Text := E.Generate(Ask('Zebra?'), 32, 0, nil, St);
    CheckEq(GRemoves, 2, 'another conversation: what differs is removed');
    CheckEq(GRemoveFrom, 1 + Length('<|im_start|>user'#10), 'from where it differs');
    CheckEq(DecodedText(N), 'Zebra?<|im_end|>'#10'<|im_start|>assistant'#10'Yes.', 'and read from there');

    { a model that cannot forget part of what it read }
    GCanForget := False;
    Say('No.');
    N := Length(GDecoded);
    Calls := GClears;
    Text := E.Generate(Ask('Zulu?'), 32, 0, nil, St);
    CheckEq(Text, 'No.', 'a model that cannot forget a part still answers');
    CheckEq(GClears, Calls + 1, 'its memory is cleared instead');
    CheckEq(St.PromptRead, St.PromptTokens, 'and the whole prompt read again');
    CheckEq(DecodedText(N), '<s><|im_start|>user'#10'Zulu?<|im_end|>'#10'<|im_start|>assistant'#10'No.',
      'from its start');
    GCanForget := True;

    { temperature }
    Say('x');
    E.Generate(Ask('t'), 8, 0.5, nil, St);
    CheckEq(GSamplers, 'top_k=40 top_p min_p temp=0.5 dist ', 'a temperature samples, the way llama.cpp chats');
    Say('x');
    E.Generate(Ask('t'), 8, -1, nil, St);
    Check(Has(GSamplers, 'temp=0.7 '), 'no temperature given is 0.7');

    { stop words }
    E.StopWords := Words(['<|im_end|>', ', 6']);
    Say('1, 2, 3, 4, 5, 6, 7');
    P.Text := '';
    P.Count := 0;
    Text := E.Generate(Ask('count'), 64, 0, P.Add, St);
    CheckEq(Text, '1, 2, 3, 4, 5', 'a stop word ends the answer');
    CheckEq(St.FinishReason, 'stop', 'as a stop');
    CheckEq(StringReplace(P.Text, '|', '', [rfReplaceAll]), Text, 'what was heard is the answer');
    CheckEq(St.ReplyTokens, Length('1, 2, 3, 4, 5, 6'), 'no token is made after it');
    E.StopWords := nil;

    { a character that comes as two tokens }
    Say(U8([99, 97, 102, $C3, $A9, 33]));
    P.Text := '';
    P.Count := 0;
    Text := E.Generate(Ask('utf'), 32, 0, P.Add, St);
    Check(LlamaToUtf8(Text) = U8([99, 97, 102, $C3, $A9, 33]), 'a character split over two tokens arrives whole');
    CheckEq(P.Count, 5, 'as one piece');
    Say(U8([97, 98, $F0, $9F, $98, $80]));
    Text := E.Generate(Ask('utf2'), 5, 0, nil, St);
    Check(Text = 'ab', 'an answer cut inside a character ends before it');
    CheckEq(St.FinishReason, 'length', 'and says it was cut');

    { thinking, white space }
    Say('<think>hm</think>'#10#10'Yes. ');
    Text := E.Generate(Ask('think'), 64, 0, nil, St);
    CheckEq(Text, 'Yes.', 'a think block and the white space around the answer are not in it');

    { the token limit }
    Say('abcdefghij');
    Calls := GDecodeCalls;
    Text := E.Generate(Ask('limit'), 4, 0, nil, St);
    CheckEq(Text, 'abcd', 'the token limit cuts the answer');
    CheckEq(St.FinishReason, 'length', 'and says so');
    CheckEq(St.ReplyTokens, 4, 'four tokens');
    CheckEq(GDecodeCalls - Calls, 1 + 3, 'the last token is not fed back: nothing follows it');

    { cancel while the answer is made }
    Say('abcdefghijklmnopqrstuvwxyz');
    P.Text := '';
    P.Count := 0;
    C.Engine := E;
    C.After := 3;
    P.OnEach := C.Heard;
    E.ResetCancel;
    Text := E.Generate(Ask('cancel'), 64, 0, P.Add, St);
    P.OnEach := nil;
    CheckEq(St.FinishReason, 'cancelled', 'cancelled part-way');
    CheckEq(Text, 'abc', 'with what there was');
    CheckEq(St.ReplyTokens, 3, 'no token made after the cancel');
    E.ResetCancel;
    Say('ok');
    CheckEq(E.Generate(Ask('after'), 8, 0, nil, St), 'ok', 'and the next answer is whole');

    { cancel while a long prompt is read: llama.cpp is told to stop, and
      what is half in memory is not trusted }
    Long := StringOfChar('x', 700);
    E.Unload;
    E.Load(ModelFile, Opts('', 2048));
    Say('never');
    Calls := GDecodeCalls;
    GCancelAtDecode := GDecodeCalls + 1;      { during the second chunk of the prompt }
    Text := E.Generate(Ask(Long), 8, 0, nil, St);
    GCancelAtDecode := -1;
    CheckEq(St.FinishReason, 'cancelled', 'cancelled while the prompt is read');
    CheckEq(Text, '', 'with no answer');
    CheckEq(St.ReplyTokens, 0, 'and no token sampled');
    CheckEq(GDecodeCalls - Calls, 2, 'the prompt was being read in chunks, and the rest was not read');
    E.ResetCancel;
    Say('ok');
    N := Length(GDecoded);
    Calls := GClears;
    CheckEq(E.Generate(Ask(Long), 8, 0, nil, St), 'ok', 'the same prompt afterwards is answered');
    CheckEq(St.PromptRead, St.PromptTokens, 'read again from its start');
    Check(GClears > Calls, 'after the memory was cleared');
    CheckEq(Length(GDecoded) - N, St.PromptTokens + 2, 'all of it, and the two tokens of the answer');

    { a decode that fails }
    Say('x');
    GFailDecodeAt := GDecodeCalls;
    Err := '';
    try
      E.Generate(Ask('fail'), 8, 0, nil, St);
    except
      on X: ELocalModel do Err := X.Message;
    end;
    GFailDecodeAt := -1;
    Check(Has(Err, 'llama_decode returned 1'), 'a prompt llama.cpp cannot read: ' + Err);
    Say('fine');
    CheckEq(E.Generate(Ask('fail'), 8, 0, nil, St), 'fine', 'and the next one is answered');
    CheckEq(St.PromptRead, St.PromptTokens, 'from nothing');

    { the library itself fails: an illegal instruction in a CPU backend
      made for a newer processor than the system allows }
    Say('x');
    CheckEq(E.Generate(Ask('before the crash'), 8, 0, nil, St), 'x', 'an answer before it');
    GRaiseAtDecode := GDecodeCalls;
    GRaiseText := 'External exception C000001D';
    Err := '';
    try
      E.Generate(Ask('before the crash, and more'), 8, 0, nil, St);
    except
      on X: ELocalModel do Err := X.Message;
    end;
    CheckEq(Err, LlamaIllegalInstructionMessage, 'an illegal instruction is explained');
    Check(Has(Err, 'ggml-cpu-sapphirerapids.dll'), 'with the file to remove');
    GRaiseAtDecode := -1;
    Say('y');
    Calls := GClears;
    CheckEq(E.Generate(Ask('before the crash, and more'), 8, 0, nil, St), 'y', 'the next one is answered');
    CheckEq(St.PromptRead, St.PromptTokens, 'with nothing taken as read');
    Check(GClears > Calls, 'the memory was cleared first');
    { any other failure of the library is passed on as it is }
    GRaiseAtDecode := GDecodeCalls;
    GRaiseText := 'Access violation';
    Err := '';
    try
      E.Generate(Ask('again'), 8, 0, nil, St);
    except
      on X: ELocalModel do Err := 'ELocalModel: ' + X.Message;
      on X: Exception do Err := X.Message;
    end;
    GRaiseAtDecode := -1;
    CheckEq(Err, 'Access violation', 'another failure is not renamed');

    { a prompt longer than the window }
    E.Unload;
    E.Load(ModelFile, Opts('', 512));
    { one that fills it exactly leaves no room for an answer }
    Err := '';
    try
      E.Generate(Ask(StringOfChar('y', 512 - Length('<s><|im_start|>user'#10'<|im_end|>'#10'<|im_start|>assistant'#10) + 2)), 8, 0, nil, St);
    except
      on X: ELocalModel do Err := X.Message;
    end;
    Check(Has(Err, 'the prompt is 512 tokens'), 'a prompt as long as the window: ' + Err);
    Err := '';
    try
      E.Generate(Ask(StringOfChar('y', 600)), 8, 0, nil, St);
    except
      on X: ELocalModel do Err := X.Message;
    end;
    Check(Has(Err, 'context window holds 512'), 'a prompt longer than the window: ' + Err);
    { one that leaves little room: the answer is cut to what is left }
    Say(UTF8String(StringOfChar('z', 100)));
    Long := StringOfChar('y', 512 - 10 - Length('<s><|im_start|>user'#10'<|im_end|>'#10'<|im_start|>assistant'#10) + 2);
    Text := E.Generate(Ask(Long), 64, 0, nil, St);
    CheckEq(St.PromptTokens + St.ReplyTokens, 512, 'the answer is cut to the room the window leaves');
    CheckEq(St.FinishReason, 'length', 'and says it was cut');

    { a template that writes the start token itself }
    GTemplateWritesBos := True;
    Say('x');
    E.Generate(Ask('bos'), 4, 0, nil, St);
    GTemplateWritesBos := False;
    CheckEq(St.PromptTokens, 1 + Length('<|im_start|>user'#10'bos<|im_end|>'#10'<|im_start|>assistant'#10),
      'a start token written by the template is not doubled');

    { --- a thinking model: switched off in the prompt --- }
    E.Unload;
    Check(not E.Loaded, 'unloaded');
    CheckEq(E.ChatFormatUsed, '', 'and no format any more');
    GTemplate := QWEN35_TEMPLATE;
    E.Load(ModelFile, Opts(LOCAL_FORMAT_AUTO, 1024));
    CheckEq(E.ChatFormatUsed, 'the model''s own template', 'a thinking model: its own template');
    CheckEq(E.PromptText(Ask('Hi')),
      '<|im_start|>user'#10'Hi<|im_end|>'#10'<|im_start|>assistant'#10'<think>'#10#10'</think>'#10#10,
      'with thinking switched off on the reply');

    { --- Gemma 4: written out here --- }
    GTemplate := GEMMA4_TEMPLATE;
    GApplied := '';
    E.Load(ModelFile, Opts('', 1024));
    CheckEq(E.ChatFormatUsed, 'gemma4 (the model''s own)', 'Gemma 4 is told by its template');
    CheckEq(E.PromptText(Ask(' Hi ')), '<|turn>user'#10'Hi<turn|>'#10'<|turn>model'#10, 'and written out by PasClaw');
    CheckEq(GApplied, '', 'llama.cpp is not asked to');
    Say('Hello.');
    N := Length(GDecoded);
    CheckEq(E.Generate(Ask('Hi'), 16, 0, nil, St), 'Hello.', 'it answers');
    Check(Copy(DecodedText(N), 1, 11) = '<s><|turn>u', 'after one start token: ' + Copy(DecodedText(N), 1, 14));

    { --- K2-Horizon: written out here too --- }
    GTemplate := K2_TEMPLATE;
    GApplied := '';
    E.Load(ModelFile, Opts('', 1024));
    CheckEq(E.ChatFormatUsed, 'k2-horizon (the model''s own)', 'K2-Horizon is told by its template');
    CheckEq(E.PromptText(Ask('Hi')),
      '<|ifm|im_start|>user'#10'Hi<|ifm|im_end|><|ifm|im_start|>assistant'#10'<ifm|think>'#10'</ifm|think>'#10,
      'and written out by PasClaw, thinking off');
    CheckEq(GApplied, '', 'llama.cpp is not asked to');
    Say('Hello.');
    E.Generate(Ask('Hi'), 16, 0, nil, St);
    SetLength(M, 3);
    M[0] := LocalMsg('user', 'Hi');
    M[1] := LocalMsg('assistant', 'Hello.');
    M[2] := LocalMsg('user', 'And?');
    Say('Yes.');
    Calls := GRemoves;
    CheckEq(E.Generate(M, 16, 0, nil, St), 'Yes.', 'its second turn');
    CheckEq(St.PromptRead, Length('<|ifm|im_end|><|ifm|im_start|>user'#10'And?<|ifm|im_end|><|ifm|im_start|>assistant'#10'<ifm|think>'#10'</ifm|think>'#10),
      'reads only what is new');
    CheckEq(GRemoves, Calls, 'with nothing to forget');

    { --- a format named in the settings replaces the model's --- }
    GTemplate := CHATML_TEMPLATE;
    E.Load(ModelFile, Opts('Plain', 1024));
    CheckEq(E.ChatFormatUsed, 'plain (chosen in the settings)', 'a format named in the settings');
    CheckEq(E.PromptText(Ask('Hi')), '[user]Hi[assistant]', 'is the one used');
    E.Load(ModelFile, Opts('gemma4', 1024));
    CheckEq(E.ChatFormatUsed, 'gemma4 (chosen in the settings)', 'gemma4 can be named too');
    Check(Has(E.PromptText(Ask('Hi')), '<|turn>user'), 'for a model whose template is another');
    Err := '';
    try
      E.Load(ModelFile, Opts('no-such-format', 1024));
    except
      on X: ELocalModel do Err := X.Message;
    end;
    Check(Has(Err, 'no chat format named "no-such-format"'), 'a name llama.cpp does not know: ' + Err);
    Check(not E.Loaded, 'and the model is not left loaded');

    { --- no template in the file, or one llama.cpp cannot render --- }
    GTemplate := '';
    E.Load(ModelFile, Opts('', 1024));
    CheckEq(E.ChatFormatUsed, 'chatml (a guess: the file has no template)', 'no template: chatml, said to be a guess');
    Check(Has(E.PromptText(Ask('Hi')), '<|im_start|>user'), 'and used');
    GTemplate := '{{ something llama.cpp does not know }}';
    E.Load(ModelFile, Opts('', 1024));
    CheckEq(E.ChatFormatUsed, 'chatml (a guess: llama.cpp cannot render the file''s template)',
      'a template llama.cpp cannot render: the same, with the reason');
    { the family's format, by the file's name, only if llama.cpp has it }
    GTemplate := '';
    Other := ExtractFilePath(ModelFile) + 'zephyr-' + ExtractFileName(ModelFile);
    with TFileStream.Create(Other, fmCreate) do Free;
    try
      E.Load(Other, Opts('', 1024));
      CheckEq(E.ChatFormatUsed, 'chatml (a guess: the file has no template)',
        'a family format llama.cpp does not have is not used');
      Check(Has(E.PromptText(Ask('Hi')), '<|im_start|>user'), 'chatml is');
    finally
      DeleteFile(Other);
    end;
    Other := ExtractFilePath(ModelFile) + 'gemma-2-' + ExtractFileName(ModelFile);
    with TFileStream.Create(Other, fmCreate) do Free;
    try
      E.Load(Other, Opts('', 1024));
      CheckEq(E.ChatFormatUsed, 'gemma (a guess: the file has no template)', 'one it has is');
    finally
      DeleteFile(Other);
    end;

    { --- loads that fail --- }
    GTemplate := CHATML_TEMPLATE;
    GFailModel := True;
    Calls := GModelsFreed;
    Err := '';
    try
      E.Load(ModelFile, Opts('', 1024));
    except
      on X: ELocalModel do Err := X.Message;
    end;
    GFailModel := False;
    Check(Has(Err, 'could not load ' + ExtractFileName(ModelFile)) and Has(Err, 'b11985'),
      'a file llama.cpp refuses: ' + Err);
    Check(not E.Loaded, 'nothing is loaded then');
    GFailContext := True;
    Calls := GModelsFreed;
    Err := '';
    try
      E.Load(ModelFile, Opts('', 1024));
    except
      on X: ELocalModel do Err := X.Message;
    end;
    GFailContext := False;
    Check(Has(Err, 'could not make a context') and Has(Err, '1024'), 'no context for it: ' + Err);
    CheckEq(GModelsFreed, Calls + 1, 'the model it had loaded is freed');
    Check(not E.Loaded, 'and nothing is loaded');

    { the window is kept within its bounds }
    E.Load(ModelFile, Opts('', 10));
    CheckEq(Integer(GCtxParams.n_ctx), LOCAL_CTX_MIN, 'a window too small is the smallest');
    Calls := GContextsFreed;
    E.Unload;
    CheckEq(GContextsFreed, Calls + 1, 'unload frees the context');
    E.Unload;
    CheckEq(GContextsFreed, Calls + 1, 'once');
  finally
    GEngine := nil;
    C.Free;
    P.Free;
    E.Free;
    LlamaSetLoadedForTest(False);
  end;
end;

procedure TestThreads;
begin
  CheckEq(LlamaAutoThreads(0), 1, 'threads: none counted is one');
  CheckEq(LlamaAutoThreads(1), 1, 'threads: one processor');
  CheckEq(LlamaAutoThreads(2), 1, 'threads: two leaves one free');
  CheckEq(LlamaAutoThreads(4), 3, 'threads: four leaves one free');
  CheckEq(LlamaAutoThreads(5), 2, 'threads: above four, half (the others are the same cores again)');
  CheckEq(LlamaAutoThreads(8), 4, 'threads: eight');
  CheckEq(LlamaAutoThreads(32), 16, 'threads: thirty-two');
  {$IF Defined(MSWINDOWS) and (Defined(CPUX64) or Defined(CPUX86_64))}
  Check(LocalEngineSupported, 'this build has the engine');
  {$ELSE}
  Check(not LocalEngineSupported, 'this build does not have the engine');
  Check(CreateLlamaEngine = nil, 'and makes none');
  Check(not LlamaCanLoad, 'nor loads the library');
  {$IFEND}
end;

var
  ModelFile: string;
  F: TFileStream;
begin
  ModelFile := IncludeTrailingPathDelimiter(GetTempDir) + 'pasclaw-local-engine-test-' +
    IntToStr(GetProcessID) + '.gguf';
  F := TFileStream.Create(ModelFile, fmCreate);
  F.Free;
  try
    TestRenderers;
    TestThinking;
    TestUtf8;
    TestFilter;
    TestBuildGuard;
    TestEngine(ModelFile);
    TestThreads;
  finally
    DeleteFile(ModelFile);
  end;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('local_engine_tests: OK');
end.
