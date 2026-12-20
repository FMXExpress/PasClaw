#!/usr/bin/env node
/* Setup's Voice step in the web UI, for the engines that need no cloud key,
   against the real gateway.

   The downloads come from a stand-in for Hugging Face and GitHub, the
   sherpa-onnx programs are shell scripts (the voice one writes a short
   silent WAV the browser really plays), and a stand-in Wyoming server
   answers "describe". Through headless Chromium:

     - Kokoro or Piper: the voice picker says what needs downloading, the
       button downloads it and the note follows the download to "ready";
       Save and test plays it; what is saved is the engine and the voice;
     - Parakeet or Moonshine: the same for dictation;
     - a Wyoming server: Check lists its voices in the picker, and an
       address nothing listens on says so.

   usage: webui_voice_engines_e2e.js <pasclaw-binary> */
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http"), net = require("net");
const { spawn } = require("child_process");
const { chromium } = require("playwright");

const binary = path.resolve(process.argv[2] || "build/pasclaw");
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
function silentWav(seconds) {
  const n = Math.round(8000 * seconds), b = Buffer.alloc(44 + n);
  b.write("RIFF", 0); b.writeUInt32LE(36 + n, 4); b.write("WAVEfmt ", 8); b.writeUInt32LE(16, 16);
  b.writeUInt16LE(1, 20); b.writeUInt16LE(1, 22); b.writeUInt32LE(8000, 24); b.writeUInt32LE(8000, 28);
  b.writeUInt16LE(1, 32); b.writeUInt16LE(8, 34); b.write("data", 36); b.writeUInt32LE(n, 40); b.fill(128, 44);
  return b;
}

/* slow enough that the page shows a download in progress */
const fetched = [];
const mirror = http.createServer((req, res) => {
  fetched.push(req.url);
  setTimeout(() => { res.writeHead(200, { "content-type": "application/octet-stream" }); res.end("stand-in"); }, 500);
});
const wyoming = net.createServer(sock => {
  sock.once("data", () => {
    const d = Buffer.from(JSON.stringify({ tts: [{ name: "piper", voices: [{ name: "en_US-amy-low" }, { name: "en_GB-alan-medium" }] }] }));
    sock.end(Buffer.concat([Buffer.from(JSON.stringify({ type: "info", data_length: d.length }) + "\n"), d]));
  });
});

