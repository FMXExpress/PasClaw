#!/usr/bin/env node
/* The web desktop's chats and apps, against the real gateway: three things
   that were seen wrong while its screenshots were being taken.

   A fake OpenAI-compatible provider plays the model: "TABLE" is answered
   with a markdown table (one cell of it an <img onerror> a reply must not
   be able to run), "BUILD <slug>" by calling the `project` tool with
   action="app" and an index.html, as an agent makes an app. Through
   /desktop in headless Chromium:

   1. A table in a reply is a table. The desktop's renderer had no table
      rule, so a reply with one showed rows of raw pipes where the web UI
      shows a table.
        - a project's chat (the dock's pane): header and body cells, the
          column alignment, bold and code inside cells; no raw pipe row;
          the <img> cell is text and nothing it carries runs;
        - the same HTML the web UI's renderer makes of the same text (both
          pages' own renderMarkdown, compared);
        - a table wider than the pane scrolls inside its box, and the chat
          does not scroll sideways;
        - a table straight after a paragraph line; a line with pipes and
          no delimiter row stays a paragraph;
        - reopened from the record after a reload: still a table;
        - Ask PasClaw (the shell window): the same.

   2. The app an agent builds opens. A project chat opens the app's window
      when its turn wrote the app -- but it looked for a file path under
      projects/<name>/app/ in the tool arguments, and the `project` tool's
      action="app", which is how apps are made, names "index.html". So the
      first build ended with "it is open in its window" and no window.
        - after the turn the app's window is open with the app in it and
          the conversation in its left pane, and what is typed next goes
          into that conversation;
        - someone typing elsewhere when the build ends (the shell window)
          keeps the keyboard and the front: the app's window still opens,
          and the rest of the sentence lands where it was being typed;
        - the same for someone typing inside another app's frame (Notes):
          the page sees only that the frame has the keyboard, and leaves
          it there;
        - a turn that did not touch the app opens nothing.

   3. Notes lists the notes. The Notes app (the suite's) shows the markdown
      files in <workspace>/memory/notes -- but only those named with a
      slug, so "Gift list.md", written by hand or by the agent, was not
      listed and the app opened on an empty list.
        - files named by hand are listed, by their heading or their name;
        - one is opened, edited (saved into the same file, no heading made
          of its name, no second file) and deleted;
        - New still makes a slug-named file.

   Needs node with Playwright and a Chromium; skips without them.
   DESKTOP_SHOTS=<dir> also writes screenshots there.
   usage: node desktop_chat_apps_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: desktop_chat_apps_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
const shots = process.env.DESKTOP_SHOTS || "";

let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { const v = await fn(); if (v) return v; } catch {} await sleep(50); }
  throw new Error("timed out waiting for " + what);
}
function check(cond, good, bad) { if (cond) ok(good); else fail(bad); return !!cond; }
/* One part's failure is reported and the next part still runs. */
async function part(name, fn) {
  console.log("-- " + name);
  try { await fn(); } catch (e) { fail(name + ": " + e.message); }
}

/* ---------------------------------------------------------------- provider */
const TABLE = [
  "Here is the plan:",
  "",
  "| Day | Plan | Cost |",
  "|:---|:---:|---:|",
  "| Mon | Land at **noon** | 12 |",
  "| Tue | `tram` cards | 7 |",
  "| Wed | <img src=x onerror=\"window.__pwned=1\"> | 0 |",
  "",
  "That is all.",
].join("\n");
const WIDE = "| " + Array.from({ length: 14 }, (_, i) => "Column number " + (i + 1)).join(" | ") + " |\n|" +
  "---|".repeat(14) + "\n| " + Array.from({ length: 14 }, (_, i) => "a value that takes room " + i).join(" | ") + " |";
const TIGHT = "Three rows follow:\n| A | B |\n|---|---|\n| 1 | 2 |\n\nx | y is not a table";

