#!/usr/bin/env node
/* Making apps from the web UI, against the real gateway.

   A fake OpenAI-compatible provider plays the model. In a project's own
   conversation (the top-level system field names the project) it answers
   the first message by calling the `project` tool with action="app" and an
   index.html -- after the test lets it go, so "Building…" can be seen; in
   an ordinary chat "APP <slug>" does the same for that project. A process
   app (python, serving a page on {port}) is set up through the gateway's
   own routes and files. Through headless Chromium:

     - New app (the empty chat's button): an inline form, not a prompt;
       Create makes the project (POST /v1/projects), opens its conversation
       desktop-<slug>, and sends the idea as the first message -- which
       reaches the model with session_context, the project named, and the
       desktop's title; the App pane says Building… while the turn runs,
       then frames the app the model wrote, live, from the feed's
       app-updated, before the turn has ended;
     - the column's own New app opens the same form, and the App pane's
       head has it too once a chat has an app;
     - an ordinary chat whose model calls `project app` gets the App pane
       when the gateway links it, and keeps it after a reload (the session
       list reports the project);
     - tool cards survive a reload: a project chat's (its transcript is the
       gateway's, so the cards come from the stored tool_calls and tool
       turns), an ordinary chat's whose last turn used a tool, and the same
       chat's after one more turn;
     - Projects lists the projects and opens one's conversation with its
       app;
     - a process app shows where it runs, its command, its declared network
       and env, and Run: Run shows the EXACT command from the gateway's 409
       and the permissions in an in-pane confirmation, Cancel runs nothing,
       Run it runs it, the run log fills, and the page it serves opens in
       the pane's frame; Stop stops it;
     - an app written as ES modules -- pasclaw.js as a module, an inline
       module importing its own ./main.js, a fetch() of its own data.json,
       then pasclaw.getJSON -- runs in the App pane and in a PasClaw
       Desktop window: the frame's origin is opaque, so all of those are
       CORS requests with Origin: null, which this token-less gateway lets
       through only under the keyed url GET /v1/apps hands the page;
     - Start automatically: on by default, the pane frames an app as it
       shows; off (remembered per app in this browser), a reload shows the
       app's name and Start and no frame, an app-updated does not start it,
       and Start does; turned back on, it is forgotten;
     - the crash guard: a "starting" record left by an earlier page for the
       app the pane is about to show makes it show Start and say why,
       instead of framing it; Start records it for this page, the record
       clears once the page has stayed up a while, and a reload after that
       frames the app by itself again;
     - phone width: the form, the pane and its Start fit, no sideways
       scroll.

   Needs node with Playwright and a Chromium; skips without them.
   APP_SHOTS=<dir> also writes screenshots there.
   usage: node webui_app_builder_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn, execFileSync } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_app_builder_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
const shots = process.env.APP_SHOTS || "";
let python = "";
try { python = execFileSync("sh", ["-c", "command -v python3"]).toString().trim(); } catch {}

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

/* ---------------------------------------------------------------- provider */
const holds = new Map();       // project -> released?   (before its project call)
const after = new Map();       // project -> released?   (before the reply that ends the turn)
const chatBodies = [];
const text = m => { const c = (m && m.content) || ""; return Array.isArray(c) ? c.map(p => p.text || "").join(" ") : c; };
const clean = t => String(t).split("\n\n[current date/time")[0].trim();
function call(id, name, args) { return { id, type: "function", function: { name, arguments: JSON.stringify(args) } }; }
function sendReply(res, stream, message, finish) {
  if (!stream) {
    const out = JSON.stringify({ id: "c", object: "chat.completion", model: "m",
      choices: [{ index: 0, finish_reason: finish, message }], usage: { prompt_tokens: 3, completion_tokens: 3 } });
    res.writeHead(200, { "content-type": "application/json", "content-length": Buffer.byteLength(out) });
    return res.end(out);
  }
  res.writeHead(200, { "content-type": "text/event-stream" });
  const frame = o => res.write("data: " + JSON.stringify(o) + "\n\n");
  if (message.tool_calls)
    frame({ choices: [{ index: 0, delta: { role: "assistant", tool_calls: message.tool_calls.map((t, i) => Object.assign({ index: i }, t)) } }] });
  else
    frame({ choices: [{ index: 0, delta: { role: "assistant", content: message.content } }] });
  frame({ choices: [{ index: 0, delta: {}, finish_reason: finish }] });
  frame({ choices: [], usage: { prompt_tokens: 3, completion_tokens: 3 } });
  res.end("data: [DONE]\n\n");
}
const appHtml = (title, body) => `<!doctype html><html><head><meta charset="utf-8"><title>${title}</title>
<style>body{font:15px system-ui,sans-serif;margin:0;padding:18px;background:#f7f4ec;color:#222}
h1{font-size:20px;margin:0 0 10px}ul{padding-left:18px}li{margin:4px 0}.bag{color:#6a5a2a;font-size:12px}</style>
</head><body><h1 id="t">${title}</h1>${body}</body></html>`;
const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    const body = JSON.parse(raw || "{}");
    const msgs = body.messages || [];
    const last = msgs[msgs.length - 1] || {};
    const system = msgs.filter(m => m.role === "system").map(text).join(" ");
    chatBodies.push(body);
    const pm = /This conversation is the PasClaw project "([a-z0-9-]+)"/.exec(system);
    if (last.role === "tool") {
      const done = () => sendReply(res, body.stream, { role: "assistant", content: "Built it -- it is open beside this chat." }, "stop");
      const key = pm && pm[1];
      if (!key || !after.has(key)) return done();
      const wait = () => { if (res.destroyed) return; if (after.get(key)) return done(); setTimeout(wait, 30); };
      return wait();
    }
    const q = clean(text(last));
    let build = "", title = "", content = "";
    if (pm) { build = pm[1]; title = "Packing list"; content = `<p class="bag">Carry-on</p><ul><li>Passport</li><li>Charger</li></ul><p>${q.slice(0, 60)}</p>`; }
    const am = /^APP ([a-z0-9-]+)$/.exec(q);
    if (am) { build = am[1]; title = "Tip calculator"; content = "<p>Bill: 42.00 · Tip 15% · <b>48.30</b></p>"; }
    if (!build) return sendReply(res, body.stream, { role: "assistant", content: "answer to " + q }, "stop");
    const go = () => sendReply(res, body.stream, { role: "assistant", content: null,
      tool_calls: [call("p" + chatBodies.length, "project", { action: "app", name: build, kind: "html", title,
        files: { "index.html": appHtml(title, content) } })] }, "tool_calls");
    if (!holds.has(build)) return go();
    const wait = () => { if (res.destroyed) return; if (holds.get(build)) return go(); setTimeout(wait, 30); };
    wait();
  });
});

