(*
  PasClaw.Client.LocalModel - the rules of running a GGUF model on this
  machine, with no UI, no HTTP and no llama.cpp in it.

  Studio can load a model in-process through the llama.cpp DLLs and serve it
  to the gateway as a relay worker (docs/local-models.md). This unit is the
  part of that which is plain logic (make test-local-models); the engine
  is PasClaw.Client.LocalModel.Llama:

    - the built-in catalog, by tier, with each model's size and RAM need,
      and whether it was load-tested with the pinned llama.cpp build;
    - the chat formats that can be chosen by name in place of a model's
      own template;
    - Hugging Face URLs, the search and file-list answers, sharded files;
    - which llama.cpp DLLs a folder is missing, whether they are 64-bit,
      whether a CPU backend plugin is there, and whether llama.dll is the
      build Studio is pinned to as far as its export table shows;
    - whether a model fits in memory;
    - what a relay request asks for, how a conversation is cut to the
      context window, and the answer posted back;
    - SHA-256 over a stream, for checking a download.

  The older half of the catalog and the shard rule come from localpal
  (github.com/FMXExpress/localpal, MIT), the command-line program this
  feature grew out of.
*)
unit PasClaw.Client.LocalModel;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

const
  (* Where the llama.cpp DLLs come from. Studio never downloads them. *)
  LOCAL_DLL_RELEASES_URL = 'https://github.com/ggml-org/llama.cpp/releases/tag/b11985';
  (* The one llama.cpp release the engine's records match
     (LLAMA_TAG in PasClaw.Client.LocalModel.LlamaApi). *)
  LOCAL_DLL_LLAMA_BUILD = 'b11985';
  (* The file of that release Studio was tested with. *)
  LOCAL_DLL_ZIP = 'llama-b11985-bin-win-cpu-x64.zip';
  (* The chat format that is no format: the model's own template. *)
  LOCAL_FORMAT_AUTO = 'auto';
  (* The one place a model file is fetched from. *)
  LOCAL_HUB_BASE = 'https://huggingface.co';

  LOCAL_CTX_DEFAULT = 4096;
  LOCAL_CTX_MIN = 512;
  LOCAL_CTX_MAX = 131072;
  LOCAL_MAX_TOKENS_DEFAULT = 512;
  (* Left free in the window for the answer when the request names no
     limit, and the least a request is given. *)
  LOCAL_REPLY_RESERVE = 512;
  LOCAL_REPLY_MIN = 64;

  LOCAL_UNSUPPORTED = 'Local models need the 64-bit Windows build of Studio.';

type
  TLocalStrings = array of string;

  TLocalTier = (ltLowEnd, ltHighEnd, ltServer);

  (* One model of the built-in catalog. FileName is the path inside the
     repository; for a sharded model, its first part. *)
  TLocalCatalogItem = record
    Key: string;
    Name: string;
    RepoId: string;
    FileName: string;
    Description: string;
    Tier: TLocalTier;
    MinRamGB: Integer;     { rough memory the Q4 file needs to run }
    SizeMB: Integer;       { the download, all parts }
    (* The family is trained to call tools. Studio serves text only for
       now (docs/local-models.md), so every model is "chat only" today;
       this says which ones tool calling will reach first. *)
    ToolTrained: Boolean;
    (* This very file loaded and answered a question with the pinned
       llama.cpp build when the catalog was last gone through
       (docs/local-models.md has the list). False says only that it was not
       tried, usually for its size. *)
    Tested: Boolean;
  end;

function LocalCatalogCount: Integer;
function LocalCatalogItem(Index: Integer): TLocalCatalogItem;
(* By key, by file name (with or without its folder), or by model id. *)
function LocalCatalogFind(const Selector: string; out Item: TLocalCatalogItem): Boolean;
function LocalTierTitle(Tier: TLocalTier): string;
(* "Chat only", and what else is worth knowing before a download. *)
(* The catalog entry to suggest on a machine with this much physical memory,
   and nothing else known about it: the most capable general chat model
   that fits with room to spare, else the smallest model there is.
     - general chat: not a coding model, not a fine-tune for one kind of
       writing;
     - one that was load-tested with the pinned llama.cpp build (Tested),
       so the suggestion works on first try;
     - room to spare: its MinRamGB plus half as much again, and at least
       2 GB, for the system, Studio and the context;
     - most capable: the larger MinRamGB, then a family trained for tools,
       then the earlier in the catalog.
   Returns the entry's Key. *)
function LocalCatalogRecommend(TotalRamBytes: Int64): string;
(* Memory in whole GB as a machine is described: 15.9 GB is "16". *)
function LocalRamGB(TotalRamBytes: Int64): Integer;
(* Is Item one LocalCatalogRecommend may choose? *)
function LocalCatalogGeneral(const Item: TLocalCatalogItem): Boolean;
(* Does the machine have at least the memory Item needs to run at all? *)
function LocalCatalogFits(const Item: TLocalCatalogItem; TotalRamBytes: Int64): Boolean;
function LocalCatalogBadges(const Item: TLocalCatalogItem): string;
(* "1.6 GB download, needs about 4 GB of memory" *)
function LocalCatalogSizeLine(const Item: TLocalCatalogItem): string;

(* ---- chat formats ----

   A GGUF file carries its own chat template, and that is what is used
   (LOCAL_FORMAT_AUTO): llama.cpp renders the ones it knows, the engine
   renders Gemma 4's and K2-Horizon's. The named formats are llama.cpp's
   built-in ones plus those two, for the file whose template is missing or wrong: choosing one
   replaces the model's own. GuessChatFormat is what the engine falls back
   on, by itself, when a file has no template llama.cpp can render. *)
function LocalChatFormatCount: Integer;
function LocalChatFormatName(Index: Integer): string;
function LocalChatFormatKnown(const Name: string): Boolean;
function GuessChatFormat(const FileName: string): string;
(* Override_ when it is a named format (Source 'setting'), else
   LOCAL_FORMAT_AUTO (Source 'model'). *)
function ResolveChatFormat(const Override_: string; out Source: string): string;

(* ---- Hugging Face ---- *)

(* owner/name, each part of letters, digits, '-', '_' and '.'. *)
function ValidRepoId(const S: string): Boolean;
(* A path inside a repository: no '..', no backslash, no leading slash,
   ends in .gguf. *)
function ValidRepoPath(const S: string): Boolean;
function HubResolveURL(const Hub, RepoId, RepoPath: string): string;
function HubModelInfoURL(const Hub, RepoId: string): string;
function HubSearchURL(const Hub, Query: string; Limit: Integer): string;
(* True for an https URL on Hub's own host and nothing else. *)
function IsHubURL(const Hub, URL: string): Boolean;

(* Is FileName one part of a sharded model ("name-00001-of-00003.gguf")?
   Dir is the folder inside the repository, with its slash, or ''. *)
function SplitShardName(const RepoPath: string; out Dir, Prefix: string;
  out Index, Total, Width: Integer): Boolean;
(* Every part of the model RepoPath belongs to, in order; RepoPath alone
   when it is not sharded. *)
function ShardPaths(const RepoPath: string): TLocalStrings;
(* The name a repository path is stored under: parts are kept flat, side by
   side, which is where llama.cpp looks for the rest of a sharded model. *)
function LocalFileNameOf(const RepoPath: string): string;
(* What a relay worker advertises and the gateway's model is set to: the
   file's name in lower case, without ".gguf" and without a shard suffix. *)
function LocalModelId(const FileName: string): string;

type
  TLocalHubRepo = record
    Id: string;
    Downloads, Likes: Int64;
    Gated: Boolean;
  end;
  TLocalHubRepos = array of TLocalHubRepo;

  TLocalHubFile = record
    Path: string;          { inside the repository; a sharded model's first part }
    Size: Int64;           { all parts }
    Parts: Integer;        { 1 unless sharded }
    Complete: Boolean;     { every part is listed }
  end;
  TLocalHubFiles = array of TLocalHubFile;

  TLocalHubPart = record
    Path: string;
    Size: Int64;
    Sha256: string;        { lower-case hex, '' when the list has none }
  end;
  TLocalHubParts = array of TLocalHubPart;

(* GET /api/models?search=... *)
function ParseHubSearch(const JSON: string): TLocalHubRepos;
(* GET /api/models/<repo>?blobs=true: the GGUF files worth offering, a
   sharded model once. Smallest first. *)
function ParseHubFiles(const JSON: string): TLocalHubFiles;
(* The same answer: the parts of one model with their sizes and hashes. Empty
   when a part is not listed. *)
function ParseHubParts(const JSON, RepoPath: string): TLocalHubParts;
function HubRepoGated(const JSON: string): Boolean;

(* ---- the llama.cpp DLLs ---- *)

type
  TPeInfo = record
    Valid: Boolean;
    Machine: Word;             { $8664 = x64, $014C = x86, $AA64 = ARM64 }
    Imports: TLocalStrings;    { the DLL names it loads, as written }
  end;

  TLocalDllCheck = record
    Dir: string;
    Ok: Boolean;
    Present: Boolean;          { llama.dll is there at all }
    Missing: TLocalStrings;    { needed and not in the folder }
    WrongArch: TLocalStrings;  { there, but not 64-bit x64 }
    NeedsRuntime: Boolean;     { imports the Visual C++ runtime }
    (* The CPU backends found: ggml-cpu-haswell.dll and the like, which
       llama.cpp loads as plugins, or ggml-cpu.dll in a build without them. *)
    CpuBackends: TLocalStrings;
    (* llama.dll is there and whole, and is not the pinned build: its
       export table lacks functions Studio calls. *)
    WrongBuild: Boolean;
    Message: string;           { one or two sentences for the user }
  end;

const
  PE_MACHINE_X64 = $8664;

function ReadPeInfo(S: TStream): TPeInfo;
(* The names a DLL exports, as its export table lists them. Empty for a
   file that is not a DLL or has no table that can be read. *)
function ReadPeExports(S: TStream): TLocalStrings;
function PeMachineName(Machine: Word): string;
(* Where the DLLs are looked for, in order: the configured folder, a
   "llamacpp" folder beside the exe, beside the exe. *)
function LlamaDllDirs(const Configured, ExeDir: string): TLocalStrings;
(* Reads the DLLs' own import tables, so the answer names the file that is
   really missing ("ggml-base.dll needs libomp.dll") whatever a zip holds.
   The CPU backends are plugins nothing imports, so they are looked for by
   name: at least one must be there, with what it imports. And llama.dll's
   export table is read for the functions Studio calls: an older llama.cpp
   (the Embarcadero bundle Studio used before) is told apart here, before
   anything is loaded. A newer one that kept every name is caught when it
   is loaded (LlamaVerifyBuild). *)
function CheckLlamaDir(const Dir: string): TLocalDllCheck;
(* The first folder that is complete; else the diagnosis of the first that
   has llama.dll; else "not found", naming every folder tried. *)
function FindLlamaDir(const Dirs: array of string): TLocalDllCheck;
(* Which bundle to download, as the lines of a table: name, tab, when. *)
function LocalDllBundleCount: Integer;
function LocalDllBundleName(Index: Integer): string;
function LocalDllBundleWhen(Index: Integer): string;
function LocalDllHelpText: string;

(* ---- memory ---- *)

type
  TLocalRamVerdict = (lrvUnknown, lrvOk, lrvTight, lrvTooBig);

(* What a model of FileBytes needs with a window of NCtx tokens: the file,
   plus the context's working memory, plus a little for the process. *)
function LocalRamNeedBytes(FileBytes: Int64; NCtx: Integer): Int64;
(* Fits in what is free; fits only in what is installed (other programs
   would have to give memory back); does not fit at all. Text says it. *)
function LocalRamCheck(FileBytes: Int64; NCtx: Integer;
  FreeBytes, TotalBytes: Int64; out Text: string): TLocalRamVerdict;
(* This machine's memory. False where it cannot be asked. *)
function LocalSystemMemory(out TotalBytes, FreeBytes: Int64): Boolean;

(* ---- settings ---- *)

function ClampCtx(N: Integer): Integer;
function ClampGpuLayers(N: Integer): Integer;
(* 0 = let llama.cpp decide. *)
function ClampThreads(N, Cores: Integer): Integer;

(* ---- text ---- *)

function LocalBytesText(Bytes: Int64): string;      { "1.6 GB", "258 MB" }
function LocalSpeedText(TokensPerSec: Double): string;   { "12.4 tokens/s" }
function LocalPercent(Done, Total: Int64): Integer;
(* "38% of 1.6 GB, 12 MB/s, part 2 of 3" *)
function LocalProgressText(Done, Total: Int64; BytesPerSec: Double;
  Part, Parts: Integer): string;

(* ---- generation ---- *)

type
  TLocalMsg = record
    Role: string;      { system, user, assistant }
    Content: string;
  end;
  TLocalMsgs = array of TLocalMsg;

  TLocalTokenCounter = function(const Text: string): Integer of object;

function LocalMsg(const Role, Content: string): TLocalMsg;
(* About how many tokens: a quarter of the characters, rounded up, and one
   for an empty text. Used only where a model's own tokenizer is not at hand. *)
function EstimateTokens(const Text: string): Integer;

(* Cut a conversation to Budget prompt tokens. The system messages are
   kept (the first is cut at its end if alone it is over half the budget),
   then as many of the newest messages as fit, the last one always: a turn
   with nothing to answer is no turn. Dropped is how many messages went,
   SystemCut whether the system text was shortened. Each message is costed
   at its text plus PerMessage tokens for the format's markers. *)
function FitMessages(const Msgs: TLocalMsgs; Budget, PerMessage: Integer;
  Count: TLocalTokenCounter; out Dropped: Integer; out SystemCut: Boolean): TLocalMsgs;
(* How many tokens an answer may have: the request's limit, no more than
   what the window has left after the prompt, at least LOCAL_REPLY_MIN. *)
function ReplyBudget(NCtx, PromptTokens, Requested: Integer): Integer;

(* Prompt speed from the time to the first token, generation speed from
   the rest. PromptTokens is how many the model read for this answer, which
   is fewer than the prompt has when it still held the start in memory. *)
procedure LocalSpeeds(PromptTokens, ReplyTokens: Integer;
  FirstTokenMs, TotalMs: Int64; out PromptPerSec, ReplyPerSec: Double);

(* ---- the relay envelope (docs/providers-relay.md) ---- *)

type
  TLocalRelayRequest = record
    Id: string;
    Model: string;
    Session: string;
    Msgs: TLocalMsgs;
    MaxTokens: Integer;      { 0 = not stated }
    Temperature: Double;     { < 0 = not stated }
    Tools: Integer;          { how many tools the gateway offered }
  end;

(* A tool's result reaches the model as a user message that says so, and an
   assistant turn that called tools as its text with the calls listed: the
   model serves text only, but it should still see what happened. A system
   prompt in the options is used when the messages carry none. *)
function ParseRelayRequest(const JSON: string; out Req: TLocalRelayRequest): Boolean;
function RelayAnswerJSON(const Content, FinishReason: string;
  PromptTokens, ReplyTokens: Integer): string;
function RelayErrorJSON(const Text: string): string;
(* Seconds to wait before connecting again: 1, 2, 4 ... 30. *)
function RelayBackoffMs(Attempt: Integer): Integer;
(* One SSE stream: feed it what arrived, take the "data:" payloads out. *)
function RelayTakeFrames(var Buffer: string; const Incoming: string): TLocalStrings;

(* The gateway's config (GET /v1/config, secrets masked) with a relay
   provider named "local" serving ModelId as the default, its window NCtx.
   What was there is returned in Previous (default_provider, default_model,
   context_window as a small JSON object) so it can be put back; '' when
   the default was "local" already, so that a second switch does not
   remember the first. *)
function ConfigWithLocalModel(const ConfigJSON, ModelId: string; NCtx: Integer;
  out Previous: string): string;
(* ConfigJSON with what Previous holds put back. The "local" provider
   stays in the list: it is harmless without a worker, and may be wanted. *)
function ConfigWithoutLocalModel(const ConfigJSON, Previous: string): string;
(* Is the gateway's default the relay provider "local" serving ModelId? *)
function ConfigUsesLocalModel(const ConfigJSON, ModelId: string): Boolean;
(* Is the default the provider "local" at all, whatever model it names? *)
function ConfigOnLocalProvider(const ConfigJSON: string): Boolean;

(* ---- SHA-256 ---- *)

type
  TLocalSha256 = record
  private
    FState: array[0..7] of Cardinal;
    FBuf: array[0..63] of Byte;
    FBufLen: Integer;
    FTotal: Int64;
    procedure Block(const P: PByte);
  public
    procedure Init;
    procedure Update(const Data; Len: Integer);
    function Final: string;      { lower-case hex }
  end;

function Sha256OfStream(S: TStream): string;
function Sha256OfText(const UTF8Text: AnsiString): string;

implementation

uses
  PasClaw.JSON, PasClaw.Client.LocalModel.LlamaApi
  {$IFNDEF FPC}{$IFDEF MSWINDOWS}, Winapi.Windows{$ENDIF}{$ENDIF};

const
  (* The current small models first, then localpal's catalog by tier; sizes
     read from the Hugging Face file lists on 2026-12-23. MinRamGB of an
     entry that was load-tested (Tested) is the most memory the process
     held while it answered with a 2048-token window, plus a tenth, rounded
     up to whole GB; of the others, localpal's figure. *)
  CATALOG: array[0..28] of TLocalCatalogItem = (
    (Key: 'qwen3.5-0.8b'; Name: 'Qwen 3.5 0.8B';
     RepoId: 'unsloth/Qwen3.5-0.8B-GGUF';
     FileName: 'Qwen3.5-0.8B-Q4_K_M.gguf';
     Description: 'The smallest of the current Qwen family: quick on any machine, short answers.';
     Tier: ltLowEnd; MinRamGB: 1; SizeMB: 508;
     ToolTrained: True; Tested: True),
    (Key: 'qwen3.5-2b'; Name: 'Qwen 3.5 2B';
     RepoId: 'unsloth/Qwen3.5-2B-GGUF';
     FileName: 'Qwen3.5-2B-Q4_K_M.gguf';
     Description: 'A current 2B model for machines with little memory.';
     Tier: ltLowEnd; MinRamGB: 3; SizeMB: 1222;
     ToolTrained: True; Tested: True),
    (Key: 'gemma4e2b'; Name: 'Gemma 4 E2B';
     RepoId: 'unsloth/gemma-4-E2B-it-GGUF';
     FileName: 'gemma-4-E2B-it-Q4_K_M.gguf';
     Description: 'The small Gemma 4: a good general chat model for a laptop. Text only here.';
     Tier: ltLowEnd; MinRamGB: 4; SizeMB: 2963;
     ToolTrained: True; Tested: True),
    (Key: 'qwen3.5-4b'; Name: 'Qwen 3.5 4B';
     RepoId: 'unsloth/Qwen3.5-4B-GGUF';
     FileName: 'Qwen3.5-4B-Q4_K_M.gguf';
     Description: 'A current 4B model: the one to start with on 8 GB of memory.';
     Tier: ltLowEnd; MinRamGB: 5; SizeMB: 2614;
     ToolTrained: True; Tested: True),
    (Key: 'gemma4e4b'; Name: 'Gemma 4 E4B';
     RepoId: 'unsloth/gemma-4-E4B-it-GGUF';
     FileName: 'gemma-4-E4B-it-Q4_K_M.gguf';
     Description: 'The larger of the two small Gemma 4 models. Text only here.';
     Tier: ltLowEnd; MinRamGB: 5; SizeMB: 4747;
     ToolTrained: True; Tested: True),
    (Key: 'qwen3.5-9b'; Name: 'Qwen 3.5 9B';
     RepoId: 'unsloth/Qwen3.5-9B-GGUF';
     FileName: 'Qwen3.5-9B-Q4_K_M.gguf';
     Description: 'A current 9B model: the most capable of the small ones, and slow without a graphics card.';
     Tier: ltLowEnd; MinRamGB: 7; SizeMB: 5417;
     ToolTrained: True; Tested: True),
    (Key: 'lfm2.6b'; Name: 'LFM2.5 2.6B';
     RepoId: 'LiquidAI/LFM2.5-2.6B-GGUF';
     FileName: 'LFM2.5-2.6B-Q4_K_M.gguf';
     Description: 'A 2.6B model made to run on a processor alone.';
     Tier: ltLowEnd; MinRamGB: 3; SizeMB: 1597;
     ToolTrained: True; Tested: True),
    (Key: 'k2horizon'; Name: 'K2-Horizon 3.7B';
     RepoId: 'IFM/K2-Horizon-3.7B-GGUF';
     FileName: 'K2-Horizon-4B-Q4_K_M.gguf';
     Description: 'A 3.7B reasoning model, used here with its thinking switched off.';
     Tier: ltLowEnd; MinRamGB: 5; SizeMB: 3010;
     ToolTrained: True; Tested: True),
    (Key: 'smollm135'; Name: 'SmolLM2 135M Instruct';
     RepoId: 'bartowski/SmolLM2-135M-Instruct-GGUF';
     FileName: 'SmolLM2-135M-Instruct-Q4_K_M.gguf';
     Description: 'The smallest model here. Answers at once on any machine; good for trying the setup, not for real work.';
     Tier: ltLowEnd; MinRamGB: 1; SizeMB: 101;
     ToolTrained: False; Tested: True),
    (Key: 'smollm360'; Name: 'SmolLM2 360M Instruct';
     RepoId: 'bartowski/SmolLM2-360M-Instruct-GGUF';
     FileName: 'SmolLM2-360M-Instruct-Q4_K_M.gguf';
     Description: 'Tiny and quick. Short answers and simple rewording.';
     Tier: ltLowEnd; MinRamGB: 1; SizeMB: 258;
     ToolTrained: False; Tested: True),
    (Key: 'llama1b'; Name: 'Llama 3.2 1B Instruct';
     RepoId: 'unsloth/Llama-3.2-1B-Instruct-GGUF';
     FileName: 'Llama-3.2-1B-Instruct-Q4_K_M.gguf';
     Description: 'A 1B model made for machines with little memory.';
     Tier: ltLowEnd; MinRamGB: 2; SizeMB: 770;
     ToolTrained: True; Tested: True),
    (Key: 'qwen1.5b'; Name: 'Qwen 2.5 1.5B Instruct';
     RepoId: 'bartowski/Qwen2.5-1.5B-Instruct-GGUF';
     FileName: 'Qwen2.5-1.5B-Instruct-Q4_K_M.gguf';
     Description: 'Capable for 1.5B, with good support for many languages.';
     Tier: ltLowEnd; MinRamGB: 2; SizeMB: 940;
     ToolTrained: True; Tested: True),
    (Key: 'smollm'; Name: 'SmolLM2 1.7B Instruct';
     RepoId: 'bartowski/SmolLM2-1.7B-Instruct-GGUF';
     FileName: 'SmolLM2-1.7B-Instruct-Q4_K_M.gguf';
     Description: 'Compact and fast 1.7B model.';
     Tier: ltLowEnd; MinRamGB: 3; SizeMB: 1007;
     ToolTrained: False; Tested: True),
    (Key: 'lfm'; Name: 'LFM2.5 1.2B Instruct';
     RepoId: 'LiquidAI/LFM2.5-1.2B-Instruct-GGUF';
     FileName: 'LFM2.5-1.2B-Instruct-Q4_K_M.gguf';
     Description: 'Very fast 1.2B model for machines without a GPU.';
     Tier: ltLowEnd; MinRamGB: 2; SizeMB: 697;
     ToolTrained: False; Tested: True),
    (Key: 'gemmasutra'; Name: 'Gemmasutra Mini 2B v1';
     RepoId: 'bartowski/Gemmasutra-Mini-2B-v1-GGUF';
     FileName: 'Gemmasutra-Mini-2B-v1-Q4_K_M.gguf';
     Description: 'A 2B model tuned for creative writing.';
     Tier: ltLowEnd; MinRamGB: 3; SizeMB: 1629;
     ToolTrained: False; Tested: True),
    (Key: 'gemma2'; Name: 'Gemma 2 2B IT';
     RepoId: 'bartowski/gemma-2-2b-it-GGUF';
     FileName: 'gemma-2-2b-it-Q4_K_M.gguf';
     Description: 'A light 2B instruction model.';
     Tier: ltLowEnd; MinRamGB: 3; SizeMB: 1630;
     ToolTrained: False; Tested: True),
    (Key: 'qwen3b'; Name: 'Qwen 2.5 3B Instruct';
     RepoId: 'bartowski/Qwen2.5-3B-Instruct-GGUF';
     FileName: 'Qwen2.5-3B-Instruct-Q4_K_M.gguf';
     Description: 'A good balance of speed and reasoning at 3B.';
     Tier: ltLowEnd; MinRamGB: 4; SizeMB: 1840;
     ToolTrained: True; Tested: True),
    (Key: 'llama3b'; Name: 'Llama 3.2 3B Instruct';
     RepoId: 'unsloth/Llama-3.2-3B-Instruct-GGUF';
     FileName: 'Llama-3.2-3B-Instruct-Q4_K_M.gguf';
     Description: 'A versatile 3B conversational model.';
     Tier: ltLowEnd; MinRamGB: 4; SizeMB: 1926;
     ToolTrained: True; Tested: True),
    (Key: 'phi3.5'; Name: 'Phi 3.5 Mini Instruct';
     RepoId: 'bartowski/Phi-3.5-mini-instruct-GGUF';
     FileName: 'Phi-3.5-mini-instruct-Q4_K_M.gguf';
     Description: 'A 3.8B model strong at reasoning, maths and code.';
     Tier: ltLowEnd; MinRamGB: 5; SizeMB: 2282;
     ToolTrained: False; Tested: True),
    (Key: 'qwencoder'; Name: 'Qwen 2.5 Coder 7B';
     RepoId: 'bartowski/Qwen2.5-Coder-7B-Instruct-GGUF';
     FileName: 'Qwen2.5-Coder-7B-Instruct-Q4_K_M.gguf';
     Description: 'A 7B model for writing and completing code.';
     Tier: ltLowEnd; MinRamGB: 9; SizeMB: 4466;
     ToolTrained: True; Tested: True),
    (Key: 'gemma26b'; Name: 'Gemma 4 26B-A4B';
     RepoId: 'unsloth/gemma-4-26B-A4B-it-qat-GGUF';
     FileName: 'gemma-4-26B-A4B-it-qat-UD-Q4_K_XL.gguf';
     Description: 'Mixture of experts with 4B active: fast and capable, the lightest of the large ones.';
     Tier: ltHighEnd; MinRamGB: 24; SizeMB: 13589;
     ToolTrained: True; Tested: False),
    (Key: 'qwen27b'; Name: 'Qwen 3.6 27B';
     RepoId: 'unsloth/Qwen3.6-27B-GGUF';
     FileName: 'Qwen3.6-27B-Q4_K_M.gguf';
     Description: 'A dense 27B model, slower and of high quality; often named for coding.';
     Tier: ltHighEnd; MinRamGB: 32; SizeMB: 16038;
     ToolTrained: True; Tested: False),
    (Key: 'gemma31b'; Name: 'Gemma 4 31B';
     RepoId: 'unsloth/gemma-4-31B-it-qat-GGUF';
     FileName: 'gemma-4-31B-it-qat-UD-Q4_K_XL.gguf';
     Description: 'A dense 31B model for general chat, translation and writing.';
     Tier: ltHighEnd; MinRamGB: 32; SizeMB: 16487;
     ToolTrained: True; Tested: False),
    (Key: 'qwen3coder'; Name: 'Qwen 3 Coder 30B-A3B';
     RepoId: 'unsloth/Qwen3-Coder-30B-A3B-Instruct-GGUF';
     FileName: 'Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf';
     Description: 'Mixture of experts with 3B active, for coding with an agent.';
     Tier: ltHighEnd; MinRamGB: 32; SizeMB: 17697;
     ToolTrained: True; Tested: False),
    (Key: 'qwen35b'; Name: 'Qwen 3.6 35B-A3B';
     RepoId: 'unsloth/Qwen3.6-35B-A3B-MTP-GGUF';
     FileName: 'Qwen3.6-35B-A3B-UD-Q4_K_M.gguf';
     Description: 'Mixture of experts with 3B active: very fast for its size.';
     Tier: ltHighEnd; MinRamGB: 32; SizeMB: 21613;
     ToolTrained: True; Tested: False),
    (Key: 'gptoss'; Name: 'GPT-OSS 120B';
     RepoId: 'unsloth/gpt-oss-120b-GGUF';
     FileName: 'gpt-oss-120b-F16.gguf';
     Description: 'A 120B mixture of experts in one 61 GB file.';
     Tier: ltServer; MinRamGB: 80; SizeMB: 62341;
     ToolTrained: True; Tested: False),
    (Key: 'qwen122b'; Name: 'Qwen 3.5 122B-A10B';
     RepoId: 'unsloth/Qwen3.5-122B-A10B-MTP-GGUF';
     FileName: 'UD-Q4_K_XL/Qwen3.5-122B-A10B-UD-Q4_K_XL-00001-of-00003.gguf';
     Description: 'Mixture of experts with 10B active, in three parts.';
     Tier: ltServer; MinRamGB: 96; SizeMB: 75003;
     ToolTrained: True; Tested: False),
    (Key: 'glm47'; Name: 'GLM-4.7';
     RepoId: 'unsloth/GLM-4.7-GGUF';
     FileName: 'UD-Q4_K_XL/GLM-4.7-UD-Q4_K_XL-00001-of-00005.gguf';
     Description: 'A large flagship model in five parts.';
     Tier: ltServer; MinRamGB: 224; SizeMB: 195088;
     ToolTrained: True; Tested: False),
    (Key: 'qwen0.5b'; Name: 'Qwen 2.5 0.5B Instruct';
     RepoId: 'bartowski/Qwen2.5-0.5B-Instruct-GGUF';
     FileName: 'Qwen2.5-0.5B-Instruct-Q4_K_M.gguf';
     Description: 'Half a billion parameters: fast, and better at following an instruction than its size suggests.';
     Tier: ltLowEnd; MinRamGB: 1; SizeMB: 379;
     ToolTrained: True; Tested: True)
  );

  (* gemma4 and k2-horizon, which the engine renders, then the templates llama.cpp b11985
     has built in (src/llama-chat.cpp), the common ones first *)
  CHAT_FORMATS: array[0..55] of string = (
    'chatml', 'llama3', 'gemma4', 'k2-horizon', 'gemma', 'phi3', 'phi4', 'zephyr',
    'mistral-v1', 'mistral-v3', 'mistral-v3-tekken', 'mistral-v7',
    'mistral-v7-tekken', 'llama2', 'llama2-sys', 'llama2-sys-bos',
    'llama2-sys-strip', 'llama4', 'deepseek', 'deepseek2', 'deepseek3',
    'gpt-oss', 'chatglm3', 'chatglm4', 'glmedge', 'granite', 'granite-4.0',
    'granite-4.1', 'falcon3', 'command-r', 'vicuna', 'vicuna-orca',
    'openchat', 'monarch', 'orion', 'minicpm', 'exaone3', 'exaone4',
    'exaone-moe', 'rwkv-world', 'gigachat', 'megrez', 'yandex', 'bailing',
    'bailing-think', 'bailing2', 'smolvlm', 'hunyuan-moe', 'hunyuan-dense',
    'hunyuan-vl', 'kimi-k2', 'seed_oss', 'grok-2', 'pangu-embedded',
    'solar-open', 'deepseek-ocr');

  (* The files of the pinned release, as its page names them. *)
  BUNDLES: array[0..2, 0..1] of string = (
    ('llama-b11985-bin-win-cpu-x64.zip',
     'Any 64-bit Intel or AMD processor. It holds a CPU backend for each processor generation and llama.cpp picks the best one. The one Studio was tested with.'),
    ('llama-b11985-bin-win-cuda-12.4-x64.zip',
     'NVIDIA graphics cards. Not tested with Studio. Take cudart-llama-bin-win-cuda-12.4-x64.zip as well, and set GPU layers above 0.'),
    ('llama-b11985-bin-win-vulkan-x64.zip',
     'AMD, Intel and NVIDIA graphics cards through Vulkan. Not tested with Studio. Set GPU layers above 0.'));

function LowerAscii(const S: string): string;
begin
  Result := LowerCase(S);
end;

function EndsWithText(const S, Suffix: string): Boolean;
begin
  Result := (Length(S) >= Length(Suffix)) and
    SameText(Copy(S, Length(S) - Length(Suffix) + 1, MaxInt), Suffix);
end;

procedure AddStr(var A: TLocalStrings; const S: string);
begin
  SetLength(A, Length(A) + 1);
  A[High(A)] := S;
end;

function HasText(const A: TLocalStrings; const S: string): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(A) do
    if SameText(A[I], S) then Exit(True);
  Result := False;
end;

function JoinStrs(const A: TLocalStrings; const Sep: string): string;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to High(A) do
  begin
    if I > 0 then Result := Result + Sep;
    Result := Result + A[I];
  end;
end;

{ ---- catalog ---- }

function LocalCatalogCount: Integer;
begin
  Result := Length(CATALOG);
end;

function LocalCatalogItem(Index: Integer): TLocalCatalogItem;
begin
  Result := CATALOG[Index];
end;

function LocalCatalogFind(const Selector: string; out Item: TLocalCatalogItem): Boolean;
var
  I: Integer;
  S: string;
begin
  S := Trim(Selector);
  if S <> '' then
    for I := Low(CATALOG) to High(CATALOG) do
      if SameText(CATALOG[I].Key, S) or SameText(CATALOG[I].FileName, S) or
         SameText(LocalFileNameOf(CATALOG[I].FileName), LocalFileNameOf(S)) or
         SameText(LocalModelId(CATALOG[I].FileName), S) then
      begin
        Item := CATALOG[I];
        Exit(True);
      end;
  Item := CATALOG[0];
  Result := False;
end;

function LocalTierTitle(Tier: TLocalTier): string;
begin
  case Tier of
    ltLowEnd: Result := 'Small: any recent computer';
    ltHighEnd: Result := 'Large: 24 GB of memory or a big graphics card';
  else
    Result := 'Server: 64 GB of memory and more';
  end;
end;

function LocalRamGB(TotalRamBytes: Int64): Integer;
begin
  if TotalRamBytes <= 0 then Exit(0);
  Result := Integer((TotalRamBytes + (Int64(1) shl 29)) shr 30);
end;

function LocalCatalogGeneral(const Item: TLocalCatalogItem): Boolean;
begin
  Result := Item.Tested and
    (not SameText(Item.Key, 'qwencoder')) and (not SameText(Item.Key, 'qwen3coder')) and
    (not SameText(Item.Key, 'gemmasutra'));
end;

function LocalCatalogFits(const Item: TLocalCatalogItem; TotalRamBytes: Int64): Boolean;
begin
  Result := (TotalRamBytes <= 0) or (LocalRamGB(TotalRamBytes) >= Item.MinRamGB);
end;

function LocalCatalogRecommend(TotalRamBytes: Int64): string;
var
  I, GB, Need, Best, Smallest: Integer;
  It, B: TLocalCatalogItem;
begin
  GB := LocalRamGB(TotalRamBytes);
  Best := -1;
  Smallest := 0;
  for I := 0 to High(CATALOG) do
  begin
    It := CATALOG[I];
    if It.SizeMB < CATALOG[Smallest].SizeMB then Smallest := I;
    if not LocalCatalogGeneral(It) then Continue;
    Need := It.MinRamGB + It.MinRamGB div 2;
    if Need < It.MinRamGB + 2 then Need := It.MinRamGB + 2;
    if Need > GB then Continue;
    if Best < 0 then
    begin
      Best := I;
      Continue;
    end;
    B := CATALOG[Best];
    if (It.MinRamGB > B.MinRamGB) or
       ((It.MinRamGB = B.MinRamGB) and It.ToolTrained and not B.ToolTrained) then
      Best := I;
  end;
  if Best < 0 then Best := Smallest;
  Result := CATALOG[Best].Key;
end;

function LocalCatalogBadges(const Item: TLocalCatalogItem): string;
begin
  Result := 'Chat only';
  if Item.ToolTrained then
    Result := Result + ' (trained for tools; not used yet)';
  if not Item.Tested then
    Result := Result + '. Not load-tested with llama.cpp ' + LOCAL_DLL_LLAMA_BUILD;
end;

function LocalCatalogSizeLine(const Item: TLocalCatalogItem): string;
begin
  Result := LocalBytesText(Int64(Item.SizeMB) * 1024 * 1024) +
    ' download, needs about ' + IntToStr(Item.MinRamGB) + ' GB of memory';
end;

{ ---- chat formats ---- }

function LocalChatFormatCount: Integer;
begin
  Result := Length(CHAT_FORMATS);
end;

function LocalChatFormatName(Index: Integer): string;
begin
  Result := CHAT_FORMATS[Index];
end;

function LocalChatFormatKnown(const Name: string): Boolean;
var
  I: Integer;
begin
  for I := Low(CHAT_FORMATS) to High(CHAT_FORMATS) do
    if CHAT_FORMATS[I] = LowerAscii(Trim(Name)) then Exit(True);
  Result := False;
end;

function GuessChatFormat(const FileName: string): string;
var
  N: string;

  function Has(const Part: string): Boolean;
  begin
    Result := Pos(Part, N) > 0;
  end;

begin
  N := LowerAscii(LocalFileNameOf(FileName));
  { the more specific names first }
  if Has('mistral') or Has('mixtral') then Exit('mistral-v1');
  if Has('tinyllama') then Exit('zephyr');   { TinyLlama-Chat uses Zephyr's }
  if Has('llama-3') or Has('llama3') then Exit('llama3');
  if Has('llama-2') or Has('llama2') then Exit('llama2');
  if Has('qwen') then Exit('chatml');
  if Has('gemma-4') or Has('gemma4') then Exit('gemma4');
  if Has('k2-horizon') then Exit('k2-horizon');
  if Has('gemma') then Exit('gemma');        { Gemmasutra too }
  if Has('smol') then Exit('chatml');
  if Has('lfm') then Exit('chatml');
  if Has('gpt-oss') then Exit('gpt-oss');
  if Has('glm') then Exit('chatglm4');
  if Has('zephyr') then Exit('zephyr');
  if Has('phi-4') or Has('phi4') then Exit('phi4');
  if Has('phi') then Exit('phi3');
  if Has('deepseek') then Exit('deepseek3');
  if Has('vicuna') then Exit('vicuna');
  if Has('openchat') then Exit('openchat');
  Result := '';
end;

function ResolveChatFormat(const Override_: string; out Source: string): string;
begin
  if LocalChatFormatKnown(Override_) then
  begin
    Source := 'setting';
    Exit(LowerAscii(Trim(Override_)));
  end;
  Source := 'model';
  Result := LOCAL_FORMAT_AUTO;
end;

{ ---- Hugging Face ---- }

function NameChars(const S: string): Boolean;
var
  I: Integer;
begin
  Result := (S <> '') and (S <> '.') and (S <> '..');
  if Result then
    for I := 1 to Length(S) do
      if not CharInSet(S[I], ['A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.']) then
        Exit(False);
end;

function ValidRepoId(const S: string): Boolean;
var
  P: Integer;
begin
  P := Pos('/', S);
  Result := (P > 1) and (Length(S) <= 200) and NameChars(Copy(S, 1, P - 1)) and
    NameChars(Copy(S, P + 1, MaxInt));
end;

function ValidRepoPath(const S: string): Boolean;
var
  Rest, Part: string;
  P: Integer;
begin
  Result := False;
  if (S = '') or (Length(S) > 400) or (S[1] = '/') or (Pos('\', S) > 0) or
     not EndsWithText(S, '.gguf') then Exit;
  Rest := S;
  repeat
    P := Pos('/', Rest);
    if P > 0 then
    begin
      Part := Copy(Rest, 1, P - 1);
      Delete(Rest, 1, P);
    end
    else
    begin
      Part := Rest;
      Rest := '';
    end;
    if (Part = '') or (Part = '.') or (Part = '..') then Exit;
    for P := 1 to Length(Part) do
      if (Ord(Part[P]) < 32) or CharInSet(Part[P], ['?', '#', '%', ':', '*', '"', '<', '>', '|']) then
        Exit;
  until Rest = '';
  Result := True;
end;

function UrlPart(const S: string; KeepSlash: Boolean): string;
var
  U: UTF8String;
  I: Integer;
  C: AnsiChar;
begin
  Result := '';
  U := UTF8String(S);
  for I := 1 to Length(U) do
  begin
    C := U[I];
    if CharInSet(Char(C), ['A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '~']) or
       (KeepSlash and (C = '/')) then
      Result := Result + Char(C)
    else
      Result := Result + '%' + IntToHex(Ord(C), 2);
  end;
end;

function TrimSlash(const S: string): string;
begin
  Result := S;
  while (Result <> '') and (Result[Length(Result)] = '/') do
    SetLength(Result, Length(Result) - 1);
end;

function HubResolveURL(const Hub, RepoId, RepoPath: string): string;
begin
  if not ValidRepoId(RepoId) or not ValidRepoPath(RepoPath) then Exit('');
  Result := TrimSlash(Hub) + '/' + RepoId + '/resolve/main/' + UrlPart(RepoPath, True);
end;

function HubModelInfoURL(const Hub, RepoId: string): string;
begin
  if not ValidRepoId(RepoId) then Exit('');
  Result := TrimSlash(Hub) + '/api/models/' + RepoId + '?blobs=true';
end;

function HubSearchURL(const Hub, Query: string; Limit: Integer): string;
begin
  if Limit < 1 then Limit := 1;
  if Limit > 50 then Limit := 50;
  Result := TrimSlash(Hub) + '/api/models?search=' + UrlPart(Trim(Query), False) +
    '&filter=gguf&sort=downloads&direction=-1&limit=' + IntToStr(Limit);
end;

function IsHubURL(const Hub, URL: string): Boolean;
var
  Base: string;
begin
  Base := TrimSlash(Hub) + '/';
  Result := (Length(URL) > Length(Base)) and (Copy(URL, 1, Length(Base)) = Base) and
    (Pos('@', URL) = 0) and (Pos('\', URL) = 0);
end;

function SplitShardName(const RepoPath: string; out Dir, Prefix: string;
  out Index, Total, Width: Integer): Boolean;
var
  Base, Core, A, B: string;
  Slash, I, Mid: Integer;

  function AllDigits(const S: string): Boolean;
  var
    K: Integer;
  begin
    Result := S <> '';
    for K := 1 to Length(S) do
      if not CharInSet(S[K], ['0'..'9']) then Exit(False);
  end;

begin
  Result := False;
  Dir := '';
  Prefix := '';
  Index := 0;
  Total := 0;
  Width := 0;
  Slash := 0;
  for I := Length(RepoPath) downto 1 do
    if RepoPath[I] = '/' then
    begin
      Slash := I;
      Break;
    end;
  Dir := Copy(RepoPath, 1, Slash);
  Base := Copy(RepoPath, Slash + 1, MaxInt);
  if not EndsWithText(Base, '.gguf') then Exit;
  Core := Copy(Base, 1, Length(Base) - 5);
  { ...-NNNNN-of-MMMMM }
  Mid := 0;
  for I := Length(Core) - 3 downto 1 do
    if Copy(Core, I, 4) = '-of-' then
    begin
      Mid := I;
      Break;
    end;
  if Mid = 0 then Exit;
  B := Copy(Core, Mid + 4, MaxInt);
  I := Mid - 1;
  while (I >= 1) and CharInSet(Core[I], ['0'..'9']) do Dec(I);
  A := Copy(Core, I + 1, Mid - 1 - I);
  if not AllDigits(A) or not AllDigits(B) or (I < 1) or (Core[I] <> '-') then Exit;
  if (Length(A) > 6) or (Length(B) > 6) then Exit;
  Index := StrToIntDef(A, 0);
  Total := StrToIntDef(B, 0);
  if (Total < 1) or (Total > 999) or (Index < 1) or (Index > Total) then
  begin
    Index := 0;
    Total := 0;
    Exit;
  end;
  Width := Length(A);
  Prefix := Copy(Core, 1, I);       { up to and with the dash }
  Result := True;
end;

function ShardName(const Dir, Prefix: string; Index, Total, Width: Integer): string;
var
  A, B: string;
begin
  A := IntToStr(Index);
  while Length(A) < Width do A := '0' + A;
  B := IntToStr(Total);
  while Length(B) < Width do B := '0' + B;
  Result := Dir + Prefix + A + '-of-' + B + '.gguf';
end;

function ShardPaths(const RepoPath: string): TLocalStrings;
var
  Dir, Prefix: string;
  Index, Total, Width, I: Integer;
begin
  SetLength(Result, 0);
  if not SplitShardName(RepoPath, Dir, Prefix, Index, Total, Width) then
  begin
    AddStr(Result, RepoPath);
    Exit;
  end;
  for I := 1 to Total do
    AddStr(Result, ShardName(Dir, Prefix, I, Total, Width));
end;

function LocalFileNameOf(const RepoPath: string): string;
var
  I: Integer;
begin
  Result := RepoPath;
  for I := Length(Result) downto 1 do
    if CharInSet(Result[I], ['/', '\']) then
    begin
      Result := Copy(Result, I + 1, MaxInt);
      Break;
    end;
end;

function LocalModelId(const FileName: string): string;
var
  Dir, Prefix: string;
  Index, Total, Width, I: Integer;
  Base: string;
begin
  Base := LocalFileNameOf(FileName);
  if SplitShardName(Base, Dir, Prefix, Index, Total, Width) then
    Base := Copy(Prefix, 1, Length(Prefix) - 1)
  else if EndsWithText(Base, '.gguf') then
    Base := Copy(Base, 1, Length(Base) - 5);
  Base := LowerAscii(Base);
  Result := '';
  { a capability travels in a header, comma-separated }
  for I := 1 to Length(Base) do
    if CharInSet(Base[I], ['a'..'z', '0'..'9', '-', '_', '.']) then
      Result := Result + Base[I]
    else
      Result := Result + '-';
  if Result = '' then Result := 'local-model';
end;

function ParseHubSearch(const JSON: string): TLocalHubRepos;
var
  Arr: TJsonArray;
  Item: TJsonObject;
  I, N: Integer;
  G: string;
begin
  SetLength(Result, 0);
  Arr := JsonTryParseArray(JSON);
  if Arr = nil then Exit;
  try
    SetLength(Result, Arr.Count);
    N := 0;
    for I := 0 to Arr.Count - 1 do
    begin
      Item := Arr.ItemObject(I);
      if Item = nil then Continue;
      try
        Result[N].Id := Item.GetStr('id', '');
        if not ValidRepoId(Result[N].Id) then Continue;
        Result[N].Downloads := Item.GetInt('downloads', 0);
        Result[N].Likes := Item.GetInt('likes', 0);
        G := LowerAscii(Item.GetRaw('gated', 'false'));
        Result[N].Gated := (G <> 'false') and (G <> 'null') and (G <> '');
        Inc(N);
      finally
        Item.Free;
      end;
    end;
    SetLength(Result, N);
  finally
    Arr.Free;
  end;
end;

function HubRepoGated(const JSON: string): Boolean;
var
  Root: TJsonObject;
  G: string;
begin
  Result := False;
  Root := JsonTryParse(JSON);
  if Root = nil then Exit;
  try
    G := LowerAscii(Root.GetRaw('gated', 'false'));
    Result := (G <> 'false') and (G <> 'null') and (G <> '');
  finally
    Root.Free;
  end;
end;

(* Every .gguf of the file list, as path, size, hash. *)
function HubSiblings(const JSON: string): TLocalHubParts;
var
  Root, Item, Lfs: TJsonObject;
  Arr: TJsonArray;
  I, N: Integer;
begin
  SetLength(Result, 0);
  Root := JsonTryParse(JSON);
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('siblings');
    if Arr = nil then Exit;
    try
      SetLength(Result, Arr.Count);
      N := 0;
      for I := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(I);
        if Item = nil then Continue;
        try
          Result[N].Path := Item.GetStr('rfilename', '');
          if not ValidRepoPath(Result[N].Path) then Continue;
          Result[N].Size := Item.GetInt('size', 0);
          Result[N].Sha256 := '';
          Lfs := Item.ChildObject('lfs');
          if Lfs <> nil then
            try
              Result[N].Sha256 := LowerAscii(Lfs.GetStr('sha256', ''));
              if Result[N].Size <= 0 then Result[N].Size := Lfs.GetInt('size', 0);
            finally
              Lfs.Free;
            end;
          if Length(Result[N].Sha256) <> 64 then Result[N].Sha256 := '';
          Inc(N);
        finally
          Item.Free;
        end;
      end;
      SetLength(Result, N);
    finally
      Arr.Free;
    end;
  finally
    Root.Free;
  end;
end;

function FindSibling(const All: TLocalHubParts; const Path: string): Integer;
var
  I: Integer;
begin
  for I := 0 to High(All) do
    if All[I].Path = Path then Exit(I);
  Result := -1;
end;

function ParseHubParts(const JSON, RepoPath: string): TLocalHubParts;
var
  All: TLocalHubParts;
  Paths: TLocalStrings;
  I, K: Integer;
begin
  SetLength(Result, 0);
  All := HubSiblings(JSON);
  Paths := ShardPaths(RepoPath);
  SetLength(Result, Length(Paths));
  for I := 0 to High(Paths) do
  begin
    K := FindSibling(All, Paths[I]);
    if K < 0 then
    begin
      SetLength(Result, 0);
      Exit;
    end;
    Result[I] := All[K];
  end;
end;

function ParseHubFiles(const JSON: string): TLocalHubFiles;
var
  All: TLocalHubParts;
  Paths: TLocalStrings;
  Dir, Prefix: string;
  Index, Total, Width, I, J, K, N: Integer;
  F, T: TLocalHubFile;
begin
  SetLength(Result, 0);
  All := HubSiblings(JSON);
  N := 0;
  SetLength(Result, Length(All));
  for I := 0 to High(All) do
  begin
    F.Path := All[I].Path;
    F.Size := All[I].Size;
    F.Parts := 1;
    F.Complete := True;
    if SplitShardName(All[I].Path, Dir, Prefix, Index, Total, Width) then
    begin
      if Index <> 1 then Continue;      { a sharded model is offered once }
      Paths := ShardPaths(All[I].Path);
      F.Parts := Length(Paths);
      F.Size := 0;
      for J := 0 to High(Paths) do
      begin
        K := FindSibling(All, Paths[J]);
        if K < 0 then
          F.Complete := False
        else
          F.Size := F.Size + All[K].Size;
      end;
    end;
    Result[N] := F;
    Inc(N);
  end;
  SetLength(Result, N);
  { smallest first: the ones most machines can run }
  for I := 1 to N - 1 do
  begin
    T := Result[I];
    J := I - 1;
    while (J >= 0) and (Result[J].Size > T.Size) do
    begin
      Result[J + 1] := Result[J];
      Dec(J);
    end;
    Result[J + 1] := T;
  end;
end;

{ ---- DLLs ---- }

function PeMachineName(Machine: Word): string;
begin
  case Machine of
    $8664: Result := '64-bit (x64)';
    $014C: Result := '32-bit (x86)';
    $AA64: Result := 'ARM64';
    $01C4: Result := 'ARM';
  else
    Result := 'unknown (0x' + IntToHex(Machine, 4) + ')';
  end;
end;

function ReadPeInfo(S: TStream): TPeInfo;
type
  TSection = record
    VAddr, VSize, RawPtr, RawSize: Cardinal;
  end;
var
  Sections: array of TSection;
  PeOfs, ImportRva: Cardinal;
  NumSections, OptSize, Magic: Word;
  I, Guard: Integer;
  DescOfs: Int64;
  NameRva, Orig, FirstThunk: Cardinal;
  Name: string;

  function ReadAt(Ofs: Int64; var Buf; Len: Integer): Boolean;
  begin
    Result := False;
    if (Ofs < 0) or (Ofs + Len > S.Size) then Exit;
    S.Position := Ofs;
    Result := S.Read(Buf, Len) = Len;
  end;

  function U16(Ofs: Int64; out V: Word): Boolean;
  var
    B: array[0..1] of Byte;
  begin
    Result := ReadAt(Ofs, B, 2);
    if Result then V := B[0] or (Word(B[1]) shl 8) else V := 0;
  end;

  function U32(Ofs: Int64; out V: Cardinal): Boolean;
  var
    B: array[0..3] of Byte;
  begin
    Result := ReadAt(Ofs, B, 4);
    if Result then
      V := Cardinal(B[0]) or (Cardinal(B[1]) shl 8) or (Cardinal(B[2]) shl 16) or
        (Cardinal(B[3]) shl 24)
    else
      V := 0;
  end;

  function RvaToOfs(Rva: Cardinal): Int64;
  var
    K: Integer;
    Span: Cardinal;
  begin
    for K := 0 to High(Sections) do
    begin
      Span := Sections[K].VSize;
      if Sections[K].RawSize > Span then Span := Sections[K].RawSize;
      if (Rva >= Sections[K].VAddr) and (Rva < Sections[K].VAddr + Span) then
        Exit(Int64(Sections[K].RawPtr) + (Rva - Sections[K].VAddr));
    end;
    Result := -1;
  end;

  function CStr(Ofs: Int64): string;
  var
    B: Byte;
    N: Integer;
  begin
    Result := '';
    N := 0;
    while (N < 260) and ReadAt(Ofs + N, B, 1) and (B <> 0) do
    begin
      Result := Result + Char(B);
      Inc(N);
    end;
  end;

var
  Mz: Word;
  Sig: Cardinal;
  OptOfs, SecOfs, DirOfs: Int64;
  NumDirs: Cardinal;
begin
  Result.Valid := False;
  Result.Machine := 0;
  SetLength(Result.Imports, 0);
  if S = nil then Exit;
  if not U16(0, Mz) or (Mz <> $5A4D) then Exit;
  if not U32($3C, PeOfs) then Exit;
  if not U32(PeOfs, Sig) or (Sig <> $00004550) then Exit;
  if not U16(Int64(PeOfs) + 4, Result.Machine) then Exit;
  if not U16(Int64(PeOfs) + 6, NumSections) then Exit;
  if not U16(Int64(PeOfs) + 20, OptSize) then Exit;
  Result.Valid := True;
  OptOfs := Int64(PeOfs) + 24;
  if not U16(OptOfs, Magic) then Exit;
  { the data directories sit after a header of 96 (PE32) or 112 (PE32+) bytes }
  if Magic = $20B then DirOfs := OptOfs + 112
  else if Magic = $10B then DirOfs := OptOfs + 96
  else Exit;
  if not U32(DirOfs - 4, NumDirs) or (NumDirs < 2) then Exit;
  if not U32(DirOfs + 8, ImportRva) or (ImportRva = 0) then Exit;
  SecOfs := OptOfs + OptSize;
  if NumSections > 96 then Exit;
  SetLength(Sections, NumSections);
  for I := 0 to NumSections - 1 do
  begin
    if not U32(SecOfs + I * 40 + 8, Sections[I].VSize) then Exit;
    if not U32(SecOfs + I * 40 + 12, Sections[I].VAddr) then Exit;
    if not U32(SecOfs + I * 40 + 16, Sections[I].RawSize) then Exit;
    if not U32(SecOfs + I * 40 + 20, Sections[I].RawPtr) then Exit;
  end;
  DescOfs := RvaToOfs(ImportRva);
  if DescOfs < 0 then Exit;
  Guard := 0;
  while Guard < 512 do
  begin
    if not U32(DescOfs, Orig) then Break;
    if not U32(DescOfs + 12, NameRva) then Break;
    if not U32(DescOfs + 16, FirstThunk) then Break;
    if (NameRva = 0) and (Orig = 0) and (FirstThunk = 0) then Break;
    if RvaToOfs(NameRva) >= 0 then
    begin
      Name := CStr(RvaToOfs(NameRva));
      if Name <> '' then AddStr(Result.Imports, Name);
    end;
    Inc(DescOfs, 20);
    Inc(Guard);
  end;
end;

function ReadPeExports(S: TStream): TLocalStrings;
type
  TSection = record
    VAddr, VSize, RawPtr, RawSize: Cardinal;
  end;
var
  Sections: array of TSection;
  Data: TBytes;

  function U16(Ofs: Int64): Cardinal;
  begin
    if (Ofs < 0) or (Ofs + 2 > Length(Data)) then Exit(0);
    Result := Data[Ofs] or (Cardinal(Data[Ofs + 1]) shl 8);
  end;

  function U32(Ofs: Int64): Cardinal;
  begin
    if (Ofs < 0) or (Ofs + 4 > Length(Data)) then Exit(0);
    Result := Cardinal(Data[Ofs]) or (Cardinal(Data[Ofs + 1]) shl 8) or
      (Cardinal(Data[Ofs + 2]) shl 16) or (Cardinal(Data[Ofs + 3]) shl 24);
  end;

  function RvaToOfs(Rva: Cardinal): Int64;
  var
    K: Integer;
    Span: Cardinal;
  begin
    for K := 0 to High(Sections) do
    begin
      Span := Sections[K].VSize;
      if Sections[K].RawSize > Span then Span := Sections[K].RawSize;
      if (Rva >= Sections[K].VAddr) and (Rva < Sections[K].VAddr + Span) then
        Exit(Int64(Sections[K].RawPtr) + (Rva - Sections[K].VAddr));
    end;
    Result := -1;
  end;

var
  PeOfs, OptOfs, DirOfs, SecOfs, ExpOfs, NamesOfs, NameOfs: Int64;
  Magic, NumSections, NumNames, ExportRva: Cardinal;
  I, N: Integer;
  Name: string;
begin
  SetLength(Result, 0);
  if (S = nil) or (S.Size < 64) or (S.Size > Int64(256) * 1024 * 1024) then Exit;
  SetLength(Data, S.Size);
  S.Position := 0;
  if S.Read(Data[0], Length(Data)) <> Length(Data) then Exit;
  if U16(0) <> $5A4D then Exit;
  PeOfs := U32($3C);
  if U32(PeOfs) <> $00004550 then Exit;
  NumSections := U16(PeOfs + 6);
  OptOfs := PeOfs + 24;
  Magic := U16(OptOfs);
  if Magic = $20B then DirOfs := OptOfs + 112
  else if Magic = $10B then DirOfs := OptOfs + 96
  else Exit;
  if U32(DirOfs - 4) < 1 then Exit;
  ExportRva := U32(DirOfs);
  if (ExportRva = 0) or (NumSections > 96) then Exit;
  SecOfs := OptOfs + U16(PeOfs + 20);
  SetLength(Sections, NumSections);
  for I := 0 to Integer(NumSections) - 1 do
  begin
    Sections[I].VSize := U32(SecOfs + I * 40 + 8);
    Sections[I].VAddr := U32(SecOfs + I * 40 + 12);
    Sections[I].RawSize := U32(SecOfs + I * 40 + 16);
    Sections[I].RawPtr := U32(SecOfs + I * 40 + 20);
  end;
  ExpOfs := RvaToOfs(ExportRva);
  if ExpOfs < 0 then Exit;
  NumNames := U32(ExpOfs + 24);
  NamesOfs := RvaToOfs(U32(ExpOfs + 32));
  if (NamesOfs < 0) or (NumNames > 100000) then Exit;
  for I := 0 to Integer(NumNames) - 1 do
  begin
    NameOfs := RvaToOfs(U32(NamesOfs + Int64(I) * 4));
    if NameOfs < 0 then Continue;
    Name := '';
    N := 0;
    while (N < 200) and (NameOfs + N < Length(Data)) and (Data[NameOfs + N] <> 0) do
    begin
      Name := Name + Char(Data[NameOfs + N]);
      Inc(N);
    end;
    if Name <> '' then AddStr(Result, Name);
  end;
end;

function LlamaDllDirs(const Configured, ExeDir: string): TLocalStrings;
var
  D: string;
begin
  SetLength(Result, 0);
  if Trim(Configured) <> '' then
    AddStr(Result, ExcludeTrailingPathDelimiter(Trim(Configured)));
  if ExeDir <> '' then
  begin
    D := IncludeTrailingPathDelimiter(ExeDir);
    AddStr(Result, D + 'llamacpp');
    AddStr(Result, ExcludeTrailingPathDelimiter(D));
  end;
end;

function IsSystemDll(const Name: string): Boolean;
var
  N: string;
begin
  N := LowerAscii(Name);
  Result := (Copy(N, 1, 7) = 'api-ms-') or (Copy(N, 1, 7) = 'ext-ms-') or
    (N = 'kernel32.dll') or (N = 'advapi32.dll') or (N = 'user32.dll') or
    (N = 'ws2_32.dll') or (N = 'ntdll.dll') or (N = 'shell32.dll') or
    (N = 'ole32.dll') or (N = 'bcrypt.dll') or (N = 'dbghelp.dll') or
    (N = 'shlwapi.dll') or (N = 'psapi.dll') or (N = 'gdi32.dll') or
    (N = 'oleaut32.dll') or (N = 'winmm.dll') or (N = 'version.dll') or
    (N = 'setupapi.dll') or (N = 'cfgmgr32.dll') or (N = 'dxgi.dll') or
    (N = 'opengl32.dll') or (N = 'vulkan-1.dll') or (N = 'opencl.dll') or
    (N = 'nvcuda.dll');
end;

function IsRuntimeDll(const Name: string): Boolean;
var
  N: string;
begin
  N := LowerAscii(Name);
  Result := (Copy(N, 1, 7) = 'msvcp14') or (Copy(N, 1, 12) = 'vcruntime140') or
    (Copy(N, 1, 8) = 'vcomp140') or (Copy(N, 1, 11) = 'concrt140') or
    (N = 'ucrtbase.dll') or (Copy(N, 1, 9) = 'libomp140');
end;

function IsCpuBackendName(const Name: string): Boolean;
var
  N: string;
begin
  N := LowerAscii(Name);
  Result := (N = 'ggml-cpu.dll') or
    ((Copy(N, 1, 9) = 'ggml-cpu-') and EndsWithText(N, '.dll'));
end;

(* The required functions Names lacks, comma-separated; at most Max named. *)
function LackingExports(const Names: TLocalStrings; Max: Integer; out Count: Integer): string;
var
  I: Integer;
begin
  Result := '';
  Count := 0;
  for I := 0 to LlamaRequiredCount - 1 do
    if not HasText(Names, LlamaRequiredName(I)) then
    begin
      Inc(Count);
      if Count <= Max then
      begin
        if Result <> '' then Result := Result + ', ';
        Result := Result + LlamaRequiredName(I);
      end;
    end;
  if Count > Max then
    Result := Result + ' and ' + IntToStr(Count - Max) + ' more';
end;

function CheckLlamaDir(const Dir: string): TLocalDllCheck;
var
  Queue, Seen: TLocalStrings;
  Needed: TLocalStrings;   { "x.dll (needed by y.dll)" for the message }
  Plugins, Names: TLocalStrings;
  Head, I, Lacking: Integer;
  Name, Path, Base, Lack: string;
  FS: TFileStream;
  Info: TPeInfo;
  SR: TSearchRec;
begin
  Result.Dir := Dir;
  Result.Ok := False;
  Result.NeedsRuntime := False;
  Result.WrongBuild := False;
  SetLength(Result.Missing, 0);
  SetLength(Result.WrongArch, 0);
  SetLength(Result.CpuBackends, 0);
  SetLength(Needed, 0);
  Base := IncludeTrailingPathDelimiter(Dir);
  Result.Present := (Dir <> '') and FileExists(Base + 'llama.dll');
  if not Result.Present then
  begin
    AddStr(Result.Missing, 'llama.dll');
    Result.Message := 'llama.dll is not in ' + Dir + '.';
    Exit;
  end;
  { the CPU backends: plugins llama.cpp finds by name, which no DLL imports }
  SetLength(Plugins, 0);
  if FindFirst(Base + '*', faAnyFile, SR) = 0 then
    try
      repeat
        if ((SR.Attr and faDirectory) = 0) and IsCpuBackendName(SR.Name) then
          AddStr(Plugins, SR.Name);
      until FindNext(SR) <> 0;
    finally
      SysUtils.FindClose(SR);
    end;
  { the two the engine loads by name, the backends, then whatever those load }
  SetLength(Queue, 0);
  SetLength(Seen, 0);
  AddStr(Queue, 'llama.dll');
  AddStr(Queue, 'ggml.dll');
  AddStr(Seen, 'llama.dll');
  AddStr(Seen, 'ggml.dll');
  for I := 0 to High(Plugins) do
    if not HasText(Seen, Plugins[I]) then
    begin
      AddStr(Queue, Plugins[I]);
      AddStr(Seen, Plugins[I]);
    end;
  Head := 0;
  while Head < Length(Queue) do
  begin
    Name := Queue[Head];
    Inc(Head);
    Path := Base + Name;
    if not FileExists(Path) then
    begin
      AddStr(Result.Missing, Name);
      Continue;
    end;
    try
      FS := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
    except
      AddStr(Result.Missing, Name);
      Continue;
    end;
    try
      Info := ReadPeInfo(FS);
    finally
      FS.Free;
    end;
    if not Info.Valid or (Info.Machine <> PE_MACHINE_X64) then
    begin
      if Info.Valid then
        AddStr(Result.WrongArch, Name + ' is ' + PeMachineName(Info.Machine))
      else
        AddStr(Result.WrongArch, Name + ' is not a Windows DLL');
      Continue;
    end;
    if IsCpuBackendName(Name) then AddStr(Result.CpuBackends, Name);
    for I := 0 to High(Info.Imports) do
    begin
      if IsRuntimeDll(Info.Imports[I]) then
      begin
        Result.NeedsRuntime := True;
        Continue;
      end;
      if IsSystemDll(Info.Imports[I]) or HasText(Seen, Info.Imports[I]) then Continue;
      AddStr(Seen, Info.Imports[I]);
      { a DLL of the zip is one that lies beside the others; anything
        else (a CUDA runtime, say) is asked for only when it is absent }
      if FileExists(Base + Info.Imports[I]) then
        AddStr(Queue, Info.Imports[I])
      else
      begin
        AddStr(Result.Missing, Info.Imports[I]);
        AddStr(Needed, Info.Imports[I] + ' (needed by ' + Name + ')');
      end;
    end;
  end;
  { is llama.dll the pinned build, as far as its export table says? }
  Lack := '';
  if (Length(Result.WrongArch) = 0) and not HasText(Result.Missing, 'llama.dll') then
  begin
    SetLength(Names, 0);
    try
      FS := TFileStream.Create(Base + 'llama.dll', fmOpenRead or fmShareDenyNone);
      try
        Names := ReadPeExports(FS);
      finally
        FS.Free;
      end;
    except
    end;
    { a table that cannot be read proves nothing: the load-time check decides }
    if Length(Names) > 0 then
    begin
      Lack := LackingExports(Names, 3, Lacking);
      Result.WrongBuild := Lacking > 0;
    end;
  end;
  Result.Ok := (Length(Result.Missing) = 0) and (Length(Result.WrongArch) = 0) and
    (Length(Result.CpuBackends) > 0) and not Result.WrongBuild;
  if Result.Ok then
    Result.Message := 'llama.cpp found in ' + Dir + '.'
  else if Length(Result.WrongArch) > 0 then
    Result.Message := 'The DLLs in ' + Dir + ' are not the 64-bit Windows build: ' +
      JoinStrs(Result.WrongArch, '; ') + '. Download ' + LOCAL_DLL_ZIP + '.'
  else if Result.WrongBuild then
    Result.Message := LlamaWrongBuildMessage(Dir, 'it lacks ' + Lack)
  else if Length(Result.Missing) > 0 then
  begin
    { name who asked for each, where that is known }
    Result.Message := 'Missing in ' + Dir + ': ';
    for I := 0 to High(Result.Missing) do
    begin
      if I > 0 then Result.Message := Result.Message + ', ';
      Name := Result.Missing[I];
      for Head := 0 to High(Needed) do
        if Copy(Needed[Head], 1, Length(Name) + 1) = Name + ' ' then
          Name := Needed[Head];
      Result.Message := Result.Message + Name;
    end;
    if Length(Result.CpuBackends) = 0 then
      Result.Message := Result.Message + ', and a CPU backend (ggml-cpu-*.dll)';
    Result.Message := Result.Message + '. Copy every DLL of ' + LOCAL_DLL_ZIP + ' into the folder.';
  end
  else
  begin
    AddStr(Result.Missing, 'ggml-cpu-*.dll');
    Result.Message := 'There is no CPU backend in ' + Dir + ': llama.cpp ' + LOCAL_DLL_LLAMA_BUILD +
      ' keeps the code that runs a model in plugins named ggml-cpu-*.dll ' +
      '(ggml-cpu-haswell.dll, ggml-cpu-x64.dll and others) and none is there. ' +
      'Copy every DLL of ' + LOCAL_DLL_ZIP + ' into the folder.';
  end;
end;

function FindLlamaDir(const Dirs: array of string): TLocalDllCheck;
var
  I: Integer;
  C, FirstPresent: TLocalDllCheck;
  HavePresent: Boolean;
  Tried: string;
begin
  HavePresent := False;
  Tried := '';
  for I := 0 to High(Dirs) do
  begin
    if Dirs[I] = '' then Continue;
    C := CheckLlamaDir(Dirs[I]);
    if C.Ok then Exit(C);
    if C.Present and not HavePresent then
    begin
      FirstPresent := C;
      HavePresent := True;
    end;
    if Tried <> '' then Tried := Tried + '; ';
    Tried := Tried + Dirs[I];
  end;
  if HavePresent then Exit(FirstPresent);
  Result.Dir := '';
  Result.Ok := False;
  Result.Present := False;
  Result.NeedsRuntime := False;
  Result.WrongBuild := False;
  SetLength(Result.Missing, 0);
  SetLength(Result.WrongArch, 0);
  SetLength(Result.CpuBackends, 0);
  AddStr(Result.Missing, 'llama.dll');
  Result.Message := 'The llama.cpp DLLs were not found. Looked in: ' + Tried + '.';
end;

function LocalDllBundleCount: Integer;
begin
  Result := Length(BUNDLES);
end;

function LocalDllBundleName(Index: Integer): string;
begin
  Result := BUNDLES[Index, 0];
end;

function LocalDllBundleWhen(Index: Integer): string;
begin
  Result := BUNDLES[Index, 1];
end;

function LocalDllHelpText: string;
var
  I: Integer;
begin
  Result :=
    'Studio does not ship the llama.cpp libraries. Download ' + LOCAL_DLL_ZIP +
    ' from ' + LOCAL_DLL_RELEASES_URL + ' and copy every DLL in it (llama.dll, ' +
    'ggml.dll, ggml-base.dll, libomp.dll and the ggml-cpu-*.dll backends; the ' +
    '.exe files are not needed) into a folder named "llamacpp" beside ' +
    'PasclawStudio.exe, or into the one set as the DLL folder.' + sLineBreak + sLineBreak;
  Result := Result +
    'It has to be release ' + LOCAL_DLL_LLAMA_BUILD + ' exactly: llama.cpp changes ' +
    'its parameter records from build to build, so Studio is made for one build ' +
    'and refuses any other when it loads. The Embarcadero llama-cpp-delphi ' +
    'bundle that earlier versions of Studio used no longer works; replace its ' +
    'DLLs with these.' + sLineBreak + sLineBreak +
    'Which file:' + sLineBreak;
  for I := 0 to High(BUNDLES) do
    Result := Result + '  ' + BUNDLES[I, 0] + ': ' + BUNDLES[I, 1] + sLineBreak;
  Result := Result + sLineBreak +
    'The DLLs also need the Microsoft Visual C++ 2015-2022 Redistributable ' +
    '(x64), which most machines already have.';
end;

{ ---- memory ---- }

function LocalRamNeedBytes(FileBytes: Int64; NCtx: Integer): Int64;
begin
  if FileBytes < 0 then FileBytes := 0;
  { the weights, about half a megabyte of working memory for each 1024
    tokens of window per gigabyte of weights (the KV cache grows with
    both), and 200 MB for the rest }
  Result := FileBytes +
    (Int64(ClampCtx(NCtx)) * (64 * 1024 + FileBytes div 16384)) div 1024 * 8 +
    Int64(200) * 1024 * 1024;
end;

function LocalRamCheck(FileBytes: Int64; NCtx: Integer;
  FreeBytes, TotalBytes: Int64; out Text: string): TLocalRamVerdict;
var
  Need: Int64;
begin
  Need := LocalRamNeedBytes(FileBytes, NCtx);
  if (TotalBytes <= 0) or (FileBytes <= 0) then
  begin
    Text := 'Needs about ' + LocalBytesText(Need) + ' of memory.';
    Exit(lrvUnknown);
  end;
  if Need > TotalBytes then
  begin
    Text := 'Needs about ' + LocalBytesText(Need) + ' of memory; this computer has ' +
      LocalBytesText(TotalBytes) + '. It would not load, or would run from the disk.';
    Exit(lrvTooBig);
  end;
  if (FreeBytes > 0) and (Need > FreeBytes) then
  begin
    Text := 'Needs about ' + LocalBytesText(Need) + ' of memory; ' +
      LocalBytesText(FreeBytes) + ' of ' + LocalBytesText(TotalBytes) +
      ' is free. Close other programs first, or it will be slow.';
    Exit(lrvTight);
  end;
  Text := 'Needs about ' + LocalBytesText(Need) + ' of memory; ' +
    LocalBytesText(FreeBytes) + ' is free.';
  Result := lrvOk;
end;

{$IF Defined(MSWINDOWS) and not Defined(FPC)}
function LocalSystemMemory(out TotalBytes, FreeBytes: Int64): Boolean;
var
  M: TMemoryStatusEx;
begin
  FillChar(M, SizeOf(M), 0);
  M.dwLength := SizeOf(M);
  Result := GlobalMemoryStatusEx(M);
  if Result then
  begin
    TotalBytes := Int64(M.ullTotalPhys);
    FreeBytes := Int64(M.ullAvailPhys);
  end
  else
  begin
    TotalBytes := 0;
    FreeBytes := 0;
  end;
end;
{$ELSE}
function LocalSystemMemory(out TotalBytes, FreeBytes: Int64): Boolean;
var
  L: TStringList;
  I: Integer;

  function Kb(const Line: string): Int64;
  var
    S: string;
    K: Integer;
  begin
    S := '';
    for K := 1 to Length(Line) do
      if CharInSet(Line[K], ['0'..'9']) then S := S + Line[K];
    Result := StrToInt64Def(S, 0);
  end;

begin
  TotalBytes := 0;
  FreeBytes := 0;
  Result := False;
  if not FileExists('/proc/meminfo') then Exit;
  L := TStringList.Create;
  try
    try
      L.LoadFromFile('/proc/meminfo', TEncoding.UTF8);
    except
      Exit;
    end;
    for I := 0 to L.Count - 1 do
      if Copy(L[I], 1, 9) = 'MemTotal:' then TotalBytes := Kb(L[I]) * 1024
      else if Copy(L[I], 1, 13) = 'MemAvailable:' then FreeBytes := Kb(L[I]) * 1024;
    Result := TotalBytes > 0;
  finally
    L.Free;
  end;
end;
{$IFEND}

{ ---- settings ---- }

function ClampCtx(N: Integer): Integer;
begin
  if N <= 0 then N := LOCAL_CTX_DEFAULT;
  if N < LOCAL_CTX_MIN then N := LOCAL_CTX_MIN;
  if N > LOCAL_CTX_MAX then N := LOCAL_CTX_MAX;
  Result := N;
end;

function ClampGpuLayers(N: Integer): Integer;
begin
  { -1 is llama.cpp's "all of them" }
  if N < -1 then N := -1;
  if N > 999 then N := 999;
  Result := N;
end;

function ClampThreads(N, Cores: Integer): Integer;
begin
  if Cores < 1 then Cores := 1;
  if N < 0 then N := 0;
  if N > Cores * 2 then N := Cores * 2;
  if N > 256 then N := 256;
  Result := N;
end;

{ ---- text ---- }

function OneDecimal(V: Double): string;
var
  Whole, Tenth: Int64;
begin
  Whole := Trunc(V * 10 + 0.5);
  Tenth := Whole mod 10;
  Whole := Whole div 10;
  if (Tenth = 0) or (Whole >= 100) then
    Result := IntToStr(Whole)
  else
    Result := IntToStr(Whole) + '.' + IntToStr(Tenth);
end;

function LocalBytesText(Bytes: Int64): string;
const
  KB = 1024;
  MB = 1024 * 1024;
  GB = 1024 * 1024 * 1024;
begin
  if Bytes < 0 then Bytes := 0;
  if Bytes >= GB then
    Result := OneDecimal(Bytes / GB) + ' GB'
  else if Bytes >= MB then
    Result := IntToStr((Bytes + MB div 2) div MB) + ' MB'
  else if Bytes >= KB then
    Result := IntToStr((Bytes + KB div 2) div KB) + ' KB'
  else
    Result := IntToStr(Bytes) + ' bytes';
end;

function LocalSpeedText(TokensPerSec: Double): string;
begin
  if TokensPerSec <= 0 then Exit('');
  Result := OneDecimal(TokensPerSec) + ' tokens/s';
end;

function LocalPercent(Done, Total: Int64): Integer;
begin
  if Total <= 0 then Exit(0);
  if Done >= Total then Exit(100);
  if Done <= 0 then Exit(0);
  Result := Integer((Done * 100) div Total);
end;

function LocalProgressText(Done, Total: Int64; BytesPerSec: Double;
  Part, Parts: Integer): string;
begin
  if Total > 0 then
    Result := IntToStr(LocalPercent(Done, Total)) + '% of ' + LocalBytesText(Total)
  else
    Result := LocalBytesText(Done);
  if BytesPerSec >= 1024 then
    Result := Result + ', ' + LocalBytesText(Trunc(BytesPerSec)) + '/s';
  if Parts > 1 then
    Result := Result + ', part ' + IntToStr(Part) + ' of ' + IntToStr(Parts);
end;

{ ---- generation ---- }

function LocalMsg(const Role, Content: string): TLocalMsg;
begin
  Result.Role := Role;
  Result.Content := Content;
end;

function EstimateTokens(const Text: string): Integer;
begin
  Result := (Length(Text) + 3) div 4;
  if Result < 1 then Result := 1;
end;

function FitMessages(const Msgs: TLocalMsgs; Budget, PerMessage: Integer;
  Count: TLocalTokenCounter; out Dropped: Integer; out SystemCut: Boolean): TLocalMsgs;
var
  Cost: array of Integer;
  Keep: array of Boolean;
  I, N, Used, SysTotal, Limit, Chars: Integer;
  Sys: TLocalMsg;
  HaveSys: Boolean;

  function CostOf(const S: string): Integer;
  begin
    if Assigned(Count) then Result := Count(S) else Result := EstimateTokens(S);
    if Result < 1 then Result := 1;
    Result := Result + PerMessage;
  end;

begin
  Dropped := 0;
  SystemCut := False;
  SetLength(Result, 0);
  if Length(Msgs) = 0 then Exit;
  if Budget < 1 then Budget := 1;
  if PerMessage < 0 then PerMessage := 0;
  { the bindings take one system message: join what there is }
  HaveSys := False;
  Sys.Role := 'system';
  Sys.Content := '';
  for I := 0 to High(Msgs) do
    if SameText(Msgs[I].Role, 'system') then
    begin
      if HaveSys and (Msgs[I].Content <> '') then Sys.Content := Sys.Content + sLineBreak + sLineBreak;
      Sys.Content := Sys.Content + Msgs[I].Content;
      HaveSys := True;
    end;
  SysTotal := 0;
  if HaveSys then
  begin
    SysTotal := CostOf(Sys.Content);
    Limit := Budget div 2;
    if SysTotal > Limit then
    begin
      { keep its beginning: that is where a prompt says who the model is }
      Chars := Length(Sys.Content);
      while (SysTotal > Limit) and (Chars > 16) do
      begin
        Chars := Trunc(Chars * (Limit / SysTotal) * 0.95);
        if Chars < 16 then Chars := 16;
        Sys.Content := Copy(Sys.Content, 1, Chars);
        SysTotal := CostOf(Sys.Content);
      end;
      SystemCut := True;
    end;
  end;
  N := Length(Msgs);
  SetLength(Cost, N);
  SetLength(Keep, N);
  Used := SysTotal;
  for I := N - 1 downto 0 do
  begin
    Keep[I] := False;
    if SameText(Msgs[I].Role, 'system') then Continue;
    Cost[I] := CostOf(Msgs[I].Content);
  end;
  { newest first; stop at the first that does not fit, so no gap is left
    in the middle of the conversation }
  for I := N - 1 downto 0 do
  begin
    if SameText(Msgs[I].Role, 'system') then Continue;
    if (Used + Cost[I] <= Budget) or (Used = SysTotal) then
    begin
      Keep[I] := True;
      Used := Used + Cost[I];
    end
    else
      Break;
  end;
  { a conversation opens with the user: an assistant turn left at the top
    by the cut goes too }
  for I := 0 to N - 1 do
  begin
    if not Keep[I] then Continue;
    if SameText(Msgs[I].Role, 'assistant') then Keep[I] := False else Break;
  end;
  if HaveSys then
  begin
    SetLength(Result, 1);
    Result[0] := Sys;
  end;
  for I := 0 to N - 1 do
    if SameText(Msgs[I].Role, 'system') then
      Continue
    else if Keep[I] then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Msgs[I];
    end
    else
      Inc(Dropped);
end;

function ReplyBudget(NCtx, PromptTokens, Requested: Integer): Integer;
var
  Room: Integer;
begin
  Room := NCtx - PromptTokens - 8;
  if Requested > 0 then Result := Requested else Result := LOCAL_MAX_TOKENS_DEFAULT;
  if Result > Room then Result := Room;
  if Result < LOCAL_REPLY_MIN then Result := LOCAL_REPLY_MIN;
end;

procedure LocalSpeeds(PromptTokens, ReplyTokens: Integer;
  FirstTokenMs, TotalMs: Int64; out PromptPerSec, ReplyPerSec: Double);
var
  Gen: Int64;
begin
  PromptPerSec := 0;
  ReplyPerSec := 0;
  if FirstTokenMs < 1 then FirstTokenMs := 1;
  if PromptTokens > 0 then
    PromptPerSec := PromptTokens / (FirstTokenMs / 1000);
  Gen := TotalMs - FirstTokenMs;
  if Gen < 1 then Gen := 1;
  { the first token came with the prompt: the rest are what was generated }
  if ReplyTokens > 1 then
    ReplyPerSec := (ReplyTokens - 1) / (Gen / 1000)
  else if ReplyTokens = 1 then
    ReplyPerSec := 1 / (Gen / 1000);
end;

{ ---- relay ---- }

function ToolCallsText(Arr: TJsonArray): string;
var
  I: Integer;
  Call, Fn: TJsonObject;
begin
  Result := '';
  for I := 0 to Arr.Count - 1 do
  begin
    Call := Arr.ItemObject(I);
    if Call = nil then Continue;
    try
      Fn := Call.ChildObject('function');
      if Fn = nil then Continue;
      try
        if Result <> '' then Result := Result + sLineBreak;
        Result := Result + '[called tool ' + Fn.GetStr('name', '?') + ' with ' +
          Fn.GetStr('arguments', '{}') + ']';
      finally
        Fn.Free;
      end;
    finally
      Call.Free;
    end;
  end;
end;

(* "0.7" or "0,7" (the gateway writes it with its machine's separator),
   whatever this machine's is. -1 for anything else. *)
function DecimalOf(const S: string): Double;
var
  I: Integer;
  Scale: Double;
  SeenDot, SeenDigit: Boolean;
begin
  Result := 0;
  Scale := 1;
  SeenDot := False;
  SeenDigit := False;
  for I := 1 to Length(S) do
    if CharInSet(S[I], ['0'..'9']) then
    begin
      SeenDigit := True;
      if SeenDot then
      begin
        Scale := Scale / 10;
        Result := Result + (Ord(S[I]) - Ord('0')) * Scale;
      end
      else
        Result := Result * 10 + (Ord(S[I]) - Ord('0'));
    end
    else if CharInSet(S[I], ['.', ',']) and not SeenDot then
      SeenDot := True
    else
      Exit(-1);
  if not SeenDigit then Result := -1;
end;

function ParseRelayRequest(const JSON: string; out Req: TLocalRelayRequest): Boolean;
var
  Root, Item, Opts: TJsonObject;
  Arr, Calls: TJsonArray;
  I, N: Integer;
  Role, Content, SysPrompt, T: string;
  HaveSystem: Boolean;
begin
  Result := False;
  Req.Id := '';
  Req.Model := '';
  Req.Session := '';
  SetLength(Req.Msgs, 0);
  Req.MaxTokens := 0;
  Req.Temperature := -1;
  Req.Tools := 0;
  Root := JsonTryParse(JSON);
  if Root = nil then Exit;
  try
    Req.Id := Root.GetStr('id', '');
    if Req.Id = '' then Exit;
    Req.Model := Root.GetStr('model', '');
    Req.Session := Root.GetStr('session_id', '');
    SysPrompt := '';
    Opts := Root.ChildObject('options');
    if Opts <> nil then
      try
        Req.MaxTokens := Integer(Opts.GetInt('max_tokens', 0));
        if Req.MaxTokens < 0 then Req.MaxTokens := 0;
        T := Opts.GetStr('temperature', '');
        if T <> '' then
        begin
          Req.Temperature := DecimalOf(T);
          if Req.Temperature > 2 then Req.Temperature := 2;
        end;
        SysPrompt := Opts.GetStr('system_prompt', '');
      finally
        Opts.Free;
      end;
    Arr := Root.ChildArray('tools');
    if Arr <> nil then
      try
        Req.Tools := Arr.Count;
      finally
        Arr.Free;
      end;
    HaveSystem := False;
    Arr := Root.ChildArray('messages');
    if Arr <> nil then
      try
        SetLength(Req.Msgs, Arr.Count);
        N := 0;
        for I := 0 to Arr.Count - 1 do
        begin
          Item := Arr.ItemObject(I);
          if Item = nil then Continue;
          try
            Role := LowerAscii(Item.GetStr('role', 'user'));
            Content := Item.GetStr('content', '');
            if Role = 'tool' then
            begin
              Role := 'user';
              T := Item.GetStr('name', '');
              if T = '' then T := 'tool';
              Content := '[result of ' + T + ']' + sLineBreak + Content;
            end
            else if Role = 'assistant' then
            begin
              Calls := Item.ChildArray('tool_calls');
              if Calls <> nil then
                try
                  T := ToolCallsText(Calls);
                  if T <> '' then
                  begin
                    if Content <> '' then Content := Content + sLineBreak;
                    Content := Content + T;
                  end;
                finally
                  Calls.Free;
                end;
            end
            else if Role = 'system' then
              HaveSystem := True
            else
              Role := 'user';
            if (Content = '') and (Role <> 'system') then Continue;
            Req.Msgs[N].Role := Role;
            Req.Msgs[N].Content := Content;
            Inc(N);
          finally
            Item.Free;
          end;
        end;
        SetLength(Req.Msgs, N);
      finally
        Arr.Free;
      end;
    if (not HaveSystem) and (SysPrompt <> '') then
    begin
      SetLength(Req.Msgs, Length(Req.Msgs) + 1);
      for I := High(Req.Msgs) downto 1 do
        Req.Msgs[I] := Req.Msgs[I - 1];
      Req.Msgs[0] := LocalMsg('system', SysPrompt);
    end;
    Result := True;
  finally
    Root.Free;
  end;
end;

function RelayAnswerJSON(const Content, FinishReason: string;
  PromptTokens, ReplyTokens: Integer): string;
var
  Root, Usage: TJsonObject;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('content', Content);
    if FinishReason <> '' then
      Root.PutStr('finish_reason', FinishReason)
    else
      Root.PutStr('finish_reason', 'stop');
    Usage := TJsonObject.Create;
    Usage.PutInt('prompt_tokens', PromptTokens);
    Usage.PutInt('completion_tokens', ReplyTokens);
    Root.PutObject('usage', Usage);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function RelayErrorJSON(const Text: string): string;
var
  Root: TJsonObject;
begin
  Root := TJsonObject.Create;
  try
    if Text <> '' then Root.PutStr('error', Text)
    else Root.PutStr('error', 'the local model failed');
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function RelayBackoffMs(Attempt: Integer): Integer;
begin
  if Attempt < 1 then Attempt := 1;
  if Attempt > 6 then Exit(30000);
  Result := 1000 shl (Attempt - 1);
  if Result > 30000 then Result := 30000;
end;

function RelayTakeFrames(var Buffer: string; const Incoming: string): TLocalStrings;
var
  P, L: Integer;
  Frame, Line, Data: string;
  Lines: TStringList;
  I: Integer;
begin
  SetLength(Result, 0);
  Buffer := Buffer + StringReplace(Incoming, #13, '', [rfReplaceAll]);
  repeat
    P := Pos(#10#10, Buffer);
    if P = 0 then Break;
    Frame := Copy(Buffer, 1, P - 1);
    Delete(Buffer, 1, P + 1);
    Data := '';
    Lines := TStringList.Create;
    try
      Lines.Text := Frame;
      for I := 0 to Lines.Count - 1 do
      begin
        Line := Lines[I];
        if Copy(Line, 1, 5) <> 'data:' then Continue;   { comments, event:, id: }
        L := 6;
        if (Length(Line) >= 6) and (Line[6] = ' ') then L := 7;
        if Data <> '' then Data := Data + #10;
        Data := Data + Copy(Line, L, MaxInt);
      end;
    finally
      Lines.Free;
    end;
    if Trim(Data) <> '' then AddStr(Result, Data);
  until False;
end;

function ConfigOnLocalProvider(const ConfigJSON: string): Boolean;
begin
  Result := SameText(JsonReadStr(ConfigJSON, 'default_provider', ''), 'local');
end;

function ConfigUsesLocalModel(const ConfigJSON, ModelId: string): Boolean;
var
  Root: TJsonObject;
begin
  Result := False;
  Root := JsonTryParse(ConfigJSON);
  if Root = nil then Exit;
  try
    Result := SameText(Root.GetStr('default_provider', ''), 'local') and
      SameText(Root.GetStr('default_model', ''), ModelId);
  finally
    Root.Free;
  end;
end;

function ConfigWithLocalModel(const ConfigJSON, ModelId: string; NCtx: Integer;
  out Previous: string): string;
var
  Root, Prev, Item, NewProv: TJsonObject;
  Arr, NewArr: TJsonArray;
  I: Integer;
  Found: Boolean;
begin
  Result := '';
  Previous := '';
  Root := JsonTryParse(ConfigJSON);
  if Root = nil then Exit;
  try
    (* A gateway already on "local" (a second model loaded and switched to)
       has nothing to remember: what "back" means is what was there before
       the first switch, and the caller still holds that. *)
    if not SameText(Root.GetStr('default_provider', ''), 'local') then
    begin
      Prev := TJsonObject.Create;
      try
        Prev.PutStr('default_provider', Root.GetStr('default_provider', ''));
        Prev.PutStr('default_model', Root.GetStr('default_model', ''));
        Prev.PutInt('context_window', Root.GetInt('context_window', 0));
        Previous := Prev.ToJSON;
      finally
        Prev.Free;
      end;
    end;
    { the list is copied item by item, with "local" replaced or added: the
      others go back exactly as they came (their keys are masked, and the
      gateway keeps the stored secret for a masked one) }
    NewArr := TJsonArray.Create;
    Found := False;
    Arr := Root.ChildArray('providers');
    if Arr <> nil then
      try
        for I := 0 to Arr.Count - 1 do
        begin
          Item := Arr.ItemObject(I);
          if Item = nil then Continue;
          try
            if SameText(Item.GetStr('name', ''), 'local') then
            begin
              Found := True;
              Item.PutStr('kind', 'relay');
              Item.PutStr('model', ModelId);
            end;
            NewArr.AddRaw(Item.ToJSON);
          finally
            Item.Free;
          end;
        end;
      finally
        Arr.Free;
      end;
    if not Found then
    begin
      NewProv := TJsonObject.Create;
      NewProv.PutStr('name', 'local');
      NewProv.PutStr('kind', 'relay');
      NewProv.PutStr('api_base', '');
      NewProv.PutStr('api_key', '');
      NewProv.PutStr('model', ModelId);
      NewArr.AddObject(NewProv);
    end;
    Root.PutArray('providers', NewArr);
    Root.PutStr('default_provider', 'local');
    Root.PutStr('default_model', ModelId);
    Root.PutInt('context_window', ClampCtx(NCtx));
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function ConfigWithoutLocalModel(const ConfigJSON, Previous: string): string;
var
  Root, Prev: TJsonObject;
  P, M: string;
begin
  Result := '';
  Root := JsonTryParse(ConfigJSON);
  if Root = nil then Exit;
  try
    P := '';
    M := '';
    Prev := JsonTryParse(Previous);
    if Prev <> nil then
      try
        P := Prev.GetStr('default_provider', '');
        M := Prev.GetStr('default_model', '');
        if Prev.GetInt('context_window', 0) > 0 then
          Root.PutInt('context_window', Prev.GetInt('context_window', 0))
        else
          Root.PutInt('context_window', 0);
      finally
        Prev.Free;
      end
    else
      Root.PutInt('context_window', 0);
    { never back to "local" itself: that would switch nothing }
    if SameText(P, 'local') then
    begin
      P := '';
      M := '';
    end;
    Root.PutStr('default_provider', P);
    Root.PutStr('default_model', M);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

{ ---- SHA-256 ---- }

const
  K256: array[0..63] of Cardinal = (
    $428a2f98, $71374491, $b5c0fbcf, $e9b5dba5, $3956c25b, $59f111f1, $923f82a4, $ab1c5ed5,
    $d807aa98, $12835b01, $243185be, $550c7dc3, $72be5d74, $80deb1fe, $9bdc06a7, $c19bf174,
    $e49b69c1, $efbe4786, $0fc19dc6, $240ca1cc, $2de92c6f, $4a7484aa, $5cb0a9dc, $76f988da,
    $983e5152, $a831c66d, $b00327c8, $bf597fc7, $c6e00bf3, $d5a79147, $06ca6351, $14292967,
    $27b70a85, $2e1b2138, $4d2c6dfc, $53380d13, $650a7354, $766a0abb, $81c2c92e, $92722c85,
    $a2bfe8a1, $a81a664b, $c24b8b70, $c76c51a3, $d192e819, $d6990624, $f40e3585, $106aa070,
    $19a4c116, $1e376c08, $2748774c, $34b0bcb5, $391c0cb3, $4ed8aa4a, $5b9cca4f, $682e6ff3,
    $748f82ee, $78a5636f, $84c87814, $8cc70208, $90befffa, $a4506ceb, $bef9a3f7, $c67178f2);

{$IFOPT Q+}{$DEFINE LM_Q_ON}{$Q-}{$ENDIF}
{$IFOPT R+}{$DEFINE LM_R_ON}{$R-}{$ENDIF}

function Ror(V: Cardinal; N: Integer): Cardinal; inline;
begin
  Result := (V shr N) or (V shl (32 - N));
end;

procedure TLocalSha256.Init;
begin
  FState[0] := $6a09e667;
  FState[1] := $bb67ae85;
  FState[2] := $3c6ef372;
  FState[3] := $a54ff53a;
  FState[4] := $510e527f;
  FState[5] := $9b05688c;
  FState[6] := $1f83d9ab;
  FState[7] := $5be0cd19;
  FBufLen := 0;
  FTotal := 0;
end;

procedure TLocalSha256.Block(const P: PByte);
var
  W: array[0..63] of Cardinal;
  A, B, C, D, E, F, G, H, T1, T2, S0, S1: Cardinal;
  I: Integer;
  Q: PByte;
begin
  Q := P;
  for I := 0 to 15 do
  begin
    W[I] := (Cardinal(Q^) shl 24);
    Inc(Q);
    W[I] := W[I] or (Cardinal(Q^) shl 16);
    Inc(Q);
    W[I] := W[I] or (Cardinal(Q^) shl 8);
    Inc(Q);
    W[I] := W[I] or Cardinal(Q^);
    Inc(Q);
  end;
  for I := 16 to 63 do
  begin
    S0 := Ror(W[I - 15], 7) xor Ror(W[I - 15], 18) xor (W[I - 15] shr 3);
    S1 := Ror(W[I - 2], 17) xor Ror(W[I - 2], 19) xor (W[I - 2] shr 10);
    W[I] := W[I - 16] + S0 + W[I - 7] + S1;
  end;
  A := FState[0];
  B := FState[1];
  C := FState[2];
  D := FState[3];
  E := FState[4];
  F := FState[5];
  G := FState[6];
  H := FState[7];
  for I := 0 to 63 do
  begin
    S1 := Ror(E, 6) xor Ror(E, 11) xor Ror(E, 25);
    T1 := H + S1 + ((E and F) xor ((not E) and G)) + K256[I] + W[I];
    S0 := Ror(A, 2) xor Ror(A, 13) xor Ror(A, 22);
    T2 := S0 + ((A and B) xor (A and C) xor (B and C));
    H := G;
    G := F;
    F := E;
    E := D + T1;
    D := C;
    C := B;
    B := A;
    A := T1 + T2;
  end;
  FState[0] := FState[0] + A;
  FState[1] := FState[1] + B;
  FState[2] := FState[2] + C;
  FState[3] := FState[3] + D;
  FState[4] := FState[4] + E;
  FState[5] := FState[5] + F;
  FState[6] := FState[6] + G;
  FState[7] := FState[7] + H;
end;

procedure TLocalSha256.Update(const Data; Len: Integer);
var
  P: PByte;
  Take: Integer;
begin
  if Len <= 0 then Exit;
  P := @Data;
  FTotal := FTotal + Len;
  if FBufLen > 0 then
  begin
    Take := 64 - FBufLen;
    if Take > Len then Take := Len;
    Move(P^, FBuf[FBufLen], Take);
    Inc(FBufLen, Take);
    Inc(P, Take);
    Dec(Len, Take);
    if FBufLen < 64 then Exit;
    Block(@FBuf[0]);
    FBufLen := 0;
  end;
  while Len >= 64 do
  begin
    Block(P);
    Inc(P, 64);
    Dec(Len, 64);
  end;
  if Len > 0 then
  begin
    Move(P^, FBuf[0], Len);
    FBufLen := Len;
  end;
end;

function TLocalSha256.Final: string;
const
  HEX: array[0..15] of Char = '0123456789abcdef';
var
  Bits: Int64;
  Pad: array[0..71] of Byte;
  PadLen, I: Integer;
begin
  Bits := FTotal * 8;
  FillChar(Pad, SizeOf(Pad), 0);
  Pad[0] := $80;
  if FBufLen < 56 then PadLen := 56 - FBufLen else PadLen := 120 - FBufLen;
  for I := 0 to 7 do
    Pad[PadLen + I] := Byte(Bits shr (8 * (7 - I)));
  Update(Pad, PadLen + 8);
  Result := '';
  for I := 0 to 7 do
    Result := Result +
      HEX[(FState[I] shr 28) and 15] + HEX[(FState[I] shr 24) and 15] +
      HEX[(FState[I] shr 20) and 15] + HEX[(FState[I] shr 16) and 15] +
      HEX[(FState[I] shr 12) and 15] + HEX[(FState[I] shr 8) and 15] +
      HEX[(FState[I] shr 4) and 15] + HEX[FState[I] and 15];
end;

{$IFDEF LM_Q_ON}{$Q+}{$ENDIF}
{$IFDEF LM_R_ON}{$R+}{$ENDIF}

function Sha256OfStream(S: TStream): string;
var
  H: TLocalSha256;
  Buf: array of Byte;
  N: Integer;
begin
  H.Init;
  SetLength(Buf, 1024 * 1024);
  repeat
    N := S.Read(Buf[0], Length(Buf));
    if N > 0 then H.Update(Buf[0], N);
  until N <= 0;
  Result := H.Final;
end;

function Sha256OfText(const UTF8Text: AnsiString): string;
var
  H: TLocalSha256;
begin
  H.Init;
  if UTF8Text <> '' then H.Update(UTF8Text[1], Length(UTF8Text));
  Result := H.Final;
end;

end.