(async () => {
  if (process.platform === "win32") { console.log("  skip: the stand-in programs are shell scripts"); console.log("OK"); return; }
  const gport = await freePort(), mport = await freePort(), wport = await freePort(), dead = await freePort();
  await new Promise(r => mirror.listen(mport, "127.0.0.1", r));
  await new Promise(r => wyoming.listen(wport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-voice-engines-e2e-"));
  const rt = path.join(home, "rt");
  fs.mkdirSync(rt);
  fs.writeFileSync(path.join(home, "silence.wav"), silentWav(0.4));
  fs.writeFileSync(path.join(rt, "sherpa-onnx-offline-tts"),
    '#!/bin/sh\nfor a in "$@"; do case "$a" in --output-filename=*) out="${a#--output-filename=}";; esac; done\necho "$*" >> "' + path.join(home, "said.log") + '"\ncp "' + path.join(home, "silence.wav") + '" "$out"\n', { mode: 0o755 });
  fs.writeFileSync(path.join(rt, "sherpa-onnx-offline"), '#!/bin/sh\necho \'{"text": " heard"}\'\n', { mode: 0o755 });
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: "http://127.0.0.1:9/v1", api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" },
    gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
    { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_PROFILE: "", REPLICATE_API_TOKEN: "",
        REPLICATE_API_BASE: `http://127.0.0.1:${dead}`,
        PASCLAW_SHERPA_DIR: rt, PASCLAW_SHERPA_MIRROR: `http://127.0.0.1:${mport}` }),
      stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  const getJ = async p => (await fetch(base + p)).json();
  let browser;
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    browser = await chromium.launch({ args: ["--autoplay-policy=no-user-gesture-required"] });
    const page = await (await browser.newContext({ viewport: { width: 1280, height: 1000 } })).newPage();
    page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
    await page.goto(base + "/");
    await page.waitForSelector("#m");
    await page.evaluate(() => voiceSetup());
    await until(async () => (await page.isVisible("#onboard-overlay")) && (await page.textContent("#ob-step-h")) === "Reading aloud", "setup on its Voice step");
    /* the step has loaded what is in use once the Replicate voices are listed */
    await until(async () => (await page.locator("#ob-tts-voice option").count()) > 0, "the step loading");
    if ((await page.locator("#ob-tts-engine option").count()) !== 10) fail("ten voice engines to choose from (darian and beeps among them)");
    if ((await page.locator("#ob-tts-engine option[value=darian]").count()) !== 1) fail("darian is a voice engine to choose");
    /* nothing set up: Automatic is the Darian voice built in, and its picker shows */
    if (!(await page.isVisible("#ob-tts-dvoice")) || (await page.inputValue("#ob-tts-dvoice")) !== "clear") fail("Automatic with nothing set up: the Darian picker, on Clear");
    if ((await page.locator("#ob-tts-engine option[value=beeps]").count()) !== 1) fail("beeps is a voice engine to choose");
    if (await page.isVisible("#ob-tts-svoice")) fail("the Kokoro/Piper picker shows before that engine is chosen");

    /* ---- Replicate's two models, Gemini, a speech server: the fields each shows ---- */
    await page.selectOption("#ob-tts-engine", "replicate");
    if (!(await page.isVisible("#ob-tts-rmodel")) || (await page.inputValue("#ob-tts-voice")) !== "Wise_Woman") fail("Replicate: the model picker and MiniMax's voices");
    await page.selectOption("#ob-tts-rmodel", "qwen3-tts");
    if ((await page.inputValue("#ob-tts-voice")) !== "Serena" || (await page.locator("#ob-tts-voice option").count()) !== 9) fail("Qwen3-TTS: its nine speakers, Serena first: " + await page.inputValue("#ob-tts-voice"));
    await page.selectOption("#ob-tts-rmodel", "");
    /* Replicate with an API key, or through its MCP server */
    if (!(await page.isVisible("#ob-tts-rvia")) || !(await page.isVisible("#ob-tts-key"))) fail("Replicate: how to connect, and the key");
    await page.selectOption("#ob-tts-rvia", "mcp");
    if (await page.isVisible("#ob-tts-key")) fail("through the MCP server there is no key to give");
    if (!/No Replicate MCP server is connected and signed in yet/.test(await page.textContent("#ob-tts-rvia-note"))) fail("the note should say no MCP server is connected: " + await page.textContent("#ob-tts-rvia-note"));
    await page.selectOption("#ob-tts-rvia", "");
    if (!(await page.isVisible("#ob-tts-key"))) fail("on Automatic the key field is back");
    await page.selectOption("#ob-tts-engine", "gemini");
    if (!(await page.isVisible("#ob-tts-gvoice")) || (await page.isVisible("#ob-tts-key")) || (await page.isVisible("#ob-tts-rmodel"))) fail("Gemini: its voice picker alone");
    if ((await page.locator("#ob-tts-gvoice option").count()) !== 30 || (await page.inputValue("#ob-tts-gvoice")) !== "Kore") fail("Gemini's voices");
    if (!/no Gemini provider with a key/.test(await page.textContent("#ob-tts-gnote"))) fail("the note with no Gemini provider: " + await page.textContent("#ob-tts-gnote"));
    await page.selectOption("#ob-tts-engine", "openai");
    if (!(await page.isVisible("#ob-tts-obase")) || (await page.isVisible("#ob-tts-gvoice"))) fail("a speech server: its address field");
    if ((await page.inputValue("#ob-tts-omodel")) !== "gpt-4o-mini-tts" || (await page.inputValue("#ob-tts-ovoice")) !== "alloy") fail("the speech server's default model and voice");
    await page.fill("#ob-tts-obase", "http://127.0.0.1:9/v1");
    if (!/the way OpenAI does/.test(await page.textContent("#ob-tts-onote"))) fail("the note for a server of one's own: " + await page.textContent("#ob-tts-onote"));
    await page.fill("#ob-tts-obase", "");
    ok("the engines' own fields: Replicate's model and its voices, Gemini's voices, a speech server's address, model and voice");

    /* ---- Darian, built in: nothing to download; Save and test speaks with it ---- */
    await page.selectOption("#ob-tts-engine", "darian");
    if ((await page.locator("#ob-tts-dvoice option").count()) !== 3) fail("Darian's three voices");
    if ((await page.isVisible("#ob-tts-key")) || (await page.isVisible("#ob-tts-voice")) || (await page.isVisible("#ob-tts-rmodel"))) fail("Darian: no Replicate key, voice or model");
    if (!/nothing is sent anywhere/.test(await page.textContent("#ob-tts-engine-note"))) fail("the Darian note: " + await page.textContent("#ob-tts-engine-note"));
    await page.selectOption("#ob-tts-dvoice", "pico");
    await page.click("#ob-tts-test");
    await until(async () => /Playing/.test(await page.textContent("#ob-tts-note")), "Save and test playing the Darian voice", 30000);
    let dar = await getJ("/v1/tts");
    if (dar.setting !== "darian" || dar.engine !== "darian" || dar.voice !== "pico" || !dar.available || dar.darian_voice_setting !== "pico")
      fail("Darian as saved: " + JSON.stringify([dar.setting, dar.engine, dar.voice, dar.darian_voice_setting]));
    if (JSON.parse(fs.readFileSync(path.join(home, "config.json"), "utf8")).tts.darian_voice !== "pico") fail("the Darian voice in config.json");
    ok("Darian: built in, its three voices, no key or download, and Save and test speaks with the one picked");

    /* ---- Kokoro or Piper ---- */
    await page.selectOption("#ob-tts-engine", "sherpa");
    await until(async () => (await page.locator("#ob-tts-svoice option").count()) === 31, "the 31 voices");
    if ((await page.inputValue("#ob-tts-svoice")) !== "kokoro:af_heart") fail("the default voice: " + await page.inputValue("#ob-tts-svoice"));
    if (!/Kokoro · Heart \(American, female\) — download 150 MB/.test(await page.textContent("#ob-tts-svoice option:checked"))) fail("the voice's label: " + await page.textContent("#ob-tts-svoice option:checked"));
    if ((await page.textContent("#ob-tts-sget")) !== "Download Kokoro (150 MB)") fail("the button for Kokoro: " + await page.textContent("#ob-tts-sget"));
    if ((await page.isVisible("#ob-tts-key")) || (await page.isVisible("#ob-tts-voice"))) fail("the Replicate key and voice should be hidden for this engine: " + JSON.stringify(await page.evaluate(() => [$("#ob-tts-engine").value, $("#ob-tts-key-f").hidden, $("#ob-tts-voice-f").hidden, $("#ob-tts-sherpa-f").hidden])));
    await page.selectOption("#ob-tts-svoice", "piper:amy");
    if ((await page.textContent("#ob-tts-sget")) !== "Download Piper: Amy (70 MB)") fail("the button for Piper Amy: " + await page.textContent("#ob-tts-sget"));
    if (!/Not downloaded yet/.test(await page.textContent("#ob-tts-snote"))) fail("the note before: " + await page.textContent("#ob-tts-snote"));
    await page.click("#ob-tts-sget");
    await until(async () => /Downloading piper-amy/.test(await page.textContent("#ob-tts-snote")), "the note following the download");
    if (await page.isVisible("#ob-tts-sget")) fail("the button should hide while it downloads");
    await until(async () => /Downloaded and ready/.test(await page.textContent("#ob-tts-snote")), "the note saying ready");
    if ((await page.inputValue("#ob-tts-svoice")) !== "piper:amy") fail("the picked voice was lost over the download: " + await page.inputValue("#ob-tts-svoice"));
    if (/download/.test(await page.textContent("#ob-tts-svoice option:checked"))) fail("a downloaded voice still says download");
    if (fetched.length !== 3) fail("what was fetched: " + JSON.stringify(fetched));
    await page.click("#ob-tts-test");
    await until(async () => /Playing/.test(await page.textContent("#ob-tts-note")), "Save and test playing it");
    let tts = await getJ("/v1/tts");
    if (tts.setting !== "sherpa" || tts.voice !== "piper:amy" || !tts.available) fail("what was saved: " + JSON.stringify([tts.setting, tts.voice, tts.available]));
    /* the only voice downloaded is also the fallback: it is saved as the choice all the same */
    if (tts.sherpa_voice_setting !== "piper:amy" || JSON.parse(fs.readFileSync(path.join(home, "config.json"), "utf8")).tts.sherpa_voice !== "piper:amy")
      fail("the picked voice should be in config.json, not left to the fallback: " + JSON.stringify(tts.sherpa_voice_setting));
    const said = fs.readFileSync(path.join(home, "said.log"), "utf8");
    if (!/piper-amy\/model\.onnx/.test(said) || !/Hello\. This is the voice/.test(said)) fail("what the voice program was run with: " + said);
    ok("Kokoro or Piper: the picker says what to download, the button downloads it, the note follows, and Save and test plays it");

    /* ---- a Wyoming server ---- */
    await page.selectOption("#ob-tts-engine", "wyoming");
    if (!(await page.isVisible("#ob-tts-wy")) || (await page.isVisible("#ob-tts-svoice"))) fail("the Wyoming fields should replace the Kokoro/Piper ones");
    await page.fill("#ob-tts-wy", "127.0.0.1:" + dead);
    await page.click("#ob-tts-wycheck");
    await until(async () => /Could not connect/.test(await page.textContent("#ob-tts-wynote")), "a server that is not there saying so");
    await page.fill("#ob-tts-wy", "127.0.0.1:" + wport);
    await page.click("#ob-tts-wycheck");
    await until(async () => /with 2 voices/.test(await page.textContent("#ob-tts-wynote")), "the server's voices");
    await page.selectOption("#ob-tts-wyvoice", "en_GB-alan-medium");

    /* ---- Parakeet or Moonshine ---- */
    await page.selectOption("#ob-stt-engine", "sherpa");
    if (!(await page.isVisible("#ob-stt-smodel")) || (await page.isVisible("#ob-stt-model"))) fail("the Parakeet/Moonshine picker should replace the Whisper one");
    await until(async () => (await page.locator("#ob-stt-smodel option").count()) === 3, "the three models");
    await page.selectOption("#ob-stt-smodel", "moonshine-tiny");
    await page.click("#ob-stt-sget");
    await until(async () => /Downloaded and ready/.test(await page.textContent("#ob-stt-snote")), "the model ready", 30000);
    if (await page.isVisible("#ob-stt-sget")) fail("the download button should be gone once it is there");

    await page.click("#onboard-next");
    await until(async () => !(await page.isVisible("#onboard-overlay")), "Save closing setup");
    tts = await getJ("/v1/tts");
    if (tts.setting !== "wyoming" || tts.wyoming !== "127.0.0.1:" + wport || tts.wyoming_voice !== "en_GB-alan-medium" || tts.engine !== "wyoming")
      fail("the Wyoming server as saved: " + JSON.stringify([tts.setting, tts.wyoming, tts.wyoming_voice, tts.engine]));
    const stt = await getJ("/v1/stt");
    if (stt.sherpa_model_setting !== "moonshine-tiny") fail("the picked speech model should be saved as the choice: " + JSON.stringify(stt.sherpa_model_setting));
    if (stt.setting !== "sherpa" || stt.sherpa_model !== "moonshine-tiny" || !stt.available) fail("dictation as saved: " + JSON.stringify([stt.setting, stt.sherpa_model, stt.available]));
    ok("a Wyoming server: Check lists its voices and says when nothing answers; Parakeet or Moonshine downloads; Save keeps all of it");

    /* ---- opened again: it shows what is in use ---- */
    await page.evaluate(() => voiceSetup());
    await until(async () => (await page.isVisible("#ob-tts-wy")) && (await page.inputValue("#ob-tts-wy")) === "127.0.0.1:" + wport, "the saved server shown again");
    if ((await page.inputValue("#ob-tts-wyvoice")) !== "en_GB-alan-medium") fail("the saved Wyoming voice: " + await page.inputValue("#ob-tts-wyvoice"));
    if ((await page.inputValue("#ob-stt-engine")) !== "sherpa" || (await page.inputValue("#ob-stt-smodel")) !== "moonshine-tiny") fail("the saved dictation choice");
    ok("opened again, the step shows what is in use");

    /* ---- Automatic: Test with nothing new, then Save, stays Automatic ---- */
    const tdisk = () => JSON.parse(fs.readFileSync(path.join(home, "config.json"), "utf8")).tts || {};
    const testDone = async () => !(await page.isDisabled("#ob-tts-test")) && !/Asking/.test(await page.textContent("#ob-tts-note"));
    await page.click("#onboard-next");
    await until(async () => !(await page.isVisible("#onboard-overlay")), "Save closing setup");
    await fetch(base + "/v1/tts/config", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ engine: "auto" }) });
    await page.evaluate(() => voiceSetup());
    await until(async () => (await page.isVisible("#onboard-overlay")) && (await page.inputValue("#ob-tts-engine")) === "auto", "setup on Automatic");
    await page.click("#ob-tts-test");
    await until(testDone, "Test on Automatic", 30000);
    await page.click("#onboard-next");
    await until(async () => !(await page.isVisible("#onboard-overlay")), "Save closing setup");
    if ((tdisk().engine || "") !== "" || (await getJ("/v1/tts")).engine !== "darian")
      fail("Test with nothing new, then Save, should stay on Automatic: " + JSON.stringify(tdisk().engine));

    /* ---- Automatic: a Replicate key typed in, Test, then Save: Replicate ---- */
    await page.evaluate(() => voiceSetup());
    await until(async () => (await page.isVisible("#onboard-overlay")) && (await page.isVisible("#ob-tts-key")), "the key field on Automatic");
    await page.fill("#ob-tts-key", "r8_wizard_k1");
    await page.click("#ob-tts-test");
    await until(testDone, "Test with a key", 30000);
    if ((await page.inputValue("#ob-tts-engine")) !== "replicate") fail("after Test the engine picker should show what was saved: " + await page.inputValue("#ob-tts-engine"));
    await page.click("#onboard-next");
    await until(async () => !(await page.isVisible("#onboard-overlay")), "Save closing setup");
    if (tdisk().engine !== "replicate" || tdisk().replicate_api_key !== "r8_wizard_k1" || (await getJ("/v1/tts")).setting !== "replicate")
      fail("a key on Automatic, Test, then Save should keep Replicate: " + JSON.stringify([tdisk().engine, (await getJ("/v1/tts")).setting]));
    ok("on Automatic: Test with nothing new then Save stays Automatic; a Replicate key, Test, then Save keeps Replicate");
    if (failures) throw new Error("page errors");
    console.log("OK");
  } catch (e) {
    console.log("FAIL: " + (e && e.message || e));
    console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-15).join("\n"));
    process.exitCode = 1;
  } finally {
    if (browser) await browser.close();
    gw.kill();
    mirror.close(); wyoming.close();
    fs.rmSync(home, { recursive: true, force: true });
  }
})();
