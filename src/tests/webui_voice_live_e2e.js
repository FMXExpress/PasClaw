#!/usr/bin/env node
/* Live voice conversation in the web UI's Chat tab (Gemini's Live API),
   against the real gateway and a stand-in for Google.

   No Google key is used and Google is never called. The stand-in speaks
   the documented protocol closely enough to hold a conversation:

     POST /v1beta/auth_tokens     the key in x-goog-api-key; answers a token
                                  ("name") good for one session
     WS   /ws/google.ai.generativelanguage.v1beta.GenerativeService.
          BidiGenerateContentConstrained?access_token=<token>
            in   {setup}, {realtimeInput:{audio:{data,mimeType}}}
            out  {setupComplete}, {serverContent:{inputTranscription,
                 outputTranscription, modelTurn:{parts:[{inlineData}]},
                 interrupted, generationComplete, turnComplete}}
          It hears "speech" as loudness in the 16 kHz PCM it is sent; a
          stretch of it followed by quiet gets an answer of 24 kHz PCM,
          and speech during an answer interrupts it.

   Chromium's stand-in microphone plays a WAV file of tones and silence.

     - With a Gemini key the gateway reports live conversation available,
       and its token answer carries a token, never the key.
     - One press: the conversation runs over the WebSocket (no /v1/stt, no
       chat request, no /v1/tts), the answer is played, what was said and
       answered are turns of the chat and are saved in its session, and
       nothing the browser received holds the key.
     - Speaking over an answer stops its playback; so does the button.
     - tts.live "off", or no token to be had: the normal voice
       conversation is used.

   usage: webui_voice_live_e2e.js <pasclaw-binary> */
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http"), crypto = require("crypto");
const { spawn } = require("child_process");
const { chromium } = require("playwright");

const binary = path.resolve(process.argv[2] || "build/pasclaw");
const GKEY = "AIzaSy-standin-voicelive-k7q2";
const WS_PATH = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContentConstrained";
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
/* silence with a 220 Hz tone in each [from, to) stretch of seconds */
function micClip(total, tones) {
  const rate = 48000, s = new Int16Array(rate * total);
  for (const [a, b] of tones)
    for (let i = Math.round(a * rate); i < Math.round(b * rate); i++) s[i] = Math.round(12000 * Math.sin(2 * Math.PI * 220 * i / rate));
  return wavOf(s, rate);
}

