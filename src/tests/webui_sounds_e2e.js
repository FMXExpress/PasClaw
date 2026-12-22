#!/usr/bin/env node
/* Reply sounds in the web UI's chat, against the real gateway.

   The chat's own stream (POST /v1/chat/completions) is answered in the
   page by a stand-in that picks the reply from the message sent, so a
   turn can end with any text, a failed tool line, an error frame or a
   question card. The sound requests go to the real gateway
   (POST /v1/sounds/classify, GET /v1/sounds/<kind>) and are recorded.
   Through headless Chromium:

     - reply audio is Off at first: a finished reply requests no sound;
     - Tones picked from the reply-audio menu: "Yes, it's done." plays yes, a reply with
       a failed tool (a ✗ result line) plays warning, a failed turn plays
       error, a reply ending "?" plays question -- none with text;
     - a question card while the turn runs plays question at once;
     - Droid picked: the sound request carries the reply's words;
     - the choice is kept across a reload; Off from the menu turns it off;
     - Settings › Voice has the Reply sounds group, and its preview buttons
       play each kind.

   usage: webui_sounds_e2e.js <pasclaw-binary> */
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http");
const { spawn } = require("child_process");
const { chromium } = require("playwright");

const binary = path.resolve(process.argv[2] || "build/pasclaw");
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

const CALL = "\u23fa", RES = "\u23bf", ERR = "\u2717";
/* what the stand-in answers, by the message sent */
const REPLIES = {
  "q-yes":  { text: "Yes, it's done." },
  "q-warn": { text: `\n${CALL} shell_exec(make)\n  ${RES} ${ERR} exit status 2\n\n${CALL} shell_exec(make)\n  ${RES} ok\nFixed it, the build passes now.` },
  "q-fail": { error: "the provider refused the request" },
  "q-ask?": { text: "I made the change. Should I push it?" },
  "q-card": { text: "Allowed, so it is written.", ask: true },
};
function sse(reply) {
  let out = "";
  const frame = o => { out += "data: " + JSON.stringify(o) + "\n\n"; };
  if (reply.ask)
    out += ": pasclaw-ask " + JSON.stringify({ id: "ask-1", tool: "fs_write", resource: "notes.md", args: "{}" }) + "\n\n";
  if (reply.error) frame({ error: { message: reply.error } });
  else {
    frame({ choices: [{ index: 0, delta: { role: "assistant", content: reply.text } }] });
    frame({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] });
  }
  return out + "data: [DONE]\n\n";
}

