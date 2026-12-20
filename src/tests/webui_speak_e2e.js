#!/usr/bin/env node
/* The speak button on a reply in the web UI's Chat tab, against the real
   gateway.

   A fake OpenAI-compatible provider answers every chat with a fixed
   markdown reply (a heading, bold text, a code block). A fake Replicate
   answers the speech prediction with a file it serves (a short silent WAV,
   so the browser really plays it) and records what it was asked. Through
   headless Chromium:

     - with no Replicate key, speak says "no voice", the reason is the
       button's tooltip, and Replicate is not called;
     - after a key is saved through POST /v1/tts/config (no restart, no
       reload), speak plays the reply: the button says "stop" while it
       plays and "speak" again when it ends; Replicate was sent the key
       and the reply as speakable text (no code, no markdown marks);
     - pressing the button while it plays stops it;
     - Settings has the Reading aloud group, with the key masked.

   usage: webui_speak_e2e.js <pasclaw-binary> */
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http");
const { spawn } = require("child_process");
const { chromium } = require("playwright");

const binary = path.resolve(process.argv[2] || "build/pasclaw");
const RKEY = "r8_speakkey_k5";
const REPLY = "## Summary\n\nThe build **passed** on the first try.\n\n```sh\nmake hidden-code-line\n```\n\nNothing else to do.";
let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(100); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    const body = JSON.parse(raw || "{}");
    if (!body.stream) {
      const out = JSON.stringify({ id: "c", object: "chat.completion", model: "m",
        choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content: REPLY } }], usage: { prompt_tokens: 3, completion_tokens: 3 } });
      res.writeHead(200, { "content-type": "application/json", "content-length": Buffer.byteLength(out) });
      return res.end(out);
    }
    res.writeHead(200, { "content-type": "text/event-stream" });
    const frame = o => res.write("data: " + JSON.stringify(o) + "\n\n");
    frame({ choices: [{ index: 0, delta: { role: "assistant", content: REPLY } }] });
    frame({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] });
    frame({ choices: [], usage: { prompt_tokens: 3, completion_tokens: 3 } });
    res.end("data: [DONE]\n\n");
  });
});

/* seconds of silence: long enough to press stop on, short enough to end */
function silentWav(seconds) {
  const n = Math.round(8000 * seconds), b = Buffer.alloc(44 + n);
  b.write("RIFF", 0); b.writeUInt32LE(36 + n, 4); b.write("WAVEfmt ", 8); b.writeUInt32LE(16, 16);
  b.writeUInt16LE(1, 20); b.writeUInt16LE(1, 22); b.writeUInt32LE(8000, 24); b.writeUInt32LE(8000, 28);
  b.writeUInt16LE(1, 32); b.writeUInt16LE(8, 34); b.write("data", 36); b.writeUInt32LE(n, 40); b.fill(128, 44);
  return b;
}
const ttsHits = [];
let ttsBase = "", wavSeconds = 4;
const replicate = http.createServer((req, res) => {
  let body = "";
  req.on("data", d => body += d);
  req.on("end", () => {
    if (req.method === "POST" && /\/predictions$/.test(req.url)) {
      ttsHits.push({ auth: req.headers.authorization || "", input: (JSON.parse(body || "{}").input) || {} });
      res.writeHead(201, { "content-type": "application/json" });
      return res.end(JSON.stringify({ id: "p", status: "succeeded", output: ttsBase + "/out.wav" }));
    }
    if (req.url === "/out.wav") { res.writeHead(200, { "content-type": "audio/wav" }); return res.end(silentWav(wavSeconds)); }
    res.writeHead(404); res.end();
  });
});

