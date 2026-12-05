#!/usr/bin/env node
/* What a running app throws reaches the agent building it, against the real
   gateway in headless Chromium (PasClaw.Apps.Errors).

   An html app breaks in its window, and the model fixing it never saw how:
   it got "the keys don't work" and the source, while the window threw
   "this.hud.triggerPainFlash is not a function" at game.js:901. The app SDK
   now reports such errors -- a framed app through the page it sits in, a
   standalone one (the FMX desktop's app windows) to the gateway directly --
   and a project chat's turn carries them in its prompt.

   Set up in a temporary PASCLAW_HOME: "err-probe", an html app whose page
   does NOT include pasclaw.js (the gateway adds it) and whose module script
   throws on demand. Checked:

     - standalone, as a native app window shows it: an uncaught TypeError
       arrives with its file and line, made relative ("app.js", line 2);
       25 repeats of another arrive as ONE error counted 25 times; a
       console.error and a rejected promise arrive with their kinds;
     - framed in the web desktop (/desktop?open=err-probe): reopening is a
       new load, so the standalone load's errors are gone, and the frame's
       own error arrives through the desktop page (the frame has no bearer);
     - a project chat turn (session desktop-err-probe) carries the errors in
       the system prompt the model gets; an ordinary chat's does not;
     - the page was served with the SDK added, and the frame is sandboxed
       with allow-pointer-lock (a game asks for the mouse);
     - a page in a folder (views/details.html) gets its SDK beside it and
       reports its errors named from the app's root (views/list.js).

   Needs node with Playwright and a Chromium; skips without them.
   usage: node app_errors_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: app_errors_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }

let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(50); }
  throw new Error("timed out waiting for " + what);
}
function check(cond, good, bad) { if (cond) ok(good); else fail(bad); return !!cond; }

/* A provider that says "ok" and keeps the system prompt of every request. */
const systems = [];
const provider = http.createServer((req, res) => {
  let body = "";
  req.on("data", d => body += d);
  req.on("end", () => {
    try {
      const j = JSON.parse(body);
      const sys = (j.messages || []).filter(m => m.role === "system").map(m => String(m.content)).join("\n");
      systems.push(sys);
    } catch {}
    const out = JSON.stringify({ id: "c", object: "chat.completion", model: "m",
      choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content: "ok" } }],
      usage: { prompt_tokens: 1, completion_tokens: 1 } });
    res.writeHead(200, { "content-type": "application/json", "content-length": Buffer.byteLength(out) });
    res.end(out);
  });
});
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

