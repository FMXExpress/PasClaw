#!/usr/bin/env node
/* The web UI's thinking display: three states, and markdown.

   Against the real binary with "thinking": "high" and a stand-in
   OpenAI-compatible model in this script, whose every round thinks in
   markdown (a heading, lists, a code fence, a link, a bare URL, and an
   <img onerror> and a <script> that must stay inert) before calling a
   tool, four rounds of it before the answer:

     - one toolbar button cycles Hidden -> Shown (collapsed) -> Expanded
       -> Hidden; its glyph, data-state, aria-label and tooltip name the
       state and what a click does next; no aria-pressed; it works from
       the keyboard;
     - Hidden: no block visible; Shown: every block visible and closed;
       Expanded: every block visible and open -- the cards already drawn
       and the ones drawn after;
     - the choice survives a reload; the old key (pasclaw.thinking.v1)
       migrates: "0" to Hidden, "1" and nothing to the default;
     - the live block of a round still thinking, stopped inside an
       unclosed code fence, in each state: hidden / closed / open, its
       partial markdown drawn (the open fence as a code block), and the
       page's layout intact;
     - a block opened or closed by hand stays so through the rest of the
       turn and the redraw at its end, until the state changes again;
     - the body is markdown, drawn by the reply's renderer: heading,
       lists, code block, links that open in a new tab; the <img> and
       <script> are text, never elements, and nothing ran;
     - the peek line is plain text: the first line without its markers.

   With SHOTS=<dir> it also writes screenshots (deviceScaleFactor 2, light
   and dark, each state). `--before` only takes the screenshots a build
   without the three states can: the default and hidden.

   usage: node webui_thinking_modes_e2e.js <pasclaw-binary> [--before] */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_thinking_modes_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
const BEFORE = process.argv.includes("--before");
const SHOTS = process.env.SHOTS || "";
if (SHOTS) fs.mkdirSync(SHOTS, { recursive: true });

/* The state a fresh browser starts in. */
const DEFAULT_STATE = "expanded";

let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(50); }
  throw new Error("timed out waiting for " + what);
}

