#!/usr/bin/env node
/* The web UI shows what the model thought between its tool calls, and
   keeps it.

   Against the real binary with "thinking": "high", and a fake
   OpenAI-compatible provider in this script whose model reasons
   (reasoning_content) before a tool call and again before its answer,
   driven through headless Chromium:

     - while the turn runs: the first round's thinking is a Thinking block
       ahead of the tool card it led to, and the thinking of the round
       under way streams into a live block after the cards;
     - once the turn is done: one collapsed Thinking block before the tool
       card and one before the answer, in that order; a click opens one
       and shows what was thought, as text (never as markup);
     - thinking is not the reply: not in what Copy copies, not in what
       Speak sends to be read aloud, not in the history sent back to the
       model on the next turn;
     - a reload brings the blocks back, in place -- for the newest turn
       (from the gateway's record) and for an earlier one (from what this
       page saved beside it);
     - the Thinking toolbar button (started in its collapsed state; the
       three states are webui_thinking_modes_e2e.js's) expands, hides and
       shows the blocks again, remembered across a reload; a block opened
       by hand mid-turn stays open through the turn's end;
     - Parameters' Thinking select sends that chat's own level with the
       next request;
     - Settings has the Thinking level select, with its five values; a
       change is saved and applied at once, and the next turn uses it;
     - a stream that thinks and then fails, answered by the gateway's
       retry: the block the failed stream filled is replaced by what the
       retry thought, or goes when the retry thought nothing; the stale
       thinking is not in the finished turn.

   Needs node with Playwright and a Chromium; skips when Playwright is not
   installed. usage: node webui_thinking_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_thinking_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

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

/* ---------------------------------------------------------------- provider */
const T1 = "First I should write the file. <b>not markup</b>";
const T2 = "The file is there, so I can answer now.";
const ANSWER = "Wrote it, as asked.";
const seen = [];              // every request body the model got
let holdAnswer = false;       // round two stops after its thinking until released
const STALE = "Stale: this stream is about to break off.";
let holdFlaky = false;        // a flaky stream waits here before it fails
const flaked = new Set();     // the flaky prompts whose first stream already failed
let holdRetry = false;        // "flaky answer": the retry's answer waits for this
function lastUserText(msgs) {
  for (let i = msgs.length - 1; i >= 0; i--)
    if (msgs[i].role === "user") {
      const c = msgs[i].content;
      const t = Array.isArray(c) ? c.map(p => p.text || "").join(" ") : (c || "");
      return t.split("\n\n[current date/time")[0].trim();
    }
  return "";
}
const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    const body = JSON.parse(raw || "{}");
    /* the gateway also asks for the model list (GET /models): not a turn */
    if (req.method !== "POST" || !Array.isArray(body.messages)) { res.writeHead(404); return res.end("{}"); }
    seen.push(body);
    const msgs = body.messages || [];
    const last = msgs[msgs.length - 1] || {};
    const second = last.role === "tool";
    const q = lastUserText(msgs);
    const plain = q === "just answer";
    /* "flaky think" / "flaky none": the first stream thinks out loud and
       then fails; the gateway's retry (not streamed) answers, with other
       thinking or with none. */
    if (/^flaky/.test(q) && !second && body.stream && !flaked.has(q)) {
      flaked.add(q);
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write("data: " + JSON.stringify({ choices: [{ index: 0, delta: { role: "assistant", reasoning_content: STALE } }] }) + "\n\n");
      const breakOff = () => {
        if (res.destroyed) return;
        if (holdFlaky) return setTimeout(breakOff, 30);
        res.write("data: " + JSON.stringify({ error: { message: "overloaded", type: "server_error" } }) + "\n\n");
        res.end("data: [DONE]\n\n");
      };
      return breakOff();
    }
    const noThought = (q === "flaky none" && !second) || q === "flaky answer";
    if (q === "flaky answer") {
      /* the retry answers in words, with no thinking and no tool */
      const answer = () => {
        if (res.destroyed) return;
        if (holdRetry) return setTimeout(answer, 30);
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ id: "c", object: "chat.completion", model: "m",
          choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content: "Answered on the retry." } }],
          usage: { prompt_tokens: 3, completion_tokens: 3 } }));
      };
      return answer();
    }
    const think = second ? T2 : T1;
    const message = second || plain
      ? { role: "assistant", content: plain ? "A plain answer." : ANSWER }
      : { role: "assistant", content: null, tool_calls: [{ id: "c1", type: "function",
          function: { name: "write_file", arguments: JSON.stringify({ path: "out.txt", content: "x" }) } }] };
    const finish = message.tool_calls ? "tool_calls" : "stop";
    if (!body.stream) {
      if (!plain && !noThought) message.reasoning_content = think;
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify({ id: "c", object: "chat.completion", model: "m",
        choices: [{ index: 0, finish_reason: finish, message }], usage: { prompt_tokens: 3, completion_tokens: 3 } }));
    }
    res.writeHead(200, { "content-type": "text/event-stream" });
    const frame = o => res.write("data: " + JSON.stringify(o) + "\n\n");
    if (!plain && !noThought) {
      const half = Math.floor(think.length / 2);
      frame({ choices: [{ index: 0, delta: { role: "assistant", reasoning_content: think.slice(0, half) } }] });
      frame({ choices: [{ index: 0, delta: { reasoning_content: think.slice(half) } }] });
    }
    const rest = () => {
      if (res.destroyed) return;
      if (second && holdAnswer) return setTimeout(rest, 30);
      if (message.tool_calls)
        frame({ choices: [{ index: 0, delta: { tool_calls: message.tool_calls.map((t, i) => Object.assign({ index: i }, t)) } }] });
      else
        frame({ choices: [{ index: 0, delta: { content: message.content } }] });
      frame({ choices: [{ index: 0, delta: {}, finish_reason: finish }] });
      frame({ choices: [], usage: { prompt_tokens: 3, completion_tokens: 3 } });
      res.end("data: [DONE]\n\n");
    };
    rest();
  });
});