(async () => {
  const pport = await freePort(), gport = await freePort(), rport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  await new Promise(r => replicate.listen(rport, "127.0.0.1", r));
  ttsBase = `http://127.0.0.1:${rport}`;
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-speak-e2e-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" },
    /* Replicate chosen, and no key: no voice engine (the Darian voice built in
       is what Automatic would use; tts_e2e.py speaks with it) */
    tts: { engine: "replicate" },
    gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
    { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_PROFILE: "", REPLICATE_API_BASE: ttsBase, REPLICATE_API_TOKEN: "" }),
      stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  let browser;
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    browser = await chromium.launch();
    const page = await (await browser.newContext({ viewport: { width: 1280, height: 900 } })).newPage();
    page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
    await page.goto(base + "/");
    await page.fill("#m", "how did the build go?");
    await page.press("#m", "Enter");
    const row = page.locator("#chat .row.a, .row.a").last();
    /* generous: under a full parallel test run the first reply has taken over 15 s */
    await until(async () => /Nothing else to do/.test(await row.textContent()), "the reply", 60000);
    const btn = row.locator(".msg-actions button", { hasText: /^(speak|stop|…|no voice)$/ });
    await until(async () => (await btn.count()) === 1, "the speak button on the reply");
    if ((await page.locator(".row.u .msg-actions button", { hasText: "speak" }).count()) !== 0) fail("a user turn has a speak button");

    /* ---- nothing set up: the browser's own voice reads it ----
       (a stand-in synthesiser that records what it is asked to say) */
    await page.evaluate(() => {
      window.__said = [];
      window.SpeechSynthesisUtterance = function (t) { this.text = t; };
      const synth = { speaking: false, pending: false, cancel() { this.speaking = false; },
        speak(u) { window.__said.push(u.text); this.speaking = true; if (u.onstart) u.onstart();
                   setTimeout(() => { this.speaking = false; if (u.onend) u.onend(); }, window.__sayMs || 500); } };
      Object.defineProperty(window, "speechSynthesis", { value: synth, configurable: true });
    });
    await row.hover();
    await btn.click();
    await until(async () => (await btn.textContent()) === "stop", "the button saying stop while the browser reads");
    const said0 = await page.evaluate(() => window.__said);
    if (said0.length !== 1 || /hidden-code-line|\*\*|##/.test(said0[0]) || !/The build passed on the first try\./.test(said0[0]) || !/Code omitted\./.test(said0[0]))
      fail("what the browser was asked to say: " + JSON.stringify(said0));
    if (!/browser's built-in voice/.test(await btn.getAttribute("title")) || !/\/voice/.test(await btn.getAttribute("title"))) fail("the tooltip: " + await btn.getAttribute("title"));
    if (ttsHits.length) fail("Replicate was called without a key");
    await until(async () => (await btn.textContent()) === "speak", "the button back to speak when the browser is done");
    if (await page.isVisible("#onboard-overlay")) fail("setup opened although the browser could read it");
    await page.evaluate(() => { window.__sayMs = 20000; });
    await row.hover(); await btn.click();
    await until(async () => (await btn.textContent()) === "stop", "reading again");
    await btn.click();
    await until(async () => (await btn.textContent()) === "speak", "stop while the browser reads");
    if (await page.evaluate(() => window.speechSynthesis.speaking)) fail("stop did not stop the browser's voice");
    ok("nothing set up: the browser's own voice reads the reply (cleaned for speaking), stop stops it, and no setup is forced");

    /* ---- the browser's voice reports an error: that is no voice too ---- */
    await page.evaluate(() => {
      const synth = { speaking: false, pending: false, cancel() {},
        speak(u) { setTimeout(() => { if (u.onerror) u.onerror({ error: "synthesis-unavailable" }); }, 50); } };
      Object.defineProperty(window, "speechSynthesis", { value: synth, configurable: true });
    });
    await row.hover(); await btn.click();
    await until(async () => (await btn.textContent()) === "no voice", "no voice after a synthesis error");
    await until(async () => (await page.isVisible("#onboard-overlay")) && (await page.textContent("#ob-step-h")) === "Reading aloud", "setup opening after a synthesis error");
    await page.click("#onboard-next");
    await until(async () => !(await page.isVisible("#onboard-overlay")), "Save closing it");
    await until(async () => (await btn.textContent()) === "speak", "the button back to speak");
    ok("a synthesis error from the browser's voice shows no voice and opens setup");

    /* ---- a browser with no voice either: setup opens on Voice, alone ---- */
    await page.evaluate(() => { Object.defineProperty(window, "speechSynthesis", { value: undefined, configurable: true }); });
    await row.hover(); await btn.click();
    await until(async () => (await btn.textContent()) === "no voice", "the button saying no voice");
    await until(async () => (await page.isVisible("#onboard-overlay")) && (await page.textContent("#ob-step-h")) === "Reading aloud", "setup opening on the Voice step");
    await until(async () => /Replicate API key/.test(await page.textContent("#onboard-err")), "setup saying what was missing");
    if ((await page.isVisible("#ob-back")) || (await page.isVisible("#onboard-skip")) || (await page.textContent("#onboard-next")) !== "Save")
      fail("the Voice step alone should have only Save");
    await page.click("#onboard-next");
    await until(async () => !(await page.isVisible("#onboard-overlay")), "Save closing it");
    ok("no voice anywhere: setup opens on its Voice step alone, says what is missing, and Save closes it");

    /* ---- a key saved while the page is open ---- */
    const r = await fetch(base + "/v1/tts/config", { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ replicate_api_key: RKEY }) });
    if (!r.ok || !(await r.json()).available) fail("saving the key");
    await row.hover();
    await btn.click();
    await until(async () => (await btn.textContent()) === "stop", "the button saying stop while it plays");
    const h = ttsHits[0] || { auth: "", input: {} }, said = String(h.input.text || "");
    if (ttsHits.length !== 1 || h.auth !== "Bearer " + RKEY) fail("what Replicate was asked: " + JSON.stringify([ttsHits.length, h.auth.slice(0, 10)]));
    if (/hidden-code-line|\*\*|##|```/.test(said) || !/The build passed on the first try\./.test(said) || !/Code omitted\./.test(said))
      fail("the spoken text: " + JSON.stringify(said));
    await until(async () => (await btn.textContent()) === "speak", "the button back to speak when the audio ends");
    ok("with a key: the reply plays (stop while playing, speak again at the end); Replicate got the key and speakable text");

    /* ---- stop ---- */
    /* the same reply again: the gateway kept the audio, Replicate is not asked twice */
    await row.hover();
    await btn.click();
    await until(async () => (await btn.textContent()) === "stop", "playing the long one");
    if (!(await page.evaluate(() => !!speech.audio && !speech.audio.paused))) fail("nothing is playing");
    await btn.click();
    await until(async () => (await btn.textContent()) === "speak", "stopped");
    if (await page.evaluate(() => !!speech.audio)) fail("the audio is still there after stop");
    if (ttsHits.length !== 1) fail("the same reply spoken again should not ask Replicate again: " + ttsHits.length);
    ok("pressing it while it plays stops it; the same reply again comes from what the gateway kept");

    /* ---- settings ---- */
    await page.goto(base + "/#settings");
    await until(() => page.isVisible('#set-nav button[data-sec="voice"]'), "Settings");
    await page.click('#set-nav button[data-sec="voice"]');
    await until(async () => /Reading aloud/.test(await page.textContent("body")), "the Reading aloud group in Settings");
    if ((await page.content()).includes(RKEY)) fail("Settings holds the Replicate key");
    if (!(await page.isVisible("#set-voice-setup"))) fail("Settings › Voice has no Open voice setup button");
    for (const t of ["Dictation", "Voice engine", "Speech to text"])
      if (!(await page.textContent("#tab-settings, body")).includes(t)) fail("Settings › Voice should show " + t);
    await page.click("#set-voice-setup");
    await until(async () => (await page.isVisible("#onboard-overlay")) && (await page.textContent("#ob-step-h")) === "Reading aloud", "the button opening setup's Voice step");
    await page.click("#onboard-next");
    await until(async () => !(await page.isVisible("#onboard-overlay")), "Save closing it");
    ok("Settings has a Voice section: reading aloud, dictation, and a button that opens voice setup; the page never holds the key");

    /* ---- setup's Voice step on a PasClaw that has Windows voices ----
       GET /v1/tts is answered here as a Windows gateway with no key would,
       and the save is caught, so only the page is under test. */
    const WIN = { engine: "windows", setting: "", available: true, reason: "", has_key: false, key_source: "",
      voice: "Microsoft David Desktop", replicate_voice: "Wise_Woman", voices: ["Wise_Woman", "Calm_Woman"],
      windows_available: true, windows_voice: "Microsoft David Desktop",
      windows_voices: ["Microsoft David Desktop", "Microsoft Zira Desktop"], engines: ["replicate", "windows", "off"] };
    const saves = [];
    await page.route("**/v1/tts", r => r.request().method() === "GET"
      ? r.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(WIN) }) : r.continue());
    await page.route("**/v1/tts/config", r => {
      saves.push(JSON.parse(r.request().postData() || "{}"));
      r.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(Object.assign({}, WIN, { windows_voice: "Microsoft Zira Desktop", voice: "Microsoft Zira Desktop" })) });
    });
    await page.goto(base + "/");
    await page.fill("#m", "/onboard");
    await page.press("#m", "Enter");
    await until(() => page.isVisible("#onboard-overlay"), "setup opening");
    for (let i = 0; i < 8 && (await page.textContent("#ob-step-h")) !== "Reading aloud"; i++) { await page.click("#onboard-skip"); await sleep(400); }
    await until(async () => (await page.textContent("#ob-step-h")) === "Reading aloud", "the Voice step");
    await until(async () => (await page.locator("#ob-tts-wvoice option").count()) === 2, "the Windows voices in the picker");
    if (!(await page.isVisible("#ob-tts-wvoice")) || (await page.isVisible("#ob-tts-voice"))) fail("Automatic, no key, Windows voices: the Windows picker should show and the Replicate one not");
    if (!/nothing is sent anywhere/.test(await page.textContent("#ob-tts-engine-note"))) fail("the note: " + await page.textContent("#ob-tts-engine-note"));
    await page.fill("#ob-tts-key", "r8_typed");
    if ((await page.isVisible("#ob-tts-wvoice")) || !(await page.isVisible("#ob-tts-voice"))) fail("a key being typed on Automatic: the Replicate voice picker should take over");
    await page.fill("#ob-tts-key", "");
    await page.selectOption("#ob-tts-engine", "replicate");
    if (await page.isVisible("#ob-tts-wvoice")) fail("Replicate chosen still shows the Windows picker");
    await page.selectOption("#ob-tts-engine", "windows");
    if ((await page.isVisible("#ob-tts-key")) || !(await page.isVisible("#ob-tts-wvoice"))) fail("Windows chosen: no key field, the Windows picker");
    await page.selectOption("#ob-tts-wvoice", "Microsoft Zira Desktop");
    await page.click("#onboard-next");
    await until(() => saves.length === 1, "the save");
    if (JSON.stringify(saves[0]) !== JSON.stringify({ engine: "windows", windows_voice: "Microsoft Zira Desktop" })) fail("what was saved: " + JSON.stringify(saves[0]));
    ok("setup on a PasClaw with Windows voices: the Windows picker on Automatic with no key and when chosen, the Replicate one otherwise; the engine and voice are what is saved");

    /* ---- Read aloud: the chat screen's switch ----
       A reply that used a tool: only what it said after the tool is read,
       never the tool's name or arguments, and only with the switch on. */
    {
      const p2 = await browser.newPage();
      p2.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
      const TOOLED = "Let me count them.\n\n\u23fa shell_exec(ls -la /etc | wc -l)\n  \u23bf 42\n\nThere are **42** files.";
      await p2.route("**/v1/chat/completions", r => {
        if (r.request().method() !== "POST") return r.fallback();
        const frame = o => "data: " + JSON.stringify(o) + "\n\n";
        r.fulfill({ status: 200, contentType: "text/event-stream",
          body: frame({ choices: [{ index: 0, delta: { role: "assistant", content: TOOLED } }] }) +
                frame({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] }) + "data: [DONE]\n\n" });
      });
      const said = [];
      await p2.route("**/v1/tts", r => {
        if (r.request().method() !== "POST") return r.fallback();
        said.push(JSON.parse(r.request().postData() || "{}").text);
        r.fulfill({ status: 200, contentType: "audio/wav", body: silentWav(0.3) });
      });
      await p2.goto(base + "/");
      await p2.waitForSelector("#reply-audio-btn");
      const overlay = await p2.isVisible("#onboard-overlay");
      if (overlay) await p2.evaluate(() => { const o = document.getElementById("onboard-overlay"); if (o) o.hidden = true; });
      await p2.evaluate(() => newSession());
      const ar = p2.locator("#reply-audio-btn");
      const pick = async mode => { await ar.click(); await p2.locator("#reply-audio-menu [data-mode=" + mode + "]").click(); };
      if ((await ar.getAttribute("data-mode")) !== "off") fail("Read aloud should start off");
      const ask = async q => {
        const n = await p2.locator(".row.a").count();
        await p2.fill("#m", q); await p2.press("#m", "Enter");
        await until(async () => (await p2.locator(".row.a").count()) > n &&
          /There are 42 files/.test(await p2.locator(".row.a").last().textContent()), "the tooled reply: " +
          JSON.stringify(await p2.locator(".row").allTextContents().catch(() => [])));
      };
      await ask("how many files?");
      await sleep(800);
      if (said.length) fail("with Read aloud off nothing should be read: " + JSON.stringify(said));
      await pick("read");
      if ((await ar.getAttribute("data-mode")) !== "read") fail("Read aloud should be on once picked");
      await ask("and now?");
      await until(() => said.length === 1, "the reply read aloud");
      if (said[0] !== "There are **42** files.") fail("only what it said last, without the tool, should be read: " + JSON.stringify(said[0]));
      /* the chat changed while the turn was still being saved: not read
         (the save is awaited after the stream; another chat is on screen
         by the time it is done) */
      let releaseSave = null;
      await p2.route("**/v1/sessions/*", async r => {
        if (r.request().method() !== "PUT" || releaseSave === false) return r.fallback();
        await new Promise(res => { releaseSave = res; });
        releaseSave = false;
        r.fallback();
      });
      await p2.fill("#m", "and in a moment?"); await p2.press("#m", "Enter");
      await until(async () => typeof releaseSave === "function", "the turn's save being held");
      await p2.evaluate(() => newSession());
      releaseSave();
      await sleep(1200);
      if (said.length !== 1) fail("a reply whose chat was left before it was saved should not be read: " + JSON.stringify(said));
      await p2.unroute("**/v1/sessions/*");
      await p2.reload();
      if ((await ar.getAttribute("data-mode")) !== "read") fail("Read aloud should be remembered across a reload");
      await pick("off");
      await ask("once more?");
      await sleep(800);
      if (said.length !== 1) fail("turned off, nothing more should be read: " + JSON.stringify(said));
      await p2.close();
    }
    ok("Read aloud: off by default; on, a finished reply's last words are read (not its tool call); remembered; off again, silent");

    if (failures) throw new Error(failures + " failure(s)");
    console.log("OK");
  } catch (e) {
    console.log("FAIL: " + (e && e.message || e));
    console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-15).join("\n"));
    process.exitCode = 1;
  } finally {
    if (browser) await browser.close();
    gw.kill();
    provider.close(); replicate.close();
    fs.rmSync(home, { recursive: true, force: true });
  }
})();
