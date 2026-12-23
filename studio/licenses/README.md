# Third-party licences shipped with PasClaw Studio

PasClaw Studio draws with Skia (`GlobalUseSkia`), so its portable zip has to
carry `sk4d.dll`, the Skia4Delphi library that RAD Studio installs
(`$(BDS)\bin64\sk4d.dll`, `$(BDS)\bin\sk4d.dll`). That DLL is the
Skia4Delphi wrapper linked with Google's Skia, and both licences ask for
their text to go along with a binary. `scripts/package-clients.sh` puts
these files in the `licenses\` folder of every Studio zip and lists them in
its `THIRD-PARTY-NOTICES.txt`.

| File | Component | Licence | Copied from |
| --- | --- | --- | --- |
| `Skia4Delphi-LICENSE.txt` | Skia4Delphi | MIT | <https://github.com/skia4delphi/skia4delphi/blob/main/LICENSE> at commit `209a1603b6c51d041b9f597794031c9338c4b9cd` |
| `Skia-LICENSE.txt` | Skia | BSD-3-Clause | <https://github.com/google/skia/blob/main/LICENSE> at commit `0dee18e833d8ed2964e95615a46c668e5950f241` |

Both were fetched on 2026-12-22 and are the upstream text unchanged, apart
from line endings: the Skia4Delphi file is stored here with LF instead of
CRLF. The zips get CRLF copies of both.

Skia itself builds in other open-source libraries (FreeType, HarfBuzz, ICU,
libpng, zlib and more). Their licences are in Skia's `third_party`
directory: <https://github.com/google/skia/tree/main/third_party>.

When RAD Studio moves to a Skia4Delphi release whose licence text changed,
fetch the two files again and update the commits above.

## Not shipped: llama.cpp

The **Local models** tab ([docs/local-models.md](../../docs/local-models.md))
runs models with llama.cpp. Nothing of llama.cpp is in a Studio zip:
whoever wants local models downloads the official release zip for the build
Studio is written against (the tab names it). llama.cpp is under the MIT
licence, Copyright (c) 2023-2026 The ggml authors:
<https://github.com/ggml-org/llama.cpp/blob/master/LICENSE>. The release zip
also holds `libomp.dll`, LLVM's OpenMP runtime, with its licence beside it
(`LICENSE-LLVM-OpenMP`).

The code in Studio that calls those DLLs is PasClaw's own, in
`src/pkg/component/PasClaw.Client.LocalModel.Llama*.pas`. Parts of it are
adapted from [Short-Long-Memory-LLM](https://github.com/FMXExpress/Short-Long-Memory-LLM)
(MIT), as the header of each of those units says. Until 2026-12-23 Studio
was built with Embarcadero's llama-cpp-delphi bindings instead; they are no
longer in the source tree or in the exe, and the zips no longer carry
`llama-cpp-delphi-LICENSE.txt` and `llama-cpp-delphi-NOTICE.txt`.
