#!/usr/bin/env node
/* The web UI's Chat page: what its visual pass added must keep working.

   Against the real binary, with a fake OpenAI-compatible provider in this
   script, driven through headless Chromium:

     - an empty chat shows the welcome (what the page is for, the keys);
       the first message puts it away;
     - a markdown table in a reply is drawn as a table: header cells,
       column alignment from the delimiter row, and HTML in a cell drawn
       as text, never as markup;
     - a code block's Copy button puts the code on the clipboard and says
       "Copied", keeping its icon;
     - a tool card's parts are drawn (tool-view.js): its JSON arguments as
       a tree, with Raw showing them as they came and Copy copying that;
     - links and images: an image whose URL a tool returned shows inline;
       one the model wrote that no tool returned is held -- not fetched --
       until Show; a bare URL is a link; [1](url) citations are numbered
       pills, and the reply ends with its sources;
     - a failed tool call is marked "failed" on its card;
     - a finished reply, redrawn as markdown, ends in view: the redraw
       used to scroll to each row before filling it, leaving the last
       reply below the fold;
     - Send turns into Stop (a different-looking button) while a reply runs;
     - a reply streaming in does not pull a reader who scrolled up back to
       the bottom; a "Latest" button appears instead, and takes them down;
     - a turn in flight says so under its reply for as long as it runs:
       "Thinking..." and the seconds so far while the model is silent, still
       there under a tool's card while the model works on its result, gone
       once the turn is done;
     - the turn's checklist (todo_write) is pinned between the reply and
       that line while it has open items: done/total, the done ones ticked,
       the first open one current; a finished list is not pinned, and the
       list goes with the turn;
     - a turn that runs out of tool steps ends with the model's summary and
       a one-line notice, with a Continue button under it; Continue sends
       "continue", and the button is gone once that reply has an answer.

   Needs node with Playwright and a Chromium; skips when Playwright is not
   installed. usage: node webui_chat_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_chat_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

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
const CODE = "begin\n  WriteLn('<hi>');\nend.";
const TABLE_REPLY = [
  "Compared:",
  "",
  "| Name | Score | Note |",
  "|:---|---:|:---:|",
  "| alpha | 10 | <b>bold?</b> |",
  "| beta | 2 | plain |",
  "",
  "```pascal", CODE, "```",
].join("\n");
const LIMIT_SUMMARY = "Finished: looked for the file. Unfinished: the fix. Next: create the file.";
let slowGo = false;           // the slow reply streams only once released
let slowToolGo = false;       // the answer after "slow tool"'s call waits for this
const imgHits = new Set();    // the images the browser fetched from the fake
const PNG = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==", "base64");
function lastUserText(msgs) {
  for (let i = msgs.length - 1; i >= 0; i--)
    if (msgs[i].role === "user") {
      const c = msgs[i].content;
      const t = Array.isArray(c) ? c.map(p => p.text || "").join(" ") : (c || "");
      return t.split("\n\n[current date/time")[0].trim();
    }
  return "";
}
function reply(res, stream, message, finish, pieces, gap) {
  if (!stream) {
    const out = JSON.stringify({ id: "c", object: "chat.completion", model: "m",
      choices: [{ index: 0, finish_reason: finish, message }], usage: { prompt_tokens: 3, completion_tokens: 3 } });
    res.writeHead(200, { "content-type": "application/json" });
    return res.end(out);
  }
  res.writeHead(200, { "content-type": "text/event-stream" });
  const frame = o => res.write("data: " + JSON.stringify(o) + "\n\n");
  const end = () => {
    frame({ choices: [{ index: 0, delta: {}, finish_reason: finish }] });
    frame({ choices: [], usage: { prompt_tokens: 3, completion_tokens: 3 } });
    res.end("data: [DONE]\n\n");
  };
  if (message.tool_calls) {
    frame({ choices: [{ index: 0, delta: { role: "assistant", tool_calls: message.tool_calls.map((t, i) => Object.assign({ index: i }, t)) } }] });
    return end();
  }
  const parts = pieces || [message.content];
  let i = 0;
  const tick = () => {
    if (res.destroyed) return;
    if (i < parts.length) { frame({ choices: [{ index: 0, delta: { content: parts[i++] } }] }); setTimeout(tick, gap || 0); return; }
    end();
  };
  tick();
}
const provider = http.createServer((req, res) => {
  if (req.method === "GET" && /\.png$/.test(req.url)) {
    imgHits.add(req.url);
    res.writeHead(200, { "Content-Type": "image/png", "Content-Length": PNG.length });
    return res.end(PNG);
  }
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    const body = JSON.parse(raw || "{}");
    const msgs = body.messages || [];
    const last = msgs[msgs.length - 1] || {};
    const q = lastUserText(msgs);
    if (last.role === "tool" && q === "show the art") {
      const host = req.headers.host;
      return reply(res, body.stream, { role: "assistant", content:
        "Here is the art:\n\n![art](http://" + host + "/art.png)\n\n" +
        "And one no tool gave: ![other](http://" + host + "/other.png)\n\n" +
        "Play it at http://" + host + "/play/1 -- it is fast [3](https://a.example/x) and " +
        "cheap [1](https://b.example/y), and fast [3](https://a.example/x)." }, "stop");
    }
    /* Never done: a tool call on every step, and the summary only when the
       gateway switches tools off at the step limit. */
    if (body.tool_choice === "none")   /* its last user message is the gateway's instruction */
      return reply(res, body.stream, { role: "assistant", content: LIMIT_SUMMARY }, "stop");
    if (q === "never done") {
      return reply(res, body.stream, { role: "assistant", content: null, tool_calls: [{ id: "n" + msgs.length, type: "function",
        function: { name: "read_file", arguments: JSON.stringify({ path: "no-such-file.txt" }) } }] }, "tool_calls");
    }
    if (q === "show the art")
      return reply(res, body.stream, { role: "assistant", content: null, tool_calls: [{ id: "a1", type: "function",
        function: { name: "read_file", arguments: JSON.stringify({ path: "art.txt" }) } }] }, "tool_calls");
    if (last.role === "tool") {
      const answer = () => reply(res, body.stream, { role: "assistant", content: "looked" }, "stop");
      if (q !== "slow tool" && q !== "slow tasks" && q !== "done tasks") return answer();
      const wait = () => { if (res.destroyed) return; if (!slowToolGo) return setTimeout(wait, 30); answer(); };
      return wait();
    }
    if (q === "slow tool")
      return reply(res, body.stream, { role: "assistant", content: null, tool_calls: [{ id: "s1", type: "function",
        function: { name: "read_file", arguments: JSON.stringify({ path: "no-such-file.txt" }) } }] }, "tool_calls");
    if (q === "slow tasks" || q === "done tasks") {
      const checklist = q === "slow tasks"
        ? "- [x] read the code\n- [ ] write the fix\n- [ ] run the tests"
        : "- [x] read the code\n- [x] write the fix";
      return reply(res, body.stream, { role: "assistant", content: null, tool_calls: [{ id: "t1", type: "function",
        function: { name: "todo_write", arguments: JSON.stringify({ checklist }) } }] }, "tool_calls");
    }
    if (q === "table please") return reply(res, body.stream, { role: "assistant", content: TABLE_REPLY }, "stop");
    if (q === "fail a tool")
      return reply(res, body.stream, { role: "assistant", content: null, tool_calls: [{ id: "r1", type: "function",
        function: { name: "read_file", arguments: JSON.stringify({ path: "no-such-file.txt" }) } }] }, "tool_calls");
    if (q === "slow reply") {
      const wait = () => {
        if (res.destroyed) return;
        if (!slowGo) return setTimeout(wait, 30);
        const lines = Array.from({ length: 40 }, (_, k) => "streamed line " + k + "\n\n");
        reply(res, body.stream, { role: "assistant", content: lines.join("") }, "stop", lines, 40);
      };
      return wait();
    }
    reply(res, body.stream, { role: "assistant", content: "answer to " + q + "\n\n" + "a paragraph of filler text. ".repeat(12) }, "stop");
  });
});

