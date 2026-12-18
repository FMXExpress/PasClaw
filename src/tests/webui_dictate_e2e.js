#!/usr/bin/env node
/* The Dictate button in the web UI's message box, against the real gateway.

   Chromium runs with a fake microphone. Three gateways:

     - one with nothing set up: Dictate records, and the answer is "No
       dictation" with the gateway's reason (a model or a key is needed);
     - one whose engine is Replicate (a fake Replicate stands in): the fake
       is asked for the model's current version, then sent a prediction
       whose audio is a 16 kHz mono 16-bit WAV with sound in it and the
       Bearer key; its text lands in the message box, after what was
       already typed;
     - only with WHISPER_E2E_MODEL (a model folder), WHISPER_E2E_ORT (an
       onnxruntime library) and WHISPER_E2E_WAV (a speech clip) set: the
       real thing. The fake microphone plays the clip, PasClaw's own
       Whisper transcribes it, and the words WHISPER_E2E_EXPECT (a regular
       expression) are in the box.

   usage: webui_dictate_e2e.js <pasclaw-binary> */
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http");
const { spawn } = require("child_process");
const { chromium } = require("playwright");

const binary = path.resolve(process.argv[2] || "build/pasclaw");
const RKEY = "r8_dictatekey_m2";
let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 20000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(100); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

const hits = [];
let fakeBase = "";
const replicate = http.createServer((req, res) => {
  let body = "";
  req.on("data", d => body += d);
  req.on("end", () => {
    const send = (code, o) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(o)); };
    hits.push({ method: req.method, url: req.url, auth: req.headers.authorization || "", body });
    if (req.method === "GET" && req.url === "/v1/models/vaibhavs10/incredibly-fast-whisper")
      return send(200, { owner: "vaibhavs10", name: "incredibly-fast-whisper", latest_version: { id: "ver123abc" } });
    if (req.method === "POST" && req.url === "/v1/predictions")
      return send(201, { id: "p", status: "succeeded", output: { text: " hello from the fake transcriber ", chunks: [] } });
    send(404, { detail: "not found" });
  });
});