/* ---------------------------------------------------------------- model */
const ROUNDS = 4;
const FENCE = "```";
function thought(r) {
  const extra = r === 2
    ? ["", "Longer this round, to see how a long block reads:"].concat(
        Array.from({ length: 10 }, (_, k) => "- consideration " + (k + 1) + ": the file must say exactly what was asked, nothing more"))
    : [];
  return [
    "## Step " + r + ": plan",
    "- read the **config** first",
    "- then write `f" + r + ".txt`",
    "",
    "1. check [the docs](https://example.com/docs/" + r + ")",
    "2. compare with https://example.org/ref",
    "",
    '<img src=x onerror="window.__pwn=1"><script>window.__pwn=2</script>',
    "",
    FENCE + "js",
    "const step = " + r + ";",
    FENCE,
  ].concat(extra, ["Done with step " + r + "."]).join("\n");
}
const FINAL_THOUGHT = "All **four** files are there; time to answer.";
const ANSWER = "Wrote f0.txt to f3.txt, as asked.";
/* Where a held stream stops: inside the code fence, before it closes. */
const HOLD_CUT = thought(1).indexOf("const step");
let holdRound = -1;            // the round whose thinking stops at HOLD_CUT until released
let held = false;              // a stream is waiting there now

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
    if (req.method !== "POST" || !Array.isArray(body.messages)) { res.writeHead(404); return res.end("{}"); }
    const msgs = body.messages;
    let at = msgs.length - 1;
    while (at >= 0 && msgs[at].role !== "user") at--;
    const round = msgs.slice(at + 1).filter(m => m.role === "tool").length;
    const plain = lastUserText(msgs) === "just answer";
    const think = plain ? "" : round < ROUNDS ? thought(round) : FINAL_THOUGHT;
    const message = plain || round >= ROUNDS
      ? { role: "assistant", content: plain ? "A plain answer." : ANSWER }
      : { role: "assistant", content: null, tool_calls: [{ id: "c" + round, type: "function",
          function: { name: "write_file", arguments: JSON.stringify({ path: "f" + round + ".txt", content: "step " + round }) } }] };
    const finish = message.tool_calls ? "tool_calls" : "stop";
    if (!body.stream) {
      if (think) message.reasoning_content = think;
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify({ id: "c", object: "chat.completion", model: "m",
        choices: [{ index: 0, finish_reason: finish, message }], usage: { prompt_tokens: 3, completion_tokens: 3 } }));
    }
    res.writeHead(200, { "content-type": "text/event-stream" });
    const frame = o => res.write("data: " + JSON.stringify(o) + "\n\n");
    const cut = round === holdRound ? HOLD_CUT : Math.floor(think.length / 2);
    if (think) frame({ choices: [{ index: 0, delta: { role: "assistant", reasoning_content: think.slice(0, cut) } }] });
    const rest = () => {
      if (res.destroyed) return;
      if (round === holdRound) { held = true; return setTimeout(rest, 30); }
      held = false;
      if (think) frame({ choices: [{ index: 0, delta: { reasoning_content: think.slice(cut) } }] });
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
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-thinkmodes-e2e-"));
  const ws = path.join(home, "ws");
  fs.mkdirSync(ws);
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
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
  const contexts = [];
  const newPage = async scheme => {
    const ctx = await browser.newContext({ viewport: { width: 1180, height: 900 }, deviceScaleFactor: 2, colorScheme: scheme });
    contexts.push(ctx);
    const page = await ctx.newPage();
    page.on("pageerror", e => fail("page error: " + e.message));
    page.on("dialog", d => d.accept());
    return page;
  };
  const shot = async (page, name) => {
    if (!SHOTS) return;
    await page.evaluate(() => { const l = document.querySelector("#log"); if (l) l.scrollTop = 0; });
    await sleep(120);
    await page.screenshot({ path: path.join(SHOTS, name + ".png") });
  };
  const button = async page => (await page.textContent("#b")).trim();
  const send = async (page, text, wait = true) => {
    await page.fill("#m", text); await page.press("#m", "Enter");
    if (wait) { await sleep(150); await until(async () => (await button(page)) === "Send", "the reply to " + text, 30000); }
  };
  const cards = page => page.evaluate(() => [...document.querySelectorAll("#log details.think-card")].map(d => ({
    open: d.open, shown: d.getClientRects().length > 0, live: d.classList.contains("live"),
    peek: (d.querySelector(".th-peek") || {}).textContent || "",
  })));
  const counts = async page => {
    const c = await cards(page);
    return { n: c.length, shown: c.filter(x => x.shown).length, open: c.filter(x => x.open).length };
  };
  const state = page => page.getAttribute("#think-toggle", "data-state");
  const NEXT = { hidden: "shown", shown: "expanded", expanded: "hidden" };
  const WORD = { hidden: "hidden", shown: "collapsed", expanded: "expanded" };
  const DOES = { hidden: "show collapsed", shown: "expand", expanded: "hide" };
  const checkState = async (page, want, total, where) => {
    const st = await state(page);
    if (st !== want) return fail(where + ": data-state should be " + want + ", is " + st);
    const c = await counts(page);
    const exp = want === "hidden" ? { shown: 0, open: null } : want === "shown" ? { shown: total, open: 0 } : { shown: total, open: total };
    if (c.n !== total) return fail(where + ": " + total + " blocks expected, " + c.n + " drawn");
    if (c.shown !== exp.shown) return fail(where + ": " + exp.shown + " visible expected, " + c.shown);
    if (exp.open !== null && c.open !== exp.open) return fail(where + ": " + exp.open + " open expected, " + c.open);
    const label = await page.getAttribute("#think-toggle", "aria-label");
    const title = await page.getAttribute("#think-toggle", "title");
    const wantLabel = "Thinking: " + WORD[want] + " \u2014 click to " + DOES[want];
    if (label !== wantLabel) return fail(where + ": aria-label " + JSON.stringify(label) + ", want " + JSON.stringify(wantLabel));
    if (!title || title.indexOf(wantLabel) !== 0) return fail(where + ": the tooltip should start with the label: " + JSON.stringify(title));
    if (await page.getAttribute("#think-toggle", "aria-pressed") !== null) return fail(where + ": a three-state button has no aria-pressed");
    const glyph = await page.getAttribute("#think-toggle svg use", "href");
    const wantGlyph = { hidden: "#i-think-off", shown: "#i-think", expanded: "#i-think-open" }[want];
    if (glyph !== wantGlyph) return fail(where + ": glyph " + glyph + ", want " + wantGlyph);
    return true;
  };

  try {
    /* ==================================================== --before */
    if (BEFORE) {
      for (const scheme of ["dark", "light"]) {
        const page = await newPage(scheme);
        await page.goto(base + "/");
        await page.waitForSelector("#m");
        await send(page, "long turn");
        await shot(page, "before-" + scheme + "-default");
        await page.click("#think-toggle");
        await shot(page, "before-" + scheme + "-hidden");
        await page.click("#think-toggle");
        await page.locator("#log details.think-card summary").first().click();
        await shot(page, "before-" + scheme + "-one-open");
        await page.close();
      }
      console.log("  before screenshots in " + (SHOTS || "(SHOTS not set)"));
      return;
    }

    const page = await newPage("dark");
    await page.goto(base + "/");
    await page.waitForSelector("#m");

    /* ---- migration of the old key ---- */
    for (const [old, want] of [["0", "hidden"], ["1", DEFAULT_STATE], [null, DEFAULT_STATE]]) {
      await page.evaluate(o => {
        localStorage.removeItem("pasclaw.thinking.v2");
        if (o === null) localStorage.removeItem("pasclaw.thinking.v1"); else localStorage.setItem("pasclaw.thinking.v1", o);
      }, old);
      await page.reload(); await page.waitForSelector("#m");
      const st = await state(page);
      const kept = await page.evaluate(() => [localStorage.getItem("pasclaw.thinking.v1"), localStorage.getItem("pasclaw.thinking.v2")]);
      if (st !== want) fail("old key " + JSON.stringify(old) + " should start " + want + ", got " + st);
      else if (kept[0] !== null) fail("the old key should be gone after the migration: " + kept[0]);
      else if (old !== null && kept[1] !== want) fail("the migrated state should be saved under the new key: " + kept[1]);
    }
    ok("the old key migrates: \"0\" to hidden, \"1\" and none to " + DEFAULT_STATE + "; the old key is removed");

    /* ---- a long tool-heavy turn, drawn in the default state ---- */
    await send(page, "long turn");
    const total = ROUNDS + 1;
    if (await checkState(page, DEFAULT_STATE, total, "a fresh browser's finished turn") === true)
      ok("a fresh browser shows thinking " + DEFAULT_STATE + ": " + total + " blocks");

    /* ---- markdown, sanitised; the peek plain ---- */
    const md = await page.evaluate(() => {
      const b = document.querySelector("#log details.think-card .th-body");
      const a = b.querySelector('a[href="https://example.com/docs/0"]');
      const bare = b.querySelector('a[href="https://example.org/ref"]');
      return {
        h2: (b.querySelector("h2") || {}).textContent || "",
        ul: b.querySelectorAll("ul > li").length, ol: b.querySelectorAll("ol > li").length,
        strong: (b.querySelector("strong") || {}).textContent || "",
        ic: (b.querySelector("code.ic") || {}).textContent || "",
        code: (b.querySelector(".code-wrap pre code") || {}).textContent || "",
        link: a ? [a.textContent, a.target, a.rel] : null, bare: bare ? [bare.target, bare.rel] : null,
        imgs: b.querySelectorAll("img").length, scripts: b.querySelectorAll("script").length,
        handlers: [...b.querySelectorAll("*")].filter(e => [...e.attributes].some(x => /^on/i.test(x.name))).length,
        text: b.textContent, pwn: window.__pwn,
        fence: /```/.test(b.textContent),
        ws: getComputedStyle(b).whiteSpace,
      };
    });
    if (md.h2 !== "Step 0: plan") fail("the heading should be an h2: " + JSON.stringify(md.h2));
    else if (md.ul !== 2 || md.ol !== 2) fail("the lists: ul " + md.ul + ", ol " + md.ol);
    else if (md.strong !== "config" || md.ic !== "f0.txt") fail("inline markup: " + JSON.stringify([md.strong, md.ic]));
    else if (md.code !== "const step = 0;" || md.fence) fail("the code fence should be a code block: " + JSON.stringify(md.code));
    else if (!md.link || md.link[0] !== "the docs" || md.link[1] !== "_blank" || md.link[2] !== "noopener") fail("the link: " + JSON.stringify(md.link));
    else if (!md.bare || md.bare[0] !== "_blank") fail("the bare URL should be a link too: " + JSON.stringify(md.bare));
    else ok("thinking is drawn as markdown: heading, lists, inline code, a code block, links that open in a new tab");
    if (md.imgs || md.scripts || md.handlers || md.pwn !== undefined) fail("markup in thinking became elements: " + JSON.stringify(md));
    else if (md.text.indexOf('<img src=x onerror="window.__pwn=1"><script>window.__pwn=2</script>') < 0) fail("the markup should show as text: " + md.text);
    else ok("an <img onerror> and a <script> in thinking are shown as text: no element, no handler, nothing ran");
    const peeks = (await cards(page)).map(c => c.peek);
    if (peeks[0] !== "Step 0: plan" || peeks[total - 1] !== "All four files are there; time to answer.")
      fail("the peek is the first line without its markers: " + JSON.stringify(peeks));
    else ok("the peek line is plain text: " + JSON.stringify(peeks[0]) + ", " + JSON.stringify(peeks[total - 1]));
    const pk = await page.evaluate(() => document.querySelector("#log details.think-card .th-peek").children.length);
    if (pk) fail("the peek line holds elements");

    /* ---- the cycle, by mouse and keyboard, with screenshots ---- */
    let st = DEFAULT_STATE;
    for (let k = 0; k < 3; k++) {
      await shot(page, "after-dark-" + st);
      const by = k === 1 ? "keyboard" : "mouse";
      if (by === "keyboard") { await page.focus("#think-toggle"); await page.keyboard.press("Enter"); }
      else await page.click("#think-toggle");
      st = NEXT[st];
      if (await checkState(page, st, total, "after a " + by + " click") === true)
        ok("a " + by + " click moves to " + st);
      const saved = await page.evaluate(() => localStorage.getItem("pasclaw.thinking.v2"));
      if (saved !== st) fail("the state should be saved: " + saved);
    }
    await page.focus("#think-toggle"); await page.keyboard.press("Space");
    st = NEXT[st];
    if (await checkState(page, st, total, "after Space") === true) ok("Space works too");

    /* ---- every state survives a reload ---- */
    for (const want of ["hidden", "shown", "expanded"]) {
      while (await state(page) !== want) await page.click("#think-toggle");
      await page.reload(); await page.waitForSelector("#m");
      await until(async () => (await counts(page)).n === total, "the turn after a reload");
      await checkState(page, want, total, "after a reload in " + want);
    }
    ok("each state survives a reload, applied to the turn drawn from the saved chat");

    /* ---- the live block, held inside an open code fence, in each state ---- */
    for (const want of ["hidden", "shown", "expanded"]) {
      while (await state(page) !== want) await page.click("#think-toggle");
      await page.click("#session-new");
      holdRound = 1;
      await send(page, "long turn", false);
      await until(() => held, "the stream held inside the fence");
      await until(async () => (await cards(page)).some(c => c.live), "the live block");
      const live = await page.evaluate(() => {
        const d = [...document.querySelectorAll("#log details.think-card")].find(x => x.classList.contains("live"));
        const b = d.querySelector(".th-body"), bub = d.closest(".bub"), log = document.querySelector("#log");
        const r = d.getBoundingClientRect(), rb = bub.getBoundingClientRect();
        return { open: d.open, shown: d.getClientRects().length > 0,
                 code: (b.querySelector(".code-wrap pre code") || {}).textContent, fence: /```/.test(b.textContent),
                 h2: !!b.querySelector("h2"),
                 inside: r.left >= rb.left - 1 && r.right <= rb.right + 1,
                 hscroll: log.scrollWidth > log.clientWidth + 1 };
      });
      const exp = { hidden: [false, false], shown: [true, false], expanded: [true, true] }[want];
      if (live.shown !== exp[0] || (want !== "hidden" && live.open !== exp[1]))
        fail("live block in " + want + ": shown " + live.shown + ", open " + live.open);
      else if (!live.h2 || live.code !== "" || live.fence)
        fail("live block in " + want + ": the partial markdown, its fence still open, should be a heading and an empty code block: " + JSON.stringify(live));
      else if (want !== "hidden" && (!live.inside || live.hscroll))
        fail("live block in " + want + ": it should stay inside its bubble with no sideways scroll: " + JSON.stringify(live));
      else ok("the live block in " + want + ": " + (want === "hidden" ? "not shown" : want === "shown" ? "shown closed" : "shown open") +
              ", its open code fence drawn as a code block, the layout intact");
      if (want === "expanded") {
        await shot(page, "after-dark-live-expanded");
        /* close the first block by hand while the turn runs */
        await page.locator("#log details.think-card summary").first().click();
      }
      holdRound = -1;
      await until(async () => (await button(page)) === "Send", "the held turn to finish", 30000);
      if (want === "expanded") {
        const c = await cards(page);
        if (c[0].open || c.slice(1).some(x => !x.open))
          fail("a block closed by hand stays closed through the turn and its end; the rest stay open: " + JSON.stringify(c.map(x => x.open)));
        else ok("a block closed by hand mid-turn stays closed after later paints and the redraw at the end; the others stay open");
        await page.click("#think-toggle");   /* hidden */
        await page.click("#think-toggle");   /* shown: every block closed */
        await page.click("#think-toggle");   /* expanded: every block open, the hand-closed one too */
        if ((await counts(page)).open !== total) fail("a change of state applies to the hand-closed block too");
        else ok("a change of state takes over the hand-toggled block again");
        /* and in Shown, one opened by hand stays open through a redraw */
        await page.click("#think-toggle"); await page.click("#think-toggle");
        await page.locator("#log details.think-card summary").nth(2).click();
        await send(page, "just answer");
        const c2 = await cards(page);
        if (!c2[2].open || c2.filter(x => x.open).length !== 1) fail("in Shown a block opened by hand stays open through the next turn's redraw: " + JSON.stringify(c2.map(x => x.open)));
        else ok("in Shown, a block opened by hand stays open through the next turn's redraw");
      }
    }

    /* ---- light ---- */
    const lpage = await newPage("light");
    await lpage.goto(base + "/");
    await lpage.waitForSelector("#m");
    await lpage.evaluate(() => localStorage.removeItem("pasclaw.thinking.v2"));
    await lpage.reload(); await lpage.waitForSelector("#m");
    await send(lpage, "long turn");
    for (let k = 0; k < 3; k++) {
      const s = await state(lpage);
      await shot(lpage, "after-light-" + s);
      await lpage.click("#think-toggle");
    }
    const lit = await lpage.evaluate(() => {
      const b = document.querySelector("#think-toggle");
      const cs = getComputedStyle(b);
      return { lite: document.documentElement.classList.contains("lite"), color: cs.color };
    });
    if (!lit.lite) fail("the light page should be in the light theme");
    else ok("light theme: the three states drawn (screenshots)");
  } catch (e) {
    fail(String(e && e.stack || e));
  } finally {
    for (const c of contexts) await c.close().catch(() => {});
    await browser.close().catch(() => {});
    gw.kill();
    provider.close();
    if (failures) console.log(gwLog.slice(-3000));
    fs.rmSync(home, { recursive: true, force: true });
  }
  if (failures) { console.log("webui_thinking_modes_e2e: " + failures + " failure(s)"); process.exit(1); }
  console.log("ok - web UI thinking display tests passed");
  process.exit(0);
})();