function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-chat-e2e-"));
  const ws = path.join(home, "ws");
  fs.mkdirSync(ws);
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m",
    sandbox: { workspace: ws }, gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");

  const browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 860 }, colorScheme: "dark",
                                         permissions: ["clipboard-read", "clipboard-write"] });
  const page = await ctx.newPage();
  page.on("pageerror", e => fail("page error: " + e.message));
  page.on("dialog", d => d.dismiss());
  const button = async () => (await page.textContent("#b")).trim();
  const send = async (text, wait = true) => {
    await page.fill("#m", text); await page.press("#m", "Enter");
    if (wait) { await sleep(150); await until(async () => (await button()) === "Send", "the reply to " + text); }
  };
  const visible = sel => page.locator(sel).isVisible();

  try {
    await page.goto(base + "/");
    await page.waitForSelector("#m");

    /* ---- the empty chat ---- */
    if (!(await visible("#chat-empty"))) fail("an empty chat shows no welcome");
    else if (!/Enter/.test(await page.textContent("#chat-empty"))) fail("the welcome does not name the keys");
    else ok("an empty chat shows the welcome");

    /* ---- a table, a code block ---- */
    await send("table please");
    if (await visible("#chat-empty")) fail("the welcome is still drawn over a conversation");
    const t = await page.evaluate(() => {
      const tb = document.querySelector("#log .md table");
      if (!tb) return null;
      return {
        th: [...tb.querySelectorAll("thead th")].map(c => c.textContent),
        align: [...tb.querySelectorAll("thead th")].map(c => getComputedStyle(c).textAlign),
        rows: tb.querySelectorAll("tbody tr").length,
        cell: tb.querySelector("tbody tr td:nth-child(3)").textContent,
        markup: !!tb.querySelector("tbody b"),
      };
    });
    if (!t) fail("a markdown table in a reply is not drawn as a table");
    else {
      if (t.th.join("|") !== "Name|Score|Note") fail("table header: " + t.th.join("|"));
      if (t.align.join("|") !== "left|right|center") fail("table alignment: " + t.align.join("|"));
      if (t.rows !== 2) fail("table rows: " + t.rows);
      if (t.markup || t.cell !== "<b>bold?</b>") fail("HTML in a table cell is not drawn as text: " + t.cell);
      if (!t.markup && t.rows === 2 && t.th.length === 3) ok("a markdown table is drawn as a table, its cells as text");
    }
    const copyBtn = page.locator("#log .code-wrap .copy-btn").first();
    await copyBtn.click();
    await until(async () => /Copied/.test(await copyBtn.textContent()), "Copied on the code block's button", 3000).catch(() => {});
    const clip = await page.evaluate(() => navigator.clipboard.readText());
    if (clip !== CODE) fail("the code block's Copy put this on the clipboard: " + JSON.stringify(clip));
    else if (!/Copied/.test(await copyBtn.textContent())) fail("the Copy button does not say Copied");
    else if (!(await copyBtn.locator("svg").count())) fail("the Copy button lost its icon");
    else ok("a code block's Copy copies the code and says Copied");

    /* ---- links, images and sources ---- */
    fs.writeFileSync(path.join(ws, "art.txt"), "the art: http://127.0.0.1:" + pport + "/art.png\n");
    await send("show the art");
    await until(async () => await page.locator("#log .md-sources").count() > 0, "the reply with the art");
    const art = await page.evaluate(() => {
      const md = [...document.querySelectorAll("#log .md")].pop();
      const img = md.querySelector('img.md-img[src$="/art.png"]');
      return {
        art: !!img, artLoaded: !!(img && img.complete && img.naturalWidth > 0),
        otherImg: !!md.querySelector('img[src$="/other.png"]'),
        held: !!md.querySelector('.md-img-hold[data-src$="/other.png"]'),
        bare: !!md.querySelector('a[href$="/play/1"]'),
        pills: [...md.querySelectorAll("a.cite")].map(a => a.textContent).join(","),
        sources: [...md.querySelectorAll(".md-sources .md-src .d")].map(a => a.textContent).join(","),
      };
    });
    await until(async () => imgHits.has("/art.png"), "the art to be fetched", 5000).catch(() => {});
    if (!art.art) fail("an image a tool returned is not shown inline");
    else if (!imgHits.has("/art.png")) fail("the tool's image was not fetched");
    if (art.otherImg || !art.held) fail("an image no tool returned is not held: " + JSON.stringify(art));
    if (imgHits.has("/other.png")) fail("the held image was fetched before Show");
    if (!art.bare) fail("a bare URL is not a link");
    if (art.pills !== "1,2,1") fail("citation pills: " + art.pills);
    if (art.sources !== "a.example,b.example") fail("sources: " + art.sources);
    await page.locator('#log .md-img-hold[data-src$="/other.png"] [data-img-show]').click();
    await until(async () => imgHits.has("/other.png"), "the held image after Show", 5000).catch(() => {});
    if (!imgHits.has("/other.png") || !(await page.locator('#log img[src$="/other.png"]').count()))
      fail("Show does not load the held image");
    if (art.art && art.held && art.bare && art.pills === "1,2,1" && imgHits.has("/other.png"))
      ok("a tool's image shows, another waits for Show; bare URLs link; citations and sources");
    /* Reloaded, the turn is drawn from the session's record: the tool's
       result is there, so its image still shows; the other is held again. */
    await page.reload();
    await until(async () => await page.locator("#log .md-sources").count() > 0, "the art reply after a reload");
    const again = await page.evaluate(() => {
      const md = [...document.querySelectorAll("#log .md")].find(m => m.querySelector(".md-sources"));
      return { art: !!md.querySelector('img.md-img[src$="/art.png"]'),
               held: !!md.querySelector('.md-img-hold[data-src$="/other.png"]') };
    });
    if (!again.art || !again.held) fail("after a reload: " + JSON.stringify(again));
    else ok("reloaded from the record, the tool's image still shows and the other is held");

    /* ---- a tool card's parts, drawn ---- */
    {
      const card = page.locator("#log details.tool-card").filter({ hasText: "read_file" }).last();
      await card.evaluate(d => { d.open = true; });   /* open, whatever it was: a click would toggle it */
      const args = card.locator(".tv-sec").first();
      const tree = await args.locator(".tv-view").textContent().catch(() => "");
      if (!/path:?\s*art\.txt/.test(tree.replace(/\s+/g, " "))) fail("the card's arguments are not drawn as a tree: " + JSON.stringify(tree));
      await args.locator("[data-tv-raw]").click();
      const raw = (await args.locator(".tv-raw").textContent()).trim();
      const rawShown = await args.locator(".tv-raw").isVisible(), treeHidden = !(await args.locator(".tv-view").isVisible());
      if (raw !== JSON.stringify({ path: "art.txt" }) || !rawShown || !treeHidden)
        fail("Raw does not show the arguments as they came: " + JSON.stringify({ raw, rawShown, treeHidden }));
      await args.locator("[data-tv-copy]").click();
      await sleep(200);
      const copied = await page.evaluate(() => navigator.clipboard.readText());
      if (copied !== raw) fail("Copy did not copy the arguments as they came: " + JSON.stringify(copied));
      else if (/art\.txt/.test(tree)) ok("a tool card's arguments are a tree; Raw shows them as they came, Copy copies that");
    }

    /* ---- a failed tool call ---- */
    await page.click("#session-new");
    await send("fail a tool");
    const card = page.locator("#log details.tool-card.err").first();
    if (!(await card.count())) fail("the failed tool call has no error card");
    else if (!/failed/i.test(await card.locator("summary").textContent())) fail("the failed card does not say so");
    else ok("a failed tool call is marked failed on its card");

    /* ---- scrolling while a reply streams ---- */
    await page.click("#session-new");
    for (let k = 1; k <= 6; k++) await send("question " + k);
    await sleep(200);
    const gap = await page.evaluate(() => { const l = document.getElementById("log");
      return Math.round(l.scrollHeight - l.scrollTop - l.clientHeight); });
    if (gap > 2) fail("after the reply is redrawn the transcript stops " + gap + "px short of its end");
    else ok("a finished reply is redrawn with its last line in view");
    slowGo = false;
    await send("slow reply", false);
    await until(async () => (await button()) === "Stop", "Stop while the reply runs");
    if (!(await page.locator("#b.chat-stop").count())) fail("Stop looks the same as Send");
    else ok("Send turns into a distinct Stop while a reply runs");
    const status = () => page.evaluate(() => {
      const el = document.querySelector("#log .run-status");
      return el ? { what: el.querySelector(".rs-w").textContent, t: el.querySelector(".rs-t").textContent,
                    dots: el.querySelectorAll(".typing span").length } : null; });
    await until(async () => { const st = await status(); return st && /^Thinking/.test(st.what) && st.dots === 3; },
      "the thinking line", 3000)
      .then(() => ok("a turn waiting on the model says Thinking, with the dots, under its reply"))
      .catch(() => fail("no Thinking line while the reply is awaited"));
    await until(async () => { const st = await status(); return st && /^\d+s$/.test(st.t); },
      "the thinking line's seconds", 6000)
      .then(() => ok("the thinking line counts the seconds"))
      .catch(() => fail("the thinking line shows no elapsed time"));
    await page.evaluate(() => { document.getElementById("log").scrollTop = 0; });
    await until(() => visible("#chat-jump"), "the Latest button after scrolling up", 3000)
      .catch(() => fail("no Latest button after scrolling up"));
    slowGo = true;
    await until(async () => /streamed line 39/.test(await page.textContent("#log")), "the slow reply", 20000);
    const top = await page.evaluate(() => document.getElementById("log").scrollTop);
    if (top > 5) fail("a streaming reply pulled the reader down to " + top + "px");
    else ok("a streaming reply leaves a reader who scrolled up where they are");
    if (await visible("#chat-jump")) {
      await page.click("#chat-jump");
      await until(() => page.evaluate(() => { const l = document.getElementById("log");
        return l.scrollHeight - l.scrollTop - l.clientHeight < 80; }), "the bottom after Latest", 5000)
        .catch(() => fail("Latest did not scroll to the newest message"));
      await until(async () => !(await visible("#chat-jump")), "Latest hidden at the bottom", 3000)
        .catch(() => fail("Latest is still shown at the bottom"));
      ok("Latest takes the reader to the newest message");
    }
    await until(async () => (await button()) === "Send", "Send after the reply");
    await until(async () => !(await status()), "the status line gone", 3000)
      .then(() => ok("a finished turn leaves no status line"))
      .catch(() => fail("the status line outlived the turn"));

    /* ---- the status line under a turn's content, mid-turn ---- */
    await page.click("#session-new");
    slowToolGo = false;
    await send("slow tool", false);
    await until(() => page.evaluate(() => {
      const bub = [...document.querySelectorAll("#log .bub")].pop();
      return !!(bub && bub.querySelector("details.tool-card") && bub.querySelector(":scope > .run-status"));
    }), "a tool card with the status line under it", 8000)
      .then(() => ok("mid-turn, the status line sits under the tool card while the model works on its result"))
      .catch(() => fail("no status line under the tool card mid-turn"));
    /* the reader switches the card's args to Raw mid-turn: the redraws as
       the answer streams in keep it so */
    const slowCard = page.locator("#log .bub").last().locator("details.tool-card").first();
    await slowCard.evaluate(d => { d.open = true; });
    await until(async () => (await slowCard.locator(".tv-sec [data-tv-raw]").count()) > 0, "the args' Raw", 5000)
      .catch(() => {});
    await slowCard.locator(".tv-sec [data-tv-raw]").first().click();
    slowToolGo = true;
    await until(async () => (await button()) === "Send", "Send after the tool turn");
    await until(async () => /looked/.test(await page.locator("#log .bub").last().textContent()), "the answer after the tool", 5000)
      .catch(() => {});
    {
      const st = await page.locator("#log .bub").last().locator("details.tool-card").first().evaluate(d => {
        const sec = d.querySelector(".tv-sec"), b = sec && sec.querySelector("[data-tv-raw]");
        return { open: d.open, pressed: b && b.getAttribute("aria-pressed"), rawHidden: sec && sec.querySelector(".tv-raw").hidden,
                 text: b && b.textContent };
      });
      if (st.open && st.pressed === "true" && st.rawHidden === false && st.text === "Formatted")
        ok("a part switched to Raw mid-turn stays Raw through the redraws as the turn streams");
      else fail("a part switched to Raw mid-turn was reset by a redraw: " + JSON.stringify(st));
    }

    /* ---- the turn's checklist, pinned above the status line ---- */
    const tasks = () => page.evaluate(() => {
      const bub = [...document.querySelectorAll("#log .bub")].pop();
      const el = bub && bub.querySelector(":scope > .run-tasks");
      if (!el) return null;
      return { n: el.querySelector(".rt-n").textContent, items: el.querySelectorAll("li").length,
        done: el.querySelectorAll("li.done").length, cur: (el.querySelector("li.cur .t") || {}).textContent,
        beforeStatus: !!(el.nextElementSibling && el.nextElementSibling.classList.contains("run-status")) };
    });
    await page.click("#session-new");
    slowToolGo = false;
    await send("slow tasks", false);
    await until(async () => { const t = await tasks(); return t && t.items === 3; }, "the pinned checklist", 8000)
      .then(async () => {
        const t = await tasks();
        if (t.n === "1/3" && t.done === 1 && t.cur === "write the fix" && t.beforeStatus)
          ok("mid-turn, the checklist is pinned above the status line: 1/3, the open step current");
        else fail("the pinned checklist reads wrong: " + JSON.stringify(t));
      })
      .catch(() => fail("no checklist pinned above the status line mid-turn"));
    slowToolGo = true;
    await until(async () => (await button()) === "Send", "Send after the checklist turn");
    if (await tasks()) fail("the checklist outlived its turn");
    else ok("the checklist goes with the turn");

    await page.click("#session-new");
    slowToolGo = false;
    await send("done tasks", false);
    await until(() => page.evaluate(() => {
      const bub = [...document.querySelectorAll("#log .bub")].pop();
      return !!(bub && bub.querySelector("details.tool-card") && bub.querySelector(":scope > .run-status"));
    }), "the finished checklist's turn, mid-way", 8000)
      .catch(() => fail("the finished checklist's turn never showed its card"));
    if (await tasks()) fail("a checklist with every item done is still pinned");
    else ok("a checklist with every item done is not pinned");
    slowToolGo = true;
    await until(async () => (await button()) === "Send", "Send after the finished checklist");

    /* ---- the step limit: a summary, a one-line notice, Continue ---- */
    await page.click("#session-new");
    await send("never done", false);
    await sleep(300);
    await until(async () => (await button()) === "Send", "the turn that runs out of steps", 60000);
    const lim = await page.evaluate(() => {
      const rows = [...document.querySelectorAll("#log .row")];
      const last = rows[rows.length - 1];
      const btn = last && last.querySelector(".limit-continue");
      return { text: last ? last.querySelector(".bub").textContent : "", btn: !!btn,
               shown: !!btn && btn.getBoundingClientRect().height > 0, label: btn ? btn.textContent : "",
               all: document.querySelectorAll("#log .limit-continue").length };
    });
    if (!lim.text.includes(LIMIT_SUMMARY)) fail("the capped turn's reply is not the model's summary: " + lim.text.slice(-300));
    else if (!/\[stopped at the \d+-step limit/.test(lim.text)) fail("no one-line limit notice after the summary: " + lim.text.slice(-300));
    else if (lim.text.indexOf("[stopped at the") < lim.text.indexOf(LIMIT_SUMMARY)) fail("the notice is drawn before the summary");
    else ok("a turn that runs out of steps ends with the summary, then the one-line notice");
    if (!lim.btn || !lim.shown || lim.label !== "Continue" || lim.all !== 1)
      fail("no Continue button under the reply that stopped at the limit: " + JSON.stringify(lim));
    else {
      await page.click("#log .limit-continue");
      await sleep(150);
      await until(async () => (await button()) === "Send", "the reply to Continue", 60000);
      const after = await page.evaluate(() => {
        const users = [...document.querySelectorAll("#log .row.u .bub")].map(b => b.textContent.trim());
        return { lastUser: users[users.length - 1] || "", all: document.querySelectorAll("#log .limit-continue").length,
                 log: document.querySelector("#log").textContent };
      });
      if (!after.lastUser.startsWith("continue")) fail("Continue did not send \"continue\": " + after.lastUser);
      else if (!after.log.includes("answer to continue")) fail("the continue turn got no reply");
      else if (after.all !== 0) fail("the Continue button is still there after the reply was answered");
      else ok("Continue sends \"continue\", and the button goes once that reply is answered");
    }
  } catch (e) {
    fail(String(e && e.stack || e));
  } finally {
    await browser.close().catch(() => {});
    gw.kill();
    provider.close();
    if (failures) console.log(gwLog.slice(-3000));
    fs.rmSync(home, { recursive: true, force: true });
  }
  if (failures) { console.log("webui_chat_e2e: " + failures + " failure(s)"); process.exit(1); }
  console.log("ok - web UI chat page tests passed");
  process.exit(0);
})();