/* ---- the stand-in for Google ---- */
const G = { tokenReqs: [], tokens: new Map(), conns: [], refuse: false, replySecs: 1, n: 0 };
function wsFrame(payload, opcode) {
  const n = payload.length;
  const head = n < 126 ? Buffer.from([0x80 | opcode, n])
    : n < 65536 ? Buffer.from([0x80 | opcode, 126, n >> 8, n & 255])
    : (() => { const h = Buffer.alloc(10); h[0] = 0x80 | opcode; h[1] = 127; h.writeBigUInt64BE(BigInt(n), 2); return h; })();
  return Buffer.concat([head, payload]);
}
function liveSession(socket, url) {
  const C = { url, setup: null, chunks: 0, mimes: new Set(), interrupts: 0, replies: 0, closed: false,
              loudMs: 0, quietMs: 0, speaking: false, timers: [], replying: false, replyAt: 0, interruptAt: 0 };
  G.conns.push(C);
  /* the documentation's JavaScript reads a message as text or as binary:
     setupComplete goes as text here and the rest as binary, so both are read */
  const send = (o, binary) => { if (!C.closed) socket.write(wsFrame(Buffer.from(JSON.stringify(o)), binary ? 2 : 1)); };
  const content = o => send({ serverContent: o }, true);
  const stopReply = () => { C.timers.forEach(clearTimeout); C.timers = []; C.replying = false; };
  const reply = () => {
    C.replies++; C.replying = true; C.replyAt = Date.now();
    const first = C.replies === 1;
    /* "there is no guaranteed ordering" of the input transcription: the
       first time it comes before the answer, afterwards in the middle of it */
    const said1 = () => { for (const t of (first ? ["what is ", "the status"] : ["and ", "then"])) content({ inputTranscription: { text: t } }); };
    if (first) said1(); else C.timers.push(setTimeout(said1, 75));
    const pcm = Buffer.alloc(4800 * 2);                    /* 200 ms at 24 kHz */
    for (let i = 0; i < 4800; i++) pcm.writeInt16LE(Math.round(600 * Math.sin(2 * Math.PI * 330 * i / 24000)), i * 2);
    const total = G.replySecs * 5, said = first ? ["It is ", "done."] : ["After ", "that."];
    for (let k = 0; k < total; k++)
      C.timers.push(setTimeout(() => {
        const o = { modelTurn: { parts: [{ inlineData: { mimeType: "audio/pcm;rate=24000", data: pcm.toString("base64") } }] } };
        if (k < 2) o.outputTranscription = { text: said[k] };
        else if (k % 10 === 0) o.outputTranscription = { text: " More." };
        content(o);
        if (k === total - 1) content({ generationComplete: true });
      }, 50 * k));
    /* the turn completes when the answer would have been played */
    C.timers.push(setTimeout(() => { C.replying = false; C.timers = []; content({ turnComplete: true }); }, G.replySecs * 1000 + 200));
  };
  const heard = pcm => {
    const n = pcm.length >> 1; if (!n) return;
    let sum = 0;
    for (let i = 0; i < n; i++) { const v = pcm.readInt16LE(i * 2); sum += v * v; }
    const rms = Math.sqrt(sum / n), ms = n / 16, loud = rms > 400;
    if (loud) {
      C.loudMs += ms; C.quietMs = 0;
      if (C.loudMs >= 200 && !C.speaking) {
        C.speaking = true;
        if (C.replying) { stopReply(); C.interrupts++; C.interruptAt = Date.now(); content({ interrupted: true }); content({ turnComplete: true }); }
      }
    } else {
      C.quietMs += ms;
      if (!C.speaking) C.loudMs = 0;
      else if (C.quietMs >= 600) { C.speaking = false; C.loudMs = 0; reply(); }
    }
  };
  let buf = Buffer.alloc(0), parts = [];
  socket.on("data", d => {
    buf = Buffer.concat([buf, d]);
    for (;;) {
      if (buf.length < 2) return;
      const fin = buf[0] & 0x80, op = buf[0] & 15, masked = buf[1] & 0x80;
      let len = buf[1] & 127, at = 2;
      if (len === 126) { if (buf.length < 4) return; len = buf.readUInt16BE(2); at = 4; }
      else if (len === 127) { if (buf.length < 10) return; len = Number(buf.readBigUInt64BE(2)); at = 10; }
      if (buf.length < at + (masked ? 4 : 0) + len) return;
      const key = masked ? buf.subarray(at, at + 4) : null; if (masked) at += 4;
      const data = Buffer.from(buf.subarray(at, at + len));
      if (key) for (let i = 0; i < len; i++) data[i] ^= key[i & 3];
      buf = buf.subarray(at + len);
      if (op === 8) { C.closed = true; stopReply(); try { socket.end(wsFrame(Buffer.alloc(0), 8)); } catch {} return; }
      if (op === 9) { socket.write(wsFrame(data, 10)); continue; }
      if (op !== 0 && op !== 1 && op !== 2) continue;
      parts.push(data);
      if (!fin) continue;
      let msg = null;
      try { msg = JSON.parse(Buffer.concat(parts).toString("utf8")); } catch {}
      parts = [];
      if (!msg) continue;
      if (!C.setup) {
        /* the first message must be the setup */
        if (!msg.setup) { C.closed = true; socket.end(wsFrame(Buffer.from([0x03, 0xef]), 8)); return; }
        C.setup = msg.setup; send({ setupComplete: {} }, false);
        continue;
      }
      const a = msg.realtimeInput && msg.realtimeInput.audio;
      if (a && a.data) { C.chunks++; C.mimes.add(a.mimeType); heard(Buffer.from(a.data, "base64")); }
    }
  });
  socket.on("close", () => { C.closed = true; stopReply(); });
  socket.on("error", () => {});
}
const google = http.createServer((req, res) => {
  let body = "";
  req.on("data", d => body += d);
  req.on("end", () => {
    const send = (code, o) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(o)); };
    if (req.method === "POST" && req.url === "/v1beta/auth_tokens") {
      let j = null; try { j = JSON.parse(body); } catch {}
      G.tokenReqs.push({ key: req.headers["x-goog-api-key"] || "", url: req.url, body: j });
      if (G.refuse || req.headers["x-goog-api-key"] !== GKEY)
        return send(403, { error: { code: 403, message: "API key not valid. Please pass a valid API key.", status: "PERMISSION_DENIED" } });
      const name = "auth_tokens/standin-" + (++G.n) + "-" + crypto.randomBytes(6).toString("hex");
      G.tokens.set(name, 1);
      return send(200, { name, uses: 1 });
    }
    send(404, { error: { message: "not found" } });
  });
});
google.on("upgrade", (req, socket) => {
  const u = new URL(req.url, "http://x"), tok = u.searchParams.get("access_token") || "";
  /* a token opens one session; the key itself is not taken here */
  if (u.pathname !== WS_PATH || !G.tokens.get(tok) || u.searchParams.has("key")) {
    G.conns.push({ url: req.url, refused: true });
    socket.end("HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n"); return;
  }
  G.tokens.set(tok, 0);
  const accept = crypto.createHash("sha1").update(req.headers["sec-websocket-key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
  socket.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + accept + "\r\n\r\n");
  liveSession(socket, req.url);
});

/* ---- a chat provider, for the normal voice conversation ---- */
const chats = [];
const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    const body = JSON.parse(raw || "{}");
    /* chat requests only: the gateway also asks the provider about its context window */
    if ((body.messages || []).length) chats.push(body.messages);
    const REPLY = "It is done.";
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

async function startGateway(tag, gbase, pport, tts) {
  const port = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-voice-live-" + tag + "-"));
  const cfg = {
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "m" },
                { name: "gemini", kind: "gemini", api_base: gbase, api_key: GKEY, model: "gemini-x" }],
    default_provider: "fake", default_model: "m", onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" },
    gateway: { port, bind_addr: "127.0.0.1" } };
  if (tts) cfg.tts = tts;
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify(cfg));
  const env = Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_PROFILE: "" });
  delete env.REPLICATE_API_TOKEN; delete env.GEMINI_API_KEY; delete env.GOOGLE_API_KEY;
  const proc = spawn(binary, ["gateway", "--port", String(port), "--addr", "127.0.0.1", "--no-mcp", "--no-tools"],
    { cwd: home, env, stdio: ["ignore", "pipe", "pipe"] });
  proc.stdout.on("data", d => gwLog += d); proc.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${port}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the " + tag + " gateway");
  return { base, home, proc };
}

