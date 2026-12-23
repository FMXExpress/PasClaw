(*
  PasClaw.Client.LocalModel.LlamaApi - a thin binding to the llama.cpp C
  API (llama.h), loaded at run time, and the check that the library found
  is the build the records below were written for.

  Adapted from Mem.Llama.pas and Mem.DynLib.pas of
  FMXExpress/Short-Long-Memory-LLM (MIT). The LoRA, training and device
  calls of the original are left out; the wrong-build check, the backend
  plugin load and the calls a chat engine wants (prefix reuse, cancel) are
  PasClaw's.

  Only the calls the engine needs. The records are passed to llama.cpp BY
  VALUE, so their layout must be exactly that of the llama.h the library
  was built from: they are pinned to LLAMA_TAG. llama.cpp changes these
  records often and keeps the function names, so a library of another build
  loads, binds every name, and then reads the parameters wrongly without a
  word. LlamaVerifyBuild is what stops that at load time:

    1. every function bound must be exported (an older build lacks some);
    2. ggml_commit() must be the commit of LLAMA_TAG, where the library
       says what it was built from (the official release does);
    3. llama_version() must be the version of LLAMA_TAG;
    4. llama_model_default_params and llama_context_default_params are
       called into a buffer full of a marker byte: how far they write must
       be the size of our record, and the defaults they write must sit at
       the offsets our record has them.

  The calls are fields of one record (Llama) so that a test can put its own
  functions there and run the engine with no library at all.

  The llama.cpp libraries are not part of PasClaw. See docs/local-models.md.
*)
unit PasClaw.Client.LocalModel.LlamaApi;

{$IFDEF FPC}
  {$MODE DELPHI}
  {$PACKRECORDS C}
{$ELSE}
  {$ALIGN 8}
  {$MINENUMSIZE 4}
{$ENDIF}
{$H+}

interface

uses
  SysUtils;

