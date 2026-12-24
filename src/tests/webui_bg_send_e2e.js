#!/usr/bin/env node
/* "Send to background" in the web UI's Chat tab is offered when the gateway
   can do it, is an icon button, and says something true when a press comes
   to nothing -- against the real gateway, a stand-in model and (for the
   container cases) a stand-in docker CLI that runs `exec` on this machine.

   Each case is a way the control was shown while the gateway answered
   "no subagent is running in this chat's turn":

     A. the shell backend is Docker (shell_backend: docker):
        - a running shell_exec command shows the control (it ran outside
          the background jobs before, so a press found nothing); pressing
          it ends the wait, the turn carries on, and when the command
          finishes the chat carries on with its output;
        - the same for an execute_code script;
        - no Stop on the line there: stopping a command in a container
          does not kill it;
     B. the local backend:
        - a turn that is only thinking has no control;
        - a shell_exec call waiting for permission has none either (it is
          not a job yet), and the gateway says "nothing_waiting";
        - a running subagent: the bar names it and carries an icon button
          with an accessible name and a tooltip; Tab reaches it and Enter
          presses it; the turn carries on and the result comes back;
        - the page a moment behind the gateway (it believes a command is
          waited on that has finished; it presses twice): a quiet line
          that says what is true, read out as a status, no error colour,
          the control gone, and the line clears itself;
        - a command on the local backend keeps Stop.

   BG_SHOTS=<dir> writes dark and light screenshots (2x) of the bar and
   the status line there.

   usage: webui_bg_send_e2e.js <pasclaw-binary> */
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_bg_send_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }
const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
if (process.platform === "win32") { console.log("  skip: the stand-in docker CLI is a POSIX script"); process.exit(0); }
const shots = process.env.BG_SHOTS || "";

let failures = 0;
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 20000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(60); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}
const text = m => { const c = (m && m.content) || ""; return Array.isArray(c) ? c.map(p => p.text || "").join(" ") : c; };
const clean = t => String(t).split("\n\n[current date/time")[0].trim();
const call = (id, name, args) => ({ id, type: "function", function: { name, arguments: JSON.stringify(args) } });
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

/* The stand-in model. "RUN <cmd>" calls shell_exec, "CODE <script>"
   execute_code (bash), "SPAWN <tag> ..." a subagent that answers when its
   tag is released, "THINK" holds until released. After a tool result it
   answers with it -- held first when holdAfterTool is set, so a turn can
   be kept running past a call that has come back. */
const holds = new Map();
let holdThinking = null, holdAfterTool = null;
const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", async () => {
    const body = JSON.parse(raw || "{}"), msgs = body.messages || [], last = msgs[msgs.length - 1] || {};
    const system = msgs.filter(m => m.role === "system").map(text).join(" ");
    if (system.includes("focused sub-agent")) {
      const tag = clean(text(msgs.filter(m => m.role === "user")[0])).split(" ")[0];
      const go = () => sendReply(res, body.stream, { role: "assistant", content: "answer for " + tag }, "stop");
      const wait = () => { if (res.destroyed) return; if (holds.get(tag)) return go(); setTimeout(wait, 30); };
      return wait();
    }
    if (last.role === "tool") {
      if (holdAfterTool === "arm") await new Promise(r => { holdAfterTool = r; });
      return sendReply(res, body.stream, { role: "assistant", content: "TOOL SAID: " + text(last).slice(0, 600) }, "stop");
    }
    const q = clean(text(last)), verb = q.split(" ")[0], rest = q.slice(verb.length + 1);
    if (verb === "[Background]") {
      const got = system.match(/answer for (HOLD-\d+)|container-out-\d+|script-out-\d+/);
      return sendReply(res, body.stream, { role: "assistant", content: got ? "Now I have it: " + got[0] : "Nothing came back." }, "stop");
    }
    if (verb === "RUN") return sendReply(res, body.stream, { role: "assistant", content: null, tool_calls: [call("c1", "shell_exec", { command: rest })] }, "tool_calls");
    if (verb === "CODE") return sendReply(res, body.stream, { role: "assistant", content: null, tool_calls: [call("c1", "execute_code", { lang: "bash", code: rest })] }, "tool_calls");
    if (verb === "SPAWN") return sendReply(res, body.stream, { role: "assistant", content: null, tool_calls: [call("p1", "spawn", { agent: "general-purpose", prompt: rest })] }, "tool_calls");
    if (verb === "THINK") { await new Promise(r => { holdThinking = r; }); return sendReply(res, body.stream, { role: "assistant", content: "thought about it" }, "stop"); }
    sendReply(res, body.stream, { role: "assistant", content: "noted: " + q.slice(0, 60) }, "stop");
  });
});

