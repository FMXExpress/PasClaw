#!/usr/bin/env node
/* The desktop screenshots: a lived-in demo workspace, made from nothing.

     node docs/screenshots/desktop/capture.js            # seed, capture the web desktop, stop
     node docs/screenshots/desktop/capture.js serve      # seed, then stay up for the FMX Desktop
     node docs/screenshots/desktop/capture.js reshoot    # retake the pictures that need no new turn, against a `serve`

   One command does all of it: it starts the scripted model (model.js), writes
   a fresh PASCLAW_HOME, starts `pasclaw gateway` against it, and drives
   /desktop in headless Chromium the way a person would -- typing each request
   into the chat and letting the agent answer. The agent's replies and tool
   calls are playbook.json, played back by model.js; the tools are real, so
   the apps on the desktop were written by PasClaw's own `project` tool, the
   team's board by its `task` tool. No model is called and no key is needed.

   Options (all optional):
     --bin <path>     the pasclaw binary            (build/pasclaw)
     --home <dir>     the demo PASCLAW_HOME, wiped  (<tmp>/pasclaw-desktop-demo)
     --port <n>       the gateway's port            (32180; the model takes n+1)
     --showcase <dir> where the README's images go  (docs/screenshots)
     --full <dir>     where the fuller set goes     (screenshots/desktop)
     --only <a,b>     capture only these shots (by name)

   The File Manager's address bar shows the home's path, so use one you do
   not mind in a picture.

   `serve` seeds the same workspace, leaves the hero layout saved on the
   gateway, and waits: point the FMX Desktop at it (PASCLAW_GATEWAY) and it
   opens on the same projects, conversations and board. Ctrl+C stops it.

   Needs node with Playwright and a Chromium (PASCLAW_SHOT_CHROME=/path/to/chrome
   for a browser Playwright did not install). */
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn, spawnSync } = require("child_process");
const { createModel } = require("./model.js");

const HERE = __dirname;
const ROOT = path.resolve(HERE, "..", "..", "..");
const args = process.argv.slice(2);
const opt = (name, dflt) => { const i = args.indexOf("--" + name); return i >= 0 && args[i + 1] ? args[i + 1] : dflt; };
const MODE = args[0] && !args[0].startsWith("--") ? args[0] : "shoot";
const BIN = path.resolve(opt("bin", path.join(ROOT, "build", "pasclaw")));
const HOME = path.resolve(opt("home", path.join(os.tmpdir(), "pasclaw-desktop-demo")));
const PORT = parseInt(opt("port", "32180"), 10);
const SHOWCASE = path.resolve(opt("showcase", path.join(ROOT, "docs", "screenshots")));
const FULL = path.resolve(opt("full", path.join(ROOT, "screenshots", "desktop")));
const ONLY = opt("only", "").split(",").filter(Boolean);
const BASE = "http://127.0.0.1:" + PORT;
const VIEW = { width: 1440, height: 900 };