const
  (* The llama.cpp release the records match. Changing it means checking
     every record and default below against that tag's llama.h. *)
  LLAMA_TAG = 'b11985';
  LLAMA_TAG_COMMIT = '6d194531e1e5876d5d1a0641ce3ca7dae23f94ad';
  LLAMA_TAG_VERSION = '0.8.0';

  LLAMA_DEFAULT_SEED = $FFFFFFFF;
  GGML_LOG_LEVEL_WARN = 3;
  GGML_LOG_LEVEL_ERROR = 4;
  GGML_LOG_LEVEL_CONT = 5;

type
  PLlamaModel = Pointer;
  PLlamaContext = Pointer;
  PLlamaVocab = Pointer;
  PLlamaSampler = Pointer;
  PLlamaMemory = Pointer;
  TLlamaToken = Int32;
  PLlamaToken = ^TLlamaToken;
  TLlamaTokens = array of TLlamaToken;
  TLlamaSize = NativeUInt;   { size_t }

  TLlamaModelParams = record
    devices: Pointer;
    tensor_buft_overrides: Pointer;
    n_gpu_layers: Int32;
    split_mode: Int32;
    load_mode: Int32;
    lazy_mode: Int32;
    main_gpu: Int32;
    tensor_split: Pointer;
    progress_callback: Pointer;
    progress_callback_user_data: Pointer;
    kv_overrides: Pointer;
    vocab_only: Boolean;
    check_tensors: Boolean;
    use_extra_bufts: Boolean;
    no_host: Boolean;
    no_alloc: Boolean;
    load_mtp: Boolean;
  end;

  TLlamaContextParams = record
    n_ctx: UInt32;
    n_batch: UInt32;
    n_ubatch: UInt32;
    n_seq_max: UInt32;
    n_rs_seq: UInt32;
    n_outputs_max: UInt32;
    n_outputs_max_per_seq: UInt32;
    n_threads: Int32;
    n_threads_batch: Int32;
    ctx_type: Int32;
    rope_scaling_type: Int32;
    pooling_type: Int32;
    attention_type: Int32;
    flash_attn_type: Int32;
    rope_freq_base: Single;
    rope_freq_scale: Single;
    yarn_ext_factor: Single;
    yarn_attn_factor: Single;
    yarn_beta_fast: Single;
    yarn_beta_slow: Single;
    yarn_orig_ctx: UInt32;
    defrag_thold: Single;
    cb_eval: Pointer;
    cb_eval_user_data: Pointer;
    type_k: Int32;
    type_v: Int32;
    moe_cache_size: TLlamaSize;
    abort_callback: Pointer;
    abort_callback_data: Pointer;
    embeddings: Boolean;
    offload_kqv: Boolean;
    no_perf: Boolean;
    op_offload: Boolean;
    swa_full: Boolean;
    kv_unified: Boolean;
    samplers: Pointer;
    n_samplers: TLlamaSize;
    ctx_other: Pointer;
  end;

  TLlamaBatch = record
    n_tokens: Int32;
    token: PLlamaToken;
    embd: Pointer;
    pos: Pointer;
    n_seq_id: Pointer;
    seq_id: Pointer;
    logits: Pointer;
  end;

  TLlamaSamplerChainParams = record
    no_perf: Boolean;
  end;

  TLlamaChatMessage = record
    role: PAnsiChar;
    content: PAnsiChar;
  end;
  PLlamaChatMessage = ^TLlamaChatMessage;

  TLlamaLogCallback = procedure(Level: Int32; Text: PAnsiChar; UserData: Pointer); cdecl;
  { true = stop the llama_decode in hand }
  TLlamaAbortCallback = function(Data: Pointer): Boolean; cdecl;

  (* How a C function that returns a record of more than 16 bytes is really
     called on x86-64, Windows and System V alike: the caller passes the
     address of the result as a hidden first argument and gets it back.
     Declared so, the same function can be pointed at a buffer larger than
     our record, which is how LlamaVerifyBuild sees how much it writes. *)
  TLlamaFillProc = function(Buf: Pointer): Pointer; cdecl;

  TLlamaApi = record
    backend_init: procedure; cdecl;
    log_set: procedure(Callback: TLlamaLogCallback; UserData: Pointer); cdecl;
    model_default_params: function: TLlamaModelParams; cdecl;
    context_default_params: function: TLlamaContextParams; cdecl;
    sampler_chain_default_params: function: TLlamaSamplerChainParams; cdecl;
    model_load_from_file: function(Path: PAnsiChar; Params: TLlamaModelParams): PLlamaModel; cdecl;
    model_free: procedure(Model: PLlamaModel); cdecl;
    init_from_model: function(Model: PLlamaModel; Params: TLlamaContextParams): PLlamaContext; cdecl;
    free: procedure(Ctx: PLlamaContext); cdecl;
    n_ctx: function(Ctx: PLlamaContext): UInt32; cdecl;
    n_batch: function(Ctx: PLlamaContext): UInt32; cdecl;
    model_get_vocab: function(Model: PLlamaModel): PLlamaVocab; cdecl;
    (* nil when the file has no template *)
    model_chat_template: function(Model: PLlamaModel; Name: PAnsiChar): PAnsiChar; cdecl;
    vocab_is_eog: function(Vocab: PLlamaVocab; Token: TLlamaToken): Boolean; cdecl;
    vocab_bos: function(Vocab: PLlamaVocab): TLlamaToken; cdecl;
    (* Tmpl is a template's text, or the name of one llama.cpp has built in.
       The length of the prompt; -1 when the template is not one it knows. *)
    chat_apply_template: function(Tmpl: PAnsiChar; Chat: PLlamaChatMessage; NMsg: TLlamaSize;
      AddAss: Boolean; Buf: PAnsiChar; Len: Int32): Int32; cdecl;
    tokenize: function(Vocab: PLlamaVocab; Text: PAnsiChar; TextLen: Int32; Tokens: PLlamaToken;
      NTokensMax: Int32; AddSpecial, ParseSpecial: Boolean): Int32; cdecl;
    token_to_piece: function(Vocab: PLlamaVocab; Token: TLlamaToken; Buf: PAnsiChar; Len: Int32;
      LStrip: Int32; Special: Boolean): Int32; cdecl;
    batch_get_one: function(Tokens: PLlamaToken; NTokens: Int32): TLlamaBatch; cdecl;
    (* 0 = done, 2 = stopped by the abort callback *)
    decode: function(Ctx: PLlamaContext; Batch: TLlamaBatch): Int32; cdecl;
    get_memory: function(Ctx: PLlamaContext): PLlamaMemory; cdecl;
    memory_clear: procedure(Mem: PLlamaMemory; Data: Boolean); cdecl;
    (* Forget positions P0 up to P1 (-1 = the end) of sequence Seq. False
       when this kind of model cannot forget part of a sequence. *)
    memory_seq_rm: function(Mem: PLlamaMemory; Seq, P0, P1: Int32): Boolean; cdecl;
    sampler_chain_init: function(Params: TLlamaSamplerChainParams): PLlamaSampler; cdecl;
    sampler_chain_add: procedure(Chain, Smpl: PLlamaSampler); cdecl;
    sampler_init_greedy: function: PLlamaSampler; cdecl;
    sampler_init_dist: function(Seed: UInt32): PLlamaSampler; cdecl;
    sampler_init_temp: function(Temp: Single): PLlamaSampler; cdecl;
    sampler_init_top_k: function(K: Int32): PLlamaSampler; cdecl;
    sampler_init_top_p: function(P: Single; MinKeep: TLlamaSize): PLlamaSampler; cdecl;
    sampler_init_min_p: function(P: Single; MinKeep: TLlamaSize): PLlamaSampler; cdecl;
    sampler_sample: function(Smpl: PLlamaSampler; Ctx: PLlamaContext; Idx: Int32): TLlamaToken; cdecl;
    sampler_free: procedure(Smpl: PLlamaSampler); cdecl;
    { from ggml.dll: the backends are plugins, see LlamaLoad }
    backend_load_all_from_path: procedure(Dir: PAnsiChar); cdecl;
    (* The backend of that name ("CPU"), nil when none was loaded. *)
    backend_reg_by_name: function(Name: PAnsiChar): Pointer; cdecl;
    version: function: PAnsiChar; cdecl;
    { from ggml-base.dll; optional: nil in a library that does not export it }
    ggml_commit: function: PAnsiChar; cdecl;
  end;

  ELlamaApi = class(Exception);

  (* What LlamaVerifyBuild looks at, apart from the library itself: here so
     that a test can describe a library that does not exist. *)
  TLlamaBuildFacts = record
    Missing: string;             { required names not exported, space-separated }
    Commit: string;              { ggml_commit(), '' when not exported }
    Version: string;             { llama_version(), '' when not exported }
    ModelFill: TLlamaFillProc;   { llama_model_default_params }
    ContextFill: TLlamaFillProc; { llama_context_default_params }
  end;

var
  Llama: TLlamaApi;

(* The names LlamaLoad binds and LlamaVerifyBuild insists on, in llama.dll. *)
function LlamaRequiredCount: Integer;
function LlamaRequiredName(Index: Integer): string;

(* How many bytes Fill writes into a buffer of Cap bytes it is handed: the
   offset past the last byte that is not the marker any more, tried with two
   markers so that a byte whose value happens to be one of them still
   counts. -1 when it wrote up to the very end of the buffer (and so,
   maybe, past it). *)
function LlamaFillExtent(Fill: TLlamaFillProc; Cap: Integer): Integer;

(* '' when the library is the build of LLAMA_TAG as far as can be told;
   else what is wrong, as a sentence fragment ("it is llama.cpp commit
   abc1234"). Does not raise. On a processor that is not x86-64 the default
   parameters are not probed: there the hidden argument travels elsewhere. *)
function LlamaVerifyBuild(const Facts: TLlamaBuildFacts): string;
(* The whole message for the user, given what LlamaVerifyBuild said. *)
function LlamaWrongBuildMessage(const Dir, Why: string): string;

(* Does this build of the program know how to load the library at all? *)
function LlamaCanLoad: Boolean;
(* Loads llama.cpp from Dir, checks the build, sets the log callback, loads
   the backend plugins of Dir and starts the backend. Raises ELlamaApi with
   a message for the user; then nothing stays loaded, and another folder
   can be tried. Once it has succeeded the library stays for the life of
   the process and a second call with the same folder does nothing. *)
procedure LlamaLoad(const Dir: string; Log: TLlamaLogCallback);
function LlamaLoaded: Boolean;
function LlamaLoadedDir: string;
(* What the library last looked at said about itself, loaded or refused:
   "commit 6d194531e, version 0.8.0-dev, model parameters 80 of 80 bytes,
   context parameters 168 of 168 bytes". For a log or a bug report. *)
function LlamaBuildSeen: string;
(* For tests: Llama was filled in by hand; count it as loaded (or not). *)
procedure LlamaSetLoadedForTest(Loaded: Boolean);

(* ggml's kernels need the C default for floating-point exceptions, masked
   (inf and NaN, no trap); Delphi and Free Pascal unmask them, per thread.
   Every thread that calls llama.cpp masks them first and puts back what
   was there. *)
procedure LlamaMaskFpu(out Saved: Cardinal);
procedure LlamaRestoreFpu(Saved: Cardinal);

function LlamaToUtf8(const S: string): UTF8String;
(* Len < 0: up to the terminating zero. *)
function LlamaFromUtf8(P: PAnsiChar; Len: Integer): string;

implementation

uses
  Math
  {$IFDEF FPC}, dynlibs{$ENDIF}
  {$IFDEF MSWINDOWS}{$IFDEF FPC}, Windows{$ELSE}, Winapi.Windows{$ENDIF}{$ENDIF}
  {$IF not Defined(FPC) and Defined(POSIX)}, Posix.Dlfcn{$IFEND};

(* sizes and offsets from a C compiler for llama.h at LLAMA_TAG (x86-64):
   a record edited out of step fails the build, not the first llama_decode *)
{$IF SizeOf(Pointer) = 8}
  {$IF (SizeOf(TLlamaModelParams) <> 80) or (SizeOf(TLlamaContextParams) <> 168) or
       (SizeOf(TLlamaBatch) <> 56) or (SizeOf(TLlamaChatMessage) <> 16) or
       (SizeOf(TLlamaSamplerChainParams) <> 1)}
    {$MESSAGE ERROR 'LlamaApi: record layout does not match llama.h at LLAMA_TAG'}
  {$IFEND}
{$IFEND}

const
  REQUIRED: array[0..33] of string = (
    'llama_backend_init', 'llama_log_set', 'llama_model_default_params',
    'llama_context_default_params', 'llama_sampler_chain_default_params',
    'llama_model_load_from_file', 'llama_model_free', 'llama_init_from_model',
    'llama_free', 'llama_n_ctx', 'llama_n_batch', 'llama_model_get_vocab',
    'llama_model_chat_template', 'llama_vocab_is_eog', 'llama_vocab_bos',
    'llama_chat_apply_template', 'llama_tokenize', 'llama_token_to_piece',
    'llama_batch_get_one', 'llama_decode', 'llama_get_memory', 'llama_memory_clear',
    'llama_memory_seq_rm', 'llama_sampler_chain_init', 'llama_sampler_chain_add',
    'llama_sampler_init_greedy', 'llama_sampler_init_dist', 'llama_sampler_init_temp',
    'llama_sampler_init_top_k', 'llama_sampler_init_top_p', 'llama_sampler_init_min_p',
    'llama_sampler_sample', 'llama_sampler_free', 'llama_version');

  { where the last field of each record ends: the least a fill must write }
  MODEL_PARAMS_FIELDS_END = 78;
  CONTEXT_PARAMS_FIELDS_END = 168;
  PROBE_CAP = 1024;
  PROBE_SLACK = 8192;

type
  {$IFDEF FPC}
  TLibHandle = dynlibs.TLibHandle;
  {$ELSE}
  TLibHandle = NativeUInt;
  {$ENDIF}

var
  GLoaded: Boolean = False;
  GDir: string = '';
  GSeen: string = '';

function LlamaRequiredCount: Integer;
begin
  Result := Length(REQUIRED);
end;

function LlamaRequiredName(Index: Integer): string;
begin
  if (Index >= 0) and (Index <= High(REQUIRED)) then
    Result := REQUIRED[Index]
  else
    Result := '';
end;

function LlamaToUtf8(const S: string): UTF8String;
begin
  {$IFDEF FPC}
  SetString(Result, PAnsiChar(S), Length(S));
  {$ELSE}
  Result := UTF8Encode(S);
  {$ENDIF}
end;

function LlamaStrLen(P: PAnsiChar): Integer;
begin
  Result := 0;
  if P = nil then Exit;
  while P[Result] <> #0 do Inc(Result);
end;

function LlamaFromUtf8(P: PAnsiChar; Len: Integer): string;
{$IFNDEF FPC}
var
  U: UTF8String;
{$ENDIF}
begin
  Result := '';
  if Len < 0 then Len := LlamaStrLen(P);
  if (P = nil) or (Len <= 0) then Exit;
  {$IFDEF FPC}
  { a Free Pascal string holds UTF-8 as it is, here as everywhere in PasClaw }
  SetString(Result, P, Len);
  {$ELSE}
  SetString(U, P, Len);
  Result := UTF8ToString(U);
  {$ENDIF}
end;

{ MXCSR is the x86 register the masks live in: that is the platform meant }
{$IFNDEF FPC}{$WARN SYMBOL_PLATFORM OFF}{$ENDIF}

procedure LlamaMaskFpu(out Saved: Cardinal);
begin
  {$IF Defined(CPUX64) or Defined(CPUX86_64) or Defined(CPUX86) or Defined(CPUI386)}
  Saved := GetMXCSR;
  { all six exceptions masked, rounding and the rest as they were }
  SetMXCSR(Saved or $1F80);
  {$ELSE}
  Saved := 0;
  SetExceptionMask([exInvalidOp, exDenormalized, exZeroDivide, exOverflow, exUnderflow, exPrecision]);
  {$IFEND}
end;

procedure LlamaRestoreFpu(Saved: Cardinal);
begin
  {$IF Defined(CPUX64) or Defined(CPUX86_64) or Defined(CPUX86) or Defined(CPUI386)}
  { the flags the library raised meanwhile would trap at once: drop them }
  SetMXCSR(Saved and not Cardinal($3F));
  {$IFEND}
end;

{$IFNDEF FPC}{$WARN SYMBOL_PLATFORM ON}{$ENDIF}

{ ---- the wrong-build check ---- }

function LlamaFillExtent(Fill: TLlamaFillProc; Cap: Integer): Integer;
const
  MARKS: array[0..1] of Byte = ($A5, $5A);
var
  Buf: array of Byte;
  M, I, E: Integer;
begin
  Result := 0;
  if not Assigned(Fill) or (Cap <= 0) then Exit;
  { room past what is looked at: a record that outgrew Cap must not run
    off the end of the buffer }
  SetLength(Buf, Cap + PROBE_SLACK);
  for M := 0 to High(MARKS) do
  begin
    FillChar(Buf[0], Length(Buf), MARKS[M]);
    Fill(@Buf[0]);
    E := 0;
    for I := Cap - 1 downto 0 do
      if Buf[I] <> MARKS[M] then
      begin
        E := I + 1;
        Break;
      end;
    if E > Result then Result := E;
  end;
  if Result >= Cap then Result := -1;
end;

function ShortCommit(const S: string): string;
begin
  Result := Copy(S, 1, 9);
end;

function IsHex(const S: string): Boolean;
var
  I: Integer;
begin
  Result := S <> '';
  for I := 1 to Length(S) do
    if not CharInSet(S[I], ['0'..'9', 'a'..'f', 'A'..'F']) then Exit(False);
end;

function ExtentText(E: Integer): string;
begin
  if E < 0 then Result := 'more than ' + IntToStr(PROBE_CAP)
  else Result := IntToStr(E);
end;

function ProbeDefaults(const Facts: TLlamaBuildFacts): string;
var
  Buf: array of Byte;
  E: Integer;
  MP: ^TLlamaModelParams;
  CP: ^TLlamaContextParams;
begin
  Result := '';
  if not Assigned(Facts.ModelFill) or not Assigned(Facts.ContextFill) then Exit;
  E := LlamaFillExtent(Facts.ModelFill, PROBE_CAP);
  if (E < MODEL_PARAMS_FIELDS_END) or (E > SizeOf(TLlamaModelParams)) then
    Exit('its model parameters are ' + ExtentText(E) + ' bytes where ' + LLAMA_TAG + ' has ' +
      IntToStr(SizeOf(TLlamaModelParams)));
  E := LlamaFillExtent(Facts.ContextFill, PROBE_CAP);
  if (E < CONTEXT_PARAMS_FIELDS_END) or (E > SizeOf(TLlamaContextParams)) then
    Exit('its context parameters are ' + ExtentText(E) + ' bytes where ' + LLAMA_TAG + ' has ' +
      IntToStr(SizeOf(TLlamaContextParams)));
  { the same size can still be other fields: the defaults of LLAMA_TAG must
    be where our records have them }
  SetLength(Buf, PROBE_CAP + PROBE_SLACK);
  FillChar(Buf[0], PROBE_CAP, 0);
  Facts.ModelFill(@Buf[0]);
  MP := @Buf[0];
  if (MP^.n_gpu_layers <> -1) or (MP^.split_mode <> 1) or (MP^.main_gpu <> 0) or
     (Byte(MP^.vocab_only) <> 0) or (Byte(MP^.check_tensors) <> 0) or
     (Byte(MP^.use_extra_bufts) <> 1) or (Byte(MP^.no_host) <> 0) or
     (Byte(MP^.no_alloc) <> 0) or (Byte(MP^.load_mtp) <> 0) or
     (MP^.devices <> nil) or (MP^.kv_overrides <> nil) then
    Exit('its default model parameters are not those of ' + LLAMA_TAG);
  FillChar(Buf[0], PROBE_CAP, 0);
  Facts.ContextFill(@Buf[0]);
  CP := @Buf[0];
  if (CP^.n_ctx <> 512) or (CP^.n_batch <> 2048) or (CP^.n_ubatch <> 512) or
     (CP^.n_seq_max <> 1) or (CP^.n_rs_seq <> 0) or (CP^.n_outputs_max_per_seq <> 1) or
     (CP^.n_threads <= 0) or (CP^.n_threads <> CP^.n_threads_batch) or
     (CP^.flash_attn_type <> -1) or
     (CP^.yarn_ext_factor <> -1) or (CP^.yarn_beta_slow <> -1) or (CP^.defrag_thold <> -1) or
     (CP^.type_k <> 1) or (CP^.type_v <> 1) or (CP^.moe_cache_size <> 0) or
     (CP^.abort_callback <> nil) or
     (Byte(CP^.embeddings) <> 0) or (Byte(CP^.offload_kqv) <> 1) or (Byte(CP^.no_perf) <> 1) or
     (Byte(CP^.op_offload) <> 1) or (Byte(CP^.swa_full) <> 1) or (Byte(CP^.kv_unified) <> 0) or
     (CP^.samplers <> nil) or (CP^.n_samplers <> 0) or (CP^.ctx_other <> nil) then
    Exit('its default context parameters are not those of ' + LLAMA_TAG);
end;

function LlamaVerifyBuild(const Facts: TLlamaBuildFacts): string;
var
  C, V: string;
begin
  Result := '';
  if Trim(Facts.Missing) <> '' then
    Exit('it lacks ' + Trim(Facts.Missing));
  C := LowerCase(Trim(Facts.Commit));
  { a build from a source archive says "unknown": then the rest decides }
  if IsHex(C) and (Length(C) >= 7) and (Copy(LLAMA_TAG_COMMIT, 1, Length(C)) <> C) then
    Exit('it is llama.cpp commit ' + ShortCommit(C) + ', and ' + LLAMA_TAG + ' is ' +
      ShortCommit(LLAMA_TAG_COMMIT));
  V := Trim(Facts.Version);
  { "0.8.0", or "0.8.0-dev" as the release build says }
  if (V <> LLAMA_TAG_VERSION) and (Copy(V, 1, Length(LLAMA_TAG_VERSION) + 1) <> LLAMA_TAG_VERSION + '-') then
  begin
    if V = '' then V := 'unknown';
    Exit('it is llama.cpp version ' + V + ', and ' + LLAMA_TAG + ' is ' + LLAMA_TAG_VERSION);
  end;
  {$IF Defined(CPUX64) or Defined(CPUX86_64)}
  Result := ProbeDefaults(Facts);
  {$IFEND}
end;

function LlamaWrongBuildMessage(const Dir, Why: string): string;
begin
  Result := 'The llama.dll in ' + Dir + ' is not llama.cpp ' + LLAMA_TAG + ': ' + Why +
    '. Studio works with exactly that build, because llama.cpp changes its parameter ' +
    'records between builds. Download llama-' + LLAMA_TAG + '-bin-win-cpu-x64.zip from ' +
    'https://github.com/ggml-org/llama.cpp/releases/tag/' + LLAMA_TAG +
    ' and replace every DLL in the folder with the ones in it.';
end;

{ ---- loading ---- }

(* A system error text as a sentence: "Module not found." *)
function Sentence(const S: string): string;
begin
  Result := Trim(S);
  while (Result <> '') and CharInSet(Result[Length(Result)], ['.', ' ', #13, #10]) do
    SetLength(Result, Length(Result) - 1);
  if Result = '' then Result := 'no reason given';
  Result := Result + '.';
end;

function LlamaCanLoad: Boolean;
begin
  {$IF Defined(MSWINDOWS) and (Defined(CPUX64) or Defined(CPUX86_64))}
  Result := True;
  {$ELSE}
  Result := False;
  {$IFEND}
end;

function LlamaLoaded: Boolean;
begin
  Result := GLoaded;
end;

function LlamaLoadedDir: string;
begin
  Result := GDir;
end;

function LlamaBuildSeen: string;
begin
  Result := GSeen;
end;

function DescribeBuild(const Facts: TLlamaBuildFacts): string;
var
  C, V: string;
begin
  C := Trim(Facts.Commit);
  if C = '' then C := 'not said';
  V := Trim(Facts.Version);
  if V = '' then V := 'not said';
  Result := 'commit ' + C + ', version ' + V;
  if Facts.Missing <> '' then Exit(Result + ', lacks ' + Facts.Missing);
  {$IF Defined(CPUX64) or Defined(CPUX86_64)}
  if Assigned(Facts.ModelFill) and Assigned(Facts.ContextFill) then
    Result := Result + ', model parameters ' + IntToStr(LlamaFillExtent(Facts.ModelFill, 1024)) +
      ' of ' + IntToStr(SizeOf(TLlamaModelParams)) + ' bytes, context parameters ' +
      IntToStr(LlamaFillExtent(Facts.ContextFill, 1024)) + ' of ' +
      IntToStr(SizeOf(TLlamaContextParams)) + ' bytes';
  {$IFEND}
end;

procedure LlamaSetLoadedForTest(Loaded: Boolean);
begin
  GLoaded := Loaded;
  if not Loaded then GDir := '';
end;

{$IF Defined(MSWINDOWS) and (Defined(CPUX64) or Defined(CPUX86_64))}

function LibLoad(const Path: string; out Err: string): TLibHandle;
begin
  Err := '';
  {$IFDEF FPC}
  Result := dynlibs.LoadLibrary(Path);
  if Result = 0 then Err := GetLoadErrorStr;
  {$ELSE}
  Result := LoadLibrary(PChar(Path));
  if Result = 0 then Err := SysErrorMessage(GetLastError);
  {$ENDIF}
end;

function LibSymbol(Lib: TLibHandle; const Name: string): Pointer;
begin
  if Lib = 0 then Exit(nil);
  {$IFDEF FPC}
  Result := GetProcedureAddress(Lib, AnsiString(Name));
  {$ELSE}
  Result := GetProcAddress(Lib, PChar(Name));
  {$ENDIF}
end;

procedure LibFree(Lib: TLibHandle);
begin
  if Lib = 0 then Exit;
  {$IFDEF FPC}
  UnloadLibrary(Lib);
  {$ELSE}
  FreeLibrary(Lib);
  {$ENDIF}
end;

(* The same address under another function type. *)
procedure CopyProc(var Src; var Dst);
begin
  Pointer(Dst) := Pointer(Src);
end;

procedure LlamaLoad(const Dir: string; Log: TLlamaLogCallback);
var
  Base, Err, Missing, Why: string;
  HLlama, HGgml, HBase: TLibHandle;
  Api: TLlamaApi;
  Facts: TLlamaBuildFacts;
  Saved: Cardinal;
  DirUtf8: UTF8String;

  procedure Bind(var Proc; const Sym: string);
  begin
    Pointer(Proc) := LibSymbol(HLlama, Sym);
    if Pointer(Proc) = nil then Missing := Missing + ' ' + Sym;
  end;

  procedure BindIn(Lib: TLibHandle; var Proc; const Sym: string);
  begin
    Pointer(Proc) := LibSymbol(Lib, Sym);
  end;

  procedure Fail(const Text: string);
  begin
    LibFree(HLlama);
    LibFree(HGgml);
    LibFree(HBase);
    raise ELlamaApi.Create(Text);
  end;

var
  I: Integer;
begin
  if GLoaded then
  begin
    { the library stays for the life of the process: another folder takes a
      restart, and saying so beats loading a second llama.dll }
    if not SameText(ExcludeTrailingPathDelimiter(GDir), ExcludeTrailingPathDelimiter(Dir)) then
      raise ELlamaApi.Create('The llama.cpp DLLs are already loaded from ' + GDir +
        '. Restart Studio to use the ones in ' + Dir + '.');
    Exit;
  end;
  Base := IncludeTrailingPathDelimiter(Dir);
  HLlama := 0;
  HGgml := 0;
  HBase := 0;
  { lets llama.dll find ggml.dll and the rest beside it, and the backend
    plugins find libomp.dll }
  SetDllDirectory(PChar(ExcludeTrailingPathDelimiter(Dir)));
  HLlama := LibLoad(Base + 'llama.dll', Err);
  if HLlama = 0 then
    Fail('Windows could not load llama.dll from ' + Dir + ': ' + Sentence(Err) +
      ' The DLLs need the Microsoft Visual C++ 2015-2022 Redistributable (x64); ' +
      'install it if it is missing.');
  { already in memory as llama.dll's own imports: these only get a handle }
  HGgml := LibLoad(Base + 'ggml.dll', Err);
  HBase := LibLoad(Base + 'ggml-base.dll', Err);

  FillChar(Api, SizeOf(Api), 0);
  Missing := '';
  Bind(Api.backend_init, 'llama_backend_init');
  Bind(Api.log_set, 'llama_log_set');
  Bind(Api.model_default_params, 'llama_model_default_params');
  Bind(Api.context_default_params, 'llama_context_default_params');
  Bind(Api.sampler_chain_default_params, 'llama_sampler_chain_default_params');
  Bind(Api.model_load_from_file, 'llama_model_load_from_file');
  Bind(Api.model_free, 'llama_model_free');
  Bind(Api.init_from_model, 'llama_init_from_model');
  Bind(Api.free, 'llama_free');
  Bind(Api.n_ctx, 'llama_n_ctx');
  Bind(Api.n_batch, 'llama_n_batch');
  Bind(Api.model_get_vocab, 'llama_model_get_vocab');
  Bind(Api.model_chat_template, 'llama_model_chat_template');
  Bind(Api.vocab_is_eog, 'llama_vocab_is_eog');
  Bind(Api.vocab_bos, 'llama_vocab_bos');
  Bind(Api.chat_apply_template, 'llama_chat_apply_template');
  Bind(Api.tokenize, 'llama_tokenize');
  Bind(Api.token_to_piece, 'llama_token_to_piece');
  Bind(Api.batch_get_one, 'llama_batch_get_one');
  Bind(Api.decode, 'llama_decode');
  Bind(Api.get_memory, 'llama_get_memory');
  Bind(Api.memory_clear, 'llama_memory_clear');
  Bind(Api.memory_seq_rm, 'llama_memory_seq_rm');
  Bind(Api.sampler_chain_init, 'llama_sampler_chain_init');
  Bind(Api.sampler_chain_add, 'llama_sampler_chain_add');
  Bind(Api.sampler_init_greedy, 'llama_sampler_init_greedy');
  Bind(Api.sampler_init_dist, 'llama_sampler_init_dist');
  Bind(Api.sampler_init_temp, 'llama_sampler_init_temp');
  Bind(Api.sampler_init_top_k, 'llama_sampler_init_top_k');
  Bind(Api.sampler_init_top_p, 'llama_sampler_init_top_p');
  Bind(Api.sampler_init_min_p, 'llama_sampler_init_min_p');
  Bind(Api.sampler_sample, 'llama_sampler_sample');
  Bind(Api.sampler_free, 'llama_sampler_free');
  Bind(Api.version, 'llama_version');
  { the list CheckLlamaDir reads the export table for must be this one }
  for I := 0 to High(REQUIRED) do
    if (LibSymbol(HLlama, REQUIRED[I]) = nil) and (Pos(' ' + REQUIRED[I] + ' ', Missing + ' ') = 0) then
      Missing := Missing + ' ' + REQUIRED[I];
  BindIn(HGgml, Api.backend_load_all_from_path, 'ggml_backend_load_all_from_path');
  BindIn(HGgml, Api.backend_reg_by_name, 'ggml_backend_reg_by_name');
  BindIn(HBase, Api.ggml_commit, 'ggml_commit');

  Facts.Missing := Trim(Missing);
  Facts.Commit := '';
  Facts.Version := '';
  CopyProc(Api.model_default_params, Facts.ModelFill);
  CopyProc(Api.context_default_params, Facts.ContextFill);
  LlamaMaskFpu(Saved);
  try
    if Facts.Missing = '' then
    begin
      if Assigned(Api.ggml_commit) then Facts.Commit := LlamaFromUtf8(Api.ggml_commit(), -1);
      if Assigned(Api.version) then Facts.Version := LlamaFromUtf8(Api.version(), -1);
    end;
    GSeen := DescribeBuild(Facts);
    Why := LlamaVerifyBuild(Facts);
    if Why <> '' then
      Fail(LlamaWrongBuildMessage(Dir, Why));
    if not Assigned(Api.backend_load_all_from_path) or not Assigned(Api.backend_reg_by_name) then
      Fail(LlamaWrongBuildMessage(Dir, 'its ggml.dll cannot load backend plugins'));
    if Assigned(Log) then Api.log_set(Log, nil);
    (* The official build keeps the CPU code in plugins (ggml-cpu-*.dll) and
       looks for them beside the program and in the current folder, not
       beside llama.dll. Told the folder, it loads the best one for this
       processor, and any GPU plugin that is there. *)
    DirUtf8 := LlamaToUtf8(ExcludeTrailingPathDelimiter(Dir));
    Api.backend_load_all_from_path(PAnsiChar(DirUtf8));
    { a GPU or RPC plugin alone is not enough: the CPU one is what every
      model falls back on }
    if Api.backend_reg_by_name('CPU') = nil then
      Fail('llama.cpp found no CPU backend it could load in ' + Dir + '. The folder needs the ' +
        'CPU plugins of the release (ggml-cpu-*.dll) and libomp.dll: copy every DLL of the ' +
        'zip into it.');
    Api.backend_init();
  finally
    LlamaRestoreFpu(Saved);
  end;
  Llama := Api;
  GDir := Dir;
  GLoaded := True;
end;

{$ELSE}

procedure LlamaLoad(const Dir: string; Log: TLlamaLogCallback);
begin
  raise ELlamaApi.Create('This build of the program cannot load llama.cpp.');
end;

{$IFEND}

end.