async function startGateway(tag, cfg, env) {
  const port = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-dictate-" + tag + "-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify(Object.assign({
    gateway: { port, bind_addr: "127.0.0.1" }, onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" } }, cfg)));
  const proc = spawn(binary, ["gateway", "--port", String(port), "--addr", "127.0.0.1", "--no-mcp", "--no-tools"],
    { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_PROFILE: "", REPLICATE_API_TOKEN: "", REPLICATE_API_BASE: fakeBase }, env || {}),
      stdio: ["ignore", "pipe", "pipe"] });
  proc.stdout.on("data", d => gwLog += d); proc.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${port}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the " + tag + " gateway");
  return { base, home, proc };
}

async function dictate(page, ms) {
  const btn = page.locator("#dictate-btn"), lbl = btn.locator(".lbl");
  await btn.click();
  await until(async () => (await lbl.textContent()) === "Stop", "recording (the button saying Stop)");
  await sleep(ms);
  await btn.click();
  await until(async () => ["Dictate", "No dictation"].includes(await lbl.textContent()), "the transcription coming back", 120000);
  return lbl.textContent();
}

(async () => {
  const rport = await freePort();
  await new Promise(r => replicate.listen(rport, "127.0.0.1", r));
  fakeBase = `http://127.0.0.1:${rport}`;
  const gws = [], browsers = [];
  try {
    const launch = async extra => {
      const b = await chromium.launch({ args: ["--use-fake-ui-for-media-stream", "--use-fake-device-for-media-stream"].concat(extra || []) });
      browsers.push(b);
      const ctx = await b.newContext({ viewport: { width: 1280, height: 900 }, permissions: ["microphone"] });
      const page = await ctx.newPage();
      page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
      return page;
    };

    /* ---- nothing set up ---- */
    const A = await startGateway("none", {}); gws.push(A);
    let page = await launch();
    await page.goto(A.base + "/");
    await until(() => page.isVisible("#dictate-btn"), "the Dictate button");
    let end = await dictate(page, 700);
    const why = await page.getAttribute("#dictate-btn", "title");
    if (end !== "No dictation" || !/Whisper model/.test(why) || !/Replicate API key/.test(why)) fail("nothing set up: " + end + " / " + why);
    if ((await page.inputValue("#m")) !== "" || hits.length) fail("nothing set up, yet something was transcribed");
    /* a question above the box, with the way to everything else: setup's Voice step */
    await until(() => page.isVisible("#voice-ask .ask-card"), "the question about downloading a model");
    if (await page.isVisible("#onboard-overlay")) fail("setup should not open by itself any more");
    await page.locator("#voice-ask .ask-card button", { hasText: "Other options" }).click();
    await until(async () => (await page.isVisible("#onboard-overlay")) && (await page.textContent("#ob-step-h")) === "Reading aloud", "Other options opening setup on the Voice step");
    await until(async () => /Whisper model/.test(await page.textContent("#onboard-err")) && (await page.isVisible("#ob-stt-get")),
      "setup saying what is missing and offering the model download");
    if (await page.isVisible("#voice-ask")) fail("the question should close when setup opens");
    ok("nothing set up: the button says No dictation with the gateway's reason, a question offers the download, and Other options opens setup on Voice");

    /* ---- Replicate ---- */
    const B = await startGateway("replicate", { stt: { engine: "replicate" }, tts: { replicate_api_key: RKEY } }); gws.push(B);
    await page.goto(B.base + "/");
    await until(() => page.isVisible("#dictate-btn"), "the Dictate button");
    /* the page draws its newest chat as it starts, which empties the box:
       type once that has settled */
    await until(async () => {
      await page.fill("#m", "Already typed.");
      await sleep(600);
      return (await page.inputValue("#m")) === "Already typed.";
    }, "the typed text staying in the box");
    end = await dictate(page, 1200);
    if (end !== "Dictate") fail("Replicate: the button ended at " + end + " / " + await page.getAttribute("#dictate-btn", "title"));
    if ((await page.inputValue("#m")) !== "Already typed. hello from the fake transcriber") fail("the box: " + JSON.stringify(await page.inputValue("#m")));
    const get = hits.find(h => h.method === "GET"), post = hits.find(h => h.method === "POST");
    if (!get || !post || get.auth !== "Bearer " + RKEY || post.auth !== "Bearer " + RKEY) fail("the calls to Replicate: " + JSON.stringify(hits.map(h => [h.method, h.url, h.auth.slice(0, 10)])));
    const req = JSON.parse(post.body), audio = String((req.input || {}).audio || "");
    if (req.version !== "ver123abc" || req.input.task !== "transcribe" || !audio.startsWith("data:audio/wav;base64,")) fail("the prediction: " + JSON.stringify([req.version, req.input && req.input.task, audio.slice(0, 30)]));
    const wav = Buffer.from(audio.slice(audio.indexOf(",") + 1), "base64");
    const n = (wav.length - 44) / 2;
    let loud = 0; for (let i = 0; i < n; i++) loud = Math.max(loud, Math.abs(wav.readInt16LE(44 + i * 2)));
    if (wav.toString("latin1", 0, 4) !== "RIFF" || wav.toString("latin1", 8, 12) !== "WAVE" || wav.readUInt16LE(22) !== 1 ||
        wav.readUInt32LE(24) !== 16000 || wav.readUInt16LE(34) !== 16 || n < 8000 || n > 16000 * 6 || loud < 200)
      fail("the WAV: " + JSON.stringify({ len: wav.length, ch: wav.readUInt16LE(22), rate: wav.readUInt32LE(24), bits: wav.readUInt16LE(34), samples: n, loud }));
    ok("Replicate: asked for the version, sent a 16 kHz mono WAV with sound and the key; its text joined what was typed");

    /* ---- a second press while the browser is still asking for the microphone ---- */
    const slow = await launch();
    await slow.addInitScript(() => {
      window.__gum = { calls: 0, streams: [] };
      const real = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
      navigator.mediaDevices.getUserMedia = async c => {
        window.__gum.calls++;
        await new Promise(r => setTimeout(r, 700));
        const st = await real(c); window.__gum.streams.push(st); return st;
      };
    });
    await slow.goto(B.base + "/");
    await until(() => slow.isVisible("#dictate-btn"), "the Dictate button");
    await slow.click("#dictate-btn");
    await slow.click("#dictate-btn");               // before the first has its stream
    await until(async () => (await slow.textContent("#dictate-btn .lbl")) === "Stop", "recording after the double press");
    await sleep(900);
    let g = await slow.evaluate(() => ({ calls: window.__gum.calls, live: window.__gum.streams.filter(s => s.getTracks().some(t => t.readyState === "live")).length }));
    if (g.calls !== 1 || g.live !== 1) fail("a double press opened " + g.calls + " microphone requests, " + g.live + " live");
    await slow.click("#dictate-btn");
    await until(async () => ["Dictate", "No dictation"].includes(await slow.textContent("#dictate-btn .lbl")), "the double-press recording ending", 60000);
    g = await slow.evaluate(() => window.__gum.streams.filter(s => s.getTracks().some(t => t.readyState === "live")).length);
    if (g !== 0) fail("a microphone stream was left open after stopping: " + g);
    ok("a second press while the microphone is being asked for opens no second stream, and stopping closes the one there is");

    /* ---- the real thing, when a model is given ---- */
    const M = process.env.WHISPER_E2E_MODEL, ORT = process.env.WHISPER_E2E_ORT, WAV = process.env.WHISPER_E2E_WAV;
    if (M && ORT && WAV) {
      const C = await startGateway("whisper", { stt: { model: "tiny.en" } }); gws.push(C);
      const cache = path.join(C.home, "cache", "localvector");
      fs.mkdirSync(path.join(cache, "models"), { recursive: true });
      fs.symlinkSync(M, path.join(cache, "models", "whisper-tiny.en"));
      fs.symlinkSync(ORT, path.join(cache, process.platform === "win32" ? "onnxruntime.dll" : process.platform === "darwin" ? "onnxruntime.dylib" : "onnxruntime.so"));
      const st = await (await fetch(C.base + "/v1/stt")).json();
      if (st.engine !== "whisper" || !st.available) fail("the whisper gateway's status: " + JSON.stringify(st).slice(0, 300));
      page = await launch(["--use-file-for-fake-audio-capture=" + WAV + "%noloop"]);
      await page.goto(C.base + "/");
      await until(() => page.isVisible("#dictate-btn"), "the Dictate button");
      end = await dictate(page, Number(process.env.WHISPER_E2E_MS || 12500));
      const got = await page.inputValue("#m");
      const want = new RegExp(process.env.WHISPER_E2E_EXPECT || "\\w+", "i");
      if (end !== "Dictate" || !want.test(got)) fail("real Whisper heard: " + JSON.stringify(got) + " (" + end + " / " + await page.getAttribute("#dictate-btn", "title") + ")");
      ok("real Whisper, in PasClaw: the fake microphone's clip came back as " + JSON.stringify(got));
    } else {
      console.log("  skip: the real-Whisper part needs WHISPER_E2E_MODEL, WHISPER_E2E_ORT and WHISPER_E2E_WAV");
    }

    if (failures) throw new Error(failures + " failure(s)");
    console.log("OK");
  } catch (e) {
    console.log("FAIL: " + (e && e.message || e));
    console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-12).join("\n"));
    process.exitCode = 1;
  } finally {
    for (const b of browsers) await b.close();
    for (const g of gws) { g.proc.kill(); fs.rmSync(g.home, { recursive: true, force: true }); }
    replicate.close();
  }
})();