const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 30000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { const v = await fn(); if (v) return v; } catch {} await sleep(100); }
  throw new Error("timed out waiting for " + what);
}
async function http(method, url, body) {
  const r = await fetch(BASE + url, { method, headers: { "content-type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body) });
  const text = await r.text();
  if (!r.ok) throw new Error(method + " " + url + " -> " + r.status + " " + text.slice(0, 200));
  try { return JSON.parse(text); } catch { return text; }
}

/* ---- the demo workspace: what is on disk before the gateway starts ---- */

const FILES = {
  "trips/lisbon/itinerary.md": `# A week in Lisbon

12 to 18 May, two travellers, an apartment in Alfama.

| Day | Plan |
|---|---|
| Mon | Land at noon, tram cards, dinner by the river |
| Tue | Market lunch, the tile museum |
| Wed | Day trip to Sintra: the 9:10 train from Rossio |
| Thu | A slow day. Seafood dinner at eight |
| Fri | Groceries, then the fado evening |
| Sat | Ferry across the river, beach lunch, the oceanarium |
| Sun | Last breakfast, taxi to the airport at 14:00 |

## Still to book

- The Sintra palace tickets (timed entry)
- A table for Thursday
`,
  "trips/lisbon/packing.md": "# Packing\n\nThe team is building this as an app: see the Packing List project.\n\n- Walking shoes, rain jacket, swimwear\n- Passports, boarding passes, chargers, plug adapter\n",
  "trips/lisbon/receipts.csv": fs.readFileSync(path.join(HERE, "seed", "lisbon-receipts.csv"), "utf8"),
  "trips/ideas.md": "# Next trips\n\n- A long weekend in Porto by train\n- The coast path in September\n",
  "memory/MEMORY.md": "# Memory\n\n- The Lisbon week is 12 to 18 May, two travellers, budget 2,400 euros.\n- Apps for the family should work with the keyboard alone.\n",
  "memory/notes/Lisbon ideas.md": "Things people recommended:\n\n- The viewpoint above Alfama at sunset\n- Custard tarts from the bakery by the tram stop\n- The Sunday flea market\n",
  "memory/notes/Gift list.md": "- Tiles for the kitchen shelf\n- Tinned fish for the neighbours\n- Postcards\n",
  "memory/notes/House jobs.md": "- Water the plants before we leave\n- Leave a key with next door\n",
};

function writeHome() {
  /* Only ever wipe a directory this script made. */
  const mark = path.join(HOME, ".pasclaw-desktop-demo");
  if (fs.existsSync(HOME) && fs.readdirSync(HOME).length && !fs.existsSync(mark))
    throw new Error(HOME + " exists and is not a demo home of this script; pass --home <an empty or new directory>");
  fs.rmSync(HOME, { recursive: true, force: true });
  fs.mkdirSync(path.join(HOME, "workspace"), { recursive: true });
  fs.writeFileSync(mark, "made by docs/screenshots/desktop/capture.js\n");
  fs.writeFileSync(path.join(HOME, "config.json"), JSON.stringify({
    providers: [{ name: "local", kind: "openai", api_base: "http://127.0.0.1:" + (PORT + 1) + "/v1",
                  api_key: "none", model: "demo-model" }],
    default_provider: "local", default_model: "demo-model",
    auto_router: { enabled: false }, subagents_enabled: false, memory_distill_enabled: false,
    onboarding: { done: true },
  }, null, 2));
  for (const rel of Object.keys(FILES)) {
    const p = path.join(HOME, "workspace", rel);
    fs.mkdirSync(path.dirname(p), { recursive: true });
    fs.writeFileSync(p, FILES[rel]);
  }
}

/* ---- the page ---- */

let chromium;
function launch() {
  try { ({ chromium } = require("playwright")); }
  catch { throw new Error("needs Playwright: require('playwright') failed"); }
  const exe = process.env.PASCLAW_SHOT_CHROME;
  return chromium.launch(exe ? { executablePath: exe } : {});
}

const errors = [];
async function openDesktop(browser, o = {}) {
  const ctx = await browser.newContext({ viewport: o.viewport || VIEW, deviceScaleFactor: 2,
    colorScheme: o.scheme || "dark" });
  const page = await ctx.newPage();
  page.on("pageerror", e => errors.push(e.message));
  page.on("dialog", d => d.accept(o.answer || "").catch(() => {}));
  if (o.style) await page.addInitScript(s => { try { localStorage.setItem("pasclaw.desktop.style.v2", s); } catch {} }, o.style);
  await page.goto(BASE + "/desktop" + (o.query || ""));
  await page.waitForFunction(() => typeof S !== "undefined" && S.projects && document.querySelector("#clock").textContent);
  await sleep(600);
  return page;
}

/* A fixed clock in the pictures, so two runs differ by nothing but it. */
const freezeClock = page => page.evaluate(() => { document.querySelector("#clock").textContent = "10:24"; });

/* Put a window where the scene wants it: {key, x, y, w, h}. */
async function place(page, key, x, y, w, h) {
  await page.evaluate(([key, x, y, w, h]) => {
    const win = WINS.get(key);
    if (!win) throw new Error("no window " + key + " (have: " + [...WINS.keys()].join(", ") + ")");
    Object.assign(win.node.style, { left: x + "px", top: y + "px", width: w + "px", height: h + "px" });
    focusWindow(win);
  }, [key, x, y, w, h]);
}
const closeAll = page => page.evaluate(() => { [...WINS.values()].forEach(w => closeWindow(w)); });
const run = (page, js) => page.evaluate(js);

/* Type into a chat and send, as a person does. `root` is the chat's home:
   the dock's project pane or an app window's side pane. */
async function say(page, root, text, o = {}) {
  const box = page.locator(root + " .composer textarea").first();
  await box.click();
  await box.fill(text);
  await page.locator(root + " .composer button", { hasText: /^Send$/ }).first().click();
  if (o.noWait) return;
  await turnDone(page, root);
}
async function turnDone(page, root) {
  await sleep(300);
  await until(() => page.locator(root + " .composer button", { hasText: /^Send$/ }).count(), "the turn to finish", 60000);
  await sleep(500);
}

async function shot(page, name, dir) {
  if (ONLY.length && !ONLY.includes(name)) return;
  await freezeClock(page);
  await sleep(250);
  fs.mkdirSync(dir, { recursive: true });
  const file = path.join(dir, name + ".png");
  await page.screenshot({ path: file });
  /* A 2x capture is 600-700 KB as it comes; pngquant, where installed, brings
     it to about a third with no visible change. Without it the file stays. */
  spawnSync("pngquant", ["--quality", "92-100", "--speed", "1", "--strip", "--force", "--output", file, file], { stdio: "ignore" });
  console.log("  shot " + path.relative(ROOT, path.join(dir, name + ".png")));
}

module.exports = { opt, sleep, until, http, place, closeAll, run, say, turnDone, shot, openDesktop, freezeClock,
                   BASE, HOME, SHOWCASE, FULL, VIEW, ROOT };

/* ---- main ---- */

async function reshoot() {
  const browser = await launch();
  try { await require("./scenes.js").gallery(browser); }
  finally { await browser.close(); }
  if (errors.length) { console.log("FAIL: the page logged JavaScript errors:\n  " + errors.join("\n  ")); process.exit(1); }
}

async function main() {
  if (MODE === "reshoot") return reshoot();
  if (!fs.existsSync(BIN)) throw new Error("no pasclaw binary at " + BIN + " (make all, or --bin)");
  writeHome();
  const model = createModel();
  await new Promise(r => model.server.listen(PORT + 1, "127.0.0.1", r));
  const env = Object.assign({}, process.env, { PASCLAW_HOME: HOME, NO_COLOR: "1" });
  delete env.PASCLAW_PROFILE; delete env.PASCLAW_WORKSPACE;
  const log = fs.openSync(path.join(HOME, "gateway.log"), "a");
  const gw = spawn(BIN, ["gateway", "--port", String(PORT), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: path.join(HOME, "workspace"), env, stdio: ["ignore", log, log] });
  let code = 0, browser;
  const stop = () => { try { gw.kill(); } catch {} try { model.server.close(); } catch {} };
  process.on("SIGINT", () => { stop(); process.exit(130); });
  process.on("SIGTERM", () => { stop(); process.exit(143); });
  try {
    await until(async () => (await fetch(BASE + "/v1/health")).ok, "the gateway on " + BASE);
    browser = await launch();
    const scenes = require("./scenes.js");
    console.log((MODE === "serve" ? "seeding " : "seeding and capturing from ") + HOME);
    const page = await scenes.story({ browser, model, take: MODE !== "serve" });
    if (MODE === "serve") {
      await scenes.restingLayout(page);
      await browser.close(); browser = null;
      console.log("\nThe demo workspace is up at " + BASE + " (no token).");
      console.log("FMX Desktop:  set PASCLAW_GATEWAY=" + BASE + "  and start PasclawDesktop.exe");
      console.log("Ctrl+C stops the gateway and the scripted model.");
      await new Promise(() => {});
    }
    if (errors.length) { console.log("FAIL: the page logged JavaScript errors:\n  " + errors.join("\n  ")); code = 1; }
  } catch (e) {
    console.log("FAIL: " + (e.stack || e.message));
    /* what the page looked like when it went wrong */
    if (browser) for (const ctx of browser.contexts()) for (const pg of ctx.pages())
      await pg.screenshot({ path: path.join(HOME, "failed.png") }).catch(() => {});
    code = 1;
  } finally {
    if (browser) await browser.close().catch(() => {});
    stop();
  }
  process.exit(code);
}

if (require.main === module) main();
