#!/usr/bin/env node
/* Voice conversation in the web UI's Chat tab, and the question asked
   before a speech model is downloaded, against the real gateway.

   Chromium's stand-in microphone plays a WAV file: a second of silence,
   two seconds of sound, then silence. A fake Replicate transcribes any
   recording as a fixed sentence and "speaks" any text as a short silent
   WAV; a fake provider answers every chat with a fixed reply.

     - Voice conversation: one press, and the sound followed by a pause
       becomes a message (written down by the gateway), the reply is read
       aloud (the gateway's voice engine was asked for it, cleaned for
       speaking), and it listens again; a second press ends it and lets
       the microphone go.
     - Nothing to listen with: Dictate records, then a card above the box
       asks to download the suggested model; Not now closes it; Download
       follows the download and then writes down the recording that was
       kept (the gateway's answers are stood in for from the page, so no
       model is fetched).

   usage: webui_voice_mode_e2e.js <pasclaw-binary> */
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http");
const { spawn } = require("child_process");
const { chromium } = require("playwright");

const binary = path.resolve(process.argv[2] || "build/pasclaw");
const RKEY = "r8_voicemode_k4";
const REPLY = "## Answer\n\nIt is **done**.\n\n```sh\nmake hidden-code-line\n```";
let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 30000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(50); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}
function wavOf(samples, rate) {
  const n = samples.length * 2, b = Buffer.alloc(44 + n);
  b.write("RIFF", 0); b.writeUInt32LE(36 + n, 4); b.write("WAVEfmt ", 8); b.writeUInt32LE(16, 16);
  b.writeUInt16LE(1, 20); b.writeUInt16LE(1, 22); b.writeUInt32LE(rate, 24); b.writeUInt32LE(rate * 2, 28);
  b.writeUInt16LE(2, 32); b.writeUInt16LE(16, 34); b.write("data", 36); b.writeUInt32LE(n, 40);
  for (let i = 0; i < samples.length; i++) b.writeInt16LE(samples[i], 44 + i * 2);
  return b;
}
/* silence, a 220 Hz tone, silence */
function micClip() {
  const rate = 48000, s = new Int16Array(rate * 5);
  for (let i = rate; i < rate * 3; i++) s[i] = Math.round(12000 * Math.sin(2 * Math.PI * 220 * i / rate));
  return wavOf(s, rate);
}

const hits = [], chats = [];
let fakeBase = "";
const replicate = http.createServer((req, res) => {
  let body = "";
  req.on("data", d => body += d);
  req.on("end", () => {
    const send = (code, o) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(o)); };
    if (req.method === "GET" && req.url === "/v1/models/vaibhavs10/incredibly-fast-whisper")
      return send(200, { owner: "vaibhavs10", name: "incredibly-fast-whisper", latest_version: { id: "ver1" } });
    if (req.method === "POST" && req.url === "/v1/predictions") {
      hits.push({ kind: "stt" });
      return send(201, { id: "p", status: "succeeded", output: { text: " what is the status ", chunks: [] } });
    }
    if (req.method === "POST" && /\/predictions$/.test(req.url)) {
      hits.push({ kind: "tts", text: ((JSON.parse(body || "{}").input) || {}).text });
      return send(201, { id: "q", status: "succeeded", output: fakeBase + "/out.wav" });
    }
    if (req.url === "/out.wav") { res.writeHead(200, { "content-type": "audio/wav" }); return res.end(wavOf(new Int16Array(4000), 8000)); }
    send(404, {});
  });
});
const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    const body = JSON.parse(raw || "{}");
    chats.push(body.messages || []);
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

async function startGateway(tag, key, pport) {
  const port = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-voice-mode-" + tag + "-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" },
    gateway: { port, bind_addr: "127.0.0.1" },
    /* the fake Replicate reads aloud only when chosen: Automatic is the
       Darian voice built in, whatever key there is */
    tts: key ? { engine: "replicate" } : {} }));
  const proc = spawn(binary, ["gateway", "--port", String(port), "--addr", "127.0.0.1", "--no-mcp", "--no-tools"],
    { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_PROFILE: "", REPLICATE_API_TOKEN: key, REPLICATE_API_BASE: fakeBase }),
      stdio: ["ignore", "pipe", "pipe"] });
  proc.stdout.on("data", d => gwLog += d); proc.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${port}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the " + tag + " gateway");
  return { base, home, proc };
}