function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-thinking-e2e-"));
  const ws = path.join(home, "ws");
  fs.mkdirSync(ws);
  const cfgPath = path.join(home, "config.json");
  fs.writeFileSync(cfgPath, JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "gpt-5-mini" }],
    default_provider: "fake", default_model: "gpt-5-mini", thinking: "high",
    permissions_ask_before: "never", auto_router: { enabled: false }, tts: { engine: "beeps" },
    sandbox: { workspace: ws }, gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");

  const browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 860 }, colorScheme: "dark",
                                         permissions: ["clipboard-read", "clipboard-write"] });
  const page = await ctx.newPage();
  page.on("pageerror", e => fail("page error: " + e.message));
  page.on("dialog", d => d.accept());
  const ttsBodies = [], chatBodies = [], puts = [];
  page.on("request", r => {
    if (r.method() === "POST" && /\/v1\/tts$/.test(r.url())) ttsBodies.push(r.postData() || "");
    if (r.method() === "POST" && /\/v1\/chat\/completions$/.test(r.url())) chatBodies.push(JSON.parse(r.postData() || "{}"));
    if (r.method() === "PUT" && /\/v1\/config$/.test(r.url())) puts.push(JSON.parse(r.postData() || "{}"));
  });
  const button = async () => (await page.textContent("#b")).trim();
  const send = async (text, wait = true) => {
    await page.fill("#m", text); await page.press("#m", "Enter");
    if (wait) { await sleep(150); await until(async () => (await button()) === "Send", "the reply to " + text); }
  };
  /* The parts of a reply's bubble, in order: "think", "card", "text". */
  const layout = which => page.evaluate(n => {
    const bubs = [...document.querySelectorAll("#log .row.a .bub, #log .bub.md")].filter(b => b.classList.contains("md"));
    const bub = bubs[n < 0 ? bubs.length + n : n];
    if (!bub) return null;
    const parts = [];
    for (const el of bub.children) {
      if (el.matches("details.think-card"))
        parts.push({ kind: "think", open: el.open, live: el.classList.contains("live"),
                     text: el.querySelector(".th-body").textContent, markup: el.querySelectorAll(".th-body b").length,
                     shown: el.getClientRects().length > 0 });
      else if (el.matches("details.tool-card")) parts.push({ kind: "card", name: (el.querySelector(".tc-name") || {}).textContent });
      else if (el.matches(".msg-actions, .run-status, .run-tasks, .bg-send")) continue;
      else if ((el.textContent || "").trim()) parts.push({ kind: "text", text: el.textContent.trim() });
    }
    return parts;
  }, which);
  const kinds = parts => (parts || []).map(p => p.kind).join(",");
  const checkDone = (parts, where) => {
    if (kinds(parts) !== "think,card,think,text") return fail(where + ": the reply should be thinking, the tool card, thinking, the answer; got " + kinds(parts));
    if (parts[0].text !== T1 || parts[2].text !== T2) return fail(where + ": the blocks hold what each round thought: " + JSON.stringify([parts[0].text, parts[2].text]));
    if (parts[0].open || parts[2].open) return fail(where + ": the blocks should be collapsed");
    if (parts[0].markup) return fail(where + ": thinking was drawn as markup");
    if (parts[1].name !== "write_file" || parts[3].text !== ANSWER) return fail(where + ": the card and the answer: " + JSON.stringify(parts));
    if (parts[0].live || parts[2].live) return fail(where + ": a finished turn has no live block");
    return true;
  };

  try {
    await page.goto(base + "/");
    await page.waitForSelector("#m");
    /* This test reads the blocks collapsed: the Thinking button's middle
       state (webui_thinking_modes_e2e.js covers the three). */
    await page.evaluate(() => localStorage.setItem("pasclaw.thinking.v2", "shown"));
    await page.reload();
    await page.waitForSelector("#m");

    /* ---- while the turn runs ---- */
    holdAnswer = true;
    await send("think and write", false);
    await until(async () => { const p = await layout(-1); return p && kinds(p) === "think,card,think"; },
                "the first round's block, its card, and the live block of round two", 12000)
      .then(async () => {
        const p = await layout(-1);
        if (p[0].text !== T1) fail("mid-turn: the block before the card is round one's thinking: " + p[0].text);
        else if (p[2].text !== T2 || !p[2].live) fail("mid-turn: round two's thinking streams into a live block after the card: " + JSON.stringify(p[2]));
        else if (p[0].live) fail("mid-turn: a round that has called its tool is not live any more");
        else ok("mid-turn: round one's thinking is a block before its tool card; round two's streams live after it");
      })
      .catch(async e => fail(String(e.message) + " -- got " + kinds(await layout(-1))));
    /* open the first block mid-turn: the next paint must not shut it */
    await page.locator("#log details.think-card summary").first().click();
    holdAnswer = false;
    await until(async () => (await button()) === "Send", "the turn to finish");

    /* ---- the finished turn ---- */
    let parts = await layout(-1);
    /* the block opened by hand mid-turn is still open after the redraw */
    if (!parts[0] || !parts[0].open) fail("a block opened by hand mid-turn should stay open through the turn's end");
    else ok("a block opened by hand mid-turn stays open through the redraw at the turn's end");
    await page.locator("#log details.think-card summary").first().click();
    parts = await layout(-1);
    if (checkDone(parts, "the finished turn") === true)
      ok("the finished turn: a collapsed Thinking block before the tool card and one before the answer");
    await page.locator("#log details.think-card summary").first().click();
    parts = await layout(-1);
    if (!parts[0].open || parts[0].text !== T1 || !parts[0].shown) fail("a click should open the block on what was thought");
    else ok("a click opens a block: the thinking, as text");
    await page.locator("#log details.think-card summary").first().click();

    /* ---- thinking is not the reply ---- */
    const raw = await page.evaluate(() => activeTurns[activeTurns.length - 1].text);
    if (/should write the file|so I can answer/.test(raw)) fail("the reply's own text carries thinking: " + raw);
    await page.locator("#log .row.a").last().hover();
    await page.locator("#log .row.a").last().locator(".msg-actions button", { hasText: "copy" }).click();
    const clip = await page.evaluate(() => navigator.clipboard.readText());
    if (!clip.includes(ANSWER) || /should write the file|so I can answer/.test(clip)) fail("Copy copied thinking: " + JSON.stringify(clip));
    await page.locator("#log .row.a").last().locator(".msg-actions button", { hasText: "speak" }).click();
    await until(() => ttsBodies.length > 0, "the Speak request", 8000).catch(() => fail("Speak sent nothing"));
    if (ttsBodies.some(b => /should write the file|so I can answer/.test(b))) fail("Speak sent thinking to be read aloud: " + ttsBodies[0]);
    if (ttsBodies.length && !ttsBodies[0].includes("Wrote it")) fail("Speak should send the answer: " + ttsBodies[0]);
    await send("just answer");
    const later = seen[seen.length - 1];
    if (/should write the file|so I can answer/.test(JSON.stringify(later.messages))) fail("the next turn sent thinking back to the model as text");
    if (/should write the file|so I can answer/.test(JSON.stringify(chatBodies[chatBodies.length - 1]))) fail("the page sent thinking back to the gateway");
    parts = await layout(-1);
    if (kinds(parts) !== "text") fail("a reply from a model that thought nothing shows no Thinking block: " + kinds(parts));
    ok("thinking is not in Copy, not in Speak, not in the history sent back; a model that thought nothing shows none");

    /* ---- a second tool turn, then a reload ---- */
    await send("think and write");
    checkDone(await layout(-1), "the second tool turn");
    await page.reload();
    await page.waitForSelector("#m");
    await until(async () => (await page.locator("#log .bub.md").count()) === 3, "the conversation after a reload");
    const first = await layout(0), newest = await layout(-1);
    if (checkDone(first, "after a reload, the earlier turn") === true && checkDone(newest, "after a reload, the newest turn") === true)
      ok("a reload brings the blocks back in place: the newest turn's and an earlier turn's");
    if (kinds(await layout(1)) !== "text") fail("after a reload the plain reply still has no block: " + kinds(await layout(1)));

    /* ---- the toolbar toggle ---- */
    const shown = () => page.evaluate(() => [...document.querySelectorAll("#log details.think-card")].filter(d => d.getClientRects().length > 0).length);
    if ((await shown()) !== 4) fail("four blocks should be visible, got " + await shown());
    await page.click("#think-toggle");   /* collapsed -> expanded */
    if ((await shown()) !== 4) fail("expanded shows all four blocks, got " + await shown());
    await page.click("#think-toggle");   /* expanded -> hidden */
    if ((await shown()) !== 0) fail("the Thinking button should hide the blocks, " + (await shown()) + " still shown");
    if ((await page.evaluate(() => localStorage.getItem("pasclaw.thinking.v2"))) !== "hidden") fail("the choice is not remembered");
    if ((await page.locator("#log details.tool-card").count()) !== 2) fail("hiding thinking must leave the tool cards");
    await page.reload();
    await page.waitForSelector("#m");
    await until(async () => (await page.locator("#log .bub.md").count()) === 3, "the conversation after a second reload");
    if ((await shown()) !== 0) fail("hidden thinking should stay hidden after a reload");
    if ((await page.getAttribute("#think-toggle", "data-state")) !== "hidden") fail("the button should say it is hidden");
    await page.click("#think-toggle");
    if ((await shown()) !== 4) fail("the button should show the blocks again, got " + await shown());
    else ok("the Thinking button hides the blocks and shows them again, remembered across a reload");

    /* ---- this chat's own level ---- */
    if (seen.filter(b => b.reasoning_effort !== "high").length) fail("with thinking: high every request so far asks for high effort: " + seen.map(b => b.reasoning_effort));
    await page.click("#params-toggle");
    await page.waitForSelector("#p-think", { state: "visible" });
    await page.selectOption("#p-think", "low");
    await send("just answer");
    if (chatBodies[chatBodies.length - 1].thinking !== "low") fail("the chat's own level should ride the request: " + chatBodies[chatBodies.length - 1].thinking);
    if (seen[seen.length - 1].reasoning_effort !== "low") fail("and reach the model: " + seen[seen.length - 1].reasoning_effort);
    await page.selectOption("#p-think", "");
    await send("just answer");
    if ("thinking" in chatBodies[chatBodies.length - 1]) fail("following Settings sends no level of its own");
    if (seen[seen.length - 1].reasoning_effort !== "high") fail("following Settings: " + seen[seen.length - 1].reasoning_effort);
    else ok("Parameters' Thinking select sends this chat's own level; \"As in Settings\" sends none");

    /* ---- Settings ---- */
    await page.goto(base + "/#settings");
    await page.waitForSelector('#config-form .set-row[data-path="default_provider"]');
    await page.fill("#set-q", "thinking level");
    const row = page.locator('#config-form .set-row[data-path="thinking"]');
    await until(async () => await row.isVisible(), "the Thinking level row");
    const sel = row.locator("select");
    const opts = await sel.locator("option").evaluateAll(os => os.map(o => o.value));
    if (opts.join(",") !== "default,off,low,medium,high") fail("the Thinking level select offers: " + opts);
    if ((await sel.inputValue()) !== "high") fail("it should show the configured level, got " + await sel.inputValue());
    if (!/between tool calls/.test(await row.locator(".set-desc").textContent())) fail("its description should say what a higher level does");
    await sel.selectOption("medium");
    await page.click("#config-save");
    await until(() => puts.length === 1, "the Settings PUT");
    await until(async () => /^Saved\./.test((await page.textContent("#config-status")).trim()), "the saved status");
    const status = (await page.textContent("#config-status")).trim();
    if (puts[0].thinking !== "medium") fail("PUT: thinking should be medium: " + puts[0].thinking);
    if (!/1 change applied now/.test(status)) fail("thinking should apply on save, not after a restart: " + status);
    if (JSON.parse(fs.readFileSync(cfgPath, "utf8")).thinking !== "medium") fail("disk: thinking");
    await page.goto(base + "/");
    await page.waitForSelector("#m");
    await until(async () => (await page.locator("#log .bub.md").count()) >= 3, "the chat again");
    await send("just answer");
    if (seen[seen.length - 1].reasoning_effort !== "medium") fail("the next turn should use the saved level: " + seen[seen.length - 1].reasoning_effort);
    else ok("Settings: the Thinking level select saves, applies at once, and the next turn uses it");

    /* ---- a stream that thinks, then fails; the retry answers ---- */
    const staleAnywhere = () => page.evaluate(() =>
      /Stale: this stream/.test(document.querySelector("#log").textContent) ||
      /Stale: this stream/.test(JSON.stringify(activeTurns)));
    for (const [prompt, want, what] of [
      ["flaky think", "think,card,think,text", "the retry's thinking takes the block's place"],
      ["flaky none", "card,think,text", "a retry that thought nothing leaves no block for the round"]]) {
      await page.click("#session-new");
      holdFlaky = true;
      await send(prompt, false);
      await until(async () => { const p = await layout(-1); return p && kinds(p) === "think" && p[0].text === STALE; },
                  "the failing stream's thinking in a live block", 12000)
        .catch(async e => fail(prompt + ": " + e.message + " -- got " + JSON.stringify(await layout(-1))));
      holdFlaky = false;
      await until(async () => (await button()) === "Send", "the retried turn to finish", 30000);
      const p = await layout(-1);
      if (kinds(p) !== want) fail(prompt + ": " + what + "; got " + kinds(p) + " " + JSON.stringify(p));
      else if (want.startsWith("think") && p[0].text !== T1) fail(prompt + ": the block should hold the retry's thinking: " + p[0].text);
      else if (await staleAnywhere()) fail(prompt + ": the failed stream's thinking is still in the chat or the turn");
      else ok("a stream that thought and failed: " + what);
    }
    /* the retry answers in words and thought nothing: the stale block is
       gone while the answer is still on its way, not only once it is drawn */
    await page.click("#session-new");
    holdFlaky = true; holdRetry = true;
    await send("flaky answer", false);
    await until(async () => { const p = await layout(-1); return p && kinds(p) === "think" && p[0].text === STALE; },
                "the failing stream's thinking before the answering retry", 12000)
      .catch(e => fail("flaky answer: " + e.message));
    holdFlaky = false;
    await until(() => page.evaluate(() => {
      const bub = [...document.querySelectorAll("#log .bub")].pop();
      return !!bub && !bub.querySelector("details.think-card") && !!bub.querySelector(":scope > .run-status");
    }), "the stale block to go while the retry is still answering", 15000)
      .then(() => ok("thinking taken back leaves the reply at once, while the turn still runs"))
      .catch(e => fail("flaky answer: " + e.message));
    holdRetry = false;
    await until(async () => (await button()) === "Send", "the retried answer", 30000);
    const pa = await layout(-1);
    if (kinds(pa) !== "text" || pa[0].text !== "Answered on the retry." || await staleAnywhere())
      fail("flaky answer: only the retry's answer should remain: " + JSON.stringify(pa));
  } catch (e) {
    fail(String(e && e.stack || e));
  } finally {
    await browser.close().catch(() => {});
    gw.kill();
    provider.close();
    if (failures) console.log(gwLog.slice(-3000));
    fs.rmSync(home, { recursive: true, force: true });
  }
  if (failures) { console.log("webui_thinking_e2e: " + failures + " failure(s)"); process.exit(1); }
  console.log("ok - web UI thinking tests passed");
  process.exit(0);
})();
