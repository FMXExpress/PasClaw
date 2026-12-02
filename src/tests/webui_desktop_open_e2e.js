#!/usr/bin/env node
/* "Open in a window", from the web UI's App pane to the desktop, against
   the real gateway.

   Without a separate apps origin the App pane's "Open in a window" link
   goes to the desktop (/desktop). It used to be a bare /desktop, so the
   desktop opened and the app did not: nothing said which one. Now the
   link names the project, /desktop?open=<project>, and the desktop opens
   that project's app once it has loaded.

   Set up through the gateway's own routes, in a temporary PASCLAW_HOME:
   "demo-app" (an html app that writes a marker), "runner" (a python
   process app), "plain" (a project with no app), and a second workspace
   holding "elsewhere". Through headless Chromium:

     - the web UI's Projects opens demo-app's conversation, whose App pane's
       link is /desktop?open=demo-app;
     - following it opens the desktop in a new tab with demo-app's window
       on it (the app's frame, from /apps/demo-app/, running), with no
       dialog; ?open= is gone from the address, the window is in the saved
       layout, and a reload shows it once (from the layout), not twice;
     - /desktop?open=runner opens the process app's Run window;
     - /desktop?open=nope says there is no such project in this workspace,
       naming it; /desktop?open=elsewhere (a project of the other
       workspace) says the same and points at Switch Workspace;
     - /desktop?open=plain says the project has no app yet, and its button
       opens the project's conversation in the dock.

   Needs node with Playwright and a Chromium; skips without them.
   usage: node webui_desktop_open_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_desktop_open_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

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

const APP_HTML = `<!doctype html><html><head><meta charset="utf-8"><title>Demo</title></head>
<body style="font:14px sans-serif;padding:12px"><h1 id="out">demo app is running</h1></body></html>`;

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-desktop-open-e2e-"));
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
  const post = (p, body) => api(p, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
  await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");

  /* ---- the projects ---- */
  const appDir = slug => path.join(home, "workspace", "projects", slug, "app");
  const made = await post("/v1/projects", { title: "Demo App", name: "demo-app" });
  if (made.name !== "demo-app") throw new Error("project slug: " + made.name);
  if (!fs.existsSync(path.dirname(appDir("demo-app")))) throw new Error("the project directory is not under " + path.join(home, "workspace", "projects"));
  fs.mkdirSync(appDir("demo-app"), { recursive: true });
  fs.writeFileSync(path.join(appDir("demo-app"), "app.json"), JSON.stringify({ name: "Demo App", kind: "html", entry: "index.html" }));
  fs.writeFileSync(path.join(appDir("demo-app"), "index.html"), APP_HTML);
  const demo = await api("/v1/apps/demo-app");
  if (!demo.exists || !demo.servable) throw new Error("the demo app is not servable: " + JSON.stringify(demo));

  await post("/v1/projects", { title: "Runner", name: "runner" });
  fs.mkdirSync(appDir("runner"), { recursive: true });
  fs.writeFileSync(path.join(appDir("runner"), "main.py"), "print('hi')\n");
  fs.writeFileSync(path.join(appDir("runner"), "app.json"), JSON.stringify({ name: "Runner", kind: "python", entry: "main.py",
    run: "python3 main.py" }));
  const runner = await api("/v1/apps/runner");
  if (!runner.exists || runner.servable) throw new Error("the process app: " + JSON.stringify(runner));

  await post("/v1/projects", { title: "Plain", name: "plain" });
  const plain = await api("/v1/apps/plain");
  if (plain.exists) throw new Error("plain has an app: " + JSON.stringify(plain));

  /* A second workspace with a project of its own; then back. */
  const wsBefore = await api("/v1/workspaces");
  const home1 = wsBefore.active;
  const home1Label = ((wsBefore.workspaces || []).find(w => w.name === home1) || {}).label || home1;
  const other = await post("/v1/workspaces", { label: "Other" });
  await post("/v1/workspaces/activate", { name: other.name });
  await post("/v1/projects", { title: "Elsewhere", name: "elsewhere" });
  await post("/v1/workspaces/activate", { name: home1 });
  if ((await api("/v1/workspaces")).active !== home1) throw new Error("could not switch back to " + home1);
  await api("/v1/apps/demo-app");

  const browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 860 }, colorScheme: "dark" });
  let dialogs = [];
  const watch = (pg, name) => {
    pg.on("pageerror", e => fail(name + " page error: " + e.message));
    pg.on("dialog", d => { dialogs.push(name + ": " + d.message()); d.dismiss().catch(() => {}); });
  };
  const page = await ctx.newPage();
  watch(page, "web UI");

  /* The desktop page's own view of itself. */
  const desk = pg => pg.evaluate(() => {
    const wins = [...WINS.entries()].map(([k, w]) => {
      const f = w.body.querySelector("iframe.app");
      return { key: k, title: w.title, text: w.body.textContent, frame: f ? f.getAttribute("src") : "" };
    });
    return { url: location.pathname + location.search, wins };
  });
  const loaded = pg => until(() => pg.evaluate(() => typeof S === "object" && !!S.projectNames && S.projectNames.length > 0),
                             "the desktop to load its projects");
  const note = async pg => {
    await until(() => pg.evaluate(() => WINS.has("open-link")), "the desktop's note", 8000);
    return pg.evaluate(() => WINS.get("open-link").body.textContent);
  };

  try {
    /* ---- the web UI's link ---- */
    await page.goto(base + "/");
    await page.waitForSelector("#m");
    await until(() => page.locator("#empty-projects").isVisible(), "the empty chat's Projects");
    await page.click("#empty-projects");
    await until(() => page.locator('#projects-list .rc-proj[data-p="demo-app"]').count(), "demo-app in Projects");
    await page.click('#projects-list .rc-proj[data-p="demo-app"]');
    await until(async () => (await page.evaluate(() => activeSessionId)) === "desktop-demo-app", "demo-app's conversation");
    await until(async () => (await page.getAttribute("#rc-app-open", "href")) !== "/desktop" &&
                            await page.locator("#rc-app-open").isVisible(), "the App pane's link", 8000).catch(() => {});
    const href = await page.getAttribute("#rc-app-open", "href");
    check(href === "/desktop?open=demo-app", "the App pane's \"Open in a window\" names the app: " + href,
      "the App pane's \"Open in a window\" is " + JSON.stringify(href) + ", which does not say which app to open");
    check((await page.getAttribute("#rc-app-open", "target")) === "_blank", "it opens in a new tab",
      "the link's target is " + (await page.getAttribute("#rc-app-open", "target")));

    /* ---- followed: the desktop opens with the app ---- */
    const [pop] = await Promise.all([ctx.waitForEvent("page"), page.click("#rc-app-open")]);
    watch(pop, "desktop");
    await pop.waitForLoadState("domcontentloaded");
    check(new URL(pop.url()).pathname === "/desktop", "the link opened the desktop", "the link opened " + pop.url());
    await loaded(pop);
    const opened = await until(() => pop.evaluate(() => WINS.has("app:demo-app")), "demo-app's window on the desktop", 10000)
      .then(() => true, e => { fail(e.message + " -- the desktop opened without the app"); return false; });
    if (opened) {
      const d = await desk(pop);
      const w = d.wins.find(x => x.key === "app:demo-app");
      check(w && w.title === "Demo App" && w.frame && w.frame.startsWith(demo.url + "?"),
        "the desktop opened demo-app's window, framed from " + demo.url,
        "demo-app's window: " + JSON.stringify(w));
      const appFrame = () => pop.frames().find(f => f.url().includes("/apps/demo-app/"));
      await until(async () => { const f = appFrame(); return f && /demo app is running/.test(await f.textContent("#out")); },
        "the app to run in its window", 10000)
        .then(() => ok("the app runs in its window"), e => fail(e.message));
      check(!d.wins.some(x => x.key === "open-link"), "with no note beside it", "a note opened with the app: " +
        JSON.stringify(d.wins.find(x => x.key === "open-link")));
      check(!/[?&]open=/.test(d.url), "?open= is gone from the address (" + d.url + ")", "the address still carries ?open=: " + d.url);
      await until(async () => ((await api("/v1/desktop/state")).windows || []).some(x => x.fn === "app" && x.arg === "demo-app"),
        "the window in the saved layout", 5000)
        .then(() => ok("the window is in the saved layout"), e => fail(e.message));
      await pop.reload();
      await loaded(pop);
      await until(() => pop.evaluate(() => WINS.has("app:demo-app")), "the window after a reload", 10000).catch(() => {});
      await sleep(500);
      const after = await desk(pop);
      const n = after.wins.filter(x => x.key === "app:demo-app").length,
            frames = await pop.evaluate(() => document.querySelectorAll("iframe.app").length);
      check(n === 1 && frames === 1, "a reload brings it back once, from the layout",
        "after a reload: " + n + " demo-app window(s), " + frames + " app frame(s)");
    }
    await pop.close();

    /* ---- a process app: its Run window ---- */
    const d2 = await ctx.newPage();
    watch(d2, "desktop");
    await d2.goto(base + "/desktop?open=runner");
    await loaded(d2);
    await until(() => d2.evaluate(() => WINS.has("proc:runner")), "runner's Run window", 10000)
      .then(async () => {
        const w = (await desk(d2)).wins.find(x => x.key === "proc:runner");
        check(w && w.title === "Runner -- Run" && /Run/.test(w.text) && /python/.test(w.text),
          "a process app opens its Run window", "runner's window: " + JSON.stringify(w));
      }, e => fail(e.message + " -- the desktop did not open the process app"));
    await d2.close();

    /* ---- no such project ---- */
    const d3 = await ctx.newPage();
    watch(d3, "desktop");
    await d3.goto(base + "/desktop?open=nope");
    await loaded(d3);
    const t3 = await note(d3).catch(e => { fail(e.message + " -- /desktop?open=nope said nothing"); return ""; });
    if (t3) check(/no project "nope" in this workspace/.test(t3) && t3.includes("(" + home1Label + ")"),
      "an unknown project is named as missing from this workspace (" + home1Label + ")", "the note: " + JSON.stringify(t3));
    check(!/[?&]open=/.test(new URL(d3.url()).search), "and ?open= is gone", "the address still carries ?open=: " + d3.url());
    await d3.close();

    /* ---- a project of another workspace ---- */
    const d4 = await ctx.newPage();
    watch(d4, "desktop");
    await d4.goto(base + "/desktop?open=elsewhere");
    await loaded(d4);
    const t4 = await note(d4).catch(e => { fail(e.message + " -- /desktop?open=elsewhere said nothing"); return ""; });
    if (t4) check(/no project "elsewhere" in this workspace/.test(t4) && /Switch Workspace/.test(t4),
      "another workspace's project: not in this one, and how to switch", "the note: " + JSON.stringify(t4));
    check(!(await d4.evaluate(() => WINS.has("app:elsewhere") || WINS.has("proc:elsewhere"))),
      "and nothing is opened for it", "a window opened for another workspace's project");
    await d4.close();

    /* ---- a project with no app ---- */
    const d5 = await ctx.newPage();
    watch(d5, "desktop");
    await d5.goto(base + "/desktop?open=plain");
    await loaded(d5);
    const t5 = await note(d5).catch(e => { fail(e.message + " -- /desktop?open=plain said nothing"); return ""; });
    if (t5) {
      check(/"Plain" has no app yet/.test(t5), "a project with no app says so", "the note: " + JSON.stringify(t5));
      await d5.click('.win button.btn:has-text("Open its conversation")');
      await until(() => d5.evaluate(() => S.dockProject === "plain" && !WINS.has("open-link")), "plain's conversation in the dock", 5000)
        .then(() => ok("and its button opens the project's conversation"), e => fail(e.message));
    }
    await d5.close();

    check(dialogs.length === 0, "no alert or confirm on the way", "dialogs: " + JSON.stringify(dialogs));
  } catch (e) {
    fail(e.message);
  } finally {
    await browser.close();
    gw.kill();
    provider.close();
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) {
    console.log("--- gateway log (tail) ---\n" + gwLog.split("\n").slice(-30).join("\n"));
    console.log("webui desktop open e2e: " + failures + " failure(s)");
    process.exit(1);
  }
  console.log("webui desktop open e2e: all checks passed");
  process.exit(0);
})();
