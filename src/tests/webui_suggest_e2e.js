#!/usr/bin/env node
/* The web UI's next-prompt guess, against the real gateway.

   A fake OpenAI-compatible provider in this script answers chat turns, and
   answers a suggestion request (one carrying the suggestion marker) with a
   guess. Through headless Chromium:

     - when a turn ends, the empty composer shows the guess grey, as its
       placeholder;
     - Enter with the box empty sends nothing, and the guess stays;
     - Up recalls the last message, as before, not the guess;
     - typing hides the guess, and it stays hidden when the box is emptied
       again; the gateway counts it as not taken;
     - Tab puts the guess in the box, and so does Right; the gateway counts
       them as taken (/v1/stats prompt_suggestions);
     - a new chat hides it;
     - with prompt_suggestions.enabled off, no guess is shown.

   usage: node webui_suggest_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_suggest_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }

const FAKE_PORT = 18763, GW_PORT = 18764;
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
    const body = JSON.parse(raw || "{}");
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
    const q = text(last.content).split("\n\n[current date/time")[0].trim();
    const content = "answer to " + q;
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
  await new Promise(r => provider.listen(FAKE_PORT, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-suggest-e2e-"));
  const ws = path.join(home, "ws");
  fs.mkdirSync(ws);
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${FAKE_PORT}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" },
    sandbox: { workspace: ws }, gateway: { port: GW_PORT, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(GW_PORT), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_PROFILE: "" }),
                     stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${GW_PORT}`;
  let browser;
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    browser = await chromium.launch();
    const page = await (await browser.newContext({ viewport: { width: 1280, height: 860 } })).newPage();
    page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
    page.on("dialog", d => d.dismiss());
    const button = async () => (await page.textContent("#b")).trim();
    const send = async q => {
      await page.fill("#m", q); await page.press("#m", "Enter");
      await sleep(150);
      await until(async () => (await button()) === "Send", "the reply to " + q);
    };
    const ghost = () => page.evaluate(() => {
      const m = document.querySelector("#m");
      return { on: m.classList.contains("suggesting"), ph: m.placeholder, value: m.value,
               data: m.getAttribute("data-suggestion") || "" };
    });
    const ghostShown = async what => {
      await until(async () => { const g = await ghost(); return g.on && g.ph === GUESS && g.data === GUESS; }, what);
    };
    const stats = async () => (await (await fetch(base + "/v1/stats")).json()).prompt_suggestions;

    await page.goto(base + "/");
    await page.waitForSelector("#m");
    const plainPh = (await ghost()).ph;

    /* ---- after a turn: the guess, grey, in the empty box ---- */
    await send("first question");
    await ghostShown("the guess after the first turn");
    if ((await ghost()).value !== "") fail("the guess must not be put in the box by itself");
    ok("after a turn the empty composer shows the guess as its placeholder");

    /* ---- Enter on the empty box sends nothing ---- */
    const before = turns;
    await page.focus("#m");
    await page.keyboard.press("Enter");
    await sleep(800);
    if (turns !== before) fail("Enter on an empty box sent something (" + (turns - before) + " turn(s))");
    if ((await button()) !== "Send") fail("Enter on an empty box started a turn");
    const g1 = await ghost();
    if (g1.value !== "" || !g1.on) fail("Enter on an empty box changed the composer: " + JSON.stringify(g1));
    ok("Enter with the box empty sends nothing and keeps the guess");

    /* ---- Up is history ---- */
    await page.keyboard.press("ArrowUp");
    const g2 = await ghost();
    if (g2.value !== "first question") fail("Up should recall the last message, got " + JSON.stringify(g2.value));
    if (g2.on) fail("the guess should be gone once Up recalled a message");
    await page.fill("#m", "");
    ok("Up recalls the last message, not the guess");

    /* ---- typing hides it ---- */
    await send("second question");
    await ghostShown("the guess after the second turn");
    await page.focus("#m");
    await page.keyboard.type("x");
    let g = await ghost();
    if (g.on || g.ph !== plainPh) fail("typing should hide the guess: " + JSON.stringify(g));
    await page.keyboard.press("Backspace");
    await sleep(300);
    g = await ghost();
    if (g.on || g.value !== "" || g.ph !== plainPh) fail("an emptied box should not bring the guess back: " + JSON.stringify(g));
    ok("typing hides the guess, and emptying the box does not bring it back");

    /* ---- Tab and Right take it ---- */
    await send("third question");
    await ghostShown("the guess after the third turn");
    await page.focus("#m");
    await page.keyboard.press("Tab");
    g = await ghost();
    if (g.value !== GUESS || g.on) fail("Tab should put the guess in the box: " + JSON.stringify(g));
    if (!(await page.evaluate(() => document.activeElement && document.activeElement.id === "m")))
      fail("Tab moved the focus out of the composer");
    await page.fill("#m", "");
    await send("fourth question");
    await ghostShown("the guess after the fourth turn");
    await page.focus("#m");
    await page.keyboard.press("ArrowRight");
    g = await ghost();
    if (g.value !== GUESS) fail("Right at the end of an empty box should take the guess: " + JSON.stringify(g));
    await until(async () => { const s = await stats(); return s && s.accepted === 2 && s.ignored >= 1; },
                "the gateway to count two taken and one not");
    const s = await stats();
    ok("Tab and Right put the guess in the box; /v1/stats counts " + JSON.stringify({ requested: s.requested, made: s.made, accepted: s.accepted, ignored: s.ignored }));

    /* ---- a new chat hides it ---- */
    await page.fill("#m", "");
    await send("fifth question");
    await ghostShown("the guess after the fifth turn");
    await page.click("#session-new");
    await sleep(200);
    g = await ghost();
    if (g.on || g.ph === GUESS) fail("a new chat should hide the guess: " + JSON.stringify(g));
    ok("a new chat hides the guess");

    /* ---- turned off ---- */
    const cfg = await (await fetch(base + "/v1/config?source=file")).json();
    cfg.prompt_suggestions = { enabled: false };
    const put = await fetch(base + "/v1/config", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(cfg) });
    if (!put.ok) fail("PUT /v1/config answered " + put.status);
    const asked = asks;
    await send("sixth question");
    await sleep(800);
    g = await ghost();
    if (g.on) fail("with prompt_suggestions off a guess was shown");
    if (asks !== asked) fail("with prompt_suggestions off the model was asked for a guess");
    ok("with prompt_suggestions.enabled off no guess is asked for or shown");
  } catch (e) {
    if (!failures) { console.log("FAIL: " + (e && e.stack || e)); failures++; }
  } finally {
    if (browser) await browser.close();
    gw.kill("SIGTERM");
    provider.close();
    if (failures) console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-30).join("\n"));
    else fs.rmSync(home, { recursive: true, force: true });
  }
  if (failures) { console.log(failures + " failure(s)"); process.exit(1); }
  console.log("webui_suggest_e2e: all checks passed");
  process.exit(0);
})();
