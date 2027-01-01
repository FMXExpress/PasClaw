#!/usr/bin/env node
/* The web desktop's composers have the web UI's Up-arrow input history.

   A fake OpenAI-compatible provider answers every turn with "Noted.".
   Through /desktop in headless Chromium:

     - a project's chat (the dock's pane): Up walks back through that
       chat's user turns, newest first; Down walks forward; Down past the
       newest puts back the draft that was in the box;
     - a recalled multi-line entry: the arrows move inside it and only
       step history at its first / last line;
     - a multi-line draft keeps its arrows (Up does not replace it);
     - any other key ends navigation, so the next Up starts again from
       the newest and keeps the edited text as the draft;
     - the oldest entry stays put on a further Up;
     - after a reload the history comes from the replayed record;
     - Ask PasClaw (the shell window) has its own history.

   Ports 18750 (gateway) and 18751 (provider).
   Needs node with Playwright and a Chromium; skips without them.
   usage: node desktop_input_history_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: desktop_input_history_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }

let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { const v = await fn(); if (v) return v; } catch {} await sleep(50); }
  throw new Error("timed out waiting for " + what);
}
function eq(got, want, what) {
  if (got === want) ok(what);
  else fail(what + ": got " + JSON.stringify(got) + ", want " + JSON.stringify(want));
}
async function part(name, fn) {
  console.log("-- " + name);
  try { await fn(); } catch (e) { fail(name + ": " + e.message); }
}

function sendReply(res, stream, content) {
  if (!stream) {
    const out = JSON.stringify({ id: "c", object: "chat.completion", model: "m",
      choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content } }],
      usage: { prompt_tokens: 3, completion_tokens: 3 } });
    res.writeHead(200, { "content-type": "application/json", "content-length": Buffer.byteLength(out) });
    return res.end(out);
  }
  res.writeHead(200, { "content-type": "text/event-stream" });
  const frame = o => res.write("data: " + JSON.stringify(o) + "\n\n");
  frame({ choices: [{ index: 0, delta: { role: "assistant", content } }] });
  frame({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] });
  frame({ choices: [], usage: { prompt_tokens: 3, completion_tokens: 3 } });
  res.end("data: [DONE]\n\n");
}
let replies = 0;
const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    let body = {};
    try { body = JSON.parse(raw || "{}"); } catch {}
    replies++;
    sendReply(res, body.stream, "Noted " + replies + ".");
  });
});

const GPORT = 18750, PPORT = 18751;

(async () => {
  await new Promise((r, j) => provider.listen(PPORT, "127.0.0.1", r).on("error", j));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-desktop-input-history-e2e-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${PPORT}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", context_window: 64000,
    auto_router: { enabled: false }, memory_distill_enabled: false, onboarding: { done: true },
    gateway: { port: GPORT, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(GPORT), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${GPORT}`;
  const api = async (p, opts) => {
    const r = await fetch(base + p, opts);
    const j = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(p + ": http " + r.status + " " + JSON.stringify(j));
    return j;
  };
  const post = (p, body) => api(p, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body || {}) });
  const browser = await chromium.launch();
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    await post("/v1/projects", { title: "History Talk", name: "history-talk" });
    await api("/v1/desktop/state", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ v: 1, windows: [] }) });

    const ctx = await browser.newContext({ viewport: { width: 1280, height: 860 } });
    const openDesktop = async () => {
      const page = await ctx.newPage();
      page.on("pageerror", e => fail("page error: " + e.message));
      page.on("dialog", d => d.accept().catch(() => {}));
      await page.goto(base + "/desktop");
      await page.waitForFunction(() => typeof S !== "undefined" && S.projects && document.querySelector("#clock").textContent);
      await sleep(400);
      return page;
    };
    const pick = async (page, title) => {
      await page.evaluate(() => { document.querySelector("#dock").classList.remove("hidden"); });
      const back = page.locator("#dock button", { hasText: /Projects$/ });
      if (await back.count()) { await back.first().click(); await sleep(200); }
      await page.locator("#treebody .node", { hasText: title }).first().click();
      await until(() => page.evaluate(() => { const t = document.querySelector("#dock .composer textarea"); return t && !t.disabled; }), "the chat's composer");
    };
    const userCount = (page, root) => page.evaluate(root => document.querySelectorAll(root + " .msg.u").length, root);
    const idle = (page, root) => until(() => page.evaluate(root =>
      [...document.querySelectorAll(root + " .composer button")].some(x => /^(Send|Go)$/.test(x.textContent.trim())), root),
      "the turn to end in " + root);
    const sendIn = async (page, root, t) => {
      const n = await userCount(page, root);
      const box = page.locator(root + " .composer textarea").first();
      await box.click();
      await box.fill(t);
      await page.locator(root + " .composer button", { hasText: /^(Send|Go)$/ }).first().click();
      await until(async () => (await userCount(page, root)) === n + 1, "the message in " + root);
      await sleep(150);
      await idle(page, root);
    };
    const val = (page, root) => page.locator(root + " .composer textarea").first().inputValue();
    const key = async (page, root, k) => { await page.locator(root + " .composer textarea").first().press(k); await sleep(30); };

    let page = await openDesktop();
    const D = "#dock";
    await part("a project's chat", async () => {
      await pick(page, "History Talk");
      await sendIn(page, D, "first one");
      await sendIn(page, D, "second\nline two");
      await sendIn(page, D, "third");
      const box = page.locator(D + " .composer textarea").first();
      await box.click();
      await box.fill("my draft");
      await key(page, D, "ArrowUp");
      eq(await val(page, D), "third", "Up recalls the newest message");
      await key(page, D, "ArrowUp");
      eq(await val(page, D), "second\nline two", "Up again recalls the one before (multi-line)");
      await key(page, D, "ArrowUp");
      eq(await val(page, D), "second\nline two", "Up off the entry's last line moves inside it");
      await key(page, D, "ArrowUp");
      eq(await val(page, D), "first one", "Up on its first line steps back");
      await key(page, D, "ArrowUp");
      eq(await val(page, D), "first one", "Up at the oldest stays put");
      await key(page, D, "ArrowDown");
      eq(await val(page, D), "second\nline two", "Down steps forward");
      await page.evaluate(root => { const t = document.querySelector(root + " .composer textarea"); t.setSelectionRange(0, 0); }, D);
      await key(page, D, "ArrowDown");
      eq(await val(page, D), "second\nline two", "Down off the entry's first line moves inside it");
      await key(page, D, "ArrowDown");
      eq(await val(page, D), "third", "Down on its last line steps forward");
      await key(page, D, "ArrowDown");
      eq(await val(page, D), "my draft", "Down past the newest puts the draft back");

      await key(page, D, "ArrowUp");
      await page.locator(D + " .composer textarea").first().type("!");
      eq(await val(page, D), "third!", "typing edits the recalled entry");
      await key(page, D, "ArrowUp");
      eq(await val(page, D), "third", "after another key, Up starts again from the newest");
      await key(page, D, "ArrowDown");
      eq(await val(page, D), "third!", "...with the edited text kept as the draft");

      await box.fill("a\nb");
      await key(page, D, "ArrowUp");
      eq(await val(page, D), "a\nb", "a multi-line draft keeps its arrows");
   
      /* Codex review on #825: recall, then send with the mouse. The click
         sends no key through the history, so the next Up must still start
         from the newest, not carry on from the old position. */
      await box.fill("");
      await key(page, D, "ArrowUp");
      eq(await val(page, D), "third", "recall the newest before a clicked Send");
      const n = await userCount(page, D);
      await page.locator(D + " .composer button", { hasText: /^(Send|Go)$/ }).first().click();
      await until(async () => (await userCount(page, D)) === n + 1, "the clicked send");
      await sleep(150);
      await idle(page, D);
      await key(page, D, "ArrowUp");
      eq(await val(page, D), "third", "after a clicked Send, Up starts again from the newest");
    });

    await part("after a reload", async () => {
      await page.close();
      page = await openDesktop();
      await pick(page, "History Talk");
      const box = page.locator(D + " .composer textarea").first();
      await box.click();
      await key(page, D, "ArrowUp");
      eq(await val(page, D), "third", "the history comes back with the record");
      await key(page, D, "ArrowUp");   /* the second "third" (the clicked send) */
      await key(page, D, "ArrowUp");
      await key(page, D, "ArrowUp");
      await key(page, D, "ArrowUp");
      eq(await val(page, D), "first one", "all of it, in order");
    });

    await part("Ask PasClaw (the shell)", async () => {
      await page.evaluate(() => openShell());
      const SH = ".win:has(.shellcomposer)";
      await until(() => page.evaluate(() => { const t = document.querySelector(".shellcomposer textarea"); return t && !t.disabled; }), "the shell's composer");
      await sendIn(page, SH, "shell question");
      const box = page.locator(SH + " .composer textarea").first();
      await box.click();
      await box.fill("");
      await key(page, SH, "ArrowUp");
      eq(await val(page, SH), "shell question", "Up recalls the shell's own message");
      await key(page, SH, "ArrowDown");
      eq(await val(page, SH), "", "Down past it puts back the empty draft");
    });
  } catch (e) {
    fail(e.stack || e.message);
  } finally {
    await browser.close().catch(() => {});
    gw.kill();
    provider.close();
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) {
    console.log("--- gateway log (tail) ---\n" + gwLog.split("\n").slice(-25).join("\n"));
    console.log("desktop input history e2e: " + failures + " failure(s)");
    process.exit(1);
  }
  console.log("desktop input history e2e: all checks passed");
  process.exit(0);
})();
