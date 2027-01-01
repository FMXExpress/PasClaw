#!/usr/bin/env node
/* The web desktop's next-prompt guess (composerSuggest), against the real
   gateway.

   A fake OpenAI-compatible provider in this script answers chat turns, and
   answers a suggestion request (one carrying the suggestion marker) with a
   guess. Through /desktop in headless Chromium:

     - a project's chat (the dock's pane): when a turn ends, the empty
       composer shows the guess grey, as its placeholder, and not in the box;
     - Enter with the box empty sends nothing, and the guess stays;
     - Up recalls the last message, as before, not the guess;
     - typing hides the guess, and it stays hidden when the box is emptied
       again; the gateway counts it as not taken;
     - Tab puts the guess in the box, and so does Right; the gateway counts
       them as taken (/v1/stats prompt_suggestions);
     - a new turn hides it;
     - Ask PasClaw (the shell window) shows its own guess, Tab takes it;
     - an agent's chat shows one once the agent answered what the window
       sent it, and Right takes it;
     - with prompt_suggestions.enabled off, no guess is asked for or shown.

   Ports 18770 (gateway) and 18771 (provider).
   Needs node with Playwright and a Chromium; skips without them.
   usage: node desktop_suggest_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: desktop_suggest_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }

const GPORT = 18770, PPORT = 18771;
const MARK = "[next-prompt suggestion request: not part of the conversation]";
const GUESS = "now run the unit tests";
let failures = 0, gwLog = "", turns = 0, asks = 0;
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(50); }
  fail("timed out waiting for " + what);
}

function text(c) { return Array.isArray(c) ? c.map(p => p.text || "").join(" ") : (c || ""); }
const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    let body = {};
    try { body = JSON.parse(raw || "{}"); } catch {}
    const msgs = body.messages || [];
    const last = msgs[msgs.length - 1] || {};
    const usage = { prompt_tokens: 3, completion_tokens: 3 };
    if (text(last.content).includes(MARK)) {
      asks++;
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify({ id: "s", object: "chat.completion", model: "m", usage,
        choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content: '"' + GUESS + '"' } }] }));
    }
    turns++;
    const content = "Noted " + turns + ".";
    if (!body.stream) {
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify({ id: "c", object: "chat.completion", model: "m", usage,
        choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content } }] }));
    }
    res.writeHead(200, { "content-type": "text/event-stream" });
    const frame = o => res.write("data: " + JSON.stringify(o) + "\n\n");
    frame({ choices: [{ index: 0, delta: { role: "assistant", content } }] });
    frame({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] });
    frame({ choices: [], usage });
    res.end("data: [DONE]\n\n");
  });
});

(async () => {
  await new Promise((r, j) => provider.listen(PPORT, "127.0.0.1", r).on("error", j));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-desktop-suggest-e2e-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${PPORT}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", context_window: 64000,
    auto_router: { enabled: false }, memory_distill_enabled: false, onboarding: { done: true },
    gateway: { port: GPORT, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(GPORT), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_PROFILE: "" }),
                     stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${GPORT}`;
  const api = async (p, opts) => {
    const r = await fetch(base + p, opts);
    const j = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(p + ": http " + r.status + " " + JSON.stringify(j));
    return j;
  };
  const post = (p, body) => api(p, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body || {}) });
  const stats = async () => (await api("/v1/stats")).prompt_suggestions;
  let browser;
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    await post("/v1/projects", { title: "Guess Talk", name: "guess-talk" });
    await api("/v1/desktop/state", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ v: 1, windows: [] }) });

    browser = await chromium.launch();
    const page = await (await browser.newContext({ viewport: { width: 1280, height: 860 } })).newPage();
    page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
    page.on("dialog", d => d.accept().catch(() => {}));
    await page.goto(base + "/desktop");
    await page.waitForFunction(() => typeof S !== "undefined" && S.projects && document.querySelector("#clock").textContent);
    await sleep(400);

    const D = "#dock";
    await page.evaluate(() => { document.querySelector("#dock").classList.remove("hidden"); });
    await page.locator("#treebody .node", { hasText: "Guess Talk" }).first().click();
    await until(() => page.evaluate(() => { const t = document.querySelector("#dock .composer textarea"); return t && !t.disabled; }), "the chat's composer");

    const box = root => page.locator(root + " .composer textarea").first();
    const userCount = root => page.evaluate(root => document.querySelectorAll(root + " .msg.u").length, root);
    const idle = root => until(() => page.evaluate(root =>
      [...document.querySelectorAll(root + " .composer button")].some(x => /^(Send|Go)$/.test(x.textContent.trim())), root),
      "the turn to end in " + root);
    const sendIn = async (root, t) => {
      const n = await userCount(root);
      await box(root).click();
      await box(root).fill(t);
      await page.locator(root + " .composer button", { hasText: /^(Send|Go)$/ }).first().click();
      await until(async () => (await userCount(root)) === n + 1, "the message in " + root);
      await sleep(150);
      await idle(root);
    };
    const ghost = root => page.evaluate(root => {
      const m = document.querySelector(root + " .composer textarea");
      return { on: m.classList.contains("suggesting"), ph: m.placeholder, value: m.value,
               data: m.getAttribute("data-suggestion") || "" };
    }, root);
    const ghostShown = (root, what) =>
      until(async () => { const g = await ghost(root); return g.on && g.ph === GUESS && g.data === GUESS; }, what);
    const plainPh = (await ghost(D)).ph;

    /* ---- after a turn: the guess, grey, in the empty box ---- */
    await sendIn(D, "first question");
    await ghostShown(D, "the guess after the first turn");
    if ((await ghost(D)).value !== "") fail("the guess must not be put in the box by itself");
    ok("after a turn the project chat's empty composer shows the guess as its placeholder");

    /* ---- Enter on the empty box sends nothing ---- */
    const before = turns, nUser = await userCount(D);
    await box(D).focus();
    await page.keyboard.press("Enter");
    await sleep(800);
    if (turns !== before || (await userCount(D)) !== nUser) fail("Enter on an empty box sent something");
    let g = await ghost(D);
    if (g.value !== "" || !g.on) fail("Enter on an empty box changed the composer: " + JSON.stringify(g));
    ok("Enter with the box empty sends nothing and keeps the guess");

    /* ---- Up is history ---- */
    await page.keyboard.press("ArrowUp");
    g = await ghost(D);
    if (g.value !== "first question") fail("Up should recall the last message, got " + JSON.stringify(g.value));
    if (g.on) fail("the guess should be gone once Up recalled a message");
    await box(D).fill("");
    ok("Up recalls the last message, not the guess");

    /* ---- typing hides it ---- */
    await sendIn(D, "second question");
    await ghostShown(D, "the guess after the second turn");
    await box(D).focus();
    await page.keyboard.type("x");
    g = await ghost(D);
    if (g.on || g.ph !== plainPh) fail("typing should hide the guess: " + JSON.stringify(g));
    await page.keyboard.press("Backspace");
    await sleep(300);
    g = await ghost(D);
    if (g.on || g.value !== "" || g.ph !== plainPh) fail("an emptied box should not bring the guess back: " + JSON.stringify(g));
    ok("typing hides the guess, and emptying the box does not bring it back");

    /* ---- Tab and Right take it ---- */
    await sendIn(D, "third question");
    await ghostShown(D, "the guess after the third turn");
    await box(D).focus();
    await page.keyboard.press("Tab");
    g = await ghost(D);
    if (g.value !== GUESS || g.on) fail("Tab should put the guess in the box: " + JSON.stringify(g));
    if (!(await page.evaluate(() => document.activeElement && document.activeElement.matches("#dock .composer textarea"))))
      fail("Tab moved the focus out of the composer");
    await box(D).fill("");
    await sendIn(D, "fourth question");
    await ghostShown(D, "the guess after the fourth turn");
    await box(D).focus();
    await page.keyboard.press("ArrowRight");
    g = await ghost(D);
    if (g.value !== GUESS) fail("Right at the end of an empty box should take the guess: " + JSON.stringify(g));
    await until(async () => { const s = await stats(); return s && s.accepted === 2 && s.ignored >= 1; },
                "the gateway to count two taken and one not");
    const s = await stats();
    ok("Tab and Right put the guess in the box; /v1/stats counts " +
       JSON.stringify({ requested: s.requested, made: s.made, accepted: s.accepted, ignored: s.ignored }));

    /* ---- a new turn hides it ---- */
    await box(D).fill("");
    await sendIn(D, "fifth question");
    await ghostShown(D, "the guess after the fifth turn");
    await box(D).fill("sixth question");
    await page.locator(D + " .composer button", { hasText: /^Send$/ }).first().click();
    await until(async () => !(await ghost(D)).on, "the guess to go with the new turn", 3000);
    await idle(D);
    ok("a new turn hides the guess");
    await ghostShown(D, "the guess after the sixth turn");

    /* ---- Ask PasClaw (the shell) ---- */
    await page.evaluate(() => openShell());
    const SH = ".win:has(.shellcomposer)";
    await until(() => page.evaluate(() => { const t = document.querySelector(".shellcomposer textarea"); return t && !t.disabled; }), "the shell's composer");
    await sendIn(SH, "shell question");
    await ghostShown(SH, "the shell's guess");
    await box(SH).focus();
    await page.keyboard.press("Tab");
    g = await ghost(SH);
    if (g.value !== GUESS || g.on) fail("Tab should put the shell's guess in its box: " + JSON.stringify(g));
    ok("Ask PasClaw shows its own guess after a turn, and Tab takes it");
    await box(SH).fill("");

    /* ---- an agent's chat (its session is agent-<name>) ---- */
    await post("/v1/agents", { name: "helper", title: "Helper", role: "You help." });
    await page.evaluate(() => openAgentChat({ name: "helper", title: "Helper" }));
    /* marked: its placeholder is the guess once one is shown */
    await until(() => page.evaluate(() => {
      const t = document.querySelector("textarea[placeholder='Send this agent a message']");
      if (t) t.id = "agent-ta";
      return !!t;
    }), "the agent's chat");
    const agBox = page.locator("#agent-ta");
    await agBox.click();
    await agBox.fill("agent question");
    await page.keyboard.press("Enter");
    /* the send queues it; a run answers it (the supervisor would, later) */
    await sleep(300);
    await post("/v1/agents/helper/run", {});
    await until(() => page.evaluate(() => {
      const m = document.querySelector("#agent-ta");
      return m.classList.contains("suggesting") && m.getAttribute("data-suggestion"); }).then(g => g === GUESS),
      "the agent chat's guess after its reply", 20000);
    ok("an agent's chat shows a guess once the agent answered what it was sent");
    await agBox.focus();
    await page.keyboard.press("ArrowRight");
    if ((await agBox.inputValue()) !== GUESS) fail("Right should take the agent chat's guess");
    await agBox.fill("");

    /* ---- turned off ---- */
    const cfg = await api("/v1/config?source=file");
    cfg.prompt_suggestions = { enabled: false };
    await api("/v1/config", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(cfg) });
    const asked = asks;
    await sendIn(D, "seventh question");
    await sleep(800);
    g = await ghost(D);
    if (g.on) fail("with prompt_suggestions off a guess was shown");
    if (asks !== asked) fail("with prompt_suggestions off the model was asked for a guess");
    ok("with prompt_suggestions.enabled off no guess is asked for or shown");
  } catch (e) {
    if (!failures) { console.log("FAIL: " + (e && e.stack || e)); failures++; }
  } finally {
    if (browser) await browser.close().catch(() => {});
    gw.kill("SIGTERM");
    provider.close();
    if (failures) console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-30).join("\n"));
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) { console.log("desktop suggest e2e: " + failures + " failure(s)"); process.exit(1); }
  console.log("desktop suggest e2e: all checks passed");
  process.exit(0);
})();