const holds = new Map();          // slug -> released? (before the reply that ends its build)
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
const appHtml = title => `<!doctype html><html><head><meta charset="utf-8"><title>${title}</title></head>
<body style="font:15px system-ui,sans-serif;padding:16px"><h1 id="t">${title}</h1><input id="amount" placeholder="amount"></body></html>`;
const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    let body = {};
    try { body = JSON.parse(raw || "{}"); } catch {}
    const msgs = body.messages || [];
    const last = msgs[msgs.length - 1] || {};
    const say = content => sendReply(res, body.stream, { role: "assistant", content }, "stop");
    if (last.role === "tool") {
      /* the build's last word, held for the turn that is to end later */
      let lastUser = "";
      msgs.forEach(m => { if (m.role === "user") lastUser = text(m); });
      const bm = /BUILD ([a-z0-9-]+)/.exec(lastUser);
      const done = () => say("**Done** -- it is open in its window.");
      if (!bm || !holds.has(bm[1])) return done();
      const wait = () => { if (res.destroyed) return; if (holds.get(bm[1])) return done(); setTimeout(wait, 30); };
      return wait();
    }
    const q = text(last);
    const bm = /BUILD ([a-z0-9-]+)/.exec(q);
    if (bm) return sendReply(res, body.stream, { role: "assistant", content: null, tool_calls: [{
      id: "p" + Date.now(), type: "function", function: { name: "project", arguments: JSON.stringify({
        action: "app", name: bm[1], kind: "html", title: "Tip Jar",
        files: [{ path: "index.html", content: appHtml("Tip Jar") }] }) } }] }, "tool_calls");
    if (/WIDE/.test(q)) return say(WIDE);
    if (/TIGHT/.test(q)) return say(TIGHT);
    if (/TABLE/.test(q)) return say(TABLE);
    say("Noted.");
  });
});