/* A docker CLI that runs `exec` on this machine, in the -w directory when
   it exists here: enough of a container for the gateway's Docker backend. */
const FAKE_DOCKER = `#!/bin/sh
case "$1" in
  info) echo 99.0; exit 0;;
  run) echo fakecontainer; exit 0;;
  exec)
    shift
    dir=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -e) export "$2"; shift 2;;
        -w) dir="$2"; shift 2;;
        *) break;;
      esac
    done
    shift
    [ -n "$dir" ] && [ -d "$dir" ] && cd "$dir"
    exec "$@";;
esac
exit 0
`;

async function gateway(pport, extra, docker) {
  const gport = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-bg-send-e2e-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify(Object.assign({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" },
    gateway: { port: gport, bind_addr: "127.0.0.1" } }, extra)));
  const env = Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_PROFILE: "" });
  if (docker) {
    const fb = path.join(home, "fakebin");
    fs.mkdirSync(fb);
    fs.writeFileSync(path.join(fb, "docker"), FAKE_DOCKER, { mode: 0o755 });
    env.PATH = fb + path.delimiter + env.PATH;
  }
  const g = { home, base: `http://127.0.0.1:${gport}`, log: "" };
  g.proc = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"], { cwd: home, env, stdio: ["ignore", "pipe", "pipe"] });
  g.proc.stdout.on("data", d => g.log += d); g.proc.stderr.on("data", d => g.log += d);
  g.jobs = async () => (await (await fetch(g.base + "/v1/background")).json()).jobs || [];
  g.stop = () => { g.proc.kill(); try { fs.rmSync(home, { recursive: true, force: true }); } catch {} };
  await until(async () => (await fetch(g.base + "/v1/health")).ok, "the gateway");
  return g;
}

/* What a button must be to be an icon button a person can find: no words
   of its own, one svg, a name for a screen reader, a tooltip, focusable. */
async function assertIconButton(btn, what) {
  const a = await btn.evaluate(b => ({ text: b.textContent.trim(), svgs: b.querySelectorAll("svg.ic use").length,
    href: (b.querySelector("svg.ic use") || { getAttribute() { return ""; } }).getAttribute("href"),
    label: b.getAttribute("aria-label"), title: b.getAttribute("title"), tab: b.tabIndex, type: b.type,
    w: b.getBoundingClientRect().width, h: b.getBoundingClientRect().height }));
  if (a.text !== "") fail(what + ": the button still carries words: " + a.text);
  if (a.svgs !== 1 || a.href !== "#i-bg-send") fail(what + ": not the one send-to-background glyph: " + JSON.stringify(a));
  if (a.label !== "Send to background") fail(what + ": no accessible name: " + a.label);
  if (!/^Send to background — the chat carries on and the result comes back when it is done$/.test(a.title || "")) fail(what + ": tooltip: " + a.title);
  if (a.tab < 0 || a.type !== "button") fail(what + ": not reachable by keyboard: " + JSON.stringify(a));
  if (a.w < 20 || a.w > 34 || Math.abs(a.w - a.h) > 4) fail(what + ": not the size of an icon button: " + a.w + "x" + a.h);
}