/* No pasclaw.js: the gateway adds it. */
const APP_HTML = `<!doctype html><html><head><meta charset="utf-8"><title>Err probe</title></head>
<body style="font:14px sans-serif;padding:12px">
<button id="boom">Boom</button> <button id="spam">Spam</button>
<button id="log">Log</button> <button id="reject">Reject</button>
<script type="module" src="app.js"></script></body></html>`;
/* Line numbers matter: the checks name them. */
const APP_JS = [
  'const hud = {};',
  'document.getElementById("boom").addEventListener("click", () => { hud.triggerPainFlash(); });',
  'let spam = 0;',
  'setInterval(() => { if (spam > 0) { spam--; hud.spin(); } }, 10);',
  'document.getElementById("spam").addEventListener("click", () => { spam = 25; });',
  'document.getElementById("log").addEventListener("click", () => { console.error("level data is bad:", { level: 3 }); });',
  'document.getElementById("reject").addEventListener("click", () => { Promise.reject(new Error("no level 9")); });',
  '',
].join("\n");

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-app-errors-e2e-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", context_window: 64000,
    gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  const api = async (p, opts) => {
    const r = await fetch(base + p, opts);
    const j = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(p + ": http " + r.status + " " + JSON.stringify(j));
    return j;
  };
  const errors = () => api("/v1/apps/err-probe/errors");
  const find = (list, pred) => (list.errors || []).find(pred);
  let browser = null;
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    const made = await api("/v1/projects", { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ title: "Err Probe", name: "err-probe" }) });
    if (made.name !== "err-probe") throw new Error("project slug: " + made.name);
    const appDir = path.join(home, "workspace", "projects", "err-probe", "app");
    fs.mkdirSync(appDir, { recursive: true });
    fs.writeFileSync(path.join(appDir, "app.json"), JSON.stringify({ name: "Err Probe", kind: "html", entry: "index.html" }));
    fs.writeFileSync(path.join(appDir, "index.html"), APP_HTML);
    fs.writeFileSync(path.join(appDir, "app.js"), APP_JS);
    /* A page in a folder, without the SDK either: its tag is views/pasclaw.js. */
    fs.mkdirSync(path.join(appDir, "views"), { recursive: true });
    fs.writeFileSync(path.join(appDir, "views", "details.html"),
      '<!doctype html><html><head><title>Details</title></head><body>' +
      '<button id="boom2">Boom</button><script type="module" src="list.js"></script></body></html>');
    fs.writeFileSync(path.join(appDir, "views", "list.js"),
      'const list = {};\ndocument.getElementById("boom2").addEventListener("click", () => { list.render(); });\n');
    const app = await api("/v1/apps/err-probe");
    if (!app.exists || !app.servable || !app.url) throw new Error("the app is not servable: " + JSON.stringify(app));
    const served = await (await fetch(base + "/apps/err-probe/index.html")).text();
    check(/<head><script src="pasclaw.js"><\/script>/.test(served),
          "a page without the SDK is served with it, first in <head>",
          "the SDK was not added: " + served.slice(0, 160));

    browser = await chromium.launch();

    /* --- standalone: the FMX desktop's app window --- */
    const page = await (await browser.newContext()).newPage();
    const url = app.url.startsWith("http") ? app.url : base + app.url;
    await page.goto(url);
    await until(() => page.evaluate(() => !!window.pasclaw), "the SDK in the app");
    await until(async () => (await errors()).run !== "", "the load to be announced");
    const run1 = (await errors()).run;
    check((await errors()).errors.length === 0, "a fresh load has thrown nothing", "errors before any click");
    await page.click("#boom");
    let e;
    await until(async () => (e = find(await errors(), x => /triggerPainFlash/.test(x.message))), "the TypeError");
    check(e.kind === "error" && e.source === "app.js" && e.line === 2,
          "an uncaught TypeError arrives with its file and line, made relative (app.js:2)",
          "the TypeError arrived as " + JSON.stringify(e));
    check(/hud\.triggerPainFlash is not a function/.test(e.message) && /app\.js:2/.test(e.stack) && !/http/.test(e.stack),
          "with its stack, paths relative too", "message/stack: " + JSON.stringify(e));
    await page.click("#spam");
    await until(async () => { const x = find(await errors(), y => /hud\.spin/.test(y.message)); return x && x.count >= 25; },
                "25 repeats counted", 8000).catch(() => {});
    const spin = find(await errors(), y => /hud\.spin/.test(y.message));
    check(spin && spin.count === 25 && spin.line === 4 &&
          (await errors()).errors.filter(y => /hud\.spin/.test(y.message)).length === 1,
          "25 repeats of an error are one error counted 25 times",
          "repeats arrived as " + JSON.stringify((await errors()).errors.filter(y => /hud\.spin/.test(y.message))));
    await page.click("#log");
    await page.click("#reject");
    await until(async () => find(await errors(), x => x.kind === "rejection"), "the rejection").catch(() => {});
    const con = find(await errors(), x => x.kind === "console");
    const rej = find(await errors(), x => x.kind === "rejection");
    check(con && /level data is bad: \{"level":3\}/.test(con.message), "a console.error arrives, its object as JSON",
          "console: " + JSON.stringify(con));
    check(rej && rej.message === "Error: no level 9", "a rejected promise arrives with its error",
          "rejection: " + JSON.stringify(rej));

    /* --- the agent's side: a project chat's turn gets them --- */
    const turn = session => api("/v1/chat/completions", {
      method: "POST",
      headers: { "content-type": "application/json", "x-pasclaw-session": session },
      body: JSON.stringify({ messages: [{ role: "user", content: "the keys don't work" }],
                             session_context: true, system: "You build the app." }) });
    const before = systems.length;
    await turn("desktop-err-probe");
    const sys = systems.slice(before).join("\n");
    check(/## The app's runtime errors/.test(sys) && /hud\.triggerPainFlash is not a function\s+-- app\.js:2/.test(sys),
          "a project chat's turn carries the app's errors in its system prompt",
          "no errors in the project chat's prompt: " + sys.slice(-600));
    check(/\(25 times\)/.test(sys), "with how often each happened", "no count in the prompt");
    const before2 = systems.length;
    await turn("chat-unrelated");
    check(!/runtime errors/.test(systems.slice(before2).join("\n")),
          "an ordinary chat's prompt does not", "an ordinary chat got the app's errors");
    await page.close();

    /* --- framed, in the web desktop --- */
    const desk = await (await browser.newContext()).newPage();
    await desk.goto(base + "/desktop?open=err-probe");
    let frame = null;
    await until(async () => {
      for (const f of desk.frames()) {
        if (f === desk.mainFrame()) continue;
        if (await f.evaluate(() => !!document.getElementById("boom") && !!window.pasclaw).catch(() => false)) { frame = f; return true; }
      }
      return false;
    }, "the app's frame in the desktop");
    const sandbox = await (await frame.frameElement()).getAttribute("sandbox");
    check(sandbox === "allow-scripts allow-forms allow-pointer-lock",
          "the desktop frames the app with allow-pointer-lock", "frame sandbox: " + sandbox);
    await until(async () => (await errors()).run !== run1, "the framed load to be announced");
    check((await errors()).errors.length === 0, "reopening is a new load: the old load's errors are gone",
          "old errors survived the reload: " + JSON.stringify((await errors()).errors.map(x => x.message)));
    await frame.click("#boom");
    await until(async () => find(await errors(), x => /triggerPainFlash/.test(x.message)),
                "the framed app's error, through the desktop page").catch(() => {});
    const fe = find(await errors(), x => /triggerPainFlash/.test(x.message));
    check(fe && fe.source === "app.js" && fe.line === 2,
          "a framed app's error arrives through the desktop page (the frame has no bearer)",
          "framed error: " + JSON.stringify(fe));
    await desk.close();

    /* --- a page in a folder: its SDK is served beside it, and paths are
       the app's, not the folder's --- */
    const sub = await (await browser.newContext()).newPage();
    await sub.goto(base + "/apps/err-probe/views/details.html");
    await until(() => sub.evaluate(() => !!window.pasclaw), "the SDK in a page in a folder");
    await sub.click("#boom2");
    await until(async () => find(await errors(), x => /list\.render/.test(x.message)), "the folder page's error")
      .catch(() => {});
    const ne = find(await errors(), x => /list\.render/.test(x.message));
    check(ne && ne.source === "views/list.js" && ne.line === 2,
          "a page in a folder reports too, its file named from the app's root (views/list.js:2)",
          "the folder page's error: " + JSON.stringify(ne));
  } catch (e) {
    fail(e.message);
  } finally {
    if (browser) await browser.close().catch(() => {});
    gw.kill();
    provider.close();
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) {
    console.log("--- gateway log (tail) ---\n" + gwLog.slice(-3000));
    console.log(`app errors e2e: ${failures} failure(s)`);
    process.exit(1);
  }
  console.log("app errors e2e: all checks passed");
  process.exit(0);
})();
