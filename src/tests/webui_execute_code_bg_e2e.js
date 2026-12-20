#!/usr/bin/env node
/* Sending a running execute_code script to the background from the web UI's
   Chat tab, against the real gateway.

   A fake OpenAI-compatible provider: "RUN <script>" makes the chat model
   call execute_code with it (bash; a backslash-n in the message is a newline);
   after a tool result it answers with that result. Through headless
   Chromium:

     - while the script runs, the status line under the reply says
       "Running execute_code…" and carries "Send to background" and "Stop";
     - Send to background ends the wait: the reply says the script is still
       running in the background as a job, with its output so far, long
       before the script ends; the Background view lists the job;
     - when it finishes, the chat carries on by itself and the model is
       given its output ([background shell results]);
     - Stop on another running script kills it: the call answers exit=130
       and the turn carries on.

   usage: webui_execute_code_bg_e2e.js <pasclaw-binary> */
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http");
const { spawn } = require("child_process");
const { chromium } = require("playwright");

const binary = path.resolve(process.argv[2] || "build/pasclaw");
let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 20000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(100); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

const bodies = [];
let holdThinking = null;
const text = m => { const c = (m && m.content) || ""; return Array.isArray(c) ? c.map(p => p.text || "").join(" ") : c; };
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
const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", async () => {
    const body = JSON.parse(raw || "{}"), msgs = body.messages || [], last = msgs[msgs.length - 1] || {};
    bodies.push(body);
    if (last.role === "tool") return sendReply(res, body.stream, { role: "assistant", content: "TOOL SAID: " + text(last) }, "stop");
    const q = text(last).split("\n")[0].trim(), verb = q.split(" ")[0], rest = q.slice(verb.length + 1);
    if (verb === "RUN") return sendReply(res, body.stream, { role: "assistant", content: null,
      tool_calls: [{ id: "c1", type: "function", function: { name: "execute_code", arguments: JSON.stringify({ lang: "bash", code: rest.split("\\n").join("\n") }) } }] }, "tool_calls");
    if (verb === "THINK") { await new Promise(r => { holdThinking = r; }); return sendReply(res, body.stream, { role: "assistant", content: "thought about it" }, "stop"); }
    sendReply(res, body.stream, { role: "assistant", content: "noted: " + q.slice(0, 60) }, "stop");
  });
});

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-execute-code-bg-e2e-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" },
    gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
    { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_PROFILE: "" }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  let browser;
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    browser = await chromium.launch();
    const page = await (await browser.newContext({ viewport: { width: 1280, height: 900 } })).newPage();
    page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
    await page.goto(base + "/");
    await sleep(800);
    const status = page.locator(".run-status").last(), btn = status.locator(".rs-bg"), stop = status.locator(".rs-stop");
    const send = async t => { await page.fill("#m", t); await page.press("#m", "Enter"); };

    /* ---- a running script: Send to background ---- */
    const t0 = Date.now();
    await send("RUN echo early-out-q8\\nsleep 6\\necho late-out-q8");
    await until(async () => /Running execute_code/.test(await status.locator(".rs-w").textContent()), "the status saying Running execute_code");
    await until(() => btn.isVisible().then(v => v), "Send to background on the line");
    await until(() => stop.isVisible().then(v => v), "Stop on the line");
    ok("a running execute_code card shows Send to background and Stop");
    await sleep(600);   /* the first line printed */
    await status.hover();
    await btn.click();
    await until(async () => /execute_code is still running in the background as job sh-/.test(await page.textContent("body")), "the reply saying the script went to the background", 8000);
    const took = Date.now() - t0;
    if (took > 5500) fail("the wait did not end before the script did (" + took + " ms)");
    const body = await page.textContent("body");
    if (!/early-out-q8/.test(body.replace(/echo early-out-q8/g, ""))) fail("the reply does not carry the output so far");
    const handle = (body.match(/as job (sh-[0-9a-f]+)/) || [])[1];
    ok("Send to background ends the wait in " + took + " ms with the output so far (" + handle + ")");

    /* ---- the Background view lists it ---- */
    await page.click('nav button[data-tab="background"]');
    await page.locator(`#bg-list .bg-item[data-h="${handle}"]`).waitFor({ timeout: 8000 });
    if (!/execute_code \(bash\)/.test(await page.textContent("#bg-list"))) fail("the Background view does not name the script");
    ok("the Background view lists the job, named as execute_code");
    await page.click('nav button[data-tab="chat"]');

    /* ---- its output comes back by itself ---- */
    await until(() => bodies.some(b => /\[background shell results\]/.test(JSON.stringify(b)) && /late-out-q8/.test(JSON.stringify(b).replace(/echo late-out-q8/g, ""))),
      "the model being given the finished script's output", 25000);
    await until(async () => /the command you were running \(sh-/.test(await page.textContent("body")), "the chat carrying on by itself");
    ok("when the script finishes the chat carries on by itself, and the model has its output");
    await until(async () => !(await page.locator(".run-status").count()) || !/Running/.test(await page.locator(".run-status").last().textContent()), "that turn ending", 15000);
    await sleep(500);

    /* ---- Stop ---- */
    const t1 = Date.now();
    await send("RUN echo stop-me-r2\\nsleep 20\\necho never-r2");
    await until(async () => /Running execute_code/.test(await status.locator(".rs-w").textContent()), "the second script running");
    await until(() => stop.isVisible().then(v => v), "Stop on the line");
    await status.hover();
    await stop.click();
    await until(async () => /TOOL SAID: exit=130/.test(await page.textContent("body")), "the stopped call answering exit=130", 8000);
    if (Date.now() - t1 > 15000) fail("Stop did not end the script early");
    ok("Stop kills the script; the call answers exit=130 and the turn carries on");

    if (failures) throw new Error(failures + " failure(s)");
    console.log("OK");
  } catch (e) {
    console.log("FAIL: " + (e && e.message || e));
    console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-12).join("\n"));
    process.exitCode = 1;
  } finally {
    if (browser) await browser.close();
    gw.kill();
    provider.close();
    fs.rmSync(home, { recursive: true, force: true });
  }
})();
