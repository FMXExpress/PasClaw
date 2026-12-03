#!/usr/bin/env node
/* Make app, from the web UI's Workflow tab to a run on the desktop, against
   the real gateway.

   A temporary PASCLAW_HOME, a fake OpenAI-compatible provider that answers
   "LLM<prompt>", and a saved workflow "summ" (one llm step, "Summarize
   {{inputs.topic}}", the output `summary`). Through headless Chromium:

     - the editor's Make app opens a small form (kind, project) with a hint
       for each kind; Make app answers with the project and a link,
       /desktop?open=summarize-it;
     - following it opens the desktop with the app's window; the app's
       page has one field per input, and Run -- the app action `workflow`,
       through the desktop's broker -- shows the output the provider's
       answer made;
     - an edit to the workflow (a second input) shows in the app when it
       reloads, with no new app made;
     - no alert or confirm on the way, and no page error.

   Needs node with Playwright and a Chromium; skips without them.
   usage: node webui_workflow_app_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_workflow_app_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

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

const prompts = [];
const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    let body = {};
    try { body = JSON.parse(raw || "{}"); } catch {}
    const msgs = body.messages || [];
    let last = (msgs[msgs.length - 1] || {}).content || "";
    if (Array.isArray(last)) last = last.map(p => p.text || "").join("");
    last = String(last).split("\n\n[current date/time")[0];
    prompts.push(last);
    const out = JSON.stringify({ id: "c", object: "chat.completion", model: "m",
      choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content: "LLM<" + last + ">" } }],
      usage: { prompt_tokens: 1, completion_tokens: 1 } });
    res.writeHead(200, { "content-type": "application/json", "content-length": Buffer.byteLength(out) });
    res.end(out);
  });
});
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

const SUMM = { id: "summ", name: "Summarize It", description: "Summarize a topic",
  inputs: [{ name: "topic", type: "string", required: true }],
  outputs: [{ name: "summary", value: "{{nodes.ask}}" }],
  nodes: [{ id: "ask", tool: "llm", args: { prompt: "Summarize {{inputs.topic}}" } }], edges: [] };

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-workflow-app-e2e-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", context_window: 64000, workflows_enabled: true,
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
  const send = (method, p, body) => api(p, { method, headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
  let browser = null;
  const dialogs = [];
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    await send("POST", "/v1/workflows", SUMM);

    browser = await chromium.launch();
    const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 } });
    const watch = (pg, name) => {
      pg.on("pageerror", e => fail(name + " page error: " + e.message));
      pg.on("dialog", d => { dialogs.push(name + ": " + d.message()); d.dismiss().catch(() => {}); });
    };
    const page = await ctx.newPage();
    watch(page, "web UI");

    /* ---- Make app in the editor ---- */
    await page.goto(base + "/#workflow");
    await until(async () => (await page.locator('#wfList .wf-row[data-id="summ"]').count()) === 1, "summ in the list");
    await page.click('#wfList .wf-row[data-id="summ"] .wf-rname');
    await until(() => page.evaluate(() => wf.current === "summ" && !document.getElementById("wf-editor").hidden),
                "summ in the editor");
    await page.click("#wfMakeApp");
    await until(() => page.isVisible("#wf-mkapp-pop"), "the Make app form");
    const kinds = await page.$$eval("#wf-mkapp-kind option", os => os.map(o => o.value));
    check(JSON.stringify(kinds) === '["html","python","fpc","delphi"]', "Make app offers html, python, fpc and delphi",
          "the kinds offered: " + JSON.stringify(kinds));
    const hint = await page.textContent("#wf-mkapp-hint");
    check(/editing the workflow changes the app/.test(hint), "the html kind says the app follows the workflow",
          "the html hint: " + JSON.stringify(hint));
    await page.selectOption("#wf-mkapp-kind", "python");
    check(/main\.py/.test(await page.textContent("#wf-mkapp-hint")), "each kind has its own hint", "the python hint");
    await page.selectOption("#wf-mkapp-kind", "html");
    await page.click("#wf-mkapp-go");
    await until(() => page.locator("#wf-mkapp-open").count(), "the app's link", 10000);
    const href = await page.getAttribute("#wf-mkapp-open", "href");
    const msg = await page.textContent("#wfMsg");
    check(href === "/desktop?open=summarize-it" && /Made the html app .summarize-it./.test(msg),
          "Make app made \"summarize-it\" and links to it on the desktop: " + href,
          "after Make app: " + JSON.stringify({ href, msg }));
    check(await page.isHidden("#wf-mkapp-pop"), "the form closes", "the Make app form is still open");
    const app = await api("/v1/apps/summarize-it");
    check(app.exists && app.servable && app.kind === "html", "the project has a servable html app",
          "the app: " + JSON.stringify(app));

    /* ---- the desktop opens it; Run runs the workflow ---- */
    const [desk] = await Promise.all([ctx.waitForEvent("page"), page.click("#wf-mkapp-open")]);
    watch(desk, "desktop");
    await desk.waitForLoadState("domcontentloaded");
    await until(() => desk.evaluate(() => typeof WINS === "object" && WINS.has("app:summarize-it")),
                "the app's window on the desktop", 15000);
    ok("the link opens the desktop with the app's window");
    const frame = () => desk.frames().find(f => f.url().includes("/apps/summarize-it/"));
    await until(async () => { const f = frame(); return f && (await f.locator("#wf-form").count()) === 1; },
                "the app's page in its window", 10000);
    const f = frame();
    check((await f.locator("[data-input]").count()) === 1 && (await f.locator('textarea[data-input="topic"][required]').count()) === 1,
          "the app's form has one field per input (topic, required)",
          "the form's fields: " + await f.locator("[data-input]").count());
    check((await f.textContent("#wf-title")) === "Summarize It", "the app is titled with the workflow's name",
          "title: " + await f.textContent("#wf-title"));
    await f.click("#wf-run");
    check(/Fill in: topic/.test(await f.textContent("#status")), "Run with the required input empty says which",
          "status: " + await f.textContent("#status"));
    await f.fill('textarea[data-input="topic"]', "cats");
    await f.click("#wf-run");
    await until(async () => (await f.locator('pre[data-output="summary"]').count()) === 1, "the run's output", 20000);
    const out = await f.textContent('pre[data-output="summary"]');
    check(out === "LLM<Summarize cats>" && prompts.includes("Summarize cats"),
          "Run runs the workflow through the desktop's broker and shows its output: " + out,
          "the output: " + JSON.stringify(out) + ", prompts " + JSON.stringify(prompts));
    check(/^Done in/.test(await f.textContent("#status")), "and says it is done",
          "status: " + await f.textContent("#status"));
    check(/ok\s+ask \(llm\)/.test(await f.textContent("#wf-steps")), "the step is listed as ok",
          "steps: " + await f.textContent("#wf-steps"));

    /* ---- an edit to the workflow shows in the app ---- */
    const edited = Object.assign({}, SUMM, {
      inputs: SUMM.inputs.concat([{ name: "tone", type: "string", required: false }]) });
    await send("PUT", "/v1/workflows/summ", edited);
    await f.evaluate(() => location.reload());
    await until(async () => { const g = frame(); return g && (await g.locator('[data-input="tone"]').count()) === 1; },
                "the new input in the app", 10000)
      .then(() => ok("after an edit to the workflow the app's form has the new input, with no new app"),
            e => fail(e.message + " -- the app did not follow the edit"));
    const projects = (await api("/v1/projects")).projects.map(p => p.name).filter(n => n.startsWith("summarize-it"));
    check(projects.length === 1, "one app, made once", "projects: " + JSON.stringify(projects));

    check(dialogs.length === 0, "no alert or confirm on the way", "dialogs: " + JSON.stringify(dialogs));
  } catch (e) {
    fail(e.message);
  } finally {
    if (browser) await browser.close().catch(() => {});
    gw.kill();
    provider.close();
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) {
    console.log("--- gateway log (tail) ---\n" + gwLog.split("\n").slice(-30).join("\n"));
    console.log("webui workflow app e2e: " + failures + " failure(s)");
    process.exit(1);
  }
  console.log("webui workflow app e2e: all checks passed");
  process.exit(0);
})();
