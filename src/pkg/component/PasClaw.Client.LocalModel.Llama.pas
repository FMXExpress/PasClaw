(*
  PasClaw.Client.LocalModel.Llama - the engine that runs a GGUF model in
  this process: llama.cpp through its C API
  (PasClaw.Client.LocalModel.LlamaApi), pinned to one llama.cpp release.

  Adapted from Mem.LlamaChat.pas of FMXExpress/Short-Long-Memory-LLM (MIT):
  the load, the tokenizer calls and the generation loop come from there.
  Cancelling, the stop words, the reuse of what the model has already read,
  the fallback for a template llama.cpp does not know and the measuring are
  PasClaw's.

  It is switched on in the 64-bit Windows build only (LocalEngineSupported):
  that is where the llama.cpp DLLs are. The code compiles everywhere, with
  Delphi and with Free Pascal, and make test-local-engine runs this very
  class on Linux against stand-ins for the C functions.

  What it does that the C API alone does not:
    - the conversation is written out with the model's own template where
      llama.cpp knows it, with this program's renderer for Gemma 4, with a
      named format when the user chose one, and otherwise with a format
      guessed from the file's name -- and ChatFormatUsed says which;
    - a reasoning model answers with its thinking off, and a <think> block
      that comes anyway is not shown;
    - what the model read for the last answer stays in its memory, so a
      conversation that grows by one turn reads only the new turn;
    - Cancel stops it between two tokens, and inside the reading of a long
      prompt through llama.cpp's abort callback;
    - llama.cpp's own log is not printed; its last error is kept, and is
      what a failed load reports.

  The llama.cpp DLLs are not part of PasClaw. See docs/local-models.md.
*)
unit PasClaw.Client.LocalModel.Llama;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  PasClaw.Client.LocalModel.Host;

(* True in the build that has the engine: 64-bit Windows. *)
function LocalEngineSupported: Boolean;
(* The llama.cpp engine, or nil where LocalEngineSupported is False. *)
function CreateLlamaEngine: TLocalEngine;
(* The same class wherever it is asked for. For tests that have put their
   own functions into LlamaApi.Llama; it loads no library then. *)
function CreateLlamaEngineUnchecked: TLocalEngine;
(* How many threads a load uses when none is asked for: all but one of up
   to four processors, half of more than that (the other half is usually
   the same cores counted twice). *)
function LlamaAutoThreads(Cores: Integer): Integer;
(* What is said when llama.cpp's CPU backend stops on an instruction the
   system does not run (Windows exception C000001D). *)
function LlamaIllegalInstructionMessage: string;

implementation

uses
  SysUtils, Classes, SyncObjs, DateUtils,
  PasClaw.Client.LocalModel,
  PasClaw.Client.LocalModel.LlamaApi,
  PasClaw.Client.LocalModel.LlamaChat;

const
  { tokens of a prompt read between two looks at Cancel }
  PROMPT_CHUNK = 256;

