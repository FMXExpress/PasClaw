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

## Compiled into the 64-bit exe: llama-cpp-delphi

The **Local models** tab ([docs/local-models.md](../../docs/local-models.md))
is built with Embarcadero's Delphi bindings for llama.cpp, vendored in
`src/pkg/vendor/llama-cpp-delphi/` at upstream commit
`9a25fe52d89ec0e4e2a68a32681ac3b6d4b760cf`, with the changes that
directory's `NOTICE` lists (one fix in `LlamaCpp.Completion.pas`), and
compiled into `PasclawStudio.exe` for 64-bit Windows only. The upstream README states the
MIT licence but the repository has no licence file, so the zips carry
PasClaw's own record of it: `llama-cpp-delphi-LICENSE.txt` and
`llama-cpp-delphi-NOTICE.txt`, copied from that directory's `LICENSE` and
`NOTICE`.

llama.cpp itself (the DLLs) is not shipped: whoever wants local models
downloads them from Embarcadero's release page.