(async () => {
  const gport = await freePort(), pport = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-sounds-e2e-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" },
    gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
    { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_PROFILE: "" }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  let browser;
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    browser = await chromium.launch({ args: ["--autoplay-policy=no-user-gesture-required"] });
    const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 } });
    const page = await ctx.newPage();
    page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
    const sounds = [], classify = [];
    page.on("request", req => {
      const u = new URL(req.url());
      if (u.pathname === "/v1/sounds/classify") classify.push(JSON.parse(req.postData() || "{}"));
      else if (u.pathname.startsWith("/v1/sounds/"))
        sounds.push({ kind: u.pathname.slice("/v1/sounds/".length), style: u.searchParams.get("style"), text: u.searchParams.get("text") || "" });
    });
    await page.route("**/v1/chat/completions", async route => {
      const body = JSON.parse(route.request().postData() || "{}");
      const users = (body.messages || []).filter(m => m.role === "user");
      const last = users.length ? String(users[users.length - 1].content) : "";
      const key = Object.keys(REPLIES).find(k => last.includes(k)) || "q-yes";
      await route.fulfill({ status: 200, contentType: "text/event-stream", body: sse(REPLIES[key]) });
    });
    await page.goto(base + "/");
    const btn = page.locator("#reply-audio-btn");
    await until(async () => (await btn.count()) === 1, "the reply-audio button");
    if ((await btn.getAttribute("data-mode")) !== "off") fail("reply audio is not off at first");
    /* pick a mode from the reply-audio menu */
    const pick = async mode => {
      await page.locator("#reply-audio-btn").click();
      await page.locator("#reply-audio-menu [data-mode=" + mode + "]").click();
      await until(async () => (await page.locator("#reply-audio-btn").getAttribute("data-mode")) === mode, mode + " picked");
    };

    let n = 0;
    const send = async (msg, wait) => {
      const before = await page.locator(".row.a, .row.e").count();
      await page.fill("#m", msg + " #" + (++n));
      await page.press("#m", "Enter");
      await until(async () => (await page.locator(".row.a, .row.e").count()) > before &&
        new RegExp(wait).test(await page.locator(".row.a, .row.e").last().textContent()), "the reply to " + msg, 30000);
      await until(async () => !(await page.evaluate(() => typeof streaming !== "undefined" && streaming)), "the turn to end");
    };
    const soundAfter = async (from, what) => {
      await until(async () => sounds.length > from, "a sound for " + what);
      await sleep(300);
      return sounds.slice(from);
    };

    /* ---- off: nothing ---- */
    await send("q-yes", "it's done");
    await sleep(1500);
    if (sounds.length || classify.length) fail("Sounds off, yet requested: " + JSON.stringify({ sounds, classify }));
    ok("off: a finished reply requests no sound");

    /* ---- Tones ---- */
    await pick("tones");
    if ((await btn.textContent()).trim() !== "Tones" || (await btn.getAttribute("aria-label")) !== "Reply audio: tones")
      fail("Tones is not shown: " + await btn.textContent());
    let from = sounds.length;
    await send("q-yes", "it's done");
    let got = await soundAfter(from, "yes");
    if (got.length !== 1 || !["yes", "done"].includes(got[0].kind) || got[0].style !== "tones" || got[0].text)
      fail("Yes, it's done: " + JSON.stringify(got));
    if (!/Yes, it's done/.test(classify[classify.length - 1].text) || classify[classify.length - 1].failed) fail("classify was sent " + JSON.stringify(classify));
    ok("tones: \"Yes, it's done.\" plays " + got[0].kind + ", with no text");

    from = sounds.length;
    await send("q-warn", "build passes now");
    got = await soundAfter(from, "a failed tool");
    if (got.length !== 1 || got[0].kind !== "warning") fail("a failed tool line: " + JSON.stringify(got));
    ok("a reply with a failed tool line plays warning");

    from = sounds.length;
    await send("q-fail", "provider refused");
    got = await soundAfter(from, "a failed turn");
    if (got.length !== 1 || got[0].kind !== "error") fail("a failed turn: " + JSON.stringify(got));
    if (!classify[classify.length - 1].failed) fail("the failed turn was not said to classify");
    ok("a failed turn plays error");

    from = sounds.length;
    await send("q-ask?", "Should I push it");
    got = await soundAfter(from, "a question");
    if (got.length !== 1 || got[0].kind !== "question") fail("a reply ending ?: " + JSON.stringify(got));
    ok("a reply ending with a question plays question");

    from = sounds.length;
    await send("q-card", "it is written");
    got = await soundAfter(from, "a question card");
    if (got[0].kind !== "question") fail("the question card did not play question first: " + JSON.stringify(got));
    ok("a question card plays question as it appears");

    /* ---- never during a voice conversation, in any phase ---- */
    from = sounds.length;
    await page.evaluate(() => { voice.on = true; voice.phase = "listen"; soundsCue("question", "on_ask", ""); });
    await sleep(800);
    await page.evaluate(() => { voice.on = false; voice.phase = ""; });
    if (sounds.length !== from) fail("a cue while Voice listens should not sound: " + JSON.stringify(sounds.slice(from)));
    ok("no sound while a voice conversation is on, listening included");

    /* ---- background: only a job this page sent away ---- */
    from = sounds.length;
    await page.evaluate(() => { bgAwayAdd("sess-bg", ["sh-mine"]); });
    await until(async () => await page.evaluate(() => !!(rcEv && rcEv.src)), "the event stream");
    const bgEvent = h => page.evaluate(h => rcEv.src.dispatchEvent(new MessageEvent("message",
      { data: JSON.stringify({ type: "background_done", session: "sess-bg", handle: h }) })), h);
    await bgEvent("sh-someone-else");
    await sleep(800);
    if (sounds.length !== from) fail("another job finishing should not sound: " + JSON.stringify(sounds.slice(from)));
    await bgEvent("sh-mine");
    got = await soundAfter(from, "the job sent away");
    if (got.length !== 1 || got[0].kind !== "background") fail("the job sent away: " + JSON.stringify(got));
    ok("background: only the job this page sent away sounds, not another one in the same chat");

    /* ---- Droid ---- */
    await pick("droid");
    if ((await btn.textContent()).trim() !== "Droid") fail("Droid is not shown");
    from = sounds.length;
    await send("q-yes", "it's done");
    got = await soundAfter(from, "yes in droid");
    if (got.length !== 1 || got[0].style !== "droid" || got[0].text !== "Yes, it's done.") fail("droid: " + JSON.stringify(got));
    ok("Droid: the sound request carries the reply's words");

    /* ---- kept ---- */
    await page.reload();
    await until(async () => (await page.locator("#reply-audio-btn").getAttribute("data-mode")) === "droid", "Droid after a reload");
    await pick("off");
    await page.reload();
    await until(async () => (await page.locator("#reply-audio-btn").getAttribute("data-mode")) === "off", "off after a reload");
    ok("the choice is kept across a reload, and Off from the menu turns it off");

    /* ---- a choice stored when Droid was called r2 ---- */
    await page.evaluate(() => { localStorage.setItem("pc.autoread", "0"); localStorage.setItem("pasclaw.sounds.v1", "r2"); });
    await page.reload();
    await until(async () => (await page.locator("#reply-audio-btn").getAttribute("data-mode")) === "droid", "a stored r2 coming back as Droid");
    if ((await page.locator("#reply-audio-btn").textContent()).trim() !== "Droid") fail("a stored r2 is not shown as Droid");
    if ((await page.locator("#reply-audio-btn").getAttribute("aria-label")) !== "Reply audio: Droid") fail("a stored r2 is not named Droid");
    if ((await page.evaluate(() => localStorage.getItem("pasclaw.sounds.v1"))) !== "droid") fail("a stored r2 is not kept as droid: " + await page.evaluate(() => localStorage.getItem("pasclaw.sounds.v1")));
    await page.locator("#reply-audio-btn").click();
    if ((await page.locator("#reply-audio-menu [aria-checked=true]").getAttribute("data-mode")) !== "droid") fail("Droid should be the checked item");
    await page.keyboard.press("Escape");
    from = sounds.length;
    await send("q-yes", "it's done");
    got = await soundAfter(from, "yes after a stored r2");
    if (got.length !== 1 || got[0].style !== "droid" || got[0].text !== "Yes, it's done.") fail("after a stored r2: " + JSON.stringify(got));
    if (/\bR2\b/.test(await page.evaluate(() => document.body.innerText + " " + [...document.querySelectorAll("[title],[aria-label]")].map(e => (e.title || "") + " " + (e.getAttribute("aria-label") || "")).join(" "))))
      fail("the page still says R2 somewhere");
    await pick("off");
    ok("a choice stored as r2 comes back as Droid, is kept as droid and asks for style=droid");

    /* ---- Settings › Voice: the group and its previews ---- */
    await page.goto(base + "/#settings");
    await page.waitForSelector('#config-form .set-row[data-path="default_provider"]');
    await page.click('#set-nav button[data-sec="voice"]');
    for (const p of ["sounds.style", "sounds.volume", "sounds.on_reply", "sounds.on_ask", "sounds.on_failed", "sounds.on_background"])
      await until(async () => (await page.locator(`#config-form .set-row[data-path="${p}"]`).count()) === 1, "the " + p + " row");
    from = sounds.length;
    for (const k of ["yes", "no", "done", "error", "question", "warning", "background"]) {
      await page.click(`#config-form button[data-sound="${k}"]`);
      await until(async () => sounds.slice(from).some(s => s.kind === k), "the " + k + " preview");
    }
    if (sounds.slice(from).some(s => s.style !== "tones" || s.text)) fail("previews in the tones style: " + JSON.stringify(sounds.slice(from)));
    ok("Settings › Voice: the Reply sounds rows, and a preview for every kind");
  } catch (e) {
    if (!failures) { console.log("FAIL: " + (e && e.stack || e)); failures++; }
  } finally {
    if (browser) await browser.close();
    gw.kill();
    if (failures) console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-30).join("\n"));
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) { console.log(`webui sounds e2e: ${failures} failure(s)`); process.exit(1); }
  console.log("webui sounds e2e: OK");
})();