type
  TLlamaLocalEngine = class(TLocalEngine)
  private
    FModel: PLlamaModel;
    FCtx: PLlamaContext;
    FVocab: PLlamaVocab;
    FTemplate: string;            { the file's own, '' when it has none }
    FFormat: string;              { '' = FTemplate through llama.cpp; one written out here; a built-in name }
    FFormatUsed: string;
    FReasoning: TLlamaReasoning;
    FInMemory: TLlamaTokens;      { what the context has read, in order }
    function ApplyTemplate(const Tmpl: string; const Msgs: TLocalMsgs;
      out Prompt: string): Boolean;
    function BuildPrompt(const Msgs: TLocalMsgs): string;
    function Tokenize(const Text: string; Special: Boolean): TLlamaTokens;
    function Piece(Token: TLlamaToken): UTF8String;
    procedure ChooseFormat(const Wanted, ModelPath: string);
    procedure ForgetMemory;
    procedure FreeModel;
  public
    destructor Destroy; override;
    function EngineName: string; override;
    function ChatFormatUsed: string; override;
    procedure Load(const ModelPath: string; const Opts: TLocalLoadOptions); override;
    procedure Unload; override;
    function Loaded: Boolean; override;
    function CountTokens(const Text: string): Integer; override;
    function PromptText(const Msgs: TLocalMsgs): string; override;
    function Generate(const Msgs: TLocalMsgs; MaxTokens: Integer;
      Temperature: Double; OnPiece: TLocalPieceProc;
      out Stats: TLocalGenStats): string; override;
  end;

var
  GLogLock: TCriticalSection;
  GLastError: string;        { llama.cpp's last error, one or more lines }
  GErrorOpen: Boolean;       { the line being continued is an error }

(* llama.cpp's own log: dropped, but for the errors. Called from its
   threads as well as ours. *)
procedure KeepErrors(Level: Int32; Text: PAnsiChar; UserData: Pointer); cdecl;
begin
  if (Text = nil) or (GLogLock = nil) then Exit;
  if (Level <> GGML_LOG_LEVEL_ERROR) and not ((Level = GGML_LOG_LEVEL_CONT) and GErrorOpen) then
  begin
    if Level <> GGML_LOG_LEVEL_CONT then GErrorOpen := False;
    Exit;
  end;
  GLogLock.Acquire;
  try
    GErrorOpen := True;
    GLastError := GLastError + LlamaFromUtf8(Text, -1);
    if Length(GLastError) > 2000 then
      GLastError := Copy(GLastError, Length(GLastError) - 1999, 2000);
  finally
    GLogLock.Release;
  end;
end;

procedure ClearLastError;
begin
  GLogLock.Acquire;
  try
    GLastError := '';
    GErrorOpen := False;
  finally
    GLogLock.Release;
  end;
end;

(* The last line llama.cpp logged as an error, without its function name:
   "llama_model_load: error loading model: unknown model architecture" *)
function TakeLastError: string;
var
  S: string;
  P: Integer;
begin
  GLogLock.Acquire;
  try
    S := Trim(GLastError);
  finally
    GLogLock.Release;
  end;
  { the first line says why; the ones after it say where it was noticed }
  P := Pos(#10, S);
  if P > 0 then S := Trim(Copy(S, 1, P - 1));
  Result := S;
end;

function CancelAsked(Data: Pointer): Boolean; cdecl;
begin
  Result := (Data <> nil) and TLocalEngine(Data).Cancelled;
end;

function LocalEngineSupported: Boolean;
begin
  Result := LlamaCanLoad;
end;

function CreateLlamaEngine: TLocalEngine;
begin
  if LocalEngineSupported then
    Result := TLlamaLocalEngine.Create
  else
    Result := nil;
end;

function CreateLlamaEngineUnchecked: TLocalEngine;
begin
  Result := TLlamaLocalEngine.Create;
end;

function LlamaAutoThreads(Cores: Integer): Integer;
begin
  if Cores <= 1 then Result := 1
  else if Cores <= 4 then Result := Cores - 1
  else Result := Cores div 2;
end;

function LlamaIllegalInstructionMessage: string;
begin
  Result := 'llama.cpp''s CPU backend used an instruction this system does not run ' +
    '(illegal instruction). llama.cpp picks the ggml-cpu-*.dll made for the newest ' +
    'processor features it finds, and the system has to allow them too. Seen under ' +
    'Wine on a processor with AMX: there, close the program, delete ' +
    'ggml-cpu-sapphirerapids.dll from the DLL folder and load the model again, so ' +
    'that the next best backend is taken.';
end;

function CpuCount: Integer;
begin
  {$IFDEF FPC}
  Result := GetCPUCount;
  {$ELSE}
  Result := TThread.ProcessorCount;
  {$ENDIF}
  if Result < 1 then Result := 1;
end;

{ TLlamaLocalEngine }

destructor TLlamaLocalEngine.Destroy;
begin
  Unload;
  inherited;
end;

function TLlamaLocalEngine.EngineName: string;
begin
  Result := 'llama.cpp ' + LLAMA_TAG;
end;

function TLlamaLocalEngine.ChatFormatUsed: string;
begin
  Result := FFormatUsed;
end;

function TLlamaLocalEngine.Loaded: Boolean;
begin
  Result := FCtx <> nil;
end;

procedure TLlamaLocalEngine.ForgetMemory;
begin
  SetLength(FInMemory, 0);
  if FCtx <> nil then
    Llama.memory_clear(Llama.get_memory(FCtx), True);
end;

procedure TLlamaLocalEngine.FreeModel;
begin
  SetLength(FInMemory, 0);
  if FCtx <> nil then Llama.free(FCtx);
  FCtx := nil;
  if FModel <> nil then Llama.model_free(FModel);
  FModel := nil;
  FVocab := nil;
  FTemplate := '';
  FFormat := '';
  FFormatUsed := '';
  FReasoning := lrNone;
end;

procedure TLlamaLocalEngine.Unload;
var
  Saved: Cardinal;
begin
  if (FCtx = nil) and (FModel = nil) then Exit;
  LlamaMaskFpu(Saved);
  try
    FreeModel;
  finally
    LlamaRestoreFpu(Saved);
  end;
end;

function TLlamaLocalEngine.ApplyTemplate(const Tmpl: string; const Msgs: TLocalMsgs;
  out Prompt: string): Boolean;
var
  Recs: array of TLlamaChatMessage;
  Strs: array of UTF8String;
  T, Buf: UTF8String;
  I, N: Integer;
begin
  Prompt := '';
  Result := False;
  if Length(Msgs) = 0 then Exit;
  SetLength(Recs, Length(Msgs));
  SetLength(Strs, Length(Msgs) * 2);
  N := 256;
  for I := 0 to High(Msgs) do
  begin
    { held in Strs until the call returns: the records only point at them }
    Strs[2 * I] := LlamaToUtf8(Msgs[I].Role);
    Strs[2 * I + 1] := LlamaToUtf8(Msgs[I].Content);
    Recs[I].role := PAnsiChar(Strs[2 * I]);
    Recs[I].content := PAnsiChar(Strs[2 * I + 1]);
    N := N + Length(Strs[2 * I]) + Length(Strs[2 * I + 1]) + 64;
  end;
  T := LlamaToUtf8(Tmpl);
  SetLength(Buf, N);
  N := Llama.chat_apply_template(PAnsiChar(T), @Recs[0], Length(Recs), True,
    PAnsiChar(Buf), Length(Buf));
  if N > Length(Buf) then
  begin
    SetLength(Buf, N);
    N := Llama.chat_apply_template(PAnsiChar(T), @Recs[0], Length(Recs), True,
      PAnsiChar(Buf), Length(Buf));
  end;
  if N < 0 then Exit;
  Prompt := LlamaFromUtf8(PAnsiChar(Buf), N);
  Result := True;
end;

procedure TLlamaLocalEngine.ChooseFormat(const Wanted, ModelPath: string);
var
  Probe: TLocalMsgs;
  P, W, Guess: string;
  Tmpl: PAnsiChar;
begin
  Tmpl := Llama.model_chat_template(FModel, nil);
  if Tmpl <> nil then FTemplate := LlamaFromUtf8(Tmpl, -1) else FTemplate := '';
  FReasoning := LlamaReasoningOf(FTemplate);
  SetLength(Probe, 1);
  Probe[0] := LocalMsg('user', 'hi');
  W := LowerCase(Trim(Wanted));
  if (W <> '') and (W <> LOCAL_FORMAT_AUTO) then
  begin
    { the user's choice }
    if not LlamaRendersHere(W) and not ApplyTemplate(W, Probe, P) then
      raise ELocalModel.Create('llama.cpp ' + LLAMA_TAG + ' has no chat format named "' + W +
        '". Set the chat format to Automatic, or to one of the list.');
    FFormat := W;
    FFormatUsed := W + ' (chosen in the settings)';
    Exit;
  end;
  if LlamaOwnRenderer(FTemplate) <> '' then
  begin
    FFormat := LlamaOwnRenderer(FTemplate);
    FFormatUsed := FFormat + ' (the model''s own)';
    Exit;
  end;
  if (FTemplate <> '') and ApplyTemplate(FTemplate, Probe, P) then
  begin
    FFormat := '';
    FFormatUsed := 'the model''s own template';
    Exit;
  end;
  { no template, or one llama.cpp cannot render: the family's, by the name
    of the file, and failing that the commonest one }
  Guess := GuessChatFormat(ExtractFileName(ModelPath));
  if (Guess = '') or (not LlamaRendersHere(Guess) and not ApplyTemplate(Guess, Probe, P)) then
    Guess := 'chatml';
  FFormat := Guess;
  if FTemplate = '' then
    FFormatUsed := Guess + ' (a guess: the file has no template)'
  else
    FFormatUsed := Guess + ' (a guess: llama.cpp cannot render the file''s template)';
end;

procedure TLlamaLocalEngine.Load(const ModelPath: string; const Opts: TLocalLoadOptions);
var
  Check: TLocalDllCheck;
  MP: TLlamaModelParams;
  CP: TLlamaContextParams;
  Path: UTF8String;
  Saved: Cardinal;
  Why: string;
begin
  Unload;
  if not FileExists(ModelPath) then
    raise ELocalModel.Create('The model file is not there: ' + ModelPath);
  { a test that filled LlamaApi.Llama by hand has no folder and no library }
  if not (LlamaLoaded and (LlamaLoadedDir = '')) then
  begin
    if not LlamaLoaded then
    begin
      Check := CheckLlamaDir(Opts.DllDir);
      if not Check.Ok then raise ELocalModel.Create(Check.Message);
    end;
    try
      if Opts.EngineLog then LlamaLoad(Opts.DllDir, nil)
      else LlamaLoad(Opts.DllDir, KeepErrors);
    except
      on E: ELlamaApi do raise ELocalModel.Create(E.Message);
    end;
  end;
  ClearLastError;
  LlamaMaskFpu(Saved);
  try
    try
      MP := Llama.model_default_params();
      MP.n_gpu_layers := Opts.NGpuLayers;
      Path := LlamaToUtf8(ModelPath);
      FModel := Llama.model_load_from_file(PAnsiChar(Path), MP);
      if FModel = nil then
      begin
        Why := TakeLastError;
        if Why = '' then Why := 'it is damaged, or not a GGUF model';
        raise ELocalModel.Create('llama.cpp ' + LLAMA_TAG + ' could not load ' +
          ExtractFileName(ModelPath) + ': ' + Why + '.');
      end;
      FVocab := Llama.model_get_vocab(FModel);
      ChooseFormat(Opts.ChatFormat, ModelPath);
      CP := Llama.context_default_params();
      CP.n_ctx := ClampCtx(Opts.NCtx);
      if CP.n_batch > CP.n_ctx then CP.n_batch := CP.n_ctx;
      if Opts.NThreads > 0 then CP.n_threads := Opts.NThreads
      else CP.n_threads := LlamaAutoThreads(CpuCount);
      CP.n_threads_batch := CP.n_threads;
      CP.no_perf := True;
      CP.abort_callback := @CancelAsked;
      CP.abort_callback_data := Self;
      ResetCancel;   { a Cancel meant for the model before this one }
      FCtx := Llama.init_from_model(FModel, CP);
      if FCtx = nil then
      begin
        Why := TakeLastError;
        if Why = '' then Why := 'there may not be enough memory for a window of ' +
          IntToStr(CP.n_ctx) + ' tokens';
        raise ELocalModel.Create('llama.cpp loaded ' + ExtractFileName(ModelPath) +
          ' but could not make a context for it: ' + Why + '.');
      end;
    except
      FreeModel;
      raise;
    end;
  finally
    LlamaRestoreFpu(Saved);
  end;
end;

function TLlamaLocalEngine.Tokenize(const Text: string; Special: Boolean): TLlamaTokens;
var
  U: UTF8String;
  N: Integer;
begin
  U := LlamaToUtf8(Text);
  SetLength(Result, Length(U) + 16);
  N := Llama.tokenize(FVocab, PAnsiChar(U), Length(U), @Result[0], Length(Result), Special, Special);
  if N < 0 then
  begin
    SetLength(Result, -N);
    N := Llama.tokenize(FVocab, PAnsiChar(U), Length(U), @Result[0], Length(Result), Special, Special);
  end;
  if N < 0 then raise ELocalModel.Create('llama.cpp could not tokenize the text');
  SetLength(Result, N);
end;

function TLlamaLocalEngine.Piece(Token: TLlamaToken): UTF8String;
var
  N: Integer;
begin
  SetLength(Result, 64);
  N := Llama.token_to_piece(FVocab, Token, PAnsiChar(Result), Length(Result), 0, False);
  if N < 0 then
  begin
    SetLength(Result, -N);
    N := Llama.token_to_piece(FVocab, Token, PAnsiChar(Result), Length(Result), 0, False);
  end;
  if N < 0 then N := 0;
  SetLength(Result, N);
end;

function TLlamaLocalEngine.CountTokens(const Text: string): Integer;
var
  Saved: Cardinal;
begin
  Result := 0;
  if FVocab = nil then Exit;
  LlamaMaskFpu(Saved);
  try
    try
      Result := Length(Tokenize(Text, False));
    except
      Result := 0;
    end;
  finally
    LlamaRestoreFpu(Saved);
  end;
end;

function TLlamaLocalEngine.BuildPrompt(const Msgs: TLocalMsgs): string;
begin
  if LlamaRendersHere(FFormat) then
    Exit(LlamaRender(FFormat, Msgs, True));
  if FFormat = '' then
  begin
    if not ApplyTemplate(FTemplate, Msgs, Result) then
      raise ELocalModel.Create('llama.cpp could not write the conversation out with the model''s template');
  end
  else if not ApplyTemplate(FFormat, Msgs, Result) then
    raise ELocalModel.Create('llama.cpp could not write the conversation out as ' + FFormat);
  Result := LlamaThinkingOff(Result, FReasoning, True);
end;

function TLlamaLocalEngine.PromptText(const Msgs: TLocalMsgs): string;
begin
  if not Loaded then raise ELocalModel.Create('no model is loaded');
  Result := BuildPrompt(Msgs);
end;

function TLlamaLocalEngine.Generate(const Msgs: TLocalMsgs; MaxTokens: Integer;
  Temperature: Double; OnPiece: TLocalPieceProc; out Stats: TLocalGenStats): string;
var
  Toks: TLlamaTokens;
  Tok, Bos: TLlamaToken;
  NPrompt, NCtx, Keep, Done, Chunk, I, Whole, Rc: Integer;
  Smpl: PLlamaSampler;
  Pending: UTF8String;
  Filter: TLocalReplyFilter;
  T0: TDateTime;
  Saved: Cardinal;
  Mem: PLlamaMemory;
begin
  Result := '';
  Stats.PromptTokens := 0;
  Stats.PromptRead := 0;
  Stats.ReplyTokens := 0;
  Stats.FirstTokenMs := 0;
  Stats.TotalMs := 0;
  Stats.FinishReason := 'stop';
  if FCtx = nil then raise ELocalModel.Create('no model loaded');
  if MaxTokens <= 0 then MaxTokens := LOCAL_MAX_TOKENS_DEFAULT;
  if Temperature < 0 then Temperature := 0.7;
  T0 := Now;
  Filter := nil;
  Smpl := nil;
  LlamaMaskFpu(Saved);
  try
   try
    (* the template holds the special tokens as text, and the tokenizer adds
       the one that starts a text where the model wants one *)
    Toks := Tokenize(BuildPrompt(Msgs), True);
    Bos := Llama.vocab_bos(FVocab);
    if (Bos >= 0) and (Length(Toks) >= 2) and (Toks[0] = Bos) and (Toks[1] = Bos) then
      Toks := Copy(Toks, 1, Length(Toks) - 1);   { the template wrote it as well }
    NPrompt := Length(Toks);
    NCtx := Integer(Llama.n_ctx(FCtx));
    Stats.PromptTokens := NPrompt;
    if NPrompt = 0 then raise ELocalModel.Create('the prompt is empty');
    if NPrompt >= NCtx then
      raise ELocalModel.Create('the prompt is ' + IntToStr(NPrompt) +
        ' tokens and the context window holds ' + IntToStr(NCtx));
    if NPrompt + MaxTokens > NCtx then MaxTokens := NCtx - NPrompt;

    (* what the context has already read and this prompt starts with stays;
       the rest is forgotten. A model that cannot forget part of what it
       read (llama.cpp says so) starts from nothing. *)
    Keep := 0;
    while (Keep < NPrompt) and (Keep < Length(FInMemory)) and (Toks[Keep] = FInMemory[Keep]) do
      Inc(Keep);
    if Keep >= NPrompt then Keep := NPrompt - 1;   { the last token is read again: its output is what is sampled }
    Mem := Llama.get_memory(FCtx);
    if Keep = 0 then
      Llama.memory_clear(Mem, True)
    else if Keep < Length(FInMemory) then
      if not Llama.memory_seq_rm(Mem, 0, Keep, -1) then
      begin
        Llama.memory_clear(Mem, True);
        Keep := 0;
      end;
    SetLength(FInMemory, Keep);
    Stats.PromptRead := NPrompt - Keep;

    Done := Keep;
    while Done < NPrompt do
    begin
      if Cancelled then Break;
      Chunk := NPrompt - Done;
      if Chunk > PROMPT_CHUNK then Chunk := PROMPT_CHUNK;
      Rc := Llama.decode(FCtx, Llama.batch_get_one(@Toks[Done], Chunk));
      if Rc <> 0 then
      begin
        { stopped half-way through a batch: what is in memory is not known }
        ForgetMemory;
        if Cancelled then Break;
        raise ELocalModel.Create('llama.cpp could not read the prompt (llama_decode returned ' +
          IntToStr(Rc) + ')');
      end;
      Inc(Done, Chunk);
      SetLength(FInMemory, Done);
      for I := Done - Chunk to Done - 1 do FInMemory[I] := Toks[I];
    end;

    Filter := TLocalReplyFilter.Create(StopWords, OnPiece);
    if not Cancelled then
    begin
      Smpl := Llama.sampler_chain_init(Llama.sampler_chain_default_params());
      if Temperature > 0 then
      begin
        { llama.cpp's own defaults for a chat }
        Llama.sampler_chain_add(Smpl, Llama.sampler_init_top_k(40));
        Llama.sampler_chain_add(Smpl, Llama.sampler_init_top_p(0.95, 1));
        Llama.sampler_chain_add(Smpl, Llama.sampler_init_min_p(0.05, 1));
        Llama.sampler_chain_add(Smpl, Llama.sampler_init_temp(Temperature));
        Llama.sampler_chain_add(Smpl, Llama.sampler_init_dist(LLAMA_DEFAULT_SEED));
      end
      else
        Llama.sampler_chain_add(Smpl, Llama.sampler_init_greedy());
      Pending := '';
      Stats.FinishReason := 'length';
      for I := 1 to MaxTokens do
      begin
        if Cancelled then Break;
        Tok := Llama.sampler_sample(Smpl, FCtx, -1);
        if Llama.vocab_is_eog(FVocab, Tok) then
        begin
          Stats.FinishReason := 'stop';
          Break;
        end;
        Inc(Stats.ReplyTokens);
        if Stats.ReplyTokens = 1 then Stats.FirstTokenMs := MilliSecondsBetween(Now, T0);
        Pending := Pending + Piece(Tok);
        { a token can end inside a character: the tail waits for the rest }
        Whole := Utf8Whole(Pending);
        if Whole > 0 then
        begin
          Filter.Feed(LlamaFromUtf8(PAnsiChar(Pending), Whole));
          Delete(Pending, 1, Whole);
        end;
        if Filter.Stopped then
        begin
          Stats.FinishReason := 'stop';
          Break;
        end;
        if I = MaxTokens then Break;   { nothing more will be sampled }
        Rc := Llama.decode(FCtx, Llama.batch_get_one(@Tok, 1));
        if Rc <> 0 then
        begin
          ForgetMemory;
          if Cancelled then Break;
          raise ELocalModel.Create('llama.cpp stopped while generating (llama_decode returned ' +
            IntToStr(Rc) + ')');
        end;
        SetLength(FInMemory, Length(FInMemory) + 1);
        FInMemory[High(FInMemory)] := Tok;
      end;
    end;
    (* a reply cut off at its limit can end inside a character (half an
       emoji): what is left over is not text, and is dropped *)
    Filter.Finish;
    Result := Filter.Text;
    if Cancelled then Stats.FinishReason := 'cancelled';
    Stats.TotalMs := MilliSecondsBetween(Now, T0);
   except
     on E: ELocalModel do raise;
     on E: Exception do
     begin
       { the library itself failed: what it has in memory is not known }
       SetLength(FInMemory, 0);
       if Pos('C000001D', UpperCase(E.Message)) > 0 then
         raise ELocalModel.Create(LlamaIllegalInstructionMessage);
       raise;
     end;
   end;
  finally
    if Smpl <> nil then Llama.sampler_free(Smpl);
    Filter.Free;
    LlamaRestoreFpu(Saved);
  end;
end;

initialization
  GLogLock := TCriticalSection.Create;

finalization
  { llama.cpp may still log from a thread of its own while the program
    closes: the callback sees nil and leaves }
  FreeAndNil(GLogLock);

end.
