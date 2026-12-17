#!/usr/bin/env node
/* Sending a running shell command to the background from the web UI's Chat
   tab, against the real gateway.

   A fake OpenAI-compatible provider: "RUN <command>" makes the chat model
   call shell_exec with it; after a tool result it answers with that
   result. Through headless Chromium:

     - while the command runs, the status line under the reply says
       "Running shell_exec…" and carries a "Send to background" button
       that is invisible until the line is pointed at;
     - pressing it ends the wait: the reply says the command went to the
       background as a job, long before the command itself ends;
     - when the command finishes, the chat carries on by itself and the
       model is given its output ([background shell results]);
     - while the model is only thinking (no command), there is no button.

   usage: webui_shell_bg_e2e.js <pasclaw-binary> */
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
      tool_calls: [{ id: "c1", type: "function", function: { name: "shell_exec", arguments: JSON.stringify({ command: rest }) } }] }, "tool_calls");
    if (verb === "THINK") { await new Promise(r => { holdThinking = r; }); return sendReply(res, body.stream, { role: "assistant", content: "thought about it" }, "stop"); }
    sendReply(res, body.stream, { role: "assistant", content: "noted: " + q.slice(0, 60) }, "stop");
  });
});

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-shell-bg-e2e-"));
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
    const status = page.locator(".run-status").last(), btn = status.locator(".rs-bg");
    const send = async t => { await page.fill("#m", t); await page.press("#m", "Enter"); };

    /* ---- only thinking: no button ---- */
    await send("THINK about it");
    await until(async () => /Thinking/.test(await status.locator(".rs-w").textContent()), "the Thinking status");
    if (await btn.isVisible()) fail("a turn that is only thinking offers Send to background");
    await until(() => !!holdThinking, "the model being asked"); holdThinking();
    await until(async () => /thought about it/.test(await page.locator(".row.a").last().textContent()), "the thinking turn ending");
    ok("a turn that is only thinking has no Send to background");

    /* ---- a running command ---- */
    const t0 = Date.now();
    await send("RUN sleep 6; echo late-output-w4");
    await until(async () => /Running shell_exec/.test(await status.locator(".rs-w").textContent()), "the status saying Running shell_exec");
    await until(() => btn.isVisible().then(v => v), "the button being in the line");
    await page.mouse.move(5, 5);
    await sleep(300);
    const dim = await btn.evaluate(e => getComputedStyle(e).opacity);
    await status.hover();
    await until(async () => (await btn.evaluate(e => getComputedStyle(e).opacity)) === "1", "the button showing when the line is pointed at");
    if (dim !== "0") fail("the button is visible without pointing at the line (opacity " + dim + ")");
    await btn.click();
    const reply = page.locator(".row.a").last();
    await until(async () => /sent this command to the background as job sh-/.test(await page.locator("#chat, body").first().textContent()), "the reply saying the command went to the background", 8000);
    const took = Date.now() - t0;
    if (took > 5500) fail("the wait did not end before the command did (" + took + " ms)");
    ok("a running command: the button appears only when its line is pointed at; pressing it ends the wait in " + took + " ms, well before the 6 s command");

    /* ---- its output comes back by itself ---- */
    await until(() => bodies.some(b => /\[background shell results\]/.test(JSON.stringify(b)) && /late-output-w4/.test(JSON.stringify(b).replace(/echo late-output-w4/g, ""))),
      "the model being given the finished command's output", 25000);
    await until(async () => /the command you were running \(sh-/.test(await page.textContent("body")), "the chat carrying on by itself");
    ok("when the command finishes the chat carries on by itself, and the model has its output");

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