(async () => {
  const pport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const browser = await chromium.launch();
  let g = null;
  const open = async () => {
    const page = await (await browser.newContext({ viewport: { width: 900, height: 560 }, deviceScaleFactor: 2, colorScheme: "dark" })).newPage();
    page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
    await page.goto(g.base + "/");
    await page.waitForSelector("#m");
    await sleep(600);
    return page;
  };
  const shot = async (page, name) => { if (shots) await page.screenshot({ path: path.join(shots, name) }); };
  try {
    /* ============ A. the Docker backend ============ */
    g = await gateway(pport, { shell_backend: "docker" }, true);
    let page = await open();
    const send = async t => { await page.fill("#m", t); await page.press("#m", "Enter"); };
    const status = () => page.locator(".run-status").last();

    await send("RUN sleep 5; echo container-out-1");
    await until(async () => /Running shell_exec/.test(await status().locator(".rs-w").textContent()), "the command running");
    await until(async () => !(await status().locator(".rs-bg").evaluate(b => b.hidden)),
                "Send to background on the line of a command in a container (the gateway lists no job for it)", 6000);
    const cj = (await g.jobs()).find(j => j.foreground && j.kind === "shell");
    if (!cj || !cj.can_detach || cj.can_kill) fail("a command in a container is not listed as waited on, detachable, not killable: " + JSON.stringify(cj));
    await assertIconButton(status().locator(".rs-bg"), "the status line");
    if (!(await status().locator(".rs-stop").evaluate(b => b.hidden))) fail("Stop is offered for a command in a container, where it does not kill it");
    await status().hover();
    await shot(page, "web-status-line-container-dark.png");
    const t0 = Date.now();
    await status().locator(".rs-bg").click();
    await until(async () => /to the background as job sh-/.test(await page.textContent("#log")), "the reply saying the command went to the background", 6000);
    if (Date.now() - t0 > 3500) fail("the press did not end the wait before the 5 s command did");
    if (/Could not send|no subagent is running/.test(await page.textContent("#log"))) fail("the old refusal is on the page");
    await until(async () => !(await page.evaluate(() => streaming)), "the turn ending");
    await until(async () => /Now I have it: container-out-1/.test(await page.textContent("#log")),
                "the chat carrying on with the command's output when it finishes", 15000);
    ok("Docker backend: a running shell_exec command is sent to the background by the icon button, and its output comes back to the chat");

    await send("CODE sleep 4; echo script-out-2");
    await until(async () => /Running execute_code/.test(await status().locator(".rs-w").textContent()), "the script running");
    await until(async () => !(await status().locator(".rs-bg").evaluate(b => b.hidden)), "Send to background for a script in a container", 6000);
    await status().locator(".rs-bg").click();
    await until(async () => /execute_code is still running in the background as job sh-/.test(await page.textContent("#log")), "the reply saying the script went to the background", 6000);
    await until(async () => /Now I have it: script-out-2/.test(await page.textContent("#log")),
                "the chat carrying on with the script's output", 15000);
    ok("Docker backend: a running execute_code script is sent to the background, and its output comes back to the chat");
    await page.context().close();
    g.stop(); g = null;

    /* ============ B. the local backend ============ */
    g = await gateway(pport, { permissions: [{ tool: "shell_exec", effect: "ask" }] }, false);
    page = await open();

    /* only thinking */
    await send("THINK");
    await until(() => !!holdThinking, "the model holding its answer");
    await until(async () => /Thinking/.test(await status().locator(".rs-w").textContent()), "Thinking");
    if (!(await status().locator(".rs-bg").evaluate(b => b.hidden)) || await page.locator("#log .bg-send").count())
      fail("a turn that is only thinking offers Send to background");
    ok("a turn that is only thinking offers nothing to send");

    /* the page a moment behind: it believes a command is waited on */
    const sid = await page.evaluate(() => [...runs][0].sid);
    await page.evaluate(s => bgWaitEvent({ session: s, handle: "sh-gone00", kind: "shell", agent: "shell", waiting: true, can_kill: true }), sid);
    await until(async () => !(await status().locator(".rs-bg").evaluate(b => b.hidden)), "the (stale) control");
    await status().locator(".rs-bg").focus();
    await page.keyboard.press("Enter");
    await until(async () => (await status().locator(".rs-w").textContent()) === "That command has already finished.",
                "a plain line saying it has finished: " + await status().locator(".rs-w").textContent(), 5000);
    if (await status().locator(".rs-w").getAttribute("role") !== "status") fail("the line is not read out as a status");
    if (!(await status().locator(".rs-bg").evaluate(b => b.hidden))) fail("the control stays after the gateway said there is nothing to send");
    if (await page.locator("#log .err, #log .bg-send.err").count()) fail("the line is drawn as an error");
    if (/Could not|no subagent|turn/.test(await status().locator(".rs-w").textContent())) fail("jargon in the line");
    await shot(page, "web-status-line-note-dark.png");
    await until(async () => /Thinking/.test(await status().locator(".rs-w").textContent()), "the line clearing itself", 9000);
    ok("a press that comes to nothing: \"That command has already finished.\", as a status, no error, the control gone, and it clears itself");
    holdThinking(); holdThinking = null;
    await until(async () => !(await page.evaluate(() => streaming)), "the thinking turn ending");

    /* waiting for permission: not a job yet */
    await send("RUN sleep 3; echo asked-first");
    await page.waitForSelector("#log .ask-card button[data-ans]", { timeout: 8000 });
    await sleep(500);
    if (!(await status().locator(".rs-bg").evaluate(b => b.hidden))) fail("Send to background is offered while the command still waits for permission");
    const sid2 = await page.evaluate(() => [...runs][0].sid);
    const r = await fetch(g.base + "/v1/background/detach", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ session: sid2 }) });
    const rj = await r.json();
    if (r.status !== 404 || rj.reason !== "nothing_waiting" || /subagent is running/.test(rj.error)) fail("the gateway on a call still asking permission: " + r.status + " " + JSON.stringify(rj));
    await page.locator("#log .ask-card button[data-ans]").first().click();
    await until(async () => !(await status().locator(".rs-bg").evaluate(b => b.hidden)), "the control once the command runs", 8000);
    if (await status().locator(".rs-stop").evaluate(b => b.hidden)) fail("no Stop for a command on the local backend");
    const stopA = await status().locator(".rs-stop").evaluate(b => ({ text: b.textContent.trim(), label: b.getAttribute("aria-label"), svg: b.querySelectorAll("svg.ic").length }));
    if (stopA.text !== "" || stopA.svg !== 1 || stopA.label !== "Stop this command") fail("Stop is not an icon button with a name: " + JSON.stringify(stopA));
    await status().hover();
    await shot(page, "web-status-line-dark.png");
    await page.click("#theme-btn");
    await status().hover();
    await shot(page, "web-status-line-light.png");
    await page.click("#theme-btn");
    await until(async () => /asked-first/.test(await page.textContent("#log")), "the command ending", 10000);
    await until(async () => !(await page.evaluate(() => streaming)), "the turn ending");
    ok("a command waiting for permission offers nothing (the gateway: nothing_waiting); once it runs, the icon buttons are there, Stop included");

    /* a running subagent: the bar, by keyboard */
    holds.set("HOLD-1", false);
    await send("SPAWN HOLD-1 dig through the archive");
    const bar = page.locator("#log .bg-send");
    await bar.waitFor({ timeout: 10000 });
    if (!/Subagent general-purpose is working; the reply waits for it/.test(await bar.textContent())) fail("the bar does not say who is working: " + await bar.textContent());
    const bbtn = bar.locator("button");
    await assertIconButton(bbtn, "the bar");
    await shot(page, "web-bar-dark.png");
    await page.click("#theme-btn");
    await shot(page, "web-bar-light.png");
    await page.click("#theme-btn");
    /* the keyboard reaches it from the composer, in order */
    await page.focus("#m");
    let reached = false;
    for (let i = 0; i < 60 && !reached; i++) {
      await page.keyboard.press("Shift+Tab");
      reached = await page.evaluate(() => document.activeElement && document.activeElement.classList.contains("bg-send-btn"));
    }
    if (!reached) fail("Shift+Tab from the composer never reaches Send to background");
    const ring = await bbtn.evaluate(b => getComputedStyle(b).outlineStyle + " " + getComputedStyle(b).outlineWidth);
    if (!/solid 2px/.test(ring)) fail("no focus ring on the button when the keyboard reaches it: " + ring);
    await shot(page, "web-bar-focus-dark.png");
    /* the turn is held after the call comes back, so a second press can be made */
    holdAfterTool = "arm";
    await page.keyboard.press("Enter");
    await until(async () => typeof holdAfterTool === "function", "the spawn call coming back to the model", 8000);
    await until(async () => (await page.locator("#log .bg-send").count()) === 0, "the bar going once the subagent is sent", 5000);
    const sj = (await g.jobs()).find(j => /HOLD-1/.test(j.prompt || ""));
    if (!sj || sj.foreground || sj.state !== "running") fail("the subagent is not running in the background: " + JSON.stringify(sj));
    /* a second press, from a page that has not heard: it is there already */
    const sid3 = await page.evaluate(() => [...runs][0].sid);
    await page.evaluate(([s, h]) => bgWaitEvent({ session: s, handle: h, kind: "subagent", agent: "general-purpose", waiting: true }), [sid3, sj.handle]);
    await page.locator("#log .bg-send button").click();
    await until(async () => (await status().locator(".rs-w").textContent()) === "It is already in the background (" + sj.handle + ").",
                "the line saying it is already in the background: " + await status().locator(".rs-w").textContent(), 5000);
    if (await page.locator("#log .bg-send").count()) fail("the bar stays after the gateway said it is already in the background");
    ok("a running subagent: an icon button on the bar, reached and pressed by keyboard; a second press says it is already in the background");
    holdAfterTool(); holdAfterTool = null;
    await until(async () => !(await page.evaluate(() => streaming)), "the turn ending");
    holds.set("HOLD-1", true);
    await until(async () => /Now I have it: answer for HOLD-1/.test(await page.textContent("#log")), "the subagent's result reaching the chat", 15000);
    ok("the turn carried on, and the subagent's result came back to the chat");

    /* the Background tab's own button keeps its words, with the glyph */
    holds.set("HOLD-2", false);
    await send("SPAWN HOLD-2 count the pages");
    await page.locator("#log .bg-send").waitFor({ timeout: 10000 });
    const fj = (await g.jobs()).find(j => /HOLD-2/.test(j.prompt || ""));
    await page.click('nav button[data-tab="background"]');
    await page.locator(`#bg-list .bg-item[data-h="${fj.handle}"]`).click();
    await page.waitForSelector("#bg-detach", { timeout: 8000 });
    const d = await page.locator("#bg-detach").evaluate(b => ({ text: b.textContent.trim(), svg: b.querySelectorAll("svg.ic").length }));
    if (d.text !== "Send to background" || d.svg !== 1) fail("the Background tab's button: " + JSON.stringify(d));
    await shot(page, "web-background-tab-dark.png");
    ok("the Background tab's button carries the glyph beside its words");
    holds.set("HOLD-2", true);
    await until(async () => !(await page.evaluate(() => streaming)), "the last turn ending", 15000);
    await until(async () => /answer for HOLD-2/.test(await page.textContent("#log")), "HOLD-2 coming back", 15000);

    /* ---- a script in the background asks before it uses a tool ----
       Sent away, it goes on calling tools; shell_exec is under an "ask"
       rule here, and no turn waits to carry the question, so it comes over
       the event feed in the job's name and is drawn above the message box. */
    await page.click('nav button[data-tab="chat"]');
    await send(`CODE sleep 3; tool shell_exec '{"command":"echo script-out-77"}'; echo tail-77`);
    await until(async () => /Running execute_code/.test(await status().locator(".rs-w").textContent()), "the script running");
    await until(async () => !(await status().locator(".rs-bg").evaluate(b => b.hidden)), "Send to background for the script", 6000);
    await status().locator(".rs-bg").click();
    await until(async () => /Its `tool` calls keep working there/.test(await page.textContent("#log")), "the reply saying its tool calls go on", 6000);
    await until(async () => !(await page.evaluate(() => streaming)), "the turn ending");
    const card = page.locator("#job-asks .ask-card");
    await card.waitFor({ timeout: 10000 });
    const ct = await card.textContent();
    const aj = (await g.jobs()).find(j => j.agent === "execute_code" && j.state === "running");
    if (!aj || !ct.includes(aj.handle) || !/A script running in the background/.test(ct) || !/shell_exec/.test(ct) || !/echo script-out-77/.test(ct))
      fail("the question card does not say who asks, and what for: " + ct);
    if (await page.locator("#log .ask-card:not(.done)").count()) fail("the question is drawn under a reply, as if a turn asked");
    await shot(page, "web-job-ask-dark.png");
    await page.click('nav button[data-tab="background"]');
    await page.locator(`#bg-list .bg-item[data-h="${aj.handle}"]`).click();
    await page.locator("#bg-asks .ask-card").waitFor({ timeout: 5000 });
    if (!/can call tools from the background/.test(await page.textContent("#bg-body"))) fail("the job's page does not say its tool calls go on");
    await page.locator('#bg-asks .ask-card button[data-ans="allow"]').click();
    await until(async () => (await page.locator("#job-asks .ask-card, #bg-asks .ask-card").count()) === 0, "the card going once answered", 5000);
    await until(async () => /Tool calls from the background/.test(await page.textContent("#bg-body"))
                         && /shell_exec/.test(await page.locator("#bg-body .bg-calls").textContent())
                         && /ok: /.test(await page.locator("#bg-body .bg-calls").textContent()),
                "the call on the job's page", 10000);
    await shot(page, "web-job-calls-dark.png");
    await page.click('nav button[data-tab="chat"]');
    await until(async () => /Now I have it: script-out-77/.test(await page.textContent("#log")),
                "the chat carrying on with what the allowed call printed", 15000);
    ok("a background script's tool call that needs a yes: asked above the message box and on the job's page in the job's name; allowed, it runs, is listed, and its output comes back");

    /* ---- the job list and the feed race (PR #808 review) ----
       The page reads GET /v1/background when its feed connects, and the
       feed tells it of each change. A list taken BEFORE an event used to
       overwrite it. Here the list's answer is held in the browser while
       the gateway sends a newer event, then let through. */
    let heldList = null, holdList = false;
    await page.route(u => u.pathname === "/v1/background", async route => {
      if (!holdList || route.request().method() !== "GET") return route.continue();
      holdList = false;
      const response = await route.fetch();      /* the list as it is NOW */
      heldList = { route, response, json: await response.json() };
    });
    const syncIdle = () => page.evaluate(() => !bgWaitSyncing);
    if (!(await page.evaluate(() => rcEv.live))) fail("the event feed is not connected: the race is not the one under test");
    await until(syncIdle, "no list request under way");

    /* order 1: the job starts after the list was taken -- its control must come */
    holds.set("HOLD-3", false);
    holdList = true;
    await page.evaluate(() => { bgWaitSync(); });
    await until(() => !!heldList, "the list request being held");
    if (heldList.json.jobs.some(j => j.foreground && j.state === "running")) fail("the held list is not the older, empty one");
    await send("SPAWN HOLD-3 look into it");
    const rsid = await page.evaluate(() => [...runs].filter(r => !r.done).pop().sid);
    await until(() => page.evaluate(s => bgWaitOf(s, "subagent").length === 1, rsid), "the waiting event arriving while the list is held");
    /* the gateway's numbers say which is newer: the list carries the number of the last event before it */
    const evSeq = await page.evaluate(s => bgSeen.get(bgWaitOf(s, "subagent")[0].handle).seq, rsid);
    if (!(heldList.json.event_seq > 0) || !(evSeq > heldList.json.event_seq))
      fail("the job list is not stamped with an event number below the later event's: list " + heldList.json.event_seq + ", event " + evSeq);
    await heldList.route.fulfill({ response: heldList.response });
    heldList = null;
    await until(syncIdle, "the older list being applied");
    if (!(await page.evaluate(s => bgWaitOf(s, "subagent").length === 1, rsid)))
      fail("an older, empty job list wiped a job the feed had announced after it: Send to background is gone for that subagent");
    await sleep(2500);   /* with the feed up nothing asks again: it must not depend on a later poll */
    if (!(await page.locator("#log .bg-send button").last().isVisible()))
      fail("no Send to background for a subagent that started while the job list was on its way");

    /* order 2: the job was sent away after the list was taken -- its control must not come back */
    holdList = true;
    await page.evaluate(() => { bgWaitSync(); });
    await until(() => !!heldList, "the second list request being held");
    const hj = heldList.json.jobs.find(j => j.foreground && j.state === "running" && j.session === rsid);
    if (!hj) fail("the held list does not have the job as waited on");
    const dr = await fetch(g.base + "/v1/background/detach", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ session: rsid }) });
    if (!dr.ok) fail("the send from outside the page: " + dr.status);
    await until(() => page.evaluate(s => bgWaitOf(s, "subagent").length === 0, rsid), "the not-waiting event arriving while the list is held");
    await heldList.route.fulfill({ response: heldList.response });
    heldList = null;
    await until(syncIdle, "the second older list being applied");
    if (await page.evaluate(s => bgWaitOf(s, "subagent").length, rsid))
      fail("an older job list brought back a job the feed had since said was sent away: Send to background is offered for it again");
    await page.unroute(u => u.pathname === "/v1/background").catch(() => {});
    holds.set("HOLD-3", true);
    await until(async () => !(await page.evaluate(() => streaming)), "the turn ending");
    ok("the job list and the feed racing: a list taken before an event does not undo it, whichever way the event went");
  } catch (e) {
    if (!failures) { console.log("FAIL: " + (e && e.stack || e)); failures++; }
    if (g) console.log(g.log.split("\n").slice(-25).join("\n"));
  } finally {
    try { await browser.close(); } catch {}
    if (g) g.stop();
    provider.close(); if (provider.closeAllConnections) provider.closeAllConnections();
  }
  console.log(failures ? "webui_bg_send_e2e: FAILED" : "webui_bg_send_e2e: OK");
  process.exit(failures ? 1 : 0);
})();