(async () => {
  const gport = await freePort(), pport = await freePort();
  await new Promise(r => google.listen(gport, "127.0.0.1", r));
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const gbase = `http://127.0.0.1:${gport}`;
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-voice-live-clip-"));
  const gws = [], browsers = [];
  try {
    /* a page with its own stand-in microphone; got = everything it received */
    const launch = async (name, total, tones) => {
      const clip = path.join(tmp, name + ".wav");
      fs.writeFileSync(clip, micClip(total, tones));
      const b = await chromium.launch({ args: ["--use-fake-ui-for-media-stream", "--use-fake-device-for-media-stream",
        "--use-file-for-fake-audio-capture=" + clip + "%noloop", "--autoplay-policy=no-user-gesture-required"] });
      browsers.push(b);
      const ctx = await b.newContext({ viewport: { width: 1280, height: 900 }, permissions: ["microphone"] });
      const page = await ctx.newPage();
      const got = { bodies: [], urls: [], posts: [], sockets: [], frames: [] };
      page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
      page.on("request", r => { got.urls.push(r.url()); if (r.method() === "POST") got.posts.push(new URL(r.url()).pathname); });
      page.on("response", async r => { try { got.bodies.push((await r.body()).toString("latin1")); } catch {} got.bodies.push(JSON.stringify(r.headers())); });
      page.on("websocket", w => { got.sockets.push(w.url()); w.on("framereceived", f => got.frames.push(Buffer.from(f.payload).toString("latin1"))); });
      return { page, got };
    };
    const phasesOf = page => page.evaluate(() => {
      window.__phases = [];
      new MutationObserver(() => { const t = document.querySelector("#voice-btn .lbl").textContent; if (window.__phases[window.__phases.length - 1] !== t) window.__phases.push(t); })
        .observe(document.querySelector("#voice-btn .lbl"), { childList: true, characterData: true, subtree: true });
    });

    /* ---- what the gateway says and hands out ---- */
    const A = await startGateway("live", gbase, pport, { live: "on" }); gws.push(A);
    const st = await (await fetch(A.base + "/v1/tts")).json();
    if (!st.live || st.live.available !== true || st.live.model !== "gemini-live-1") fail("GET /v1/tts should offer live conversation: " + JSON.stringify(st.live));
    const tr = await fetch(A.base + "/v1/voice/live", { method: "POST" }), ttext = await tr.text();
    if (tr.status !== 200) fail("POST /v1/voice/live: " + tr.status + " " + ttext);
    const tj = JSON.parse(ttext);
    if (!/^auth_tokens\/standin-/.test(tj.token)) fail("the token: " + ttext);
    if (tj.url !== `ws://127.0.0.1:${gport}${WS_PATH}`) fail("the address: " + tj.url);
    if (!tj.setup || tj.setup.model !== "models/gemini-live-1" || tj.input_rate !== 16000 || tj.output_rate !== 24000) fail("the setup: " + ttext);
    if (ttext.includes(GKEY) || JSON.stringify(st).includes(GKEY)) fail("the gateway handed out the key");
    const req = G.tokenReqs[0] || {}, setup = (req.body || {}).bidiGenerateContentSetup || {};
    if (req.key !== GKEY) fail("the token should be asked for with the Gemini key in x-goog-api-key: " + JSON.stringify(req.key));
    if (req.body.uses !== 1) fail("the token should open one session: " + JSON.stringify(req.body));
    if (setup.model !== "models/gemini-live-1" || JSON.stringify((setup.generationConfig || {}).responseModalities) !== '["AUDIO"]'
        || !setup.inputAudioTranscription || !setup.outputAudioTranscription
        || ((((setup.generationConfig || {}).speechConfig || {}).voiceConfig || {}).prebuiltVoiceConfig || {}).voiceName !== "Kore"
        || !/spoken conversation/.test(JSON.stringify(setup.systemInstruction || {})) || "tools" in setup)
      fail("the setup locked into the token: " + JSON.stringify(setup));
    ok("with a Gemini key: GET /v1/tts offers live conversation, and POST /v1/voice/live gives a one-session token made with the key, the address and the setup, not the key");

    /* ---- a live conversation ---- */
    G.replySecs = 1;
    let { page, got } = await launch("one", 8, [[1.5, 3.5]]);
    await page.goto(A.base + "/");
    await page.waitForSelector("#voice-btn");
    const lbl = page.locator("#voice-btn .lbl");
    await phasesOf(page);
    const conns0 = G.conns.length, chats0 = chats.length;
    await page.click("#voice-btn");
    await until(async () => { const p = await page.evaluate(() => window.__phases); return p.includes("Speaking") && p[p.length - 1] === "Listening"; }, "an answer spoken and listening again", 40000);
    let phases = await page.evaluate(() => window.__phases);
    for (const want of ["Connecting", "Listening", "Hearing you", "Speaking"]) if (!phases.includes(want)) fail("the button never said " + want + ": " + JSON.stringify(phases));
    for (const not of ["Writing it down", "Thinking"]) if (phases.includes(not)) fail("the normal conversation's steps were taken: " + JSON.stringify(phases));
    if ((await page.getAttribute("#voice-btn", "aria-pressed")) !== "true") fail("the button should be pressed while the conversation is on");
    if (!(await page.evaluate(() => voice.mode === "live" && voice.live.played >= 5))) fail("the answer's audio was not played: " + await page.evaluate(() => JSON.stringify({ mode: voice.mode, played: voice.live.played })));
    const C = G.conns[conns0];
    if (!C || C.refused || G.conns.length !== conns0 + 1) fail("one live session should have been opened: " + JSON.stringify(G.conns.map(c => c.url)));
    if (!/[?&]access_token=auth_tokens%2Fstandin-/.test(C.url) || /[?&]key=/.test(C.url)) fail("the session should be opened with the token: " + C.url);
    if (!C.setup || C.chunks < 20 || C.mimes.size !== 1 || !C.mimes.has("audio/pcm;rate=16000")) fail("the microphone should be streamed as 16 kHz PCM after a setup message: " + JSON.stringify({ setup: !!C.setup, chunks: C.chunks, mimes: [...C.mimes] }));
    if (C.replies !== 1) fail("one stretch of speech should have been answered: " + C.replies);
    if (got.posts.some(p => p === "/v1/stt" || p === "/v1/tts" || p === "/v1/chat/completions") || chats.length !== chats0)
      fail("the normal conversation's routes were used: " + JSON.stringify(got.posts) + " " + JSON.stringify(chats.slice(chats0)));
    await until(async () => (await page.locator(".row.u").count()) === 1 && (await page.locator(".row.a").count()) === 1, "the turns in the chat");
    const u = await page.locator(".row.u").last().textContent(), a = await page.locator(".row.a").last().textContent();
    if (!/what is the status/.test(u)) fail("what was said should be a turn of the chat: " + u);
    if (!/It is done\./.test(a)) fail("what was answered should be a turn of the chat: " + a);
    /* saved in the chat's session, like a typed turn */
    let saved = null;
    await until(async () => {
      const list = (await (await fetch(A.base + "/v1/sessions")).json()).sessions || [];
      if (list.length !== 1) return false;
      saved = await (await fetch(A.base + "/v1/sessions/" + encodeURIComponent(list[0].id))).json();
      return (saved.messages || []).length === 2;
    }, "the conversation saved as a session");
    if (saved.messages[0].role !== "user" || !/what is the status/.test(saved.messages[0].content) ||
        saved.messages[1].role !== "assistant" || !/It is done\./.test(saved.messages[1].content)) fail("the saved session: " + JSON.stringify(saved.messages));
    await page.click("#voice-btn");
    await until(async () => (await lbl.textContent()) === "Voice", "a second press ending the conversation");
    if (await page.evaluate(() => !!(voice.stream || voice.ctx || voice.live.ws))) fail("the microphone or the session was not let go");
    await until(async () => C.closed, "the session closed on Google's side");
    /* nothing the browser was given holds the key */
    await sleep(300);
    const html = await page.content();
    const seen = got.bodies.concat(got.urls, got.sockets, got.frames, [html]);
    if (seen.some(t => t.includes(GKEY))) fail("the browser was given the Gemini key");
    if (!got.frames.length || !got.bodies.some(t => t.includes("auth_tokens/standin-"))) fail("what the browser received was not recorded");
    if (got.sockets.length !== 1 || !got.sockets[0].startsWith(`ws://127.0.0.1:${gport}${WS_PATH}?access_token=`)) fail("the page's sockets: " + JSON.stringify(got.sockets));
    ok("live conversation: one press, the microphone streamed to the model, its answer played, both turns in the chat and saved in its session, and no key in anything the browser received");

    /* ---- speaking over the answer, and the button, stop it ---- */
    G.replySecs = 20;
    ({ page, got } = await launch("two", 14, [[1.5, 3], [6, 8]]));
    await page.goto(A.base + "/");
    await page.waitForSelector("#voice-btn");
    const lbl2 = page.locator("#voice-btn .lbl");
    /* the page opens on the chat saved above: this conversation gets its own */
    await until(async () => (await page.locator(".row.u").count()) === 1, "the saved chat opening");
    await page.evaluate(() => newSession());
    if (await page.locator(".row.u").count()) fail("a new chat should be empty");
    const conns1 = G.conns.length;
    await page.click("#voice-btn");
    await until(async () => G.conns.length > conns1 && G.conns[conns1].replies === 1, "the first answer starting", 40000);
    const D = G.conns[conns1];
    await until(async () => page.evaluate(() => voice.phase === "speak" && voice.live.sources.length > 0), "the first answer playing");
    /* twenty seconds of answer are on their way; the second tone speaks over them */
    await until(async () => D.interrupts === 1, "the model noticing it was spoken over", 20000);
    await until(async () => page.evaluate(() => voice.live.sources.length === 0 && voice.phase !== "speak"), "playback stopping when spoken over", 2000);
    const cutAfter = D.interruptAt - D.replyAt;
    if (cutAfter > 10000) fail("the answer should have been cut short well before its twenty seconds: " + cutAfter + " ms");
    if (!(await page.evaluate(() => voice.on && voice.mode === "live"))) fail("the conversation should go on after an interruption");
    await until(async () => D.replies === 2, "the second answer starting", 20000);
    await until(async () => page.evaluate(() => voice.phase === "speak" && voice.live.sources.length > 0), "the second answer playing");
    await until(async () => (await page.locator(".row.u").count()) === 2 && (await page.locator(".row.a").count()) === 2, "both exchanges in the chat");
    const us = await page.locator(".row.u").allTextContents(), as = await page.locator(".row.a").allTextContents();
    if (!/what is the status/.test(us[0]) || !/and then/.test(us[1])) fail("what was said, in order: " + JSON.stringify(us));
    if (!/It is done\./.test(as[0]) || /After/.test(as[0]) || !/After that\./.test(as[1])) fail("what was answered, in order: " + JSON.stringify(as));
    /* the button while it speaks: quiet, still listening */
    await page.click("#voice-btn");
    await until(async () => page.evaluate(() => voice.live.sources.length === 0), "playback stopping at the button", 2000);
    await sleep(600);
    if ((await lbl2.textContent()) === "Speaking" || !(await page.evaluate(() => voice.on && voice.live.sources.length === 0)))
      fail("the button while speaking should stop the answer and keep listening: " + await lbl2.textContent());
    /* an answer that was all sent before the button stopped it (it comes
       faster than it plays): the next answer must still be heard */
    const dropped = await page.evaluate(() => {
      const L = voice.live, pcm = "A".repeat(64000), part = { inlineData: { data: pcm, mimeType: "audio/pcm;rate=24000" } };
      const was = L.drop;
      voiceLiveMessage({ serverContent: { turnComplete: true } });
      voiceLiveHush();
      voiceLiveMessage({ serverContent: { modelTurn: { parts: [part] } } });
      voiceLiveMessage({ serverContent: { turnComplete: true } });
      const playing = L.sources.length;
      voiceToggle();                                   /* the button: stop this answer */
      const before = L.played;
      voiceLiveMessage({ serverContent: { modelTurn: { parts: [part] } } });
      const next = L.played - before, on = voice.on;
      voiceLiveMessage({ serverContent: { turnComplete: true } });
      voiceLiveHush(); voicePhase("listen"); L.drop = was;
      return { playing, next, on };
    });
    if (dropped.playing !== 1 || dropped.next !== 1 || !dropped.on) fail("an answer stopped after it was all sent should not silence the next one: " + JSON.stringify(dropped));
    await page.click("#voice-btn");
    await until(async () => (await lbl2.textContent()) === "Voice", "ending the conversation");
    /* ended in the middle of an answer: both exchanges are saved, each answer as far as it got */
    await until(async () => {
      const list = (await (await fetch(A.base + "/v1/sessions")).json()).sessions || [];
      if (list.length !== 2) return false;
      for (const it of list) {
        const m = (await (await fetch(A.base + "/v1/sessions/" + encodeURIComponent(it.id))).json()).messages || [];
        if (m.length >= 3 && /what is the status/.test(m[0].content) && /It is done\./.test(m[1].content) && /and then/.test(m[2].content)) return true;
      }
      return false;
    }, "the interrupted conversation saved as its own session");
    /* a turn begun in one chat and finished after another was opened is
       saved in the chat it began in, not as a new session */
    /* opened afresh, so this is the chat's first live turn in this page */
    await page.reload();
    await page.waitForSelector("#voice-btn");
    await until(async () => (await page.locator(".row.u").count()) >= 1 && !!(await page.evaluate(() => activeSessionId)), "a saved chat opening again");
    const owner = await page.evaluate(() => activeSessionId);
    await page.evaluate(() => { voiceLiveHeard("one more thing"); newSession(); voiceLiveSaid("Noted."); voiceLiveMessage({ serverContent: { turnComplete: true } }); });
    await until(async () => {
      const m = (await (await fetch(A.base + "/v1/sessions/" + encodeURIComponent(owner))).json()).messages || [];
      return m.some(x => /one more thing/.test(x.content)) && m.some(x => /Noted\./.test(x.content));
    }, "the turn saved in the chat it began in");
    const count = ((await (await fetch(A.base + "/v1/sessions")).json()).sessions || []).length;
    if (count !== 2) fail("a turn finished after the chat was left should not make a new session: " + count);
    if (got.bodies.concat(got.urls, got.sockets, got.frames).some(t => t.includes(GKEY))) fail("the browser was given the Gemini key");
    ok("speaking over an answer stops its playback (after " + cutAfter + " ms of a 20 s answer) and the next one is a new turn; the button stops it too");

    /* ---- no token to be had: the normal conversation, and a word about it ---- */
    G.refuse = true;
    const chain = async (base, what) => {
      const { page: p, got: g } = await launch("three-" + what, 8, [[1.5, 3.5]]);
      await p.goto(base + "/");
      await p.waitForSelector("#voice-btn");
      await phasesOf(p);
      await p.route("**/v1/stt", r => r.request().method() === "POST"
        ? r.fulfill({ status: 200, contentType: "application/json", body: JSON.stringify({ text: "what is the status" }) }) : r.fallback());
      await p.route("**/v1/tts", r => r.request().method() === "POST"
        ? r.fulfill({ status: 200, contentType: "audio/wav", body: wavOf(new Int16Array(4000), 8000) }) : r.fallback());
      const before = chats.length;
      await p.click("#voice-btn");
      let note = "";
      await until(async () => {
        note = note || await p.evaluate(() => { const n = document.querySelector("#attach-note"); return n && !n.hidden ? n.textContent : ""; });
        const ph = await p.evaluate(() => window.__phases); return ph.includes("Speaking") && ph[ph.length - 1] === "Listening";
      }, "the normal conversation's turn (" + what + ")", 40000);
      const ph = await p.evaluate(() => window.__phases);
      for (const want of ["Hearing you", "Writing it down", "Thinking", "Speaking"]) if (!ph.includes(want)) fail("the normal conversation should have run (" + what + "): " + JSON.stringify(ph));
      if (!g.posts.includes("/v1/stt") || !g.posts.includes("/v1/chat/completions") || chats.length !== before + 1) fail("the normal conversation's routes (" + what + "): " + JSON.stringify(g.posts));
      if (g.sockets.length || await p.evaluate(() => voice.mode !== "chain")) fail("no live session should be open (" + what + "): " + JSON.stringify(g.sockets));
      await p.click("#voice-btn");
      return { note, posts: g.posts, phases: ph };
    };
    const conns2 = G.conns.length, toks2 = G.tokenReqs.length;
    let r = await chain(A.base, "refused");
    if (!r.posts.includes("/v1/voice/live") || G.tokenReqs.length !== toks2 + 1) fail("a token should have been asked for once: " + JSON.stringify(r.posts));
    if (!r.phases.includes("Connecting")) fail("the button should say Connecting first: " + JSON.stringify(r.phases));
    if (G.conns.length !== conns2) fail("no session should have been opened without a token");
    if (!/Live conversation could not start/.test(r.note) || !/did not accept the API key/.test(r.note) || r.note.includes(GKEY)) fail("it should say why the normal conversation is used: " + r.note);
    G.refuse = false;
    ok("Google gives no token: the normal voice conversation is used, with a word about why");

    /* ---- turned off ---- */
    const B = await startGateway("off", gbase, pport, null); gws.push(B);
    const stB = await (await fetch(B.base + "/v1/tts")).json();
    if (!stB.live || stB.live.available !== false || !/not turned on/.test(stB.live.reason)) fail("tts.live off: " + JSON.stringify(stB.live));
    const offR = await fetch(B.base + "/v1/voice/live", { method: "POST" });
    if (offR.status !== 503) fail("POST /v1/voice/live when turned off: " + offR.status);
    const toks3 = G.tokenReqs.length;
    r = await chain(B.base, "off");
    if (r.posts.includes("/v1/voice/live") || G.tokenReqs.length !== toks3 || r.phases.includes("Connecting")) fail("turned off, nothing live should be tried: " + JSON.stringify(r));
    if (r.note) fail("turned off is not worth a notice: " + r.note);
    ok("tts.live not set (the default): not offered, no token handed out, and the Voice button holds the normal conversation");

    /* ---- the Settings choice ---- */
    const sp = (await launch("four", 2, [])).page;
    await sp.goto(B.base + "/");
    const fields = await sp.evaluate(() => {
      const out = {};
      for (const tab of SET_SECTIONS) for (const g of tab.groups || []) for (const f of g.fields || [])
        if (f.path === "tts.live" || f.path === "tts.live_model") out[f.path] = { type: f.type, opts: (f.opts || []).map(o => o[0]) };
      return out;
    });
    if (!fields["tts.live"] || fields["tts.live"].type !== "select" || JSON.stringify(fields["tts.live"].opts) !== '["","on"]' || !fields["tts.live_model"])
      fail("the Settings fields: " + JSON.stringify(fields));
    ok("Settings has the choice to turn live conversation on, and its model");

    if (failures) throw new Error("page errors");
    console.log("OK");
  } catch (e) {
    console.log("FAIL: " + (e && e.message || e));
    console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-12).join("\n"));
    process.exitCode = 1;
  } finally {
    for (const b of browsers) await b.close();
    for (const g of gws) { g.proc.kill(); fs.rmSync(g.home, { recursive: true, force: true }); }
    google.close(); provider.close();
    google.closeAllConnections && google.closeAllConnections();
    fs.rmSync(tmp, { recursive: true, force: true });
    setTimeout(() => process.exit(), 500).unref();
  }
})();
