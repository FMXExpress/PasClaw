# Reply sounds

Like R2-D2's beeps for yes and no: a short tone that says what a reply
means, so you know how a turn went without reading it or having it read
aloud. Made on the PasClaw machine by `PasClaw.Sounds` -- no key, nothing
downloaded, nothing sent anywhere.

## In the web UI

The message box's **reply audio** button (the speaker, after Attach) opens
a menu of how a finished reply is heard: **Off** (the default), **Tones**,
**R2** or **Read aloud** -- one at a time. The button shows the one picked
(in the accent colour unless Off), and this browser remembers it. The
menu works from the keyboard too: ArrowDown on the button opens it, the
arrows move, Enter picks, Escape closes.

- **Tones**: the tone alone.
- **R2**: the tone, then about a second and a half of R2-style chatter made
  from the reply's first words.

It plays when:

- a reply in the open chat is done (yes, no, done, warning or question,
  from what the reply says);
- a turn fails (error);
- an approval or question card appears, in any chat (question);
- a background job you sent away finishes (background).

Settings › Voice › Reply sounds sets the volume (0–100), the style the
button turns on first, and which of those events sound; its buttons play
each sound. Nothing plays while a voice conversation is on: that reads the
reply itself. Stopping a turn plays nothing.

## The sounds

All 24 kHz, 8-bit mono, square waves -- the same synth as the chatter.

| kind | sound | length |
|---|---|---|
| `yes` | two rising notes: 880 Hz, then 1320 gliding up to 1560 Hz | 230 ms |
| `no` | two falling notes: 700 Hz, then 440 gliding down to 330 Hz | 325 ms |
| `done` | three rising notes: 660, 880, then 1320→1400 Hz | 340 ms |
| `error` | a low double buzz (150/190 Hz, then 110/140 Hz, alternating every 2 ms) | 410 ms |
| `question` | a warble rising from 500 to 1300 Hz (±90 Hz, 22 times a second), ending on 1500→1700 Hz | 370 ms |
| `warning` | a quick wobble: 1000 and 750 Hz, four times each, 35 ms apiece | 280 ms |
| `background` | `done`, lower (523, 659, 784→830 Hz) and at half the loudness | 340 ms |

The chatter is [PasTiny](https://github.com/FMXExpress/PasTiny)'s
TinyVoice, ported: each letter is a short sound -- vowels a two-formant
buzz, S/Z/C/X and F/H/V/J a hiss, P/T/K/Q a click, B/D/G, M/N and L/R/W
short buzzes, digits pitched buzzes, punctuation a pause -- with the pitch
drifting down across the words. It is cut at a word to fit 1.5 seconds.

## Which sound

`POST /v1/sounds/classify` decides, so every client gets the same answer.
First what the client knows, in this order: the turn failed → `error`; an
approval or question waits → `question`; a background job finished →
`background`; a tool failed during the turn (`tool_failed`, or a `✗` result
line in the text) → `warning`.

Otherwise a word scanner reads the **final answer** -- the text after the
last tool line (`⏺`, `⎿`, `✗`), without code blocks. Whole words, any case,
in stages; the first stage that finds a cue decides:

1. the first word: yes / yep / sure / ok / all good → `yes`; no / nope →
   `no` (but "No errors", "No problem" → `done`); warning / careful /
   caution / heads up → `warning`;
2. error / failed / failure / couldn't / cannot / unable / exception /
   crash / broken anywhere in the first or last sentence → `error`;
3. the answer ends with `?` → `question`;
4. warning / careful / note that / however / keep in mind in the first or
   last sentence → `warning`;
5. the first sentence, earliest cue wins: not / don't / won't / isn't /
   doesn't within its first five words, or denied / refused / declined
   anywhere → `no`; done / finished / complete / passed / fixed / succeeded
   / all set / ready / works → `done`;
6. the same good-news words in the last sentence → `done`;
7. nothing matched → `done`.

A cue right after a negation does not count: "0 failed", "without any
errors", "didn't fail". The table is `SoundCues` in
`src/pkg/providers/PasClaw.Sounds.pas`; `make test-sounds` runs it over
38 realistic replies.

## Routes

- `GET /v1/sounds` -- the setting (`style`, `volume`, `on_reply`, `on_ask`,
  `on_failed`, `on_background`), `kinds` and `styles`.
- `GET /v1/sounds/<kind>?style=tones|r2&text=...` -- the WAV. The text (up
  to 300 characters) is only used by `r2`. Cached by the browser for a day
  without text, ten minutes with. 404 an unknown kind, 400 an unknown style.
- `POST /v1/sounds/classify {"text", "failed"?, "asking"?, "tool_failed"?,
  "background"?}` -- `{"kind", "say"}`: the sound, and the plain words of the
  final answer the chatter would use.

## Settings

```json
"sounds": {
  "style": "tones",
  "volume": 60,
  "on_reply": true,
  "on_ask": true,
  "on_failed": true,
  "on_background": true
}
```

Written to `config.json` only where it differs from these defaults. The
on/off switch is per browser (it is the web UI's button); the rest is
shared, so other clients can follow it.

## Beeps instead of a voice

`"tts": {"engine": "beeps"}` (Settings › Voice, or voice setup) makes
`POST /v1/tts` answer with the reply's sound and its chatter instead of
words: the speak button on a reply, and a voice conversation, then run in
beeps with no key and no download.
