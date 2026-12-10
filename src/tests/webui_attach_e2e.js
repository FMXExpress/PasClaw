#!/usr/bin/env node
/* File attachments in the chat composers, on both gateway pages.

   The report this answers: the desktop's chats could not attach files at
   all, and the web UI's chat read EVERY file as text -- a video went into
   the message as binary garbage, which the transcript then showed. Now a
   text file is inlined for the model, anything else is uploaded into the
   workspace and the message names its path, and the transcript shows
   cards, never a file's body.

   Against the real binary, with a fake OpenAI-compatible provider that
   records what it is sent, driven through headless Chromium:

     web UI chat (/):
       - a text file (by the button), a fake .mp4 (dropped on the chat) and
         a PNG (pasted) become chips: name, size, an icon for the video and
         a thumbnail for the image -- never a <video> -- and the composer's
         box holds none of their bytes;
       - the provider gets the text file inline (in a fence longer than the
         backticks inside it) and, for the video and the image, only
         "Attached file: uploads/<chat>/<name> (<type>, <size>) -- saved in
         the workspace at that path": none of their bytes;
       - POST /v1/uploads put them in the workspace, byte for byte;
       - the transcript shows three cards and what was typed, not the text
         file's body (View opens it) and no <video>; the chat list titles
         the chat by what was typed; a reloaded chat shows the same cards;
       - edit puts the files back on the tray and only the typed text in
         the box;
       - a failed upload keeps the message back, its chip saying why.
     desktop (/desktop):
       - a project chat has an attach button; a text file and a fake .mp4
         make chips, the request carries the text inline and the video as a
         path under uploads/desktop-<project>/, the transcript shows cards,
         and so does the conversation reopened after a reload;
       - the Ask PasClaw shell does the same with a drop and a paste, under
         uploads/desktop-shell/.

   Needs node with Playwright and a Chromium; skips without them.
   ATTACH_SHOTS=<dir> also writes screenshots there.
   usage: node webui_attach_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_attach_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
const shots = process.env.ATTACH_SHOTS || "";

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

/* ---------------------------------------------------------------- files */
const TEXT_MARK = "TEXT-BODY-MARKER-7d1f";
const NOTES = "line one\n```js\nconsole.log('fenced inside');\n```\n" + TEXT_MARK + "\nlast line\n";
const VIDEO_MARK = "MP4-BODY-MARKER-93ab";
const MP4 = Buffer.concat([
  Buffer.from([0, 0, 0, 0x18]), Buffer.from("ftypmp42"), Buffer.alloc(64, 0),
  Buffer.from(VIDEO_MARK), Buffer.from(Array.from({ length: 3000 }, (_, i) => (i * 131 + 7) % 256)),
]);
const PNG = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==", "base64");
const SHELL_TEXT_MARK = "SHELL-TEXT-MARKER-41c2";
const SHELL_VIDEO_MARK = "SHELL-MP4-MARKER-0e77";
const MP4B = Buffer.concat([Buffer.from([0, 0, 0, 0x18]), Buffer.from("ftypisom"), Buffer.alloc(40, 0),
                            Buffer.from(SHELL_VIDEO_MARK), Buffer.from(Array.from({ length: 900 }, (_, i) => (i * 17) % 256))]);

/* ---------------------------------------------------------------- provider */
const seen = [];                      // the last user message of every request
function userText(m) {
  const c = m && m.content;
  return Array.isArray(c) ? c.map(p => p.text || "").join("") : String(c || "");
}
function reply(res, stream, content) {
  if (!stream) {
    const out = JSON.stringify({ id: "c", object: "chat.completion", model: "m",
      choices: [{ index: 0, finish_reason: "stop", message: { role: "assistant", content } }],
      usage: { prompt_tokens: 3, completion_tokens: 3 } });
    res.writeHead(200, { "content-type": "application/json" });
    return res.end(out);
  }
  res.writeHead(200, { "content-type": "text/event-stream" });
  const frame = o => res.write("data: " + JSON.stringify(o) + "\n\n");
  frame({ choices: [{ index: 0, delta: { role: "assistant", content } }] });
  frame({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] });
  frame({ choices: [], usage: { prompt_tokens: 3, completion_tokens: 3 } });
  res.end("data: [DONE]\n\n");
}
const provider = http.createServer((req, res) => {
  /* Only a chat request is a message sent. The gateway also asks this
     provider for its model list (the model picker, a context window); that
     is answered as a list, not counted -- counted as a turn with no user
     text, one landing just after a held message read as "the message
     went", and left unanswered as a list, it was asked again and again. */
  if (!(req.method === "POST" && /\/chat\/completions$/.test(req.url))) {
    res.writeHead(200, { "Content-Type": "application/json" });
    return res.end(JSON.stringify({ object: "list", data: [{ id: "m", object: "model", owned_by: "test" }] }));
  }
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    const body = JSON.parse(raw || "{}");
    const msgs = body.messages || [];
    let last = null;
    for (let i = msgs.length - 1; i >= 0; i--) if (msgs[i].role === "user") { last = msgs[i]; break; }
    const t = userText(last);
    seen.push(t);
    reply(res, body.stream, "Got it: " + (t.match(/Attached file:/g) || []).length + " file(s).");
  });
});
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