(async () => {
  const rport = await freePort(), pport = await freePort();
  await new Promise(r => replicate.listen(rport, "127.0.0.1", r));
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  fakeBase = `http://127.0.0.1:${rport}`;
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-voice-mode-clip-"));
  const clip = path.join(tmp, "mic.wav");
  fs.writeFileSync(clip, micClip());
  const gws = [], browsers = [];
  try {
    const launch = async () => {
      const b = await chromium.launch({ args: ["--use-fake-ui-for-media-stream", "--use-fake-device-for-media-stream",
        "--use-file-for-fake-audio-capture=" + clip + "%noloop", "--autoplay-policy=no-user-gesture-required"] });
      browsers.push(b);
      const ctx = await b.newContext({ viewport: { width: 1280, height: 900 }, permissions: ["microphone"] });
      const page = await ctx.newPage();
      page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
      return page;
    };

    /* ---- voice conversation ---- */
    const A = await startGateway("voice", RKEY, pport); gws.push(A);
    let page = await launch();
    await page.goto(A.base + "/");
    await page.waitForSelector("#voice-btn");
    const lbl = page.locator("#voice-btn .lbl");
    if ((await lbl.textContent()) !== "Voice") fail("the button at rest: " + await lbl.textContent());
    /* every label the button shows, in order */
    await page.evaluate(() => {
      window.__phases = [];
      new MutationObserver(() => { const t = document.querySelector("#voice-btn .lbl").textContent; if (window.__phases[window.__phases.length - 1] !== t) window.__phases.push(t); })
        .observe(document.querySelector("#voice-btn .lbl"), { childList: true, characterData: true, subtree: true });
    });
    await page.click("#voice-btn");
    await until(async () => (await lbl.textContent()) === "Listening", "listening after one press");
    if ((await page.getAttribute("#voice-btn", "aria-pressed")) !== "true") fail("the button should be pressed while the conversation is on");
    await until(async () => hits.some(h => h.kind === "tts"), "the reply being read aloud", 60000);
    await until(async () => { const p = await page.evaluate(() => window.__phases); return p.includes("Speaking") && p[p.length - 1] === "Listening"; }, "listening again after the reply was read");
    const phases = await page.evaluate(() => window.__phases);
    const want = ["Listening", "Hearing you", "Writing it down", "Thinking", "Speaking", "Listening"];
    if (JSON.stringify(phases) !== JSON.stringify(want)) fail("the phases: " + JSON.stringify(phases));
    if (hits.filter(h => h.kind === "stt").length !== 1) fail("one recording should have been transcribed: " + JSON.stringify(hits));
    const u = await page.locator(".row.u").last().textContent(), a = await page.locator(".row.a").last().textContent();
    if (!/what is the status/.test(u)) fail("what was said should be the message: " + u);
    if (!/It is done\./.test(a)) fail("the reply in the chat: " + a);
    const last = chats[chats.length - 1] || [], lastUser = last.filter(m => m.role === "user").pop() || {};
    if (!/what is the status/.test(JSON.stringify(lastUser.content))) fail("what the model was sent: " + JSON.stringify(lastUser));
    const said = hits.filter(h => h.kind === "tts").map(h => h.text).join(" ");
    if (!/It is done\./.test(said) || /hidden-code-line|\*\*|##/.test(said)) fail("what was read aloud: " + JSON.stringify(said));
    if ((await page.inputValue("#m")) !== "") fail("the message box should be empty after the message went");
    await page.click("#voice-btn");
    await until(async () => (await lbl.textContent()) === "Voice", "a second press ending the conversation");
    if (await page.evaluate(() => !!(voice.stream || voice.ctx))) fail("the microphone was not let go");
    if ((await page.getAttribute("#voice-btn", "aria-pressed")) !== "false") fail("the button should not be pressed afterwards");
    ok("voice conversation: sound then a pause is a message, the reply is read aloud, it listens again, and a second press ends it");

    /* ---- a reply that cannot be read aloud says why, and listening goes on ---- */
    await page.click("#voice-btn");
    await until(async () => (await lbl.textContent()) === "Listening", "listening again for the silent cases");
    const unspoken = async (route, browserSilent) => {
      await page.unroute("**/v1/tts").catch(() => {});
      await page.route("**/v1/tts", r => r.request().method() === "POST" ? route(r) : r.fallback());
      return page.evaluate(async silent => {
        const note = () => { const n = document.getElementById("attach-note"); return n && !n.hidden ? n.textContent : ""; };
        const was = window.speechSynthesis && window.speechSynthesis.speak;
        /* true: a browser with no voices (takes the request, says nothing);
           a string: one that fails with that error code */
        if (silent && window.speechSynthesis) window.speechSynthesis.speak = typeof silent === "string"
          ? u => setTimeout(() => u.onerror && u.onerror({ error: silent }), 20)
          : () => {};
        const n0 = document.getElementById("attach-note"); if (n0) { n0.textContent = ""; n0.hidden = true; }
        voicePhase("think");
        voiceTurnDone({ text: "It is done.", error: null, abort: new AbortController() });
        const t0 = Date.now();
        while (Date.now() - t0 < 8000 && voice.phase !== "listen") await new Promise(r => setTimeout(r, 100));
        if (silent && was) window.speechSynthesis.speak = was;
        return { note: note(), phase: voice.phase, on: voice.on };
      }, browserSilent);
    };
    let u1 = await unspoken(r => r.fulfill({ status: 503, contentType: "application/json",
      body: JSON.stringify({ error: "Reading aloud needs a voice.", setup: true, text: "It is done." }) }), true);
    if (!/not read aloud/.test(u1.note) || !/no voice set up/.test(u1.note) || !/Settings . Voice/.test(u1.note) || u1.phase !== "listen" || !u1.on)
      fail("no voice anywhere should say so and keep listening: " + JSON.stringify(u1));
    const noVoice = r => r.fulfill({ status: 503, contentType: "application/json",
      body: JSON.stringify({ error: "Reading aloud needs a voice.", setup: true, text: "It is done." }) });
    const u1b = await unspoken(noVoice, "not-allowed");
    if (!/blocked speaking/.test(u1b.note) || /none of its own/.test(u1b.note) || u1b.phase !== "listen")
      fail("a browser voice that is blocked should say it was blocked, not that there is no voice: " + JSON.stringify(u1b));
    const u1c = await unspoken(noVoice, "audio-busy");
    if (!/own voice failed \(audio-busy\)/.test(u1c.note) || /none of its own/.test(u1c.note))
      fail("another browser voice error should be named: " + JSON.stringify(u1c));
    const u1d = await unspoken(noVoice, "voice-unavailable");
    if (!/none of its own/.test(u1d.note))
      fail("a browser with no voice should say so: " + JSON.stringify(u1d));
    let u2 = await unspoken(r => r.fulfill({ status: 200, contentType: "audio/mpeg", body: "this is not audio" }), false);
    if (!/not read aloud/.test(u2.note) || !/could not play/.test(u2.note) || u2.phase !== "listen")
      fail("audio the browser cannot play should say so: " + JSON.stringify(u2));
    let u3 = await unspoken(r => r.fulfill({ status: 502, contentType: "application/json",
      body: JSON.stringify({ error: "Replicate answered 500." }) }), false);
    if (!/not read aloud: Replicate answered 500/.test(u3.note) || u3.phase !== "listen")
      fail("a failed voice engine should say so: " + JSON.stringify(u3));
    await page.unroute("**/v1/tts");
    await page.click("#voice-btn");
    await until(async () => (await lbl.textContent()) === "Voice", "ending it after the silent cases");
    ok("a reply that cannot be read aloud says why (no voice, a blocked or failing browser voice, unplayable audio, a failed engine) and voice mode keeps listening");

    /* ---- two presses before the microphone is granted ---- */
    await page.evaluate(() => {
      window.__gum = 0; window.__streams = [];
      const real = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
      navigator.mediaDevices.getUserMedia = async c => {
        window.__gum++;
        await new Promise(r => setTimeout(r, 500));
        const st = await real(c); window.__streams.push(st); return st;
      };
      voiceOn(); voiceOn();
    });
    await until(async () => (await lbl.textContent()) === "Listening", "listening after two starts at once");
    await page.waitForTimeout(700);
    let live = await page.evaluate(() => ({ asked: window.__gum, open: window.__streams.filter(s => s.getTracks().some(t => t.readyState === "live")).length }));
    if (live.asked !== 1 || live.open !== 1) fail("two starts at once should open one microphone: " + JSON.stringify(live));
    await page.click("#voice-btn");
    await until(async () => (await lbl.textContent()) === "Voice", "ending it");
    await page.click("#voice-btn"); await page.click("#voice-btn");
    await page.waitForTimeout(1200);
    live = await page.evaluate(() => ({ on: voice.on, open: window.__streams.filter(s => s.getTracks().some(t => t.readyState === "live")).length }));
    if (live.on || live.open !== 0 || (await lbl.textContent()) !== "Voice") fail("a second press before the microphone is granted should leave nothing open: " + JSON.stringify(live));
    ok("two presses before the microphone is granted: one stream, or none when the second press cancels");

    /* ---- said in one chat, written down after another was opened ---- */
    await page.click("#voice-btn");
    await until(async () => (await lbl.textContent()) === "Listening", "listening again");
    const before = chats.length;
    await page.route("**/v1/stt", r => r.request().method() === "POST"
      ? setTimeout(() => r.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify({ text: "meant for the first chat" }) }), 800)
      : r.fallback());
    await page.evaluate(() => { voiceHeard(new Blob([new Uint8Array(64)], { type: "audio/wav" })); newSession(); });
    await until(async () => (await lbl.textContent()) === "Listening", "listening again after the discarded message");
    await page.waitForTimeout(800);
    if (chats.length !== before) fail("what was said in one chat was sent in another");
    if (await page.locator(".row.u").count()) fail("the new chat should have no message: " + await page.locator(".row.u").last().textContent());
    if ((await page.inputValue("#m")) !== "") fail("the message box of the new chat should be empty");
    await page.unroute("**/v1/stt");
    await page.click("#voice-btn");
    await until(async () => (await lbl.textContent()) === "Voice", "ending it again");
    ok("said in one chat, written down after another was opened: not sent");

    /* ---- nothing to listen with: asked before a download ---- */
    const B = await startGateway("bare", "", pport); gws.push(B);
    page = await launch();
    await page.goto(B.base + "/");
    await page.waitForSelector("#dictate-btn");
    const st = await (await fetch(B.base + "/v1/stt")).json();
    if (st.available || !st.suggest || st.suggest.name !== "tiny.en" || st.suggest.mb !== 150) fail("what the gateway suggests: " + JSON.stringify(st.suggest));
    const dl = page.locator("#dictate-btn .lbl");
    const record = async () => {
      await page.click("#dictate-btn");
      await until(async () => (await dl.textContent()) === "Stop", "recording");
      await sleep(600);
      await page.click("#dictate-btn");
    };
    await record();
    await until(async () => page.isVisible("#voice-ask .ask-card"), "the question above the message box");
    if (await page.isVisible("#onboard-overlay")) fail("setup opened although a question was asked");
    const card = page.locator("#voice-ask .ask-card");
    if (!/Download a speech model\?/.test(await card.textContent()) || !/Whisper tiny\.en \(150 MB\)/.test(await card.textContent()) || !/recordings stay there/.test(await card.textContent()))
      fail("what the question says: " + await card.textContent());
    const btns = await card.locator("button").allTextContents();
    if (JSON.stringify(btns) !== JSON.stringify(["Download Whisper tiny.en", "Other options", "Not now"])) fail("its buttons: " + JSON.stringify(btns));
    await card.locator("button", { hasText: "Not now" }).click();
    if (await page.isVisible("#voice-ask")) fail("Not now should close the question");
    /* asked again; this time yes, with the gateway's answers stood in for */
    await until(async () => (await dl.textContent()) === "Dictate", "the button back to Dictate", 8000);
    await record();
    await until(async () => page.isVisible("#voice-ask .ask-card"), "the question again");
    let posted = null, polls = 0, sent = 0;
    await page.route("**/v1/stt/model", r => { posted = JSON.parse(r.request().postData() || "{}"); r.fulfill({ status: 202, contentType: "application/json", body: "{}" }); });
    await page.route("**/v1/stt", r => {
      if (r.request().method() === "POST") { sent++; return r.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify({ text: "written after the download" }) }); }
      polls++;
      const body = polls < 3 ? { available: false, download: { active: true, model: "tiny.en", step: "onnx/encoder_model.onnx (5 of 6)", error: "" } }
                             : { available: true, engine: "whisper", download: { active: false, model: "tiny.en", step: "done", error: "" } };
      r.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify(body) });
    });
    await page.locator("#voice-ask .ask-card button", { hasText: "Download Whisper tiny.en" }).click();
    await until(async () => /Downloading Whisper tiny\.en: onnx\/encoder_model\.onnx/.test(await page.textContent("#voice-ask")), "the card following the download");
    await until(async () => (await page.inputValue("#m")) === "written after the download", "the kept recording written down once the model is there", 20000);
    if (!posted || posted.name !== "tiny.en") fail("what was asked to download: " + JSON.stringify(posted));
    if (sent !== 1) fail("the kept recording should be sent once: " + sent);
    if (await page.isVisible("#voice-ask")) fail("the question should be gone when it is done");
    ok("nothing to listen with: a question, not setup; Not now closes it; Download follows the download and then writes down what was said");
    if (failures) throw new Error("page errors");
    console.log("OK");
  } catch (e) {
    console.log("FAIL: " + (e && e.message || e));
    console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-12).join("\n"));
    process.exitCode = 1;
  } finally {
    for (const b of browsers) await b.close();
    for (const g of gws) { g.proc.kill(); fs.rmSync(g.home, { recursive: true, force: true }); }
    replicate.close(); provider.close();
    fs.rmSync(tmp, { recursive: true, force: true });
  }
})();
