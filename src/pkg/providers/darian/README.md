# Darian voice data

The data the `darian` voice engine (`src/pkg/providers/PasClaw.TTS.Darian.pas`)
speaks with, from [Darian](https://github.com/AustinAWay/Darian-Voice) by
Austin Way, commit 757bff9, unchanged:

| File | What | Licence |
| --- | --- | --- |
| `pico.bin`, `nano.bin`, `clear.bin` | the three voices' weights | MIT (`LICENSE`) |
| `compact.lex`, `english.lex` | the letter-to-sound model (MIT) and the pronunciation dictionary | dictionary entries: CMUdict (`CMUDICT-LICENSE`) |

`darian.rc` lists them; `make darian-res` compiles it to `../darian.res`,
which the unit embeds, so PasClaw needs no file at run time.