/* The request whose last user message carries `mark`. When there is none,
   say what the provider did get, so a failure can be read. */
const sentWith = mark => {
  const t = seen.filter(t => t.includes(mark)).pop() || "";
  if (!t) console.log("  (the provider's requests, last user message each: " +
                      JSON.stringify(seen.map(x => x.slice(0, 240))) + ")");
  return t;
};
/* "Attached file: <path> (<type>, <size>) -- saved in the workspace at that path" lines. */
const pathLines = t => (t.match(/^Attached file: (\S+) \(([^(),\n]+), ([^(),\n]+)\) -- saved in the workspace at that path$/gm) || [])
  .map(l => /^Attached file: (\S+) \(([^(),\n]+), ([^(),\n]+)\)/.exec(l)).map(m => ({ path: m[1], mime: m[2], size: m[3] }));

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-attach-e2e-"));
  const ws = path.join(home, "workspace");
  const files = path.join(home, "files");
  fs.mkdirSync(files);
  fs.writeFileSync(path.join(files, "notes.txt"), NOTES);
  fs.writeFileSync(path.join(files, "clip.mp4"), MP4);
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", context_window: 64000,
    gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
  const made = await (await fetch(base + "/v1/projects", { method: "POST", headers: { "content-type": "application/json" },
    body: JSON.stringify({ title: "Attach Demo", name: "attach-demo" }) })).json();
  if (made.name !== "attach-demo") throw new Error("project: " + JSON.stringify(made));

  const browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 860 }, colorScheme: "dark" });
  const page = await ctx.newPage();
  page.on("pageerror", e => fail("page error: " + e.message));
  page.on("dialog", d => d.dismiss());
  const shot = async (pg, name) => { if (shots) { fs.mkdirSync(shots, { recursive: true }); await pg.screenshot({ path: path.join(shots, name + ".png") }); } };

  /* Drop files on an element, as a drag from the file manager would. */
  const dropOn = (pg, sel, list) => pg.evaluate(({ sel, list }) => {
    const el = document.querySelector(sel);
    const dt = new DataTransfer();
    for (const f of list) dt.items.add(new File([Uint8Array.from(f.bytes)], f.name, { type: f.type }));
    for (const type of ["dragenter", "dragover", "drop"])
      el.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, dataTransfer: dt }));
  }, { sel, list });
  /* Paste files into a textarea, as a pasted screenshot would. */
  const pasteInto = (pg, sel, list) => pg.evaluate(({ sel, list }) => {
    const el = document.querySelector(sel);
    const dt = new DataTransfer();
    for (const f of list) dt.items.add(new File([Uint8Array.from(f.bytes)], f.name, { type: f.type }));
    el.dispatchEvent(new ClipboardEvent("paste", { bubbles: true, cancelable: true, clipboardData: dt }));
  }, { sel, list });
  const fileArg = (name, type, buf) => ({ name, type, bytes: Array.from(buf) });
  /* Type into a desktop composer and press Enter, in one step in the page.
     Playwright's fill and press each focus the field first, and the
     desktop can move the focus between them (a chat whose history lands
     late focuses its own box), which sent the text to another chat. */
  const sendIn = (pg, sel, text) => pg.evaluate(({ sel, text }) => {
    const ta = document.querySelector(sel);
    ta.value = text;
    ta.dispatchEvent(new Event("input", { bubbles: true }));
    ta.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  }, { sel, text });
  const chipsIn = (pg, scope) => pg.evaluate(scope => [...document.querySelectorAll(scope + " .att-chip")].map(c => ({
    name: c.querySelector(".att-name") && c.querySelector(".att-name").textContent,
    sub: c.querySelector(".att-sub") && c.querySelector(".att-sub").textContent,
    kind: c.dataset.kind, cls: c.className,
    thumb: !!c.querySelector("img.att-thumb"), icon: !!c.querySelector(".att-ico svg"),
  })), scope);
  const videos = pg => pg.evaluate(() => document.querySelectorAll("video, audio").length);
  const sameBytes = (rel, buf) => { const p = path.join(ws, rel); return fs.existsSync(p) && Buffer.compare(fs.readFileSync(p), buf) === 0; };
  /* No sign of a binary's bytes: its marker, a NUL, or the replacement
     character a decoder leaves for bytes that are not text. */
  const clean = (t, mark) => !t.includes(mark) && !/\u0000|�/.test(t);

  try {
    /* ================================================================ web UI */
    await page.goto(base + "/");
    await page.waitForSelector("#m");
    check(await page.locator("#attach-btn").isVisible(), "the web UI's composer has an attach button",
      "the web UI's composer has no attach button");

    await page.setInputFiles("#attach-file", path.join(files, "notes.txt"));
    await dropOn(page, ".chat-pane", [fileArg("clip.mp4", "video/mp4", MP4)]);
    await pasteInto(page, "#m", [fileArg("shot.png", "image/png", PNG)]);
    await until(async () => (await chipsIn(page, "#attach-chips")).length === 3, "three chips in the web UI", 8000)
      .catch(e => fail(e.message + ": " + JSON.stringify(gwLog.slice(-400))));
    await until(async () => (await chipsIn(page, "#attach-chips")).every(c => /is-(text|ready)/.test(c.cls)),
      "the web UI's chips to be ready", 10000).catch(e => fail(e.message));
    let chips = await chipsIn(page, "#attach-chips");
    const byName = n => chips.find(c => c.name === n) || {};
    check(byName("notes.txt").cls && /is-text/.test(byName("notes.txt").cls) && /7 lines/.test(byName("notes.txt").sub),
      "notes.txt is a text chip: " + byName("notes.txt").sub, "notes.txt's chip: " + JSON.stringify(byName("notes.txt")));
    check(/is-ready/.test(byName("clip.mp4").cls || "") && byName("clip.mp4").icon && !byName("clip.mp4").thumb &&
          byName("clip.mp4").kind === "video" && /MP4 video/.test(byName("clip.mp4").sub),
      "the dropped clip.mp4 uploaded, with a video icon: " + byName("clip.mp4").sub,
      "clip.mp4's chip: " + JSON.stringify(byName("clip.mp4")));
    check(/is-ready/.test(byName("shot.png").cls || "") && byName("shot.png").thumb,
      "the pasted shot.png uploaded, with a thumbnail", "shot.png's chip: " + JSON.stringify(byName("shot.png")));
    check(await videos(page) === 0, "no <video> or <audio> anywhere on the page", "the page has a media player");
    check((await page.inputValue("#m")) === "", "the composer's box holds none of the files",
      "the composer's box: " + JSON.stringify((await page.inputValue("#m")).slice(0, 120)));
    await shot(page, "webui-chips");

    await page.fill("#m", "please look at these");
    await page.press("#m", "Enter");
    /* The request reached the provider and its answer is drawn: the send is
       asynchronous (it waits for uploads), so "Send" alone can be read
       before the turn has even started. */
    await until(async () => seen.some(t => t.includes("please look at these")) &&
                            (await page.textContent("#b")).trim() === "Send" &&
                            /Got it: 3 file/.test(await page.textContent("#log")), "the web UI's reply")
      .catch(e => fail(e.message));
    const sent = sentWith(TEXT_MARK);
    check(sent.includes("Attached file: notes.txt\n````\n" + NOTES + "\n````"),
      "the provider got notes.txt inline, in a ```` fence around its own ``` lines",
      "the request does not carry notes.txt inline: " + JSON.stringify(sent.slice(0, 300)));
    const paths = pathLines(sent);
    const vid = paths.find(p => /clip\.mp4$/.test(p.path)), img = paths.find(p => /shot\.png$/.test(p.path));
    check(vid && /^uploads\/[A-Za-z0-9._-]+\/clip\.mp4$/.test(vid.path) && vid.mime === "video/mp4",
      "the provider got the video as a workspace path: " + (vid && vid.path + " (" + vid.mime + ", " + vid.size + ")"),
      "the request's video line: " + JSON.stringify(paths));
    check(img && img.mime === "image/png", "and the image as one: " + (img && img.path), "the request's image line: " + JSON.stringify(paths));
    check(clean(sent, VIDEO_MARK), "none of the video's bytes went in the message",
      "the message carries binary: " + JSON.stringify(sent.slice(0, 400)));
    check(/please look at these\s*(\n\n\[current date|$)/.test(sent), "what was typed comes after the files",
      "the typed text: " + JSON.stringify(sent.slice(-200)));
    check(vid && sameBytes(vid.path, MP4), "clip.mp4 is in the workspace at " + (vid && vid.path) + ", byte for byte",
      "clip.mp4 is not in the workspace at " + (vid && vid.path));
    check(img && sameBytes(img.path, PNG), "shot.png is in the workspace too", "shot.png is not in the workspace");

    const bubble = () => page.evaluate(() => {
      const b = [...document.querySelectorAll("#log .row.u .bub")].pop();
      if (!b) return null;
      return { cards: b.querySelectorAll(".att-card").length, text: b.innerText,
               names: [...b.querySelectorAll(".att-card .att-name")].map(n => n.textContent),
               typed: (b.querySelector(".att-text") || {}).textContent || "",
               thumbs: b.querySelectorAll("img.att-thumb").length };
    });
    let ub = await bubble();
    check(ub && ub.cards === 3 && ub.names.join(",") === "notes.txt,clip.mp4,shot.png",
      "the sent turn shows three cards: " + (ub && ub.names.join(", ")), "the sent turn: " + JSON.stringify(ub));
    check(ub && ub.typed === "please look at these", "and what was typed under them", "the typed text: " + JSON.stringify(ub && ub.typed));
    check(ub && !ub.text.includes(TEXT_MARK) && clean(ub.text, VIDEO_MARK) && !ub.text.includes("```"),
      "the transcript shows no file body", "the transcript shows a file's body: " + JSON.stringify(ub && ub.text.slice(0, 300)));
    await until(async () => ((await bubble()) || {}).thumbs === 1, "the image card's preview", 5000)
      .then(() => ok("the image's card has a preview"), e => fail(e.message));
    await page.locator("#log .row.u .att-card.is-text .att-act").last().click();
    ub = await bubble();
    check(ub.text.includes(TEXT_MARK), "View opens the text file's contents", "View showed nothing");
    check(await videos(page) === 0, "still no <video> on the page", "a media player appeared in the transcript");
    check((await chipsIn(page, "#attach-chips")).length === 0, "the tray is empty after sending", "chips are left after sending");
    await shot(page, "webui-transcript");

    /* ---- the chat list names it by what was asked ---- */
    const sid = await page.evaluate(() => activeSessionId);
    await until(async () => ((await page.evaluate(id => (sessions.find(s => s.id === id) || {}).title, sid)) || "") !== "",
      "the chat's title", 5000).catch(() => {});
    const title = await page.evaluate(id => (sessions.find(s => s.id === id) || {}).title, sid);
    check(title === "please look at these", "the chat is titled by what was typed, not the first file's text",
      "the chat's title: " + JSON.stringify(title));

    /* ---- the stored chat, reopened ---- */
    await page.reload();
    await page.waitForSelector("#m");
    await page.evaluate(id => activateSession(id), sid);
    await until(async () => ((await bubble()) || {}).cards === 3, "the reloaded chat's cards", 8000)
      .then(() => ok("the reloaded chat draws the same three cards"), async e => fail(e.message + ": " + JSON.stringify(await bubble())));
    ub = await bubble();
    check(ub && !ub.text.includes(TEXT_MARK) && ub.typed === "please look at these",
      "and no file body", "the reloaded turn: " + JSON.stringify(ub));

    /* ---- edit: the files go back on the tray ---- */
    await page.evaluate(() => editTurn(activeTurns.findIndex(t => t.role === "u")));
    chips = await chipsIn(page, "#attach-chips");
    check(chips.map(c => c.name).join(",") === "notes.txt,clip.mp4,shot.png" && chips.every(c => /is-(text|ready)/.test(c.cls)),
      "edit puts the three files back on the tray", "the tray after edit: " + JSON.stringify(chips));
    check((await page.inputValue("#m")) === "please look at these", "and only the typed text in the box",
      "the box after edit: " + JSON.stringify((await page.inputValue("#m")).slice(0, 100)));
    await page.evaluate(() => { attachTray.clear(); });
    await page.fill("#m", "");

    /* ---- a failed upload keeps the message back ---- */
    await page.route("**/v1/uploads*", r => r.fulfill({ status: 413, contentType: "application/json",
      body: JSON.stringify({ error: "file too large: 80.0 MB; the limit is 64.0 MB" }) }));
    const before = seen.length;
    await page.setInputFiles("#attach-file", { name: "big.mov", mimeType: "video/quicktime", buffer: MP4 });
    await until(async () => (await chipsIn(page, "#attach-chips")).some(c => /is-error/.test(c.cls)), "the failed chip", 8000)
      .catch(e => fail(e.message));
    chips = await chipsIn(page, "#attach-chips");
    check(chips.length === 1 && /too large/.test(chips[0].sub), "a refused upload's chip says why: " + (chips[0] || {}).sub,
      "the failed chip: " + JSON.stringify(chips));
    await page.fill("#m", "with the big one");
    await page.press("#m", "Enter");
    await sleep(600);
    check(seen.length === before && (await page.inputValue("#m")) === "with the big one",
      "and the message is not sent while it is there", "the message went without its file");
    await page.unroute("**/v1/uploads*");
    await page.evaluate(() => attachTray.clear());
    await page.fill("#m", "");

    /* ---- sent, then another conversation opened while the file goes up:
       the message must not land in the one opened meanwhile ---- */
    const mkChat = title => page.evaluate(t => createSessionId(JSON.stringify({
      title: t, messages: [{ role: "user", content: "an earlier question" },
                           { role: "assistant", content: "an earlier answer" }] })), title);
    const firstId = await mkChat("the first chat"), otherId = await mkChat("another chat");
    await page.evaluate(id => activateSession(id), firstId);
    await until(async () => (await page.evaluate(() => activeTurns.length)) === 2, "the first chat's turns", 8000)
      .catch(e => fail(e.message));
    await page.route("**/v1/uploads*", async r => { await sleep(1500); await r.continue(); });
    const beforeSwitch = seen.length;
    await page.setInputFiles("#attach-file", { name: "slow.mp4", mimeType: "video/mp4", buffer: MP4 });
    await page.fill("#m", "meant for the first chat");
    await page.press("#m", "Enter");
    await sleep(200);
    await page.evaluate(id => activateSession(id), otherId);
    await until(async () => (await page.evaluate(() => activeTurns.length)) === 2, "the other chat to open", 8000)
      .catch(e => fail(e.message));
    await until(async () => (await chipsIn(page, "#attach-chips")).every(c => /is-ready/.test(c.cls)),
      "the slow upload to finish", 8000).catch(e => fail(e.message));
    await sleep(600);
    check(seen.length === beforeSwitch && (await page.evaluate(() => activeTurns.length)) === 2,
      "a message whose conversation was left while its file uploaded is not sent into the one opened",
      "it went into the conversation opened meanwhile (" + (seen.length - beforeSwitch) + " request(s), " +
      (await page.evaluate(() => activeTurns.length)) + " turns)");
    check((await page.inputValue("#m")) === "meant for the first chat" &&
          (await chipsIn(page, "#attach-chips")).length === 1,
      "it stays in the composer, with its file", "the composer lost it");
    check(/Not sent/.test(await page.evaluate(() => (document.getElementById("attach-note") || {}).textContent || "")),
      "and a line says why", "nothing said why it was not sent");
    await page.unroute("**/v1/uploads*");
    await page.evaluate(() => attachTray.clear());
    await page.fill("#m", "");

    /* ================================================================ desktop: a project chat */
    const dk = await ctx.newPage();
    dk.on("pageerror", e => fail("desktop page error: " + e.message));
    dk.on("dialog", d => d.dismiss());
    const openProjectChat = async () => {
      await until(() => dk.evaluate(() => typeof S === "object" && !!S.projectNames && S.projectNames.includes("attach-demo")),
        "the desktop to load its projects");
      await dk.evaluate(() => { openChat("attach-demo"); });
      await until(() => dk.evaluate(() => {
        const c = PROJECT_CHATS.get("attach-demo");
        if (!c || !c.root.isConnected) return false;
        c.root.id = "pc";
        return !c.root.querySelector("textarea").disabled;
      }), "the project chat to open");
    };
    await dk.goto(base + "/desktop");
    await openProjectChat();
    check(await dk.locator("#pc .att-btn").isVisible(), "the desktop's project chat has an attach button",
      "the desktop's project chat has no attach button");
    await dk.setInputFiles("#pc .att-picker", [path.join(files, "notes.txt"), path.join(files, "clip.mp4")]);
    await until(async () => { const c = await chipsIn(dk, "#pc"); return c.length === 2 && c.every(x => /is-(text|ready)/.test(x.cls)); },
      "the project chat's chips", 10000).catch(e => fail(e.message));
    chips = await chipsIn(dk, "#pc");
    check(chips.length === 2 && chips[1].kind === "video" && chips[1].icon && !chips[1].thumb,
      "the project chat shows a text chip and a video chip: " + chips.map(c => c.name + " (" + c.sub + ")").join(", "),
      "the project chat's chips: " + JSON.stringify(chips));
    check(await videos(dk) === 0, "no <video> on the desktop", "the desktop has a media player");
    await shot(dk, "desktop-project-chips");
    const before2 = seen.length;
    await sendIn(dk, "#pc textarea", "build me a player for this");
    await until(() => seen.slice(before2).some(t => t.includes("build me a player")) && dk.evaluate(() =>
      [...document.querySelectorAll("#pc .msg")].some(m => /Got it: 2 file/.test(m.textContent))), "the project chat's reply")
      .catch(e => fail(e.message));
    const sent2 = sentWith("build me a player");
    const p2 = pathLines(sent2);
    check(sent2.includes("Attached file: notes.txt\n````\n" + NOTES + "\n````"),
      "the project chat sent notes.txt inline", "the project chat's request: " + JSON.stringify(sent2.slice(0, 300)));
    check(p2.length === 1 && p2[0].path === "uploads/desktop-attach-demo/clip.mp4" && p2[0].mime === "video/mp4",
      "and the video as uploads/desktop-attach-demo/clip.mp4", "the project chat's path lines: " + JSON.stringify(p2));
    check(clean(sent2, VIDEO_MARK), "with none of its bytes", "the project chat sent binary");
    check(sameBytes("uploads/desktop-attach-demo/clip.mp4", MP4), "the video is in the workspace, byte for byte",
      "the video is not in the workspace");
    const pcTurn = () => dk.evaluate(() => {
      const u = [...document.querySelectorAll("#pc .msg.u")].pop();
      if (!u) return null;
      const b = u.querySelector(".body");
      return { cards: b.querySelectorAll(".att-card").length, text: b.innerText,
               typed: (b.querySelector(".att-text") || {}).textContent || "" };
    });
    let pt = await pcTurn();
    check(pt && pt.cards === 2 && pt.typed === "build me a player for this" && !pt.text.includes(TEXT_MARK) && clean(pt.text, VIDEO_MARK),
      "the project chat's turn shows two cards and the typed text, no file body", "the project chat's turn: " + JSON.stringify(pt));
    check((await chipsIn(dk, "#pc")).length === 0, "its tray is empty after sending", "chips left in the project chat");
    await shot(dk, "desktop-project-transcript");

    await dk.reload();
    await openProjectChat();
    await until(async () => ((await pcTurn()) || {}).cards === 2, "the reopened project chat's cards", 8000)
      .then(() => ok("the reopened project conversation draws the same cards"), async e => fail(e.message + ": " + JSON.stringify(await pcTurn())));
    pt = await pcTurn();
    check(pt && !pt.text.includes(TEXT_MARK), "and no file body", "the reopened turn: " + JSON.stringify(pt));

    /* ================================================================ desktop: the shell */
    const openShellWin = async () => {
      await dk.evaluate(() => { openShell(); });
      await until(() => dk.evaluate(() => {
        const w = WINS.get("shell");
        if (!w) return false;
        w.body.id = "sh";
        const ta = w.body.querySelector("textarea");
        return ta && !ta.disabled;
      }), "the shell to open");
    };
    await openShellWin();
    check(await dk.locator("#sh .att-btn").isVisible(), "the Ask PasClaw shell has an attach button",
      "the shell has no attach button");
    await dropOn(dk, "#sh .chat", [fileArg("take2.mp4", "video/mp4", MP4B)]);
    await pasteInto(dk, "#sh textarea", [fileArg("todo.md", "text/markdown", Buffer.from("# todo\n" + SHELL_TEXT_MARK + "\n"))]);
    await until(async () => { const c = await chipsIn(dk, "#sh"); return c.length === 2 && c.every(x => /is-(text|ready)/.test(x.cls)); },
      "the shell's chips", 10000).catch(e => fail(e.message));
    chips = await chipsIn(dk, "#sh");
    check(chips.map(c => c.name).join(",") === "take2.mp4,todo.md", "a drop and a paste make the shell's chips",
      "the shell's chips: " + JSON.stringify(chips));
    await shot(dk, "desktop-shell-chips");
    const before3 = seen.length;
    await sendIn(dk, "#sh textarea", "what are these");
    await until(() => seen.slice(before3).some(t => t.includes("what are these")) && dk.evaluate(() =>
      [...document.querySelectorAll("#sh .msg")].some(m => /Got it: 2 file/.test(m.textContent))), "the shell's reply")
      .catch(e => fail(e.message));
    const sent3 = sentWith("what are these");
    const p3 = pathLines(sent3);
    check(sent3.includes("Attached file: todo.md\n```\n# todo\n" + SHELL_TEXT_MARK + "\n\n```"),
      "the shell sent todo.md inline", "the shell's request: " + JSON.stringify(sent3.slice(0, 300)));
    check(p3.length === 1 && p3[0].path === "uploads/desktop-shell/take2.mp4" && clean(sent3, SHELL_VIDEO_MARK),
      "and take2.mp4 as uploads/desktop-shell/take2.mp4, no bytes", "the shell's path lines: " + JSON.stringify(p3));
    check(sameBytes("uploads/desktop-shell/take2.mp4", MP4B), "take2.mp4 is in the workspace", "take2.mp4 is not in the workspace");
    const shTurn = () => dk.evaluate(() => {
      const u = [...document.querySelectorAll("#sh .msg.u")].pop();
      if (!u) return null;
      const b = u.querySelector(".body");
      return { cards: b.querySelectorAll(".att-card").length, text: b.innerText };
    });
    let st = await shTurn();
    check(st && st.cards === 2 && !st.text.includes(SHELL_TEXT_MARK) && clean(st.text, SHELL_VIDEO_MARK),
      "the shell's turn shows two cards, no file body", "the shell's turn: " + JSON.stringify(st));
    await shot(dk, "desktop-shell-transcript");
    await dk.reload();
    await until(() => dk.evaluate(() => typeof S === "object" && !!S.projectNames), "the desktop after a reload");
    await dk.evaluate(() => { const w = WINS.get("shell"); if (w) closeWindow(w); });
    await openShellWin();
    await until(async () => ((await shTurn()) || {}).cards === 2, "the reopened shell's cards", 8000)
      .then(() => ok("the reopened shell draws the same cards"), async e => fail(e.message + ": " + JSON.stringify(await shTurn())));
    check(await videos(dk) === 0, "and still no <video> on the desktop", "a media player appeared on the desktop");
  } catch (e) {
    fail(String(e && e.stack || e));
  } finally {
    await browser.close().catch(() => {});
    gw.kill();
    provider.close();
    if (failures) console.log(gwLog.slice(-3000));
    fs.rmSync(home, { recursive: true, force: true });
  }
  if (failures) { console.log("webui_attach_e2e: " + failures + " failure(s)"); process.exit(1); }
  console.log("ok - chat attachment tests passed");
  process.exit(0);
})();
