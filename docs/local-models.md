# Local models in Studio

PasClaw Studio can run a model on your own computer and let PasClaw use
it. The model is a GGUF file, run inside Studio by
[llama.cpp](https://github.com/ggerganov/llama.cpp); nothing is sent to a
hosted service. It is the engine of
[localpal](https://github.com/FMXExpress/localpal), moved into Studio.

**Where it works:** the 64-bit Windows build of Studio. The Win32, macOS
and Linux builds have the **Local models** tab too, and it says *"Local
models need the 64-bit Windows build of Studio."* On those, run a model
with another program and connect it on the Relay tab
([providers-relay.md](providers-relay.md)) or as a provider in Settings.

## How it fits together

```
  PasClaw gateway  <--- GET /v1/relay/poll (SSE) ------  Studio
  agent loop, tools,                                     llama.cpp, in-process
  sessions, compaction ---- one request at a time --->   the loaded GGUF
                     <--- POST /v1/relay/respond/<id> -
```

Studio does not become a second agent. It serves the loaded model to the
gateway it is already connected to as a **relay worker**
([providers-relay.md](providers-relay.md)): the gateway keeps the agent
loop, the sessions, memory and compaction, and asks Studio only for the
model's text. So a chat in the web UI, the terminal, a channel or Studio
itself can be answered by the model in this window.

A llama.cpp provider compiled into `pasclaw.exe` itself is not part of
this; the relay is the seam that was already there.

## What you need

Two things that PasClaw does not ship:

**1. The llama.cpp DLLs.** Download a bundle from
<https://github.com/Embarcadero/llama-cpp-delphi/releases> (release
`main-b3-d4ec316`, llama.cpp build b4274) and unzip it into a folder named
`llamacpp` beside `PasclawStudio.exe`. Studio does not download DLLs.

| Bundle (the `...-bin-win-<name>-x64.zip` asset) | Use it when |
| --- | --- |
| `avx2` | Most PCs from 2015 on. Start here. |
| `avx` | An older processor without AVX2. |
| `avx512` | A processor with AVX-512 (some Intel desktop and server parts, AMD Zen 4 and later). |
| `cuda-cu12.4` (plus `cudart-llama-bin-win-cu12.4-x64.zip`) | An NVIDIA card. Then set **GPU layers**. |

The files Studio needs from it are `llama.dll`, `ggml.dll`,
`ggml-base.dll`, `ggml-cpu.dll` and `ggml-rpc.dll` (the CUDA bundle adds
`ggml-cuda.dll`). They are found by reading what `llama.dll` and
`ggml.dll` import, so a different bundle is checked against its own list.
They also need the Microsoft Visual C++ runtime (the "VC++ 2015-2022
redistributable", x64), which most PCs have.

Studio looks in, in order: the **DLL folder** set on the tab,
`<Studio's folder>\llamacpp`, and Studio's own folder. The tab says which
folder it found them in, or exactly what is wrong: which file is missing
and which DLL asks for it, or that the DLLs are 32-bit.

**2. A model.** Pick one on the tab and press **Download**, or put a
`.gguf` file in the models folder yourself.

## The tab

**Status**, at the top: the loaded model, its context size, chat format and
file size, how long it took to load, and the tokens and speed of the last
answer (measured, not estimated: the prompt's tokens are counted with the
model's own tokenizer, the answer's as they are produced, the speeds from
the clock). **Unload** frees the memory. **Benchmark** generates 128 tokens
of a fixed prompt and reports the reading and generating speeds.

**Models**: what is in the models folder, then the catalog in three groups
by how much memory a model needs, then anything you searched for.

- The catalog is localpal's, checked against Hugging Face on 2026-12-23,
  plus three very small models to try things with (SmolLM2 135M and 360M,
  Qwen2.5 0.5B). Each entry shows its download size and the memory it
  needs.
- **Recommended for this PC.** One entry is marked *recommended for this
  PC (N GB)* and is the one selected when nothing has been downloaded yet.
  It is chosen from the machine's physical memory alone: the most capable
  general chat model that fits with room to spare (its memory figure plus
  half as much again, and at least 2 GB, left for Windows, Studio and the
  context). Coding models, the creative-writing fine-tune, and models the
  released DLLs may not load are never the suggestion; below 3 GB it is
  the smallest model in the list. With the current catalog that is
  SmolLM2 135M up to 2 GB, Qwen 2.5 0.5B at 3 GB, Llama 3.2 1B at 4 GB,
  Qwen 2.5 1.5B at 5 GB and Qwen 2.5 3B from 6 GB up; the larger entries
  that would suit 16 GB and more are all newer than the DLLs, so the
  suggestion stops at 3B until the engine is updated. Graphics memory is
  not looked at.
- Entries that need more memory than the machine has stay in the list,
  marked *needs more memory than this PC has*.
- **Search** asks huggingface.co for GGUF repositories; choosing one lists
  its files, smallest first, a split ("sharded") model as one entry.
- The details say whether the model fits: its file size plus the context
  against this computer's free and total memory. Loading one that cannot
  fit asks first.

**Download** fetches from `https://huggingface.co/<repository>` only, and
only when you press it. It shows progress and speed, can be stopped, and
continues where it stopped the next time. Each part is checked against
the SHA-256 that Hugging Face lists for it; a file that does not match is
deleted. A file that is already in the folder is checked the same way, not
taken on its size: pressing **Download** on a model that is on disk hashes
it (the status says *Checking*) and fetches it again if it is damaged or is
another repository's file of the same name. The status ends with
*Downloaded and checked* only when every part was hashed and matched; a
file Hugging Face lists no hash for ends with *Downloaded, not checked*.
The loaded model's file is in use, so unload before checking it. Gated repositories (ones that ask for a sign-in) are not
supported. Models are kept in `<PasClaw home>\models` (`~/.pasclaw/models`,
or under `PASCLAW_HOME`) unless you choose another folder. **Delete**
removes a model's files.

**Settings**, used the next time a model is loaded:

| Setting | Meaning |
| --- | --- |
| Context size | How many tokens of conversation the model sees: 2048 to 32768, default 4096. PasClaw's own instructions take about 1,500 tokens, so 2048 leaves little room. More context needs more memory. |
| GPU layers | Layers to run on the graphics card: 0 for none, -1 for all. Needs a GPU bundle of the DLLs. |
| Threads | 0 lets llama.cpp choose (half the cores). |
| Chat format | How the conversation is written out for the model. Automatic: the catalog's, else a guess from the file name, else `chatml`. Set it by hand when replies come out garbled. |

The chat format is always one of the bindings' named formats (`chatml`,
`llama-3`, `llama-2`, `qwen`, `gemma`, `zephyr`, `mistral-instruct`, ...).
The template stored inside a GGUF file is not used: the bindings' reader
for it is not finished.

## Serving to PasClaw

**Serve to PasClaw** connects to the gateway Studio is connected to (the
address and token in Settings) and offers the loaded model under its file
name in lower case, without `.gguf`. Studio asks the gateway for its
relay-only token and connects with that, not with your own. The status
line shows the connection, how many requests were answered and failed,
and `Generating: N tokens` while one is in hand. If the connection drops,
Studio tries again after 1, 2, 4 ... 30 seconds, under a new worker id each
time (`studio-<computer>-<nnnn>-<n>`), so a connection the gateway has not
yet noticed ending cannot take the new one down with it. Unloading the model or
closing Studio stops it cleanly, and the tick is remembered: serving starts
again when a model is next loaded; a request in hand is answered with an
error so the gateway can fall back at once.

**Use for chats** makes the gateway ask this model: it adds a provider
named `local` of kind `relay` to the gateway's saved config, makes it the
default provider with the model as default model, and sets
`context_window` to the model's context size so compaction happens at the
right point. The change is live; nothing restarts. **Switch back** restores
the provider, model and window the gateway had before. If you close Studio
without switching back, the gateway keeps asking a worker that is gone:
switch back, or change the provider in Settings.

## What a local model can and cannot do here

- **Chat only.** The gateway's tools are not passed to the model, so it
  cannot read files, run commands or search. Every catalog entry is marked
  *Chat only*; entries whose model family was trained for tool use say so,
  for when that is added. Tool results and tool calls already in a
  conversation reach the model as plain text.
- **No streaming yet.** The relay carries a whole answer at a time, so the
  chat shows nothing until the model has finished; Studio's status line
  counts the tokens meanwhile. Expect a wait of
  `answer tokens / tokens per second`.
- **Answers are 512 tokens at most** unless the request sets `max_tokens`.
  The gateway waits five minutes for a worker
  (`relay_wait_timeout_ms` in the gateway's config raises that), so a slow
  model needs a small limit or a longer wait.
- **Small models are small.** A 135M or 360M model loads in a second and
  proves the path works; it does not follow PasClaw's instructions well.
  Use 3B and up for real work.
- **Newer models may not load.** The DLLs are llama.cpp from December
  2024. Model families released after that (the catalog marks them *may
  not load*) need newer DLLs than Embarcadero has published; the load
  fails with llama.cpp's own message and nothing else is affected.

  Tested with the b4274 DLLs on 2026-12-23 (under 64-bit Wine, CPU), and
  **not in the catalog because they do not load**:

  | Model | File tested | llama.cpp says |
  |---|---|---|
  | Gemma 4 E2B | `unsloth/gemma-4-E2B-it-GGUF`, `gemma-4-E2B-it-Q4_K_M.gguf` (3.1 GB) | `unknown model architecture: 'gemma4'` |
  | Qwen 3.5 0.8B | `unsloth/Qwen3.5-0.8B-GGUF`, `Qwen3.5-0.8B-Q4_K_M.gguf` (533 MB) | `unknown model architecture: 'qwen35'` |

  Both are refused when the file is opened, before any memory is used, so
  the size of the model does not matter: the rest of those two families
  needs a newer engine as well. That covers Gemma 4 E4B and Qwen 3.5 2B,
  4B and 9B (not downloaded; GGUF files exist), and it means the catalog's
  **Gemma 4 26B-A4B and 31B and Qwen 3.5 122B-A10B entries are expected
  to fail** with the same message. They were not loaded here (13 GB and
  more), and stay in the list marked *may not load* for when the DLLs
  catch up. LFM2.5 2.6B and K2-Horizon 3.7B have GGUF files too and were
  not tested; both are newer than the DLLs.

  Run `local_model_win_tests.exe` with `LM_ENGINE_LOG=1` in the environment
  to see llama.cpp's own log, which names the reason a file is refused.
- **One request at a time**, one model at a time.
- A conversation longer than the context is cut from the oldest end before
  it reaches the model (the status line says how many messages were left
  out), and a system prompt longer than half the context is shortened.

- **Wine is not a supported place to run it.** It works there for testing,
  with one quirk: Wine's WinHTTP holds back the end of each request the
  gateway sends until the next one starts, so a single request waits for a
  second one behind it. Windows itself delivers each as it arrives.

Planned next, not in this version: streaming over the relay, and tool
calling by prompt for the families that support it.

## Where the code is

| Unit | What it is |
| --- | --- |
| `src/pkg/component/PasClaw.Client.LocalModel.pas` | The catalog, chat formats, Hugging Face addresses and answers, the DLL folder check, memory, the conversation cut to the window, the relay envelope, the config switch, SHA-256. No I/O beyond reading DLL headers. |
| `...LocalModel.Host.pas` | One loaded model: load and unload on a thread, one generation at a time, measuring, the benchmark. Also the echo engine the tests use. |
| `...LocalModel.Files.pas` | The models folder, downloads and searches. |
| `...LocalModel.Worker.pas` | The relay worker. |
| `...LocalModel.Llama.pas` | The llama.cpp engine. Compiled only by Delphi for 64-bit Windows; a stub elsewhere. |
| `src/pkg/vendor/llama-cpp-delphi/` | Embarcadero's bindings, vendored, with one fix of PasClaw's in `LlamaCpp.Completion.pas` (its `NOTICE` lists it). |
| `studio/MasterDetail.pas` (`Lm...`) | The tab. |

Tests: `make test-local-models` (the logic, and downloads against a fake
hub) and `make test-local-model-relay` (the worker against a real gateway,
with the echo engine) run under Free Pascal on Linux.
`src/tests/local_model_win_tests.dpr` loads the DLLs and a real GGUF on
Windows or under 64-bit Wine: one answer, a cancelled one, the benchmark,
and serving a gateway.
