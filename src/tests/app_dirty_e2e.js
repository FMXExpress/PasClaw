#!/usr/bin/env node
/* Unsaved work in an app that is not in a frame, against the real gateway.

   The web desktop frames its apps, and the app SDK tells the frame's parent
   when there is unsaved work in the app, so a rebuild does not reload over
   it. The FMX desktop shows an app in a window of its own -- the page is
   the top level, there is no parent to tell -- so the SDK tells the gateway
   instead (PUT /v1/apps/<p>/dirty), which passes it on to the desktops as
   an app-dirty event.

   Set up in a temporary PASCLAW_HOME: "notes-probe", an html app with an
   input and a Save button that persists through pasclaw.set. Reading the
   desktop event stream, through headless Chromium with the app as the top
   level page (as a native app window shows it):

     - loading the app says nothing: a fresh page has no unsaved work;
     - typing into it sends app-dirty, dirty:true, for that project;
     - typing more sends nothing more (one change of state, one event);
     - saving through pasclaw.set sends app-dirty, dirty:false.

   Needs node with Playwright and a Chromium; skips without them.
   usage: node app_dirty_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: app_dirty_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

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

/* A provider that only says "ok": nothing here chats, but the gateway
   wants one configured. */
const provider = http.createServer((req, res) => {
  req.resume();
  req.on("end", () => {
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

const APP_HTML = `<!doctype html><html><head><meta charset="utf-8"><title>Notes probe</title>
<script src="pasclaw.js"></script></head>
<body style="font:14px sans-serif;padding:12px">
<input id="note" placeholder="a note"> <button id="save">Save</button> <span id="said"></span>
<script>
document.getElementById("save").addEventListener("click", function () {
  pasclaw.set("note", document.getElementById("note").value)
    .then(function () { document.getElementById("said").textContent = "saved"; });
});
</script></body></html>`;

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-app-dirty-e2e-"));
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
  let browser = null, events = null;
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");

    const made = await api("/v1/projects", { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ title: "Notes Probe", name: "notes-probe" }) });
    if (made.name !== "notes-probe") throw new Error("project slug: " + made.name);
    const appDir = path.join(home, "workspace", "projects", "notes-probe", "app");
    fs.mkdirSync(appDir, { recursive: true });
    fs.writeFileSync(path.join(appDir, "app.json"), JSON.stringify({ name: "Notes Probe", kind: "html", entry: "index.html" }));
    fs.writeFileSync(path.join(appDir, "index.html"), APP_HTML);
    const app = await api("/v1/apps/notes-probe");
    if (!app.exists || !app.servable || !app.url) throw new Error("the app is not servable: " + JSON.stringify(app));

    /* The desktop event stream, read as a passive watcher. */
    const seen = [];
    events = new AbortController();
    const stream = await fetch(base + "/v1/desktop/events?passive=1", { signal: events.signal });
    (async () => {
      const reader = stream.body.getReader();
      const dec = new TextDecoder();
      let buf = "";
      try {
        for (;;) {
          const { value, done } = await reader.read();
          if (done) break;
          buf += dec.decode(value, { stream: true });
          let i;
          while ((i = buf.indexOf("\n\n")) >= 0) {
            const chunk = buf.slice(0, i); buf = buf.slice(i + 2);
            const data = chunk.split("\n").filter(l => l.startsWith("data: ")).map(l => l.slice(6)).join("");
            try { const ev = JSON.parse(data); if (ev.type === "app-dirty") seen.push(ev); } catch {}
          }
        }
      } catch {}
    })();
    await sleep(300);

    browser = await chromium.launch();
    const page = await (await browser.newContext()).newPage();
    page.on("pageerror", e => fail("app page error: " + e.message));
    const url = app.url.startsWith("http") ? app.url : base + app.url;
    await page.goto(url);
    await until(() => page.evaluate(() => !!window.pasclaw), "the SDK in the app");
    check(await page.evaluate(() => window.parent === window),
          "the app is the top level page, as a native app window shows it",
          "the app is in a frame");
    await sleep(600);
    check(seen.length === 0, "a fresh page reports no unsaved work",
          "a fresh page sent " + JSON.stringify(seen));

    await page.fill("#note", "buy milk");
    await until(() => seen.length >= 1, "app-dirty after typing", 5000).catch(e => fail(e.message));
    check(seen[0] && seen[0].project === "notes-probe" && seen[0].dirty === true,
          "typing sends app-dirty, dirty:true, for the project",
          "after typing: " + JSON.stringify(seen));

    await page.type("#note", " and eggs");
    await sleep(600);
    check(seen.length === 1, "typing more sends nothing more",
          "more typing sent " + JSON.stringify(seen.slice(1)));

    await page.click("#save");
    await until(() => page.evaluate(() => document.getElementById("said").textContent === "saved"), "the save");
    await until(() => seen.length >= 2, "app-dirty after saving", 5000).catch(e => fail(e.message));
    check(seen[1] && seen[1].project === "notes-probe" && seen[1].dirty === false,
          "saving through pasclaw.set sends dirty:false",
          "after saving: " + JSON.stringify(seen));
    const st = await api("/v1/apps/notes-probe/state/note");
    check(st.value === "buy milk and eggs", "and the note was saved", "saved state: " + JSON.stringify(st));
  } catch (e) {
    fail(e.message);
  } finally {
    if (events) events.abort();
    if (browser) await browser.close().catch(() => {});
    gw.kill();
    provider.close();
  }
  if (failures) { console.log(gwLog.split("\n").slice(-40).join("\n")); console.log("app_dirty_e2e: " + failures + " failure(s)"); process.exit(1); }
  console.log("app_dirty_e2e: OK");
  process.exit(0);
})();
