# Local models in Studio

PasClaw Studio can run a model on your own computer and let PasClaw use
it. The model is a GGUF file, run inside Studio by
[llama.cpp](https://github.com/ggml-org/llama.cpp); nothing is sent to a
hosted service. Studio talks to llama.cpp's own DLLs directly, with a small
binding adapted from
[Short-Long-Memory-LLM](https://github.com/FMXExpress/Short-Long-Memory-LLM)
(MIT), so current model families load: Gemma 4, Qwen 3.5, LFM2.5 and
K2-Horizon among them.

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

**1. The llama.cpp DLLs, release `b11985` exactly.** Download
`llama-b11985-bin-win-cpu-x64.zip` from
<https://github.com/ggml-org/llama.cpp/releases/tag/b11985> and copy every
DLL in it into a folder named `llamacpp` beside `PasclawStudio.exe`. The
`.exe` files in the zip are not needed. Studio does not download DLLs.

| File of that release | Use it when |
| --- | --- |
| `llama-b11985-bin-win-cpu-x64.zip` | Any 64-bit Intel or AMD processor. It holds a CPU backend for each processor generation and llama.cpp picks the best one. **The one Studio was tested with.** |
| `llama-b11985-bin-win-cuda-12.4-x64.zip` (plus `cudart-llama-bin-win-cuda-12.4-x64.zip`) | An NVIDIA card. **Not tested with Studio.** Then set **GPU layers**. |
| `llama-b11985-bin-win-vulkan-x64.zip` | AMD, Intel and NVIDIA cards through Vulkan. **Not tested with Studio.** Then set **GPU layers**. |

**Why exactly b11985.** llama.cpp passes its settings in records whose
layout changes from build to build, with no version number in them. A
program made for one build that calls another reads and writes the wrong
fields. So Studio is made for one build and checks it when a model is
loaded: the names the DLL exports, the commit and version it reports, the
size of its two parameter records and the default values in them. Anything
else is refused before a model is opened, with a message that names the
build needed and the zip to download. A newer llama.cpp needs a newer
Studio.

**If you used an earlier Studio: the Embarcadero `llama-cpp-delphi` bundle
(llama.cpp b4274) no longer works.** Studio says so (*"The llama.dll in ...
is not llama.cpp b11985: it lacks ..."*). Delete the DLLs in the folder and
copy in the ones from the zip above; models already downloaded are kept
and need nothing.

What has to be in the folder: `llama.dll`, `ggml.dll`, `ggml-base.dll`,
`libomp.dll`, whatever else those import (found by reading the DLLs'
import tables) and **at least one CPU backend**, a file named
`ggml-cpu-*.dll` (`ggml-cpu-haswell.dll`, `ggml-cpu-x64.dll`, ...). The
code that runs a model lives in those plugins, so a folder with only
`llama.dll` and `ggml*.dll` loads and then cannot run anything; Studio
checks for a plugin up front and says which files are missing. Copying
everything is the simple rule. The DLLs also need the Microsoft Visual
C++ runtime (the "VC++ 2015-2022 redistributable", x64), which most PCs
have.

Studio looks in, in order: the **DLL folder** set on the tab,
`<Studio's folder>\llamacpp`, and Studio's own folder. The tab says which
folder it found them in, or exactly what is wrong: which file is missing
and which DLL asks for it, that there is no CPU backend, that the DLLs are
32-bit, or that `llama.dll` is another build.

llama.cpp is MIT licensed
([LICENSE](https://github.com/ggml-org/llama.cpp/blob/b11985/LICENSE)) and
is not part of PasClaw's downloads; the zip also carries
`LICENSE-LLVM-OpenMP` for `libomp.dll`.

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

- The catalog starts with the current small families (Qwen 3.5 0.8B, 2B,
  4B and 9B, Gemma 4 E2B and E4B, LFM2.5 2.6B, K2-Horizon 3.7B), then the
  older ones (SmolLM2, Llama 3.2, Qwen 2.5, Gemma 2, Phi 3.5, LFM2.5
  1.2B), then the large ones. Each entry shows its download size and the
  memory it needs. For the entries that were loaded here, that figure is
  measured: the most memory the process held with a 2048-token window,
  plus a tenth, rounded up to a whole GB. An entry that was not loaded
  here says *Not load-tested with llama.cpp b11985*; see
  [What was tested](#what-was-tested).
- **Recommended for this PC.** One entry is marked *recommended for this
  PC (N GB)* and is the one selected when nothing has been downloaded yet.
  It is chosen from the machine's physical memory alone: the general chat
  model with the largest memory figure that still fits with room to spare
  (its figure plus half as much again, and at least 2 GB, left for
  Windows, Studio and a longer context). Coding models, the
  creative-writing fine-tune and entries that were not load-tested are
  never the suggestion; below 3 GB it is the smallest model in the list.

  | Memory in the PC | Suggested |
  | --- | --- |
  | up to 2 GB | SmolLM2 135M |
  | 3 GB | Qwen 3.5 0.8B |
  | 4 GB | Llama 3.2 1B |
  | 5 GB | Qwen 3.5 2B |
  | 6 GB | Gemma 4 E2B |
  | 7 to 9 GB | Qwen 3.5 4B |
  | 10 GB and more | Qwen 3.5 9B |

  A PC sold as "8 GB" usually reports a little less and so gets the 7 GB
  row. The suggestion stops at Qwen 3.5 9B because nothing larger was
  loaded here. Graphics memory is not looked at.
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
| GPU layers | Layers to run on the graphics card: 0 for none, -1 for all. Needs the CUDA or Vulkan DLLs of the release, which were not tested with Studio. |
| Threads | 0 lets Studio choose: half the processors Windows counts, or all but one of up to four. |
| Chat format | How the conversation is written out for the model. **Automatic** uses the template inside the model file. A named format replaces it; choose one only when replies come out garbled. |

**Chat formats.** A GGUF file carries its own chat template, and
Automatic uses it:

- llama.cpp's C API renders the templates it recognises (ChatML, Llama 3,
  Gemma, Phi, Mistral and some fifty more). That covers Qwen 3.5, LFM2.5
  and every older catalog model.
- Gemma 4 and K2-Horizon have templates the C API does not recognise, so
  Studio renders those two itself, from the template text in the files
  that were tested. The status line then says `gemma4 (the model's own)`
  or `k2-horizon (the model's own)`.
- A file with no template, or one nobody recognises, falls back on a
  format guessed from the file name, else ChatML, and the status line
  says so.

The named formats in the list are llama.cpp's built-in ones plus `gemma4`
and `k2-horizon`. The status line always shows which was used.

**Thinking is off.** Models that can write out their reasoning before the
answer are told not to, and any reasoning that still arrives is cut from
the reply: for Qwen 3.5 and K2-Horizon the reply is started with an empty
`<think>` block, which is what their own templates do when thinking is
switched off; Gemma 4 does not think unless asked. LFM2.5 2.6B is the
exception to "what the template does": its template always opens a
`<think>` block and has no switch, so closing that block empty is Studio's
choice, not the model's. It answered correctly that way here. There is no
setting to turn thinking on yet.

**Stop words** in a request (`stop`) end the answer where one appears;
the stop word is not part of the reply. A character split across two
tokens is held back until it is whole, so replies never contain half a
UTF-8 character.

**Stopping.** Unload, Stop serving and closing Studio interrupt an answer
between two tokens, and while a long prompt is being read between two
batches of it.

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
- **One request at a time**, one model at a time.
- A conversation longer than the context is cut from the oldest end before
  it reaches the model (the status line says how many messages were left
  out), and a system prompt longer than half the context is shortened.

- **Qwen 3.5 and LFM2.5 2.6B re-read the whole conversation each turn.**
  Other models keep what they have already read, and a new turn reads
  only what was added. These two families keep a running state that
  llama.cpp cannot wind back to the middle of a conversation, so Studio
  starts again from the top: each turn costs
  `conversation tokens / reading speed` before the first word. (llama.cpp's
  own server saves checkpoints of that state to avoid this; Studio does
  not yet.)
- **Wine is not a supported place to run it.** It works there for testing,
  with two quirks. Wine's WinHTTP holds back the end of each request the
  gateway sends until the next one starts, so a single request waits for a
  second one behind it; Windows itself delivers each as it arrives. And on
  a processor with AMX (Intel Sapphire Rapids and later) llama.cpp picks
  `ggml-cpu-sapphirerapids.dll`, which stops with an illegal instruction
  under Wine 9 because Wine does not switch AMX on; Studio reports that as
  a processor the backend cannot run on. Removing that one file from the
  folder makes llama.cpp take the next backend. On Windows that backend is
  expected to work and was not tested.

Planned next, not in this version: streaming over the relay, and tool
calling by prompt for the families that support it.

## What was tested

On 2026-12-23, with the DLLs of `llama-b11985-bin-win-cpu-x64.zip`, under
64-bit Wine 9 on Linux, CPU only, 3 threads, a 2048-token window, in a
4-core virtual machine. **Not on Windows itself and not on a GPU.** The
speeds are from that slow machine and are only good for comparing models
with each other.

Each model was loaded, asked "What is the capital of France?" and then
"And what is the capital of Italy?", asked to count with a stop word,
cancelled in the middle of a long answer, and run through the benchmark.
All of them loaded, answered Paris and Rome, and stopped when cancelled.
All files are the `Q4_K_M` ones the catalog downloads.

| Model | Repository | Chat format used | Tokens/s | Peak memory |
| --- | --- | --- | --- | --- |
| Qwen 3.5 0.8B | `unsloth/Qwen3.5-0.8B-GGUF` | own template, empty think block | 13.5 | 0.87 GB |
| Qwen 3.5 2B | `unsloth/Qwen3.5-2B-GGUF` | own template, empty think block | 7.2 | 1.93 GB |
| Qwen 3.5 4B | `unsloth/Qwen3.5-4B-GGUF` | own template, empty think block | 2.4 | 3.79 GB |
| Qwen 3.5 9B | `unsloth/Qwen3.5-9B-GGUF` | own template, empty think block | 1.6 | 5.58 GB |
| Gemma 4 E2B | `unsloth/gemma-4-E2B-it-GGUF` | `gemma4`, Studio's renderer | 6.2 | 2.74 GB |
| Gemma 4 E4B | `unsloth/gemma-4-E4B-it-GGUF` | `gemma4`, Studio's renderer | 3.4 | 4.38 GB |
| LFM2.5 2.6B | `LiquidAI/LFM2.5-2.6B-GGUF` | own template, think block closed by Studio | 4.0 | 2.67 GB |
| K2-Horizon 3.7B | `IFM/K2-Horizon-3.7B-GGUF` (`K2-Horizon-4B-Q4_K_M.gguf`) | `k2-horizon`, Studio's renderer | 4.4 | 3.72 GB |
| SmolLM2 135M | `bartowski/SmolLM2-135M-Instruct-GGUF` | own template | 56.6 | 0.22 GB |
| SmolLM2 360M | `bartowski/SmolLM2-360M-Instruct-GGUF` | own template | 20.4 | 0.43 GB |
| SmolLM2 1.7B | `bartowski/SmolLM2-1.7B-Instruct-GGUF` | own template | 5.0 | 2.11 GB |
| Qwen 2.5 0.5B | `bartowski/Qwen2.5-0.5B-Instruct-GGUF` | own template | 25.9 | 0.53 GB |
| Qwen 2.5 1.5B | `bartowski/Qwen2.5-1.5B-Instruct-GGUF` | own template | 10.5 | 1.72 GB |
| Qwen 2.5 3B | `bartowski/Qwen2.5-3B-Instruct-GGUF` | own template | 6.6 | 2.80 GB |
| Qwen 2.5 Coder 7B | `bartowski/Qwen2.5-Coder-7B-Instruct-GGUF` | own template | 2.6 | 7.54 GB |
| Llama 3.2 1B | `unsloth/Llama-3.2-1B-Instruct-GGUF` | own template | 11.8 | 1.41 GB |
| Llama 3.2 3B | `unsloth/Llama-3.2-3B-Instruct-GGUF` | own template | 5.9 | 2.86 GB |
| Gemma 2 2B | `bartowski/gemma-2-2b-it-GGUF` | own template | 3.8 | 2.71 GB |
| Gemmasutra Mini 2B | `bartowski/Gemmasutra-Mini-2B-v1-GGUF` | own template | 7.1 | 2.57 GB |
| Phi 3.5 Mini | `bartowski/Phi-3.5-mini-instruct-GGUF` | own template | 3.4 | 4.15 GB |
| LFM2.5 1.2B | `LiquidAI/LFM2.5-1.2B-Instruct-GGUF` | own template | 11.2 | 1.29 GB |

Notes on that run:

- SmolLM2 135M answered the questions and failed the counting task (it
  wrote a program instead). It is in the catalog to prove the path works,
  not to be useful.
- Qwen 3.5 and LFM2.5 2.6B read the whole prompt again on the second turn;
  the others read only the new part (Gemma 4 E2B: 18 of 50 tokens).
- The wrong-build check was run against stand-in DLLs built for the
  purpose: one with b4274's export names and its 72-byte model record, one
  with the right names and the old record, one reporting another version,
  one another commit, and one of the right build with no backend. Each was
  refused with the message for its case. An empty folder and a folder
  with everything but the CPU backends were refused too.

**Not load-tested** (too large for the test machine), and marked so in the
list: Gemma 4 26B-A4B and 31B, Qwen 3.5 122B-A10B (same architectures as
the small ones that loaded), Qwen 3.6 27B and 35B-A3B, Qwen3 Coder 30B,
gpt-oss 120B and GLM 4.7. A model that llama.cpp cannot load fails with
llama.cpp's own message and nothing else is affected.

Run `local_model_win_tests.exe` with `LM_ENGINE_LOG=1` in the environment
to see llama.cpp's own log, which names the reason a file is refused.

## Where the code is

| Unit | What it is |
| --- | --- |
| `src/pkg/component/PasClaw.Client.LocalModel.pas` | The catalog, chat format names, Hugging Face addresses and answers, the DLL folder check, memory, the conversation cut to the window, the relay envelope, the config switch, SHA-256. No I/O beyond reading DLL headers. |
| `...LocalModel.Host.pas` | One loaded model: load and unload on a thread, one generation at a time, measuring, the benchmark. Also the echo engine the tests use. |
| `...LocalModel.Files.pas` | The models folder, downloads and searches. |
| `...LocalModel.Worker.pas` | The relay worker. |
| `...LocalModel.LlamaApi.pas` | The binding: the part of llama.cpp b11985's C API that Studio calls, its two parameter records, the loader and the wrong-build check. No Delphi-only code; the check runs under Free Pascal against a stand-in library. |
| `...LocalModel.LlamaChat.pas` | The Gemma 4 and K2-Horizon renderers, taking reasoning out of a reply, and holding back half a UTF-8 character. |
| `...LocalModel.Llama.pas` | The engine: prompt, the part of it the model has already read, sampling, stop words, cancelling. It runs against the real DLLs on 64-bit Windows and against a stand-in in the tests; elsewhere the tab says local models need the 64-bit Windows build. |
| `studio/MasterDetail.pas` (`Lm...`) | The tab. |

The three `Llama` units are adapted from
[FMXExpress/Short-Long-Memory-LLM](https://github.com/FMXExpress/Short-Long-Memory-LLM)
(MIT). Embarcadero's `llama-cpp-delphi` bindings, which earlier versions
vendored under `src/pkg/vendor/`, are gone.

Tests: `make test-local-models` (the logic, and downloads against a fake
hub), `make test-local-engine` (the renderers, reasoning, UTF-8, the
wrong-build check and the engine itself against a stand-in for llama.cpp)
and `make test-local-model-relay` (the worker against a real gateway,
with the echo engine) run under Free Pascal on Linux.
`src/tests/local_model_win_tests.dpr` loads the DLLs and a real GGUF on
Windows or under 64-bit Wine: two turns, a stop word, a cancelled answer,
the benchmark, and serving a gateway; `check <folder>` and
`rawload <folder>` report what the folder check and the loader say about
a DLL folder.
