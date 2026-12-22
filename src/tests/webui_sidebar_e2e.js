#!/usr/bin/env node
/* The chat list on the left of the web UI's Chat tab, against the real
   gateway: pinned chats, the search box, and the shortcuts above the list.

   A gateway is started on a home that already holds six chats (written
   straight into workspace/sessions, so no model is needed), two cron jobs
   switched on and one off, and five projects made through POST
   /v1/projects.

   The routes:
     - PUT /v1/sessions/<id>/pin sets and clears meta.pinned_at; the list
       route carries it and stays newest-first; a bad body is 400, an
       unknown chat 404;
     - a PUT of the transcript with a new title (a rename) keeps the pin;
       the export carries it and the import of that export is pinned;
     - GET /v1/sessions/search finds a chat by a word said in it.

   Through headless Chromium:
     - pinning a row moves it under "Pinned", above "Recent"; the newest
       pin is first; a reload keeps it; unpinning puts it back;
     - the keyboard reaches a row and its pin button, and stays there;
     - the search box filters by title as you type and counts the matches;
       a word only said inside a chat finds it under "In messages"; no
       match shows the empty state and its Clear button; Esc clears; "/"
       and Ctrl+K focus the box;
     - Plugins opens the MCP tab, Scheduled jobs the Cron tab (and counts
       the jobs that are on), Projects the project picker; the recent
       projects are listed, four at most, and one opens its conversation;
     - the block folds and stays folded over a reload; with the Cron tab
       taken out of the page its shortcut is not there;
     - wide, short (420 px high) and phone layouts: nothing spills out of
       the column, and the chat list keeps room.

   Needs node with Playwright and a Chromium; skips without them.
   SIDEBAR_SHOTS=<dir> also writes screenshots there.
   usage: node webui_sidebar_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_sidebar_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
const shots = process.env.SIDEBAR_SHOTS || "";
if (shots) fs.mkdirSync(shots, { recursive: true });

let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 12000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(50); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

/* Six chats, oldest first; the list shows them newest first. */
const NOW = Math.floor(Date.now() / 1000);
const CHATS = [
  { id: "20260101T000001-aaaaaaaa", title: "Alpha release notes", said: "the changelog needs a zeppelin entry" },
  /* forty messages that say "quokka": a search limited by message would
     return this chat alone and hide the two that say it once */
  { id: "20260101T000002-bbbbbbbb", title: "Budget for the offsite", said: "numbers for the team trip", loud: 40 },
  { id: "20260101T000003-cccccccc", title: "Cron job that mails me", said: "every morning at nine, long after the quokka has gone to sleep for the day" },
  { id: "20260101T000004-dddddddd", title: "Deploy script fails", said: "permission denied on the server that the quokka team looks after these days" },
  { id: "20260101T000005-eeeeeeee", title: "Email to the landlord", said: "about the broken heating" },
  { id: "20260101T000006-ffffffff", title: "Fix the release pipeline", said: "the build is red again" },
];
const CRONS = [
  { id: "brief", spec: "0 9 * * 1-5", skill: "daily-brief", args: "", enabled: true },
  { id: "sweep", spec: "*/5 * * * *", skill: "triage", args: "", enabled: true },
  { id: "off", spec: "0 17 * * 5", skill: "weekly", args: "", enabled: false },
];
const PROJECTS = ["Garden planner", "Invoice maker", "Reading list", "Trip budget", "Workout log"];