function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-desktop-chat-apps-e2e-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", context_window: 64000,
    auto_router: { enabled: false }, memory_distill_enabled: false, onboarding: { done: true },
    gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  /* notes that were there before the app: written by hand, named by hand */
  const notesDir = path.join(home, "workspace", "memory", "notes");
  fs.mkdirSync(notesDir, { recursive: true });
  fs.writeFileSync(path.join(notesDir, "Lisbon ideas.md"), "# Places to see\n\nThe viewpoint above Alfama at sunset.\n");
  fs.writeFileSync(path.join(notesDir, "Gift list.md"), "- Tiles for the kitchen shelf\n- Postcards\n");
  fs.writeFileSync(path.join(notesDir, "house-jobs.md"), "# House jobs\n\n- Water the plants\n");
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
  const post = (p, body) => api(p, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body || {}) });
  const browser = await chromium.launch();
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    await post("/v1/suite");
    await post("/v1/projects", { title: "Plain Talk", name: "plain-talk" });
    await post("/v1/projects", { title: "Tip Jar", name: "tip-jar" });
    await post("/v1/projects", { title: "Second Jar", name: "second-jar" });
    await post("/v1/projects", { title: "Third Jar", name: "third-jar" });
    await api("/v1/desktop/state", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify({ v: 1, windows: [] }) });

    const ctx = await browser.newContext({ viewport: { width: 1440, height: 900 } });
    const dialogs = [];
    const openDesktop = async () => {
      const page = await ctx.newPage();
      page.on("pageerror", e => fail("page error: " + e.message));
      page.on("dialog", d => { dialogs.push(d.message()); d.accept().catch(() => {}); });
      await page.goto(base + "/desktop");
      await page.waitForFunction(() => typeof S !== "undefined" && S.projects && document.querySelector("#clock").textContent);
      await sleep(500);
      return page;
    };
    const shot = async (page, name) => { if (shots) { fs.mkdirSync(shots, { recursive: true }); await page.screenshot({ path: path.join(shots, name + ".png") }); } };
    /* Select a project in the Projects dock, as a click on its row does. */
    const pick = async (page, title) => {
      await page.evaluate(() => { document.querySelector("#dock").classList.remove("hidden"); });
      const back = page.locator("#dock button", { hasText: /Projects$/ });
      if (await back.count()) { await back.first().click(); await sleep(200); }
      await page.locator("#treebody .node", { hasText: title }).first().click();
      await sleep(400);
    };
    const sendIn = async (page, root, t) => {
      const box = page.locator(root + " .composer textarea").first();
      await box.click();
      await box.fill(t);
      await page.locator(root + " .composer button", { hasText: /^Send$/ }).first().click();
    };
    /* the turn is over when a reply with `mark` in it is the chat's last */
    const replied = (page, root, mark) => until(() => page.evaluate(([root, mark]) => {
      const b = [...document.querySelectorAll(root + " .msg .body.md")].pop();
      return !!b && b.textContent.includes(mark) &&
        [...document.querySelectorAll(root + " .composer button")].some(x => /^Send$/.test(x.textContent.trim()));
    }, [root, mark]), "the reply with " + JSON.stringify(mark) + " in " + root);
    const lastBody = (page, root) => page.evaluate(root => {
      const b = [...document.querySelectorAll(root + " .msg .body.md")].pop();
      if (!b) return null;
      const t = b.querySelector(".md-table table");
      const log = b.closest(".log");
      return {
        html: b.innerHTML, text: b.innerText,
        th: t ? [...t.querySelectorAll("thead th")].map(x => x.textContent) : [],
        rows: t ? [...t.querySelectorAll("tbody tr")].map(r => [...r.children].map(c => c.textContent)) : [],
        align: t ? [...t.querySelectorAll("thead th")].map(x => getComputedStyle(x).textAlign) : [],
        strong: t ? !!t.querySelector("td strong") : false, code: t ? !!t.querySelector("td code") : false,
        imgs: b.querySelectorAll("img").length, tables: b.querySelectorAll("table").length,
        display: t ? getComputedStyle(t.querySelector("td")).display : "",
        boxScrolls: t ? t.parentNode.scrollWidth > t.parentNode.clientWidth : false,
        logSideways: log ? log.scrollWidth > log.clientWidth + 1 : false,
        pwned: window.__pwned,
      };
    }, root);
    const isTable = (b, where) => {
      if (!check(b && b.tables === 1, where + ": the reply's table is a table",
                 where + ": no table in the reply -- " + JSON.stringify(b && b.text))) return false;
      check(JSON.stringify(b.th) === JSON.stringify(["Day", "Plan", "Cost"]) && b.rows.length === 3 &&
            b.rows[0][0] === "Mon" && b.rows[1][2] === "7" && b.display === "table-cell",
        where + ": three header cells and three rows of cells", where + ": the cells: " + JSON.stringify([b.th, b.rows, b.display]));
      check(b.align[1] === "center" && b.align[2] === "right", where + ": the columns keep their alignment",
        where + ": alignment " + JSON.stringify(b.align));
      check(b.strong && b.code, where + ": bold and code are drawn inside cells", where + ": cell formatting lost: " + b.html);
      check(!/\|\s*Mon\s*\|/.test(b.text) && !/\|:?-{3}/.test(b.text), where + ": no row of raw pipes",
        where + ": raw pipes are shown: " + JSON.stringify(b.text));
      check(b.imgs === 0 && b.pwned === undefined && b.rows[2][1].includes("<img src=x onerror="),
        where + ": HTML in a cell is shown as text and does not run",
        where + ": a cell's HTML was not kept as text: " + JSON.stringify([b.imgs, b.pwned, b.rows[2]]));
      return true;
    };

    let page = await openDesktop();

    /* ================================================================ 1 */
    await part("tables", async () => {
      await pick(page, "Plain Talk");
      await sendIn(page, "#dock", "TABLE please");
      await replied(page, "#dock", "That is all.");
      const b = await lastBody(page, "#dock");
      await shot(page, "table-project-chat");
      isTable(b, "a project's chat");

      /* the same text through each page's own renderer */
      const here = await page.evaluate(src => renderMarkdown(src, null), TABLE);
      const web = await ctx.newPage();
      await web.goto(base + "/");
      await web.waitForFunction(() => typeof renderMarkdown === "function");
      const there = await web.evaluate(src => renderMarkdown(src, null), TABLE);
      await web.close();
      const tableOf = h => (/<div class="md-table">[\s\S]*<\/table><\/div>/.exec(h) || [""])[0];
      check(tableOf(there) !== "" && tableOf(here) === tableOf(there), "the web UI's renderer makes the same table of it",
        "the two pages differ:\n  desktop: " + tableOf(here) + "\n  web UI:  " + tableOf(there));

      await sendIn(page, "#dock", "WIDE one");
      await replied(page, "#dock", "Column number 14");
      const w = await lastBody(page, "#dock");
      check(w.tables === 1 && w.th.length === 14 && w.boxScrolls && !w.logSideways,
        "a table wider than the pane scrolls in its own box, not the chat",
        "the wide table: " + JSON.stringify({ tables: w.tables, th: w.th.length, boxScrolls: w.boxScrolls, logSideways: w.logSideways }));

      await sendIn(page, "#dock", "TIGHT one");
      await replied(page, "#dock", "is not a table");
      const t = await lastBody(page, "#dock");
      check(t.tables === 1 && JSON.stringify(t.rows) === JSON.stringify([["1", "2"]]) &&
            /<p>Three rows follow:<\/p>/.test(t.html) && /<p>x \| y is not a table<\/p>/.test(t.html),
        "a table straight after a paragraph is a table; pipes with no delimiter row stay text",
        "the tight reply: " + t.html);

      /* reopened from the record */
      await page.close();
      page = await openDesktop();
      await pick(page, "Plain Talk");
      await until(() => page.evaluate(() => document.querySelectorAll("#dock .msg .body.md .md-table").length >= 1 ||
        document.querySelectorAll("#dock .msg .body.md").length >= 3), "the conversation to be read back");
      const again = await page.evaluate(() => {
        const bodies = [...document.querySelectorAll("#dock .msg .body.md")];
        const b = bodies.find(x => x.textContent.includes("Here is the plan"));
        return b ? { tables: b.querySelectorAll(".md-table table").length, rows: b.querySelectorAll("tbody tr").length,
                     text: b.innerText } : null;
      });
      check(again && again.tables === 1 && again.rows === 3 && !/\|\s*Mon\s*\|/.test(again.text),
        "reopened from the record, it is still a table", "after a reload: " + JSON.stringify(again));

      /* Ask PasClaw */
      await page.evaluate(() => openShell());
      const shell = ".win:has(.shellcomposer)";
      await until(() => page.evaluate(() => { const t = document.querySelector(".shellcomposer textarea"); return t && !t.disabled; }), "the shell's composer");
      await page.locator(shell + " .shellcomposer textarea").fill("TABLE in the shell");
      await page.locator(shell + " .shellcomposer textarea").press("Enter");
      await until(() => page.evaluate(sel => {
        const b = [...document.querySelectorAll(sel + " .msg .body.md")].pop();
        return !!b && b.textContent.includes("That is all.");
      }, shell), "the shell's reply");
      await sleep(400);
      const sb = await lastBody(page, shell);
      await shot(page, "table-ask-pasclaw");
      isTable(sb, "Ask PasClaw");

      /* The dock repaints its project pane whenever the board changes; the
         chat in it must not take the keyboard from the shell each time. */
      await page.locator(shell + " .shellcomposer textarea").click();
      const kept = await page.evaluate(() => {
        paintTree();
        const inShell = WINS.get("shell").node.contains(document.activeElement);
        document.querySelector("#dock .composer textarea").focus();
        paintTree();
        const a = document.activeElement;
        return { inShell, inDock: !!a && a.tagName === "TEXTAREA" && document.querySelector("#dock").contains(a) };
      });
      check(kept.inShell && kept.inDock, "a repaint of the dock leaves the keyboard where it is: in the shell, or in the dock's own chat",
        "after the dock repainted: " + JSON.stringify(kept));
      await page.evaluate(() => closeWindow(WINS.get("shell")));
    });

    /* ================================================================ 2 */
    await part("the app an agent builds opens", async () => {
      await pick(page, "Tip Jar");
      await sendIn(page, "#dock", "BUILD tip-jar");
      await until(() => page.evaluate(() => [...document.querySelectorAll(".msg .body.md")].some(b => b.textContent.includes("it is open in its window"))),
        "the build's reply");
      const opened = await until(() => page.evaluate(() => WINS.has("app:tip-jar")), "the app's window", 6000).catch(() => false);
      await sleep(600);
      await shot(page, "app-opens-after-build");
      if (!check(opened, "the app's window opens when the turn that built it ends",
                 "no window for the app the turn built (windows: " + JSON.stringify(await page.evaluate(() => [...WINS.keys()])) + ")")) return;
      const frame = await until(() => page.frames().find(f => f.url().includes("/apps/tip-jar/")), "the app's frame");
      check((await frame.textContent("#t")) === "Tip Jar", "with the app in it", "the frame does not show the app");
      const st = await page.evaluate(() => {
        const w = WINS.get("app:tip-jar").node, a = document.activeElement;
        return { chatInWin: !!w.querySelector(".appside .chat .composer textarea"), sideShown: getComputedStyle(w.querySelector(".appside")).display !== "none",
                 said: w.querySelector(".appside").textContent.includes("BUILD tip-jar"),
                 focus: a ? a.tagName : "", focusInWin: !!a && w.contains(a), active: w.classList.contains("active") };
      });
      check(st.chatInWin && st.sideShown && st.said, "and the conversation in its left pane", "the app window's chat pane: " + JSON.stringify(st));
      await page.keyboard.type("and a total row");
      const typed = await page.evaluate(() => WINS.get("app:tip-jar").node.querySelector(".appside .composer textarea").value);
      check(st.focus === "TEXTAREA" && st.focusInWin && typed === "and a total row",
        "what is typed next goes into that conversation", "typing after the build: " + JSON.stringify([st, typed]));
      await page.evaluate(() => { WINS.get("app:tip-jar").node.querySelector(".appside .composer textarea").value = ""; });

      /* a turn that does not touch the app: no window comes back */
      await page.evaluate(() => closeWindow(WINS.get("app:tip-jar")));
      await sleep(300);
      await pick(page, "Tip Jar");
      const root = await until(() => page.evaluate(() => document.querySelector("#dock .chat .composer textarea") ? "#dock" : ""), "the chat back in the dock", 5000)
        .catch(() => "");
      if (root) {
        await sendIn(page, root, "TABLE again");
        await replied(page, root, "That is all.");
        await sleep(900);
        check(!(await page.evaluate(() => WINS.has("app:tip-jar"))), "a turn that did not touch the app opens nothing",
          "the app's window opened after a turn that changed nothing in it");
      } else fail("the chat did not return to the dock when the app's window closed");

      /* typing elsewhere when a build ends */
      holds.set("second-jar", false);
      await pick(page, "Second Jar");
      await sendIn(page, "#dock", "BUILD second-jar");
      await until(async () => (await api("/v1/apps/second-jar")).ready, "the second app to be written");
      await page.evaluate(() => openShell());
      await until(() => page.evaluate(() => { const t = document.querySelector(".shellcomposer textarea"); return t && !t.disabled; }), "the shell's composer");
      await page.locator(".shellcomposer textarea").click();
      await page.keyboard.type("half a sent");
      holds.set("second-jar", true);
      const second = await until(() => page.evaluate(() => WINS.has("app:second-jar")), "the second app's window", 8000).catch(() => false);
      await sleep(500);
      await page.keyboard.type("ence");
      const after = await page.evaluate(() => {
        const a = document.activeElement, sh = WINS.get("shell");
        return { shellValue: document.querySelector(".shellcomposer textarea").value,
                 focusInShell: !!a && !!sh && sh.node.contains(a), shellActive: !!sh && sh.node.classList.contains("active"),
                 appChat: WINS.has("app:second-jar") ? WINS.get("app:second-jar").node.querySelector(".appside .composer textarea").value : null };
      });
      await shot(page, "app-opens-while-typing-elsewhere");
      check(second, "a build that ends while someone types elsewhere still opens its window", "the second app's window did not open");
      check(after.shellValue === "half a sentence" && after.focusInShell && after.shellActive && !after.appChat,
        "and they keep the keyboard and the front: the sentence ends where it began",
        "typing elsewhere was interrupted: " + JSON.stringify(after));
      await page.evaluate(() => { for (const k of ["shell", "app:second-jar"]) if (WINS.get(k)) closeWindow(WINS.get(k)); });

      /* typing INSIDE another app when a build ends. The page cannot see
         into an app's frame (sandboxed, another origin): all it knows is
         that the frame has the keyboard, and that has to be enough. */
      holds.set("third-jar", false);
      await pick(page, "Third Jar");
      await sendIn(page, "#dock", "BUILD third-jar");
      await until(async () => (await api("/v1/apps/third-jar")).ready, "the third app to be written");
      await page.evaluate(() => openApp("notes"));
      const notes = await until(() => page.frames().find(f => f.url().includes("/apps/notes/")), "the Notes app's frame");
      await notes.waitForSelector("#t");
      await notes.click("#t");
      await page.keyboard.type("half a ti");
      holds.set("third-jar", true);
      const third = await until(() => page.evaluate(() => WINS.has("app:third-jar")), "the third app's window", 8000).catch(() => false);
      await sleep(500);
      await page.keyboard.type("tle");
      const inApp = await page.evaluate(() => {
        const a = document.activeElement, n = WINS.get("app:notes");
        return { focus: a ? a.tagName : "", focusInNotes: !!a && !!n && n.node.contains(a), notesActive: !!n && n.node.classList.contains("active"),
                 appChat: WINS.has("app:third-jar") ? WINS.get("app:third-jar").node.querySelector(".appside .composer textarea").value : null };
      });
      inApp.title = await notes.evaluate(() => document.querySelector("#t").value);
      await shot(page, "app-opens-while-typing-in-an-app");
      check(third, "a build that ends while someone types inside another app still opens its window", "the third app's window did not open");
      check(inApp.title === "half a title" && inApp.focus === "IFRAME" && inApp.focusInNotes && inApp.notesActive && !inApp.appChat,
        "and the app they are typing in keeps the keyboard and the front",
        "typing inside an app was interrupted: " + JSON.stringify(inApp));
      await notes.evaluate(() => { document.querySelector("#t").value = ""; });
      await page.evaluate(() => { for (const k of ["app:notes", "app:third-jar"]) if (WINS.get(k)) closeWindow(WINS.get(k)); });
    });

    /* ================================================================ 3 */
    await part("Notes lists the notes", async () => {
      await page.evaluate(() => loadProjects());
      await page.evaluate(() => openApp("notes"));
      const frame = await until(() => page.frames().find(f => f.url().includes("/apps/notes/")), "the Notes app's frame");
      await frame.waitForSelector("#sel");
      const titles = await until(async () => {
        const t = await frame.evaluate(() => [...document.querySelectorAll("#sel option")].map(o => o.textContent));
        return t.length >= 3 ? t : null;
      }, "the notes to be listed", 6000).catch(async () => frame.evaluate(() => [...document.querySelectorAll("#sel option")].map(o => o.textContent)));
      await shot(page, "notes-app");
      if (!check(titles.includes("Gift list") && titles.includes("Places to see") && titles.includes("House jobs") && titles.length === 3,
        "the notes in memory/notes are listed, named by hand or not: " + JSON.stringify(titles),
        "Notes lists " + JSON.stringify(titles) + " of Gift list.md, Lisbon ideas.md and house-jobs.md")) return;
      const pickNote = title => frame.evaluate(title => {
        const s = document.querySelector("#sel");
        s.value = [...s.options].find(o => o.textContent === title).value;
        s.dispatchEvent(new Event("change"));
        return document.querySelector("#body").value;
      }, title);
      check((await pickNote("Gift list")).includes("Postcards"), "one named by hand opens with its text", "Gift list did not open");
      await frame.fill("#body", "- Tiles for the kitchen shelf\n- Tinned fish\n");
      await until(async () => /^Saved/.test(await frame.textContent("#status")), "the edit to be saved");
      const onDisk = fs.readFileSync(path.join(notesDir, "Gift list.md"), "utf8");
      check(onDisk === "- Tiles for the kitchen shelf\n- Tinned fish\n" && !fs.existsSync(path.join(notesDir, "gift-list.md")),
        "an edit is saved into its own file, as written", "Gift list.md after the edit: " + JSON.stringify(onDisk) +
        " (gift-list.md exists: " + fs.existsSync(path.join(notesDir, "gift-list.md")) + ")");
      await frame.fill("#t", "Tram times");
      await frame.click("#add");
      await until(() => fs.existsSync(path.join(notesDir, "tram-times.md")), "the new note's file")
        .then(() => ok("New makes a slug-named file as before"), e => fail(e.message));
      await until(async () => (await frame.evaluate(() => document.querySelectorAll("#sel option").length)) === 4, "the new note in the list");
      await pickNote("Gift list");
      await frame.click("#del");
      await until(() => !fs.existsSync(path.join(notesDir, "Gift list.md")), "the note's file to be deleted")
        .then(() => ok("and one named by hand is deleted by its own name"), e => fail(e.message));
      check(fs.existsSync(path.join(notesDir, "Lisbon ideas.md")) && fs.existsSync(path.join(notesDir, "house-jobs.md")),
        "the others are untouched", "another note's file went with it");
    });

    check(dialogs.length === 0, "no alert or confirm on the way", "dialogs: " + JSON.stringify(dialogs));
  } catch (e) {
    fail(e.stack || e.message);
  } finally {
    await browser.close().catch(() => {});
    gw.kill();
    provider.close();
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) {
    console.log("--- gateway log (tail) ---\n" + gwLog.split("\n").slice(-25).join("\n"));
    console.log("desktop chat apps e2e: " + failures + " failure(s)");
    process.exit(1);
  }
  console.log("desktop chat apps e2e: all checks passed");
  process.exit(0);
})();