function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

/* An app as a WebGPU game would be written: modules all the way down. */
const MODULE_HTML = `<!doctype html><html><head><meta charset="utf-8"><title>Module App</title></head>
<body style="font:15px system-ui,sans-serif;padding:14px"><h1 id="t">Module App</h1><p id="msg">loading</p>
<script type="module" src="pasclaw.js"></script>
<script type="module">
import { start } from "./main.js";
const msg = document.getElementById("msg");
try {
  const data = await (await fetch("data.json")).json();
  const best = await pasclaw.getJSON("best", 0);
  msg.textContent = start() + " · level " + data.level + " · best " + best;
} catch (e) { msg.textContent = "failed: " + e; }
</script></body></html>`;

/* The process app: a tiny HTTP server on the port the runner assigns. */
const SERVE_PY = `import http.server, sys
port = int(sys.argv[1])
page = b"<!doctype html><title>Proc</title><body style='font:15px sans-serif;padding:14px'><h1 id=t>process app page</h1></body>"
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header("content-type", "text/html"); self.end_headers(); self.wfile.write(page)
    def log_message(self, *a): pass
print("serving on", port, flush=True)
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
`;

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-apps-e2e-"));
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
  const post = (p, body, headers) => api(p, { method: "POST",
    headers: Object.assign({ "content-type": "application/json" }, headers || {}), body: JSON.stringify(body) });
  await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");

  /* ---- the process app ---- */
  await post("/v1/projects", { title: "Mail Sorter", name: "mail-sorter", description: "Sorts the inbox into folders" });
  const procDir = path.join(home, "workspace", "projects", "mail-sorter", "app");
  fs.mkdirSync(procDir, { recursive: true });
  fs.writeFileSync(path.join(procDir, "serve.py"), SERVE_PY);
  fs.writeFileSync(path.join(procDir, "app.json"), JSON.stringify({ name: "Mail Sorter", kind: "python", entry: "serve.py",
    run: `${python || "python3"} serve.py {port}`,
    permissions: { network: ["imap.example.com:993"], env: ["IMAP_PASSWORD"] } }));
  const procInfo = await api("/v1/apps/mail-sorter");
  if (procInfo.servable || !procInfo.runnable) throw new Error("the process app: " + JSON.stringify(procInfo));

  const browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, colorScheme: "dark" });
  const page = await ctx.newPage();
  /* Any error but the one thrown on purpose into the App pane's app. */
  page.on("pageerror", e => { if (!/probe from the App pane/.test(e.message)) fail("page error: " + e.message); });
  let dialogs = 0;
  page.on("dialog", d => { dialogs++; d.dismiss(); });
  const button = async () => (await page.textContent("#b")).trim();
  const colOpen = () => page.evaluate(() => !document.querySelector("#rc-col").classList.contains("collapsed"));
  const appFrame = slug => page.frames().find(f => f.url().includes("/apps/" + slug + "/"));
  /* After the transcript's entrance fade has settled. */
  const shot = async (name, pg) => { if (shots) { await sleep(450); await (pg || page).screenshot({ path: path.join(shots, name + ".png") }); } };
  const light = async (pg, on) => pg.evaluate(v => {
    document.documentElement.classList.toggle("lite", v); document.documentElement.style.colorScheme = v ? "light" : "";
  }, on);
  if (shots) fs.mkdirSync(shots, { recursive: true });
  /* A reload long after the app on screen started. By then the crash
     guard's record is gone (it clears once the page has stayed up 8 s after
     the frame loaded), so a check that reloads at once drops it first
     rather than waiting; the guard itself is tested on its own below. */
  const reloadLater = async pg => {
    await pg.evaluate(() => localStorage.removeItem("pasclaw.rc.starting"));
    await pg.reload(); await pg.waitForSelector("#m");
  };

  try {
    await page.goto(base + "/");
    await page.waitForSelector("#m");
    await until(() => page.locator("#chat-empty").isVisible(), "the empty chat");
    /* Tool cards folded, as a reader usually has them. */
    if (await page.evaluate(() => document.querySelector("#tools-toggle").classList.contains("on"))) await page.click("#tools-toggle");

    /* ---- New app, from the empty chat ---- */
    check(await page.locator("#empty-new-app").isVisible() && await page.locator("#empty-projects").isVisible(),
      "the empty chat offers New app and Projects", "the empty chat has no New app / Projects");
    await page.click("#empty-new-app");
    await until(() => page.locator("#newapp-sheet").isVisible(), "the New app form");
    check(await page.evaluate(() => !!document.querySelector("#chat-empty #newapp-sheet")) && dialogs === 0,
      "New app is an inline form in the empty chat, not a prompt", "the form is not inline in the empty chat");
    await page.click("#newapp-go");
    check(/name/i.test(await page.textContent("#newapp-err")), "an empty name is refused in the form",
      "no error for an empty name: " + await page.textContent("#newapp-err"));
    holds.set("packing-list", false);
    after.set("packing-list", false);
    await page.fill("#newapp-name", "Packing List");
    await page.fill("#newapp-idea", "A checklist for trips, grouped by bag");
    if (shots) { await shot("app-new-dark"); await light(page, true); await shot("app-new-light"); await light(page, false); }
    const before = chatBodies.length;
    await page.click("#newapp-go");
    await until(async () => (await page.evaluate(() => activeSessionId)) === "desktop-packing-list", "the project's conversation");
    ok("Create made the project and opened its conversation, desktop-packing-list");
    const proj = await api("/v1/apps/packing-list");
    check(proj && proj.exists === false, "the project exists, with no app yet", "GET /v1/apps/packing-list: " + JSON.stringify(proj));
    await until(async () => chatBodies.length > before, "the idea to reach the model");
    const first = chatBodies.slice(before).find(b => (b.messages || []).some(m => clean(text(m)) === "A checklist for trips, grouped by bag"));
    check(!!first, "the idea is sent as the first message", "the idea did not reach the model");
    await until(() => page.locator("#rc-app-empty").isVisible(), "Building…");
    check(/Building/.test(await page.textContent("#rc-app-empty")) && await colOpen(),
      "the column opens on the App pane, which says Building… while the agent works",
      "the App pane while building: " + await page.textContent("#rc-app-empty"));
    if (shots) await shot("app-building-dark");
    holds.set("packing-list", true);
    await until(() => page.locator("#rc-app-wrap iframe").count(), "the app frame", 15000);
    await until(async () => { const f = appFrame("packing-list"); return f && /Packing list/.test(await f.textContent("#t")); }, "the app's page");
    check((await button()) !== "Send", "the App pane frames the app the model wrote with `project app`, live -- before the turn has ended",
      "the app showed only after the turn ended");
    after.set("packing-list", true);
    await until(async () => (await button()) === "Send", "the turn to end");
    const sent = await page.evaluate(() => document.querySelector("#rc-app-wrap iframe").getAttribute("sandbox"));
    check(sent === "allow-scripts allow-forms allow-pointer-lock", "the frame keeps the desktop's sandbox", "frame sandbox: " + sent);
    /* What the app throws goes to the gateway through this page (the frame
       has no bearer), for the agent building it (PasClaw.Apps.Errors). */
    await appFrame("packing-list").evaluate(() => { setTimeout(() => { throw new Error("probe from the App pane"); }, 0); });
    let thrown = false;
    await until(async () => (thrown = ((await api("/v1/apps/packing-list/errors")).errors || [])
                  .some(e => /probe from the App pane/.test(e.message))), "the App pane's error").catch(() => {});
    check(thrown, "an error thrown in the App pane's app reaches the gateway through the page",
          "the App pane's error never arrived: " + JSON.stringify(await api("/v1/apps/packing-list/errors")));
    const lst = await api("/v1/sessions");
    const srow = (lst.sessions || []).find(s => s.id === "desktop-packing-list");
    check(srow && srow.title === "Desktop: packing-list" && srow.project === "packing-list",
      "the conversation is filed like the desktop's, and reports its project", "the session row: " + JSON.stringify(srow));
    /* The second turn goes the desktop's way too: just the new message. */
    const b2 = chatBodies.length;
    await page.fill("#m", "make the bags collapsible"); await page.press("#m", "Enter");
    await until(async () => chatBodies.length > b2 && (await button()) === "Send", "the second turn");
    const users = (chatBodies[b2].messages || []).filter(m => m.role === "user").map(m => clean(text(m)));
    check(users.includes("make the bags collapsible") && users.includes("A checklist for trips, grouped by bag"),
      "a later turn sends only the new message; the server supplies the rest (session_context)",
      "the second request's user turns: " + JSON.stringify(users));
    if (shots) {
      await shot("app-built-dark");
      await light(page, true); await sleep(150); await shot("app-built-light"); await light(page, false);
      await page.locator("#rc-pane-app").screenshot({ path: path.join(shots, "app-pane.png") });
    }

    /* Regenerate and Edit in a project conversation: the gateway holds the
       transcript, so the turn says what it replaces (session_rewind) and the
       model sees the question once -- not the old answer and then the
       question again. */
    const clickAction = label => page.evaluate(l => {
      const bs = [...document.querySelectorAll("#log .msg-actions button")].filter(x => x.textContent === l);
      bs[bs.length - 1].click();
    }, label);
    const said = (b, role, t) => (b.messages || []).filter(m => m.role === role && clean(text(m)) === t).length;
    const b3 = chatBodies.length;
    await clickAction("regenerate");
    await until(async () => chatBodies.length > b3 && (await button()) === "Send", "the regenerated turn");
    check(said(chatBodies[b3], "user", "make the bags collapsible") === 1 &&
          said(chatBodies[b3], "assistant", "Built it -- it is open beside this chat.") === 1,
      "Regenerate in a project chat: the model sees the question once, and not the answer it replaces",
      "the regenerated request: " + JSON.stringify((chatBodies[b3].messages || []).map(m => [m.role, clean(text(m))])));
    const b4 = chatBodies.length;
    await clickAction("edit");
    await page.fill("#m", "make the bags collapsible, heaviest first"); await page.press("#m", "Enter");
    await until(async () => chatBodies.length > b4 && (await button()) === "Send", "the edited turn");
    check(said(chatBodies[b4], "user", "make the bags collapsible") === 0 &&
          said(chatBodies[b4], "user", "make the bags collapsible, heaviest first") === 1 &&
          said(chatBodies[b4], "user", "A checklist for trips, grouped by bag") === 1,
      "Edit in a project chat: the edited question replaces the old one on the gateway too",
      "the edited request: " + JSON.stringify((chatBodies[b4].messages || []).map(m => [m.role, clean(text(m))])));
    /* An edit whose request never reaches the gateway, then Retry: the
       gateway still holds the question the edit replaces, so the retried
       turn must still replace it -- worked out again at the send, not lost
       with the failed request. */
    await page.route("**/v1/chat/completions", r => r.abort(), { times: 1 });
    await clickAction("edit");
    await page.fill("#m", "make the bags collapsible, lightest first"); await page.press("#m", "Enter");
    await until(async () => (await page.evaluate(() => activeTurns.some(t => t.role === "e"))) && (await button()) === "Send",
      "the edit's request to fail");
    const b5 = chatBodies.length;
    await clickAction("retry");
    await until(async () => chatBodies.length > b5 && (await button()) === "Send", "the retried turn");
    check(said(chatBodies[b5], "user", "make the bags collapsible, heaviest first") === 0 &&
          said(chatBodies[b5], "user", "make the bags collapsible, lightest first") === 1 &&
          said(chatBodies[b5], "user", "A checklist for trips, grouped by bag") === 1,
      "an edit whose request failed, retried: it still replaces the old question on the gateway",
      "the retried request: " + JSON.stringify((chatBodies[b5].messages || []).map(m => [m.role, clean(text(m))])));
    /* The rule itself, for what the browser cannot easily stage. */
    const rw = await page.evaluate(() => [
      rcRewindFor(["a"], ["a", "b", "c"]),          // Regenerate an earlier exchange, later turns on the gateway
      rcRewindFor(["a", "b", "c"], ["b", "c", "x"]), // the gateway's copy compacted at the front
      rcRewindFor(["a", "b"], ["a", "b"]),           // nothing replaced
      rcRewindFor([], ["a", "b"]),                   // the first question edited
      rcRewindFor(["q"], ["z", "y"]),                // the two disagree: cut nothing
    ]);
    check(JSON.stringify(rw) === JSON.stringify([{ from: "b", count: 2 }, { from: "x", count: 1 }, null, { from: "a", count: 2 }, null]),
      "the rewind rule: an earlier exchange, a compacted front, nothing to replace, the first question, a disagreement",
      "rcRewindFor: " + JSON.stringify(rw));
    /* Rebuilding cards from a stored transcript whose call ids repeat (as
       Gemini's made-up ones do, per response): each call gets the result
       that answered its own batch -- not the last one with that id. */
    const cards = await page.evaluate(() => {
      const call = (id, args) => ({ id, name: "fs_read", args });
      const msgs = [
        { role: "user", content: "read a" },
        { role: "assistant", content: "", tool_calls: [call("gemini_call_fs_read_0", '{"path":"a.txt"}')] },
        { role: "tool", tool_call_id: "gemini_call_fs_read_0", content: "contents of A" },
        { role: "assistant", content: "A read" },
        { role: "user", content: "read b" },
        { role: "assistant", content: "", tool_calls: [call("gemini_call_fs_read_0", '{"path":"b.txt"}')] },
        { role: "tool", tool_call_id: "gemini_call_fs_read_0", content: "ERROR: no such file b.txt" },
        { role: "assistant", content: "B failed" },
        { role: "user", content: "read c and d" },
        { role: "assistant", content: "", tool_calls: [call("dup", "c"), call("dup", "d")] },
        { role: "tool", tool_call_id: "dup", content: "C" },
        { role: "tool", tool_call_id: "dup", content: "D" },
        { role: "assistant", content: "done" },
      ];
      return turnsFromRecord(msgs, null).filter(t => t.role === "a")
        .map(t => (t.tools || []).map(d => d.result !== undefined ? d.result : "ERR:" + d.err));
    });
    check(JSON.stringify(cards) === JSON.stringify([["contents of A"], ["ERR:no such file b.txt"], ["C", "D"]]),
      "rebuilt cards: a call id repeated across responses (Gemini's), or within one, keeps each call's own result",
      "the cards' results: " + JSON.stringify(cards));

    /* ---- New app in the column, and in the App pane's head ---- */
    check(await page.locator("#rc-app-new").isVisible() && !(await page.locator("#rc-new-app").isVisible()),
      "with an app showing, New app sits in the App pane's head (the column's own steps aside)",
      "New app buttons: pane " + await page.locator("#rc-app-new").isVisible() + ", column " + await page.locator("#rc-new-app").isVisible());
    await page.click("#rc-app-new");
    await sleep(50);
    check(await page.evaluate(() => !!document.querySelector("#rc-col #newapp-sheet:not([hidden])")),
      "the App pane's New app opens the form in the column", "the form did not open in the column");
    await page.keyboard.press("Escape");
    check(!(await page.locator("#newapp-sheet").isVisible()), "Escape puts it away", "the form stayed open after Escape");

    /* ---- an ordinary chat that builds an app gets the pane ---- */
    await page.click("#session-new");
    await until(() => page.evaluate(() => document.querySelector("#rc-pane-app").hidden), "a plain chat without the App pane");
    check(await page.locator("#rc-new-app").isVisible(), "a plain chat's column has New app in its head",
      "no New app in the column's head for a plain chat");
    await page.fill("#m", "APP tip-calc"); await page.press("#m", "Enter");
    await until(() => page.evaluate(() => !document.querySelector("#rc-pane-app").hidden), "the App pane for the ordinary chat");
    await until(async () => { const f = appFrame("tip-calc"); return f && /Tip calculator/.test(await f.textContent("#t")); }, "the tip-calc app");
    ok("an ordinary chat whose model calls `project app` gets the App pane, with the app");
    await until(async () => (await button()) === "Send", "the turn to end");
    const plainId = await page.evaluate(() => activeSessionId);
    check(/^\d{8}T/.test(plainId || ""), "it is an ordinary chat id (" + plainId + "), not desktop-<slug>", "the chat id: " + plainId);
    /* The chat list held back on this reload, so the project chat below is
       opened before it arrives: the page's default (the newest chat, the one
       just used) must not take over when it does. */
    await page.route("**/v1/sessions", async r => { await sleep(800); r.continue().catch(() => {}); });
    await reloadLater(page);

    /* ---- tool cards after a reload ----
       A project chat's transcript is the gateway's (session_context): the
       tool work is stored as assistant tool_calls and tool turns, and the
       cards are rebuilt from that record -- the same title, the full args
       and result as the body, one reply per question. */
    /* A card's parts (tool-view.js): each a label, and the text as it came
       in its Raw, so the args are read there whatever the drawing. */
    const cardsNow = () => page.evaluate(() => [...document.querySelectorAll("#log details.tool-card")].map(d => ({
      call: d.querySelector(".tc-call").textContent,
      parts: [...d.querySelectorAll(".tv-sec")].map(s => ({ label: s.querySelector(".tc-h").textContent,
                                                           raw: s.querySelector(".tv-raw").textContent })) })));
    const projectCard = (c, slug) => {
      if (c.call !== "project(app " + slug + ")" || !c.parts.length || c.parts[0].label !== "args") return false;
      let a = null;
      try { a = JSON.parse(c.parts[0].raw); } catch {}
      const res = c.parts.find(p => p.label === "result");
      return !!a && a.action === "app" && a.name === slug && !!res && res.raw.trim() !== "";
    };
    await page.evaluate(id => activateSession(id), "desktop-packing-list");
    await sleep(1200);
    await page.unroute("**/v1/sessions");
    check(await page.evaluate(() => activeSessionId) === "desktop-packing-list",
      "a chat opened while the chat list is still loading stays open when the list arrives",
      "the newest chat took over: " + await page.evaluate(() => activeSessionId));
    await until(async () => (await cardsNow()).length >= 2, "the project chat's tool cards after a reload", 6000).catch(() => {});
    const pcards = await cardsNow();
    const pturns = await page.evaluate(() => activeTurns.map(t => t.role).join(""));
    check(pcards.length === 2 && pcards.every(c => projectCard(c, "packing-list")) && pturns === "uaua",
      "after a reload a project chat keeps its tool cards: project(app packing-list), with its args and result, one reply per question",
      "the project chat after a reload: turns " + pturns + ", cards " + JSON.stringify(pcards).slice(0, 400));

    await page.evaluate(id => activateSession(id), plainId);
    if (!(await colOpen())) await page.click("#rc-toggle");
    await until(async () => { const f = appFrame("tip-calc"); return f && /Tip calculator/.test(await f.textContent("#t")); }, "the app after a reload")
      .then(() => ok("after a reload the chat still shows its app (the session list reports the link)"), e => fail(e.message));
    /* An ordinary chat whose last turn used a tool: the gateway stored that
       turn as structure too. And after one more turn, which resends it as
       plain history, the card keeps its body from the saved tool_details. */
    const plainCards = async what => {
      await until(async () => (await cardsNow()).length >= 1, what, 6000).catch(() => {});
      const c = await cardsNow();
      return c.length === 1 && projectCard(c[0], "tip-calc") ? "" : JSON.stringify(c).slice(0, 300);
    };
    let bad = await plainCards("the ordinary chat's tool card after a reload");
    check(!bad, "an ordinary chat keeps its tool card after a reload, when the tool turn was its last",
      "the ordinary chat's cards after a reload: " + bad);
    await page.fill("#m", "thanks"); await page.press("#m", "Enter");
    await until(async () => (await page.evaluate(() => activeTurns.length)) === 4 && (await button()) === "Send", "the reply to thanks");
    await reloadLater(page);
    await page.evaluate(id => activateSession(id), plainId);
    bad = await plainCards("the ordinary chat's tool card after another turn and a reload");
    check(!bad, "and after another turn and a reload", "the ordinary chat's cards after another turn: " + bad);
    if (!(await colOpen())) await page.click("#rc-toggle");
    await until(async () => { const f = appFrame("tip-calc"); return f && /Tip calculator/.test(await f.textContent("#t")); }, "the app again");

    /* ---- Projects ---- */
    await page.click("#rc-app-projects");
    await until(() => page.locator("#projects-list .rc-proj").count(), "the project list");
    const names = await page.locator("#projects-list .rc-proj .t b").allTextContents();
    check(["Packing list", "Tip calculator", "Mail Sorter"].every(n => names.some(x => x.toLowerCase() === n.toLowerCase())),
      "Projects lists the projects (" + names.join(", ") + ")", "the picker lists " + JSON.stringify(names));
    if (shots) await shot("app-projects-dark");
    await page.locator("#projects-list .rc-proj", { hasText: "Mail Sorter" }).click();
    await until(async () => (await page.evaluate(() => activeSessionId)) === "desktop-mail-sorter", "the project's conversation");
    ok("a project opens its conversation, desktop-mail-sorter");

    /* ---- a process app ---- */
    await until(() => page.locator("#rc-app-proc").isVisible(), "the process app panel");
    const facts = await page.textContent("#rc-app-proc");
    check(/Runs as a process on the PasClaw host/.test(facts) && /imap\.example\.com:993/.test(facts) &&
          /IMAP_PASSWORD/.test(facts) && /app\/\.env/.test(facts) && /serve\.py <port>/.test(facts),
      "the pane says where it runs, its declared network and env, and its command",
      "the process panel: " + facts.slice(0, 300));
    check(!/PasClaw Desktop/.test(facts), "and does not send you to PasClaw Desktop", "the panel mentions PasClaw Desktop");
    const runBtn = page.locator('#rc-app-proc [data-act="run"]');
    check(await runBtn.isVisible() && await runBtn.isEnabled(), "Run is offered", "no Run button");
    await runBtn.click();
    await until(() => page.locator('#rc-app-proc [data-f="confirm"]').isVisible(), "the run confirmation");
    const conf = await page.textContent('#rc-app-proc [data-f="confirm"]');
    const planned = (procInfo.run_command || "").trim();
    check(dialogs === 0 && conf.includes(planned) && /<port>/.test(conf) && /imap\.example\.com:993/.test(conf) &&
          /directly on that machine/.test(conf),
      "Run asks in the pane, showing the exact command from the 409 and the declared network",
      "the confirmation: " + conf + " (planned " + planned + ", dialogs " + dialogs + ")");
    if (shots) await shot("app-process-confirm-dark");
    await page.click('#rc-app-proc [data-ans="no"]');
    await sleep(400);
    check((await api("/v1/apps/mail-sorter")).run_state !== "running", "Cancel runs nothing", "Cancel ran the app");
    /* Run it. The runner hands out ports from 8700 up, free ones only, but
       another test's app may take the same port a moment later: when ours
       could not listen and exited, it is run again (on the next port). */
    const procFrame = () => page.frames().find(f => /^http:\/\/127\.0\.0\.1:87\d\d\//.test(f.url()));
    let served = false, runs = 0;
    for (; runs < 3 && !served; runs++) {
      await until(() => runBtn.isEnabled(), "Run to be offered", 10000);
      await runBtn.click();
      await until(() => page.locator('#rc-app-proc [data-ans="yes"]').isVisible(), "the confirmation again");
      await page.click('#rc-app-proc [data-ans="yes"]');
      await until(async () => ["running", "exited", "failed"].includes((await api("/v1/apps/mail-sorter")).run_state),
        "the app to start", 10000);
      try {
        await until(async () => { const f = procFrame(); return f && /process app page/.test(await f.textContent("#t")); },
          "the served page in the pane", 15000);
        served = true;
      } catch {
        if ((await api("/v1/apps/mail-sorter")).run_state === "running") break;
      }
    }
    check(served, "Run it runs it, and the page it serves opens in the pane's frame" + (runs > 1 ? " (run " + runs + ")" : ""),
      "the served page never showed in the pane: " + JSON.stringify(await api("/v1/apps/mail-sorter")));
    const pf = await page.evaluate(() => {
      const f = document.querySelector('#rc-app-proc [data-f="wrap"] iframe');
      return f ? { sandbox: f.getAttribute("sandbox"), tab: document.querySelector('#rc-app-proc [data-f="tab"]').href } : null;
    });
    check(pf && pf.sandbox === null && /^http:\/\/127\.0\.0\.1:87\d\d\/$/.test(pf.tab),
      "a server the user chose to run is not framed as an app; Open in a new tab links it", "the run frame: " + JSON.stringify(pf));
    await until(async () => /serving on/.test(await page.textContent('#rc-app-proc [data-f="log"]')), "the run log", 8000)
      .then(() => ok("the run log fills"), e => fail(e.message));
    check(/running · port 87\d\d/.test(await page.textContent('#rc-app-proc [data-f="state"]')),
      "the state line reads running, with its port", "the state line: " + await page.textContent('#rc-app-proc [data-f="state"]'));
    if (shots) {
      await shot("app-process-dark");
      await light(page, true); await sleep(150); await shot("app-process-light"); await light(page, false);
    }
    await page.click('#rc-app-proc [data-act="stop"]');
    await until(async () => (await api("/v1/apps/mail-sorter")).run_state !== "running", "the app to stop", 8000)
      .then(() => ok("Stop stops it"), e => fail(e.message));
    /* Polling stops when the pane is not on screen. */
    await page.click("#rc-close");
    const polls = await page.evaluate(() => !!rc.procTimer);
    check(!polls, "the run panel stops polling when the column closes", "the run panel still polls with the column closed");

    /* ---- an app written as ES modules ---- */
    await post("/v1/projects", { title: "Module App", name: "module-app" });
    const modDir = path.join(home, "workspace", "projects", "module-app", "app");
    fs.mkdirSync(modDir, { recursive: true });
    fs.writeFileSync(path.join(modDir, "index.html"), MODULE_HTML);
    fs.writeFileSync(path.join(modDir, "main.js"), 'export function start() { return "module ran"; }\n');
    fs.writeFileSync(path.join(modDir, "data.json"), JSON.stringify({ level: 3 }));
    fs.writeFileSync(path.join(modDir, "app.json"), JSON.stringify({ name: "Module App", kind: "html", entry: "index.html" }));
    await api("/v1/apps/module-app/state/best", { method: "PUT", body: "42" });
    const modInfo = await api("/v1/apps/module-app");
    check(/^\/apps\/module-app\/~[0-9a-f]{32}\/$/.test(modInfo.url || ""),
      "GET /v1/apps hands the page the app's keyed url (" + modInfo.url + ")", "the module app's url: " + JSON.stringify(modInfo));
    const modText = async pg => {
      const f = pg.frames().find(x => x.url().includes("/apps/module-app/"));
      return f ? await f.textContent("#msg") : "(no frame)";
    };
    const modWant = "module ran · level 3 · best 42";
    await page.evaluate(() => rcOpenProject("module-app"));
    await until(async () => (await modText(page)) === modWant, "the module app in the App pane", 10000)
      .then(() => ok("a module app runs in the App pane: its module SDK, an import of ./main.js and a fetch of " +
                     "its own data.json load, and the SDK answers"),
            async e => fail(e.message + " -- #msg: " + await modText(page).catch(() => "?")));
    const modSrc = await page.getAttribute("#rc-app-wrap iframe", "src");
    check(modSrc.startsWith(modInfo.url + "?"), "the pane frames it from that keyed url", "the frame's src: " + modSrc);
    if (shots) await shot("app-module-dark");
    const desk = await ctx.newPage();
    desk.on("pageerror", e => fail("desktop page error: " + e.message));
    desk.on("dialog", d => d.dismiss());
    await desk.goto(base + "/desktop");
    await until(() => desk.evaluate(() => typeof openApp === "function"), "the desktop");
    await desk.evaluate(() => openApp("module-app"));
    await until(async () => (await modText(desk)) === modWant, "the module app in a desktop window", 10000)
      .then(() => ok("and in a PasClaw Desktop window"),
            async e => fail(e.message + " -- #msg: " + await modText(desk).catch(() => "?")));
    await desk.close();

    /* ---- Start automatically, and the crash guard ----
       The pane frames an app as soon as it shows -- unless Start
       automatically is off for that app (remembered in this browser), or
       the app was starting when the last page stopped: a heavy app (a WebGPU
       game) can take the tab down, and starting it again on every load
       keeps it down. Then the pane shows the app's name and Start. */
    const startCard = pg => pg.evaluate(() => {
      const c = document.querySelector("#rc-app-start");
      return c.hidden ? null : { name: c.querySelector("b").textContent, why: c.querySelector("span").textContent,
        frames: document.querySelectorAll("#rc-app-wrap iframe").length,
        reload: document.querySelector("#rc-app-reload").disabled, auto: document.querySelector("#rc-app-autostart").checked };
    });
    const packingUp = pg => async () => { const f = pg.frames().find(x => x.url().includes("/apps/packing-list/"));
      return f && /Packing list/.test(await f.textContent("#t")); };
    const autoMap = pg => pg.evaluate(() => JSON.parse(localStorage.getItem("pasclaw.rc.autostart") || "{}"));
    await page.evaluate(() => rcOpenProject("packing-list"));
    await until(packingUp(page), "the packing list, started as the pane showed it");
    check(await page.locator("#rc-app-auto").isVisible() && await page.isChecked("#rc-app-autostart"),
      "the App pane has Start automatically, on by default, and frames the app at once", "no Start automatically switch, or it is off");
    await page.click('#rc-app-auto label');
    check((await autoMap(page))["packing-list"] === false, "turned off, it is remembered for this app",
      "the switch stored " + JSON.stringify(await autoMap(page)));
    await reloadLater(page);
    await page.evaluate(id => activateSession(id), "desktop-packing-list");
    if (!(await colOpen())) await page.click("#rc-toggle");
    await until(async () => !!(await startCard(page)), "Start, with Start automatically off", 8000).catch(() => {});
    await sleep(600);
    let sc = await startCard(page);
    check(sc && sc.frames === 0 && /Packing list/i.test(sc.name) && !sc.why && sc.reload && !sc.auto && !appFrame("packing-list"),
      "with Start automatically off, after a reload the pane shows the app's name and Start -- no frame -- and the switch is still off",
      "the pane with Start automatically off: " + JSON.stringify(sc) + ", frame " + !!appFrame("packing-list"));
    /* The agent changes the app: a live reload applies to a started frame only. */
    await page.fill("#m", "add a sun hat"); await page.press("#m", "Enter");
    await sleep(150);
    await until(async () => (await button()) === "Send", "the turn that changes the app");
    await sleep(900);
    sc = await startCard(page);
    check(sc && sc.frames === 0 && !appFrame("packing-list"), "an app-updated while it is not started does not start it",
      "after the agent changed the app: " + JSON.stringify(sc));
    await page.click("#rc-app-start-go");
    await until(packingUp(page), "the app after Start", 8000)
      .then(() => ok("Start frames it"), e => fail(e.message));
    check(!(await startCard(page)) && !(await page.evaluate(() => document.querySelector("#rc-app-reload").disabled)),
      "and Reload works again once it is started", "after Start: " + JSON.stringify(await startCard(page)));
    await page.click('#rc-app-auto label');
    check(!("packing-list" in await autoMap(page)), "turned back on, the app starts by itself again",
      "the switch stored " + JSON.stringify(await autoMap(page)));

    /* The crash guard: a "starting" record left by a page that died (or was
       reloaded) while the app was starting. */
    const gp = await ctx.newPage();
    gp.on("pageerror", e => fail("guard page error: " + e.message));
    await gp.addInitScript(() => {
      if (window !== window.top) return;   // not in the app's sandboxed frame
      if (sessionStorage.getItem("seeded")) return;
      sessionStorage.setItem("seeded", "1");
      localStorage.setItem("pasclaw.rc.starting", JSON.stringify({ project: "packing-list", at: Date.now() - 2000, page: "an-earlier-page" }));
    });
    await gp.goto(base + "/"); await gp.waitForSelector("#m");
    await gp.evaluate(id => activateSession(id), "desktop-packing-list");
    if (!(await gp.evaluate(() => !document.querySelector("#rc-col").classList.contains("collapsed")))) await gp.click("#rc-toggle");
    await until(async () => !!(await startCard(gp)), "Start, after a page that stopped while the app was starting", 8000).catch(() => {});
    await sleep(600);
    sc = await startCard(gp);
    check(sc && sc.frames === 0 && /was starting when the page last stopped\. Start it again\?/.test(sc.why) && sc.auto &&
          !gp.frames().some(x => x.url().includes("/apps/packing-list/")),
      "a stale starting record: the pane does not start the app, it shows Start and says why",
      "the pane after a stale record: " + JSON.stringify(sc));
    if (shots) { await sleep(300); await gp.screenshot({ path: path.join(shots, "app-start-dark.png") }); }
    await gp.click("#rc-app-start-go");
    await until(packingUp(gp), "the app after Start", 8000);
    const rec = await gp.evaluate(() => JSON.parse(localStorage.getItem("pasclaw.rc.starting") || "null"));
    check(rec && rec.project === "packing-list" && rec.page !== "an-earlier-page",
      "Start records the app as starting, for this page", "the record after Start: " + JSON.stringify(rec));
    await until(() => gp.evaluate(() => !localStorage.getItem("pasclaw.rc.starting")), "the record to clear", 14000)
      .then(() => ok("once the page has stayed up a while after the app loaded, the record is cleared"), e => fail(e.message));
    await gp.reload(); await gp.waitForSelector("#m");
    await gp.evaluate(id => activateSession(id), "desktop-packing-list");
    await until(packingUp(gp), "the app after a later reload", 8000)
      .then(async () => check(!(await startCard(gp)), "and a reload after that starts the app by itself again", "Start is shown after a later reload"),
            e => fail(e.message));
    await gp.close();

    /* ---- phone ---- */
    const phone = await browser.newContext({ viewport: { width: 390, height: 844 }, colorScheme: "dark", isMobile: true, hasTouch: true });
    const pp = await phone.newPage();
    pp.on("pageerror", e => fail("phone page error: " + e.message));
    /* This phone's last page stopped while the packing list was starting. */
    await pp.addInitScript(() => {
      if (window !== window.top) return;   // not in the app's sandboxed frame
      if (sessionStorage.getItem("seeded")) return;
      sessionStorage.setItem("seeded", "1");
      localStorage.setItem("pasclaw.rc.starting", JSON.stringify({ project: "packing-list", at: Date.now(), page: "an-earlier-page" }));
    });
    await pp.goto(base + "/");
    await pp.waitForSelector("#m");
    await pp.click("#session-new").catch(() => pp.evaluate(() => newSession()));
    await pp.evaluate(() => newSession());
    await until(() => pp.locator("#empty-new-app").isVisible(), "the phone's empty chat");
    await pp.click("#empty-new-app");
    await until(() => pp.locator("#newapp-sheet").isVisible(), "the phone's form");
    await pp.fill("#newapp-name", "Habit tracker");
    await pp.fill("#newapp-idea", "Tick off habits each day and see streaks");
    const sx = await pp.evaluate(() => document.documentElement.scrollWidth - innerWidth);
    check(sx <= 0, "on a phone the form fits, with no sideways scroll", "phone sideways scroll " + sx);
    if (shots) { await shot("app-new-phone-dark", pp); await light(pp, true); await shot("app-new-phone-light", pp); await light(pp, false); }
    await pp.evaluate(id => activateSession(id), "desktop-packing-list");
    await pp.click("#rc-toggle");
    await until(async () => !!(await startCard(pp)), "Start in the phone's drawer", 8000).catch(() => {});
    const psc = await startCard(pp), pssx = await pp.evaluate(() => document.documentElement.scrollWidth - innerWidth);
    check(psc && psc.frames === 0 && /was starting/.test(psc.why) && pssx <= 0,
      "on a phone the crash guard's Start fits the drawer, with no sideways scroll",
      "the phone's pane: " + JSON.stringify(psc) + ", sideways scroll " + pssx);
    if (shots) await shot("app-start-phone-dark", pp);
    await pp.click("#rc-app-start-go");
    await until(async () => { const f = pp.frames().find(x => x.url().includes("/apps/packing-list/")); return f && /Packing list/.test(await f.textContent("#t")); },
      "the phone's app pane", 8000).catch(e => fail(e.message));
    const psx = await pp.evaluate(() => document.documentElement.scrollWidth - innerWidth);
    check(psx <= 0, "on a phone the App pane is in the drawer, with no sideways scroll", "phone sideways scroll " + psx);
    if (shots) { await shot("app-built-phone-dark", pp); await light(pp, true); await sleep(150); await shot("app-built-phone-light", pp); }
    await phone.close();
  } catch (e) {
    fail(e.message);
  } finally {
    try { await fetch(base + "/v1/apps/mail-sorter/stop", { method: "POST" }); } catch {}
    await browser.close();
    gw.kill();
    provider.close();
    for (const h of holds.keys()) holds.set(h, true);
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) {
    console.log("--- gateway log (tail) ---\n" + gwLog.split("\n").slice(-30).join("\n"));
    console.log("webui app builder e2e: " + failures + " failure(s)");
    process.exit(1);
  }
  console.log("webui app builder e2e: all checks passed");
  process.exit(0);
})();