async function startGateway() {
  const port = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-sidebar-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    gateway: { port, bind_addr: "127.0.0.1" }, crons: CRONS,
    providers: [{ name: "fake", kind: "openai", api_base: "http://127.0.0.1:9/v1", api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m" }));
  const dir = path.join(home, "workspace", "sessions");
  fs.mkdirSync(dir, { recursive: true });
  CHATS.forEach((c, i) => {
    const at = NOW - (CHATS.length - i) * 600;
    fs.writeFileSync(path.join(dir, c.id + ".json"), JSON.stringify({
      meta: { id: c.id, created_at: at, updated_at: at, title: c.title, model: "m", provider: "fake", profile: "",
              system_prompt_override: "" },
      messages: [{ role: "user", content: c.said }, { role: "assistant", content: "Noted: " + c.said + "." }]
        .concat(Array.from({ length: c.loud || 0 }, () => ({ role: "user", content: "quokka quokka quokka quokka" }))) }));
  });
  const proc = spawn(binary, ["gateway", "--port", String(port), "--addr", "127.0.0.1", "--no-mcp"],
                     { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home }), stdio: ["ignore", "pipe", "pipe"] });
  proc.stdout.on("data", d => gwLog += d); proc.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${port}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
  return { base, home, proc };
}

(async () => {
  const G = await startGateway();
  const api = async (method, p, body) => {
    const r = await fetch(G.base + p, { method, headers: body === undefined ? {} : { "content-type": "application/json" },
                                        body: body === undefined ? undefined : (typeof body === "string" ? body : JSON.stringify(body)) });
    let j = null; const text = await r.text();
    try { j = JSON.parse(text); } catch {}
    return { status: r.status, j, text };
  };
  const listIds = async () => (await api("GET", "/v1/sessions")).j.sessions.map(s => s.id);
  const browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, colorScheme: "dark" });
  const page = await ctx.newPage();
  page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
  page.on("dialog", d => d.dismiss());
  const shot = async name => { if (shots) await page.screenshot({ path: path.join(shots, name) }); };
  /* The list as drawn: group names in [brackets], then titles. */
  const drawn = () => page.$$eval("#session-list li", ls => ls.map(l =>
    l.classList.contains("s-group") ? "[" + l.textContent.trim() + "]"
      : l.classList.contains("muted") ? "(" + l.textContent.trim() + ")" : l.querySelector(".s-title").textContent));
  const row = title => page.locator("#session-list li[data-id]", { hasText: title }).first();
  const newestFirst = CHATS.map(c => c.title).reverse();
  const A = CHATS[0], C = CHATS[2], D = CHATS[3];

  try {
    /* ================= the routes ================= */
    const before = await listIds();
    if (JSON.stringify(before) !== JSON.stringify(CHATS.map(c => c.id).reverse())) fail("the list is not newest-first: " + before);
    let r = await api("PUT", `/v1/sessions/${A.id}/pin`, { pinned: true });
    if (r.status !== 200 || !(r.j.pinned_at >= NOW - 5) || r.j.id !== A.id) fail("pin: " + r.status + " " + r.text);
    const pinnedAt = r.j.pinned_at;
    let list = (await api("GET", "/v1/sessions")).j.sessions;
    if (JSON.stringify(list.map(s => s.id)) !== JSON.stringify(before)) fail("pinning reordered the list route");
    if (list.find(s => s.id === A.id).pinned_at !== pinnedAt) fail("the list does not carry pinned_at");
    if (list.some(s => s.id !== A.id && "pinned_at" in s)) fail("an unpinned chat carries pinned_at");
    if (list.find(s => s.id === A.id).updated_at !== NOW - CHATS.length * 600) fail("pinning changed updated_at");
    ok("PUT /v1/sessions/<id>/pin stamps pinned_at; the list carries it and stays newest-first");

    r = await api("PUT", `/v1/sessions/${A.id}/pin`, { pinned: true });
    if (r.j.pinned_at !== pinnedAt) fail("a second pin moved the time");
    if ((await api("PUT", `/v1/sessions/${A.id}/pin`, {})).status !== 400) fail("a body without pinned should be 400");
    if ((await api("PUT", `/v1/sessions/${A.id}/pin`, "nope")).status !== 400) fail("a body that is not JSON should be 400");
    if ((await api("PUT", "/v1/sessions/20260101T000009-zzzzzzzz/pin", { pinned: true })).status !== 404) fail("an unknown chat should be 404");
    if ((await api("PUT", "/v1/sessions/..%2Fx/pin", { pinned: true })).status === 200) fail("an unsafe id was accepted");
    ok("a second pin keeps its time; bad bodies are 400, an unknown chat 404");

    /* A rename: the web UI's PUT of the transcript with a new title. */
    r = await api("PUT", `/v1/sessions/${A.id}`, { title: "Alpha release notes (renamed)",
      messages: [{ role: "user", content: A.said }, { role: "assistant", content: "Noted." }] });
    if (r.status !== 200 || r.j.pinned_at !== pinnedAt) fail("the rename lost the pin: " + r.text);
    A.title = "Alpha release notes (renamed)";
    const exp = await api("GET", `/v1/sessions/${A.id}/export`);
    if (JSON.parse(exp.text).meta.pinned_at !== pinnedAt) fail("the export does not carry the pin");
    r = await api("POST", "/v1/sessions/import", exp.text);
    if (r.status !== 200 || !r.j.ids || r.j.ids.length !== 1) fail("import: " + r.text);
    const copy = r.j.ids[0];
    list = (await api("GET", "/v1/sessions")).j.sessions;
    if (list.find(s => s.id === copy).pinned_at !== pinnedAt) fail("the imported copy is not pinned");
    if ((await api("DELETE", `/v1/sessions/${copy}`)).status !== 200) fail("could not delete the copy");
    ok("a rename keeps the pin; the export carries it; an import of it is pinned");

    r = await api("PUT", `/v1/sessions/${A.id}/pin`, { pinned: false });
    if (r.status !== 200 || "pinned_at" in r.j) fail("unpin: " + r.text);
    /* The rename made A the newest; put the fixture order back in mind. */
    const order = (await api("GET", "/v1/sessions")).j.sessions.map(s => s.title);
    ok("unpinning takes pinned_at away");

    r = await api("GET", "/v1/sessions/search?q=zeppelin");
    const haveIndex = r.status === 200 && !r.j.unavailable;
    if (r.status !== 200) fail("search: " + r.status + " " + r.text);
    if (haveIndex) {
      if (!r.j.hits.some(h => h.id === A.id && /zeppelin/i.test(h.snippet))) fail("search did not find the word: " + r.text);
      if ((await api("GET", "/v1/sessions/search")).status !== 400) fail("search without q should be 400");
      ok("GET /v1/sessions/search finds a chat by a word said in it");
      /* k counts chats: the loud chat's forty messages do not use it up */
      r = await api("GET", "/v1/sessions/search?q=quokka&k=3");
      const ids = r.j.hits.map(h => h.id);
      if (ids.length !== 3 || new Set(ids).size !== 3) fail("k=3 should give three different chats: " + r.text);
      if (ids[0] !== CHATS[1].id || r.j.hits[0].matches !== 40) fail("the loud chat first, with its 40 matches: " + r.text);
      if (!ids.includes(CHATS[2].id) || !ids.includes(CHATS[3].id)) fail("the two quiet chats are missing: " + r.text);
      r = await api("GET", "/v1/sessions/search?q=quokka&k=2");
      if (r.j.hits.length !== 2 || r.j.hits[1].id === CHATS[1].id) fail("k=2: two different chats: " + r.text);
      ok("the search limit counts chats, not messages: one chat with 40 matches does not hide the others");
    } else console.log("  note: no SQLite here (" + r.j.unavailable + "): content search not checked");

    for (const t of PROJECTS) {
      r = await api("POST", "/v1/projects", { title: t, description: "A test project." });
      if (r.status !== 200 || !r.j.name) fail("could not make project " + t + ": " + r.text);
    }

    /* ================= the list ================= */
    await page.goto(G.base + "/");
    await until(async () => (await page.locator("#session-list li[data-id]").count()) === CHATS.length, "the chat rows");
    let d = await drawn();
    if (JSON.stringify(d) !== JSON.stringify(order)) fail("the list before any pin: " + JSON.stringify(d));
    ok("with nothing pinned the list has no groups");

    /* ---- pin with the mouse ---- */
    await row(D.title).hover();
    await row(D.title).locator(".pin").click();
    await until(async () => (await drawn())[0] === "[Pinned]", "the Pinned group");
    d = await drawn();
    const restOrder = order.filter(t => t !== D.title);
    if (JSON.stringify(d) !== JSON.stringify(["[Pinned]", D.title, "[Recent]", ...restOrder])) fail("after one pin: " + JSON.stringify(d));
    if ((await row(D.title).locator(".pin").getAttribute("aria-pressed")) !== "true") fail("the pin button is not pressed");
    if (!(await row(D.title).locator(".pin").isVisible())) fail("a pinned row's pin is not shown");
    await page.mouse.move(900, 500);
    if (!(await row(D.title).locator(".pin").isVisible())) fail("a pinned row's pin hides without hover");
    if (await row(C.title).locator(".pin").isVisible()) fail("an unpinned row shows its pin without hover");
    ok("pinning moves the row under Pinned, above Recent; its pin stays shown");

    /* ---- a second pin goes first; both survive a reload ---- */
    await sleep(1100);   /* pinned_at is in seconds */
    await row(C.title).hover();
    await row(C.title).locator(".pin").click();
    const want2 = ["[Pinned]", C.title, D.title, "[Recent]", ...order.filter(t => t !== D.title && t !== C.title)];
    await until(async () => JSON.stringify(await drawn()) === JSON.stringify(want2), "the newest pin first");
    await until(async () => (await api("GET", "/v1/sessions")).j.sessions.filter(s => s.pinned_at).length === 2, "both pins on the gateway");
    await page.reload();
    await until(async () => (await page.locator("#session-list li[data-id]").count()) === CHATS.length, "the rows after a reload");
    d = await drawn();
    if (JSON.stringify(d) !== JSON.stringify(want2)) fail("after a reload: " + JSON.stringify(d));
    await shot("sidebar-wide-dark.png");
    ok("the newest pin is first, and a reload keeps both");

    /* ---- unpin with the keyboard ---- */
    await page.focus("#session-search");
    await page.keyboard.press("ArrowDown");
    let at = await page.evaluate(() => document.activeElement.textContent);
    if (at !== C.title) fail("ArrowDown from the search box went to " + JSON.stringify(at));
    await page.keyboard.press("ArrowDown");
    at = await page.evaluate(() => document.activeElement.textContent);
    if (at !== D.title) fail("ArrowDown went to " + JSON.stringify(at));
    await page.keyboard.press("Tab");
    const onPin = await page.evaluate(() => [document.activeElement.className, document.activeElement.getAttribute("aria-label")]);
    if (!/\bpin\b/.test(onPin[0]) || onPin[1] !== "Unpin: " + D.title) fail("Tab from the title went to " + JSON.stringify(onPin));
    const ring = await page.evaluate(() => getComputedStyle(document.activeElement).outlineStyle);
    if (ring === "none") fail("the focused pin button has no focus ring");
    await page.keyboard.press("Enter");
    const want1 = ["[Pinned]", C.title, "[Recent]", ...order.filter(t => t !== C.title)];
    await until(async () => JSON.stringify(await drawn()) === JSON.stringify(want1), "the row back under Recent");
    await until(async () => (await api("GET", "/v1/sessions")).j.sessions.filter(s => s.pinned_at).length === 1, "the unpin on the gateway");
    const still = await page.evaluate(() => [document.activeElement.className, document.activeElement.getAttribute("aria-label")]);
    if (!/\bpin\b/.test(still[0]) || still[1] !== "Pin to the top: " + D.title) fail("the keyboard left the row: " + JSON.stringify(still));
    /* Enter on a title opens the chat. */
    await page.keyboard.press("Shift+Tab");
    await page.keyboard.press("Enter");
    await until(async () => (await page.locator("#session-list li.active .s-title").textContent()) === D.title, "the chat opened by Enter");
    ok("keyboard: arrows walk the rows, Tab reaches the pin, Enter unpins and focus stays; Enter on a title opens it");

    /* ================= search ================= */
    await page.locator("#log").click({ position: { x: 5, y: 5 } }).catch(() => {});
    await page.evaluate(() => document.activeElement && document.activeElement.blur());
    await page.keyboard.press("/");
    if ((await page.evaluate(() => document.activeElement.id)) !== "session-search") fail("/ did not focus the search box");
    await page.keyboard.type("release");
    await until(async () => (await page.locator("#session-list li[data-id]").count()) === 2, "two title matches");
    d = await drawn();
    if (JSON.stringify(d) !== JSON.stringify([A.title, "Fix the release pipeline"].sort((x, y) => order.indexOf(x) - order.indexOf(y))))
      fail("title filter: " + JSON.stringify(d));
    let cnt = await page.textContent("#session-count");
    if (!/^2 of 6 chats/.test(cnt) || !(await page.isVisible("#session-count"))) fail("the count reads " + JSON.stringify(cnt));
    if (!(await page.isVisible("#session-search-clear"))) fail("no clear button while searching");
    if (await page.isVisible("#side-nav")) fail("the shortcuts stay between the search box and its results");
    ok("/ focuses the search box; typing filters by title and counts the matches");

    /* a pinned chat keeps its group while searching */
    await page.fill("#session-search", "cron");
    await until(async () => JSON.stringify(await drawn()) === JSON.stringify(["[Pinned]", C.title]), "a pinned match under Pinned");

    if (haveIndex) {
      await page.fill("#session-search", "zeppelin");
      await until(async () => (await page.locator("#session-list li.s-hit").count()) === 1, "the chat found by its content");
      d = await drawn();
      if (JSON.stringify(d) !== JSON.stringify(["[In messages]", A.title])) fail("content search: " + JSON.stringify(d));
      const snip = await page.locator("#session-list li.s-hit .s-snip").innerHTML();
      if (!/<mark>zeppelin<\/mark>/i.test(snip)) fail("the snippet does not mark the word: " + snip);
      cnt = await page.textContent("#session-count");
      if (!/^0 of 6 chats · 1 more in messages$/.test(cnt)) fail("the count reads " + JSON.stringify(cnt));
      await shot("sidebar-search-content-dark.png");
      ok("a word only said inside a chat finds it under In messages, with the words around it");
      await page.fill("#session-search", "quokka");
      await page.waitForFunction(() => document.querySelectorAll("#session-list li.s-hit").length === 3, null, { timeout: 8000 })
        .catch(() => fail("timed out waiting for the three chats that say quokka"));
      const loud = await page.locator("#session-list li.s-hit").first().evaluate(li =>
        [li.querySelector(".s-title").textContent, (li.querySelector(".s-n") || {}).textContent || ""]);
      if (loud[0] !== CHATS[1].title || loud[1] !== "40×") fail("the loud chat's row: " + JSON.stringify(loud));
      if ((await page.textContent("#session-count")).trim() !== "0 of 6 chats · 3 more in messages") fail("the count reads " + await page.textContent("#session-count"));
      ok("three chats found by content are three rows, the one with 40 matches says so");
    }

    await page.fill("#session-search", "qqqq-nothing");
    await until(async () => await page.isVisible("#session-list li.s-empty"), "the empty state");
    const empty = (await page.textContent("#session-list li.s-empty")).replace(/\s+/g, " ");
    if (!/No chats match “qqqq-nothing”/.test(empty)) fail("empty state: " + empty);
    if ((await page.textContent("#session-count")) !== "No matches") fail("the count on no match");
    await shot("sidebar-search-empty-dark.png");
    await page.click("#session-list li.s-empty button");
    await until(async () => (await page.locator("#session-list li[data-id]").count()) === CHATS.length, "all rows after Clear search");
    if ((await page.inputValue("#session-search")) !== "" || !(await page.isHidden("#session-count"))) fail("Clear search left the search on");
    if (!(await page.isVisible("#side-nav"))) fail("the shortcuts did not come back after the search");
    ok("no match: an empty state with Clear search, which brings the list back");

    await page.fill("#session-search", "budget");
    await until(async () => (await page.locator("#session-list li[data-id]").count()) === 1, "one match");
    await page.focus("#session-search");
    await page.keyboard.press("Escape");
    await until(async () => (await page.locator("#session-list li[data-id]").count()) === CHATS.length, "all rows after Esc");
    if ((await page.inputValue("#session-search")) !== "") fail("Esc did not clear the box");
    if ((await page.evaluate(() => document.activeElement.id)) !== "session-search") fail("Esc on a search left the box");
    await page.keyboard.press("Escape");
    if ((await page.evaluate(() => document.activeElement.id)) !== "m") fail("Esc on an empty box did not go back to the composer");
    /* "/" typed into the composer is the composer's. */
    await page.keyboard.type("/");
    if ((await page.inputValue("#m")) !== "/" || (await page.evaluate(() => document.activeElement.id)) !== "m") fail("/ in the composer was taken");
    await page.fill("#m", "");
    await page.keyboard.press("Control+k");
    if ((await page.evaluate(() => document.activeElement.id)) !== "session-search") fail("Ctrl+K did not focus the search box");
    ok("Esc clears, then hands the keyboard back; Ctrl+K focuses from the composer; / typed in the composer stays there");

    /* ================= shortcuts ================= */
    await until(async () => (await page.textContent("#sn-cron-n")) === "2" && await page.isVisible("#sn-cron-n"), "the count of jobs that are on");
    const labels = await page.$$eval("#side-nav .sn-item .sn-l", l => l.map(x => x.textContent));
    if (JSON.stringify(labels) !== JSON.stringify(["Plugins", "Scheduled jobs", "Projects"])) fail("shortcut labels: " + labels);
    await until(async () => (await page.locator("#sn-projects-list .sn-proj").count()) === 4, "four recent projects");
    if ((await page.textContent("#sn-projects-all")) !== "All 5 projects") fail("the all-projects link reads " + await page.textContent("#sn-projects-all"));
    if ((await page.textContent("#sn-projects-n")) !== "5") fail("the project count");
    await shot("sidebar-shortcuts-dark.png");

    await page.click("#sn-plugins");
    await until(async () => await page.evaluate(() => document.querySelector("#tab-mcp").classList.contains("active") && location.hash === "#mcp"), "the MCP tab");
    await page.click('nav button[data-tab="chat"]');
    await page.click("#sn-cron");
    await until(async () => await page.evaluate(() => document.querySelector("#tab-cron").classList.contains("active") && location.hash === "#cron"), "the Cron tab");
    await page.click('nav button[data-tab="chat"]');
    ok("Plugins opens the MCP tab; Scheduled jobs opens the Cron tab and counts the two jobs that are on");

    await page.click("#sn-projects");
    await until(async () => await page.isVisible("#projects-sheet"), "the project picker");
    await until(async () => (await page.locator("#projects-list .rc-proj").count()) === PROJECTS.length, "the picker's projects");
    /* A second press leaves it open. */
    await page.click("#sn-projects");
    await sleep(150);
    if (!(await page.isVisible("#projects-sheet"))) fail("a second press on Projects closed the picker");
    await page.keyboard.press("Escape");
    const first = await page.locator("#sn-projects-list .sn-proj").first();
    const slug = await first.getAttribute("data-p");
    await first.click();
    await until(async () => await page.evaluate(s => activeSessionId === "desktop-" + s, slug), "the project's conversation");
    await until(async () => (await page.locator("#sn-projects-list .sn-proj.on").count()) === 1, "the open project marked");
    if ((await page.locator("#sn-projects-list .sn-proj.on").getAttribute("data-p")) !== slug) fail("the wrong project is marked");
    await page.click("#sn-projects-all");
    await until(async () => await page.isVisible("#projects-sheet"), "the picker from All projects");
    await page.keyboard.press("Escape");
    ok("Projects opens the picker; four recent projects are listed, one opens its conversation, All projects opens the picker");

    /* ---- fold, and stay folded ---- */
    await page.click("#sn-projects-more");
    if (!(await page.isHidden("#sn-projects-list"))) fail("the recent projects did not fold");
    await page.focus("#side-nav-toggle");
    await page.keyboard.press("Enter");
    if (!(await page.isHidden("#side-nav-items")) || (await page.getAttribute("#side-nav-toggle", "aria-expanded")) !== "false") fail("the shortcuts did not fold");
    const foldedH = await page.evaluate(() => document.querySelector("#side-nav").getBoundingClientRect().height);
    if (foldedH > 40) fail("folded, the block is still " + foldedH + " px tall");
    await page.reload();
    await until(async () => (await page.locator("#session-list li[data-id]").count()) >= CHATS.length, "the rows after a reload");
    if (!(await page.isHidden("#side-nav-items"))) fail("the fold was not remembered");
    await page.click("#side-nav-toggle");
    if (!(await page.isVisible("#sn-plugins"))) fail("the shortcuts did not open again");
    await until(async () => (await page.locator("#sn-projects-list .sn-proj").count()) === 4, "the projects loaded again");
    if (!(await page.isHidden("#sn-projects-list"))) fail("the projects fold was not remembered");
    await page.click("#sn-projects-more");
    if (!(await page.isVisible("#sn-projects-list"))) fail("the recent projects did not open again");
    ok("the block and the recent projects fold, by mouse and keyboard, and a reload remembers it");

    /* ================= layouts ================= */
    const boxes = () => page.evaluate(() => {
      const b = s => { const e = document.querySelector(s); if (!e || e.hidden) return null; const r = e.getBoundingClientRect(); return { l: r.left, t: r.top, r: r.right, b: r.bottom, w: r.width, h: r.height }; };
      const aside = document.querySelector("aside.sessions");
      return { aside: b("aside.sessions"), head: b("aside.sessions header"), search: b("#session-search-box"), nav: b("#side-nav"),
               list: b("#session-list"), row: b("#session-list li[data-id]"), sw: aside.scrollWidth, cw: aside.clientWidth,
               navSw: document.querySelector("#side-nav").scrollWidth, navCw: document.querySelector("#side-nav").clientWidth,
               docW: document.documentElement.scrollWidth, vw: innerWidth, vh: innerHeight };
    });
    const checkLayout = (L, what, minList) => {
      for (const k of ["head", "search", "nav", "list"]) {
        const x = L[k];
        if (!x) fail(what + ": " + k + " is not there");
        if (x.l < L.aside.l - 0.5 || x.r > L.aside.r + 0.5) fail(what + ": " + k + " spills sideways " + JSON.stringify(x));
        if (x.t < L.aside.t - 0.5 || x.b > L.aside.b + 0.5) fail(what + ": " + k + " spills out of the column " + JSON.stringify(x) + " in " + JSON.stringify(L.aside));
      }
      if (!(L.head.b <= L.search.t + 0.5 && L.search.b <= L.nav.t + 0.5 && L.nav.b <= L.list.t + 0.5)) fail(what + ": the parts overlap " + JSON.stringify(L));
      if (L.sw > L.cw || L.navSw > L.navCw) fail(what + ": sideways scroll in the column " + [L.sw, L.cw, L.navSw, L.navCw]);
      if (L.docW > L.vw) fail(what + ": the page scrolls sideways " + [L.docW, L.vw]);
      if (L.list.h < minList) fail(what + ": the chat list is squeezed to " + L.list.h + " px");
      if (!L.row || L.row.t < L.list.t - 0.5 || L.row.b > L.aside.b) fail(what + ": the first chat row is off-screen " + JSON.stringify(L.row));
    };
    checkLayout(await boxes(), "1280x900", 300);
    /* Short: the shortcuts give way, the list keeps its rows. */
    await page.setViewportSize({ width: 1280, height: 420 });
    await sleep(100);
    let L = await boxes();
    checkLayout(L, "1280x420", 100);
    await shot("sidebar-short-dark.png");
    await page.setViewportSize({ width: 1280, height: 320 });
    await sleep(100);
    L = await boxes();
    checkLayout(L, "1280x320", 100);
    const navScrolls = await page.evaluate(() => { const n = document.querySelector("#side-nav"); return n.scrollHeight > n.clientHeight; });
    if (!navScrolls) fail("at 320 px high the shortcuts should scroll inside themselves");
    ok("wide and short layouts: nothing spills, the chat list keeps at least 100 px, the shortcuts scroll instead");

    /* A narrow column: dragged down to 150 px. */
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.evaluate(() => { document.querySelector("aside.sessions").style.flexBasis = "150px"; });
    await sleep(100);
    checkLayout(await boxes(), "a 150 px column", 300);
    await shot("sidebar-narrow-column-dark.png");
    await page.evaluate(() => { document.querySelector("aside.sessions").style.flexBasis = ""; });
    ok("a 150 px wide column: labels clip, nothing spills");

    /* Phone, light: the list is a drawer. */
    await page.setViewportSize({ width: 380, height: 700 });
    await page.click("#theme-btn");
    await page.reload();
    await until(async () => (await page.locator("#session-list li[data-id]").count()) >= CHATS.length, "the rows on a phone");
    if (await page.isVisible("aside.sessions")) fail("the drawer should start closed on a phone");
    await page.keyboard.press("Control+k");
    await until(async () => await page.isVisible("aside.sessions"), "Ctrl+K opening the drawer");
    if ((await page.evaluate(() => document.activeElement.id)) !== "session-search") fail("Ctrl+K on a phone did not focus the search box");
    checkLayout(await boxes(), "380x700", 200);
    await shot("sidebar-phone-light.png");
    await page.click("#sn-cron");
    await until(async () => await page.evaluate(() => document.querySelector("#tab-cron").classList.contains("active")), "the Cron tab from the drawer");
    await page.click('nav button[data-tab="chat"]');
    if (await page.isVisible("aside.sessions")) fail("the drawer stayed open after a shortcut");
    ok("phone width: Ctrl+K opens the drawer on the search box, nothing spills, a shortcut puts the drawer away");

    await page.setViewportSize({ width: 1280, height: 900 });
    await page.reload();
    await until(async () => (await page.locator("#session-list li[data-id]").count()) >= CHATS.length, "the rows, light");
    await page.evaluate(() => { localStorage.removeItem("pasclaw.sidebarCollapsed"); });
    await page.reload();
    await until(async () => await page.isVisible("#session-list li[data-id]"), "the list, light");
    await until(async () => (await page.locator("#sn-projects-list .sn-proj").count()) === 4, "the projects, light");
    await row(C.title).hover();
    await shot("sidebar-wide-light.png");

    /* ================= a build without the Cron tab ================= */
    const page2 = await ctx.newPage();
    page2.on("pageerror", e => { console.log("FAIL: page error (no cron): " + e.message); failures++; });
    await page2.route(G.base + "/", async route => {
      const resp = await route.fetch();
      const html = (await resp.text()).replace('<button data-tab="cron">Cron</button>', "");
      await route.fulfill({ response: resp, body: html });
    });
    await page2.goto(G.base + "/");
    await until(async () => (await page2.locator("#session-list li[data-id]").count()) >= CHATS.length, "the rows without Cron");
    if (await page2.locator('nav button[data-tab="cron"]').count()) fail("the Cron tab was not taken out");
    if (await page2.isVisible("#sn-cron")) fail("the Scheduled jobs shortcut shows without a Cron tab");
    if (!(await page2.isVisible("#sn-plugins")) || !(await page2.isVisible("#sn-projects"))) fail("the other shortcuts went with it");
    await page2.close();
    ok("without the Cron tab in the page, its shortcut is not there and the others are");
  } catch (e) {
    if (!failures) { console.log("FAIL: " + (e && e.stack || e)); failures++; }
  } finally {
    await browser.close();
    G.proc.kill();
    try { fs.rmSync(G.home, { recursive: true, force: true }); } catch {}
  }
  if (failures) {
    console.log("--- gateway log (tail) ---\n" + gwLog.split("\n").slice(-30).join("\n"));
    process.exit(1);
  }
  console.log("webui_sidebar_e2e: all checks passed");
})();
