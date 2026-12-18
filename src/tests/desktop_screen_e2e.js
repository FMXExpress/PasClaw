#!/usr/bin/env node
/* The screen tools on the browser desktop, end to end: the real gateway, a
   scripted model, and /desktop in headless Chromium answering ui_tree /
   ui_point / ui_click / ui_type over its event feed.

   Playwright's mouse and keyboard are the person here: Chromium marks
   their events trusted, exactly as it does a real device's, and that is
   what the desktop tells the person by. What the tools do is dispatched
   by the page's own script and is never trusted.

     - the browser desktop offers its screen, and the four tools come with
       it; ui_tree lists a window's controls;
     - ui_point draws a ring round the one control it names, clicks
       nothing, and takes the ring down again;
     - numbered ui_tree: the numbers in the answer are the numbers on the
       badges, each beside the control the answer gives that number to;
       ui_click by number clicks that control and numbers the screen anew;
     - a number stays on its control while the list around it shifts; one
       whose control was replaced or renamed is refused as stale and
       nothing is clicked; so is a number that was never given out;
     - a click says whether it changed anything: one that did, one that
       did not (the control's own handler ran, and nothing on the screen
       is different);
     - the person takes over: a real click while a turn is working the
       screen refuses that turn's next click, and the one after while
       they are still within the quiet period; once they have been quiet
       it clicks again. A click from before the turn began -- the one
       that sent the message -- pauses nothing;
     - ask first: with the switch off a click by number asks in Needs you,
       and the person answering there (real clicks) neither counts as
       taking over nor makes the number stale;
     - the person's own row -- "Agent clicks and typing" -- is refused, and
       so is anything in Needs you; the page sends no permission answer
       while the last click on it was the agent's;
     - ui_type types into a field; the Enter and the clicks the tools make
       themselves are not taken for the person's.

   Needs node with Playwright and a Chromium; skips without them.
   usage: node desktop_screen_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: desktop_screen_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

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
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

/* ---- the scripted model ----
   A user message "SCRIPT <json>" is a list of tool calls to make, one per
   request, each after the result of the one before. A call with "gate"
   waits for the test to open that gate first -- which is how the person
   gets to act between two of the agent's calls in one turn. RESULTS has
   what each call came back with. */
const RESULTS = {};          /* script id -> [tool result text, ...] */
const GATES = {};            /* name -> { waiting, open() } */
function gate(name) {
  if (!GATES[name]) { let open; const p = new Promise(r => open = r); GATES[name] = { waiting: false, p, open }; }
  return GATES[name];
}
const textOf = m => typeof m.content === "string" ? m.content
  : Array.isArray(m.content) ? m.content.map(p => p.text || "").join("") : "";
function modelServer() {
  return http.createServer((req, res) => {
    let raw = "";
    req.on("data", d => raw += d);
    req.on("end", async () => {
      let body = {};
      try { body = JSON.parse(raw || "{}"); } catch {}
      const msgs = body.messages || [];
      let last = -1;
      msgs.forEach((m, i) => { if (m.role === "user") last = i; });
      const user = last >= 0 ? textOf(msgs[last]) : "";
      const send = (message, finish) => {
        const out = JSON.stringify({ id: "c", object: "chat.completion", model: "m",
          choices: [{ index: 0, finish_reason: finish, message }],
          usage: { prompt_tokens: 5, completion_tokens: 3 } });
        res.writeHead(200, { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(out) });
        res.end(out);
      };
      const at = user.indexOf("SCRIPT ");
      if (at < 0) return send({ role: "assistant", content: "plain answer" }, "stop");
      let script;
      /* the gateway may add to the message after ours: the JSON is one line */
      try { script = JSON.parse(user.slice(at + 7).split("\n")[0]); }
      catch { return send({ role: "assistant", content: "bad script" }, "stop"); }
      const results = msgs.slice(last + 1).filter(m => m.role === "tool").map(textOf);
      RESULTS[script.id] = results;
      const call = script.calls[results.length];
      if (!call) return send({ role: "assistant", content: "done" }, "stop");
      if (call.gate) { const g = gate(call.gate); g.waiting = true; await g.p; }
      send({ role: "assistant", content: null, tool_calls: [{ id: "t" + results.length, type: "function",
        function: { name: call.name, arguments: JSON.stringify(call.args || {}) } }] }, "tool_calls");
    });
  });
}

(async () => {
  const mport = await freePort();
  const model = modelServer();
  await new Promise(r => model.listen(mport, "127.0.0.1", r));
  const gport = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-desktop-screen-e2e-"));
  fs.mkdirSync(path.join(home, "workspace"), { recursive: true });
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "main", kind: "openai", api_base: `http://127.0.0.1:${mport}`, api_key: "sk-test", model: "main-model" }],
    default_provider: "main", default_model: "main-model",
    auto_router: { enabled: false }, subagents_enabled: false }));
  const env = Object.assign({}, process.env, { PASCLAW_HOME: home, NO_COLOR: "1" });
  delete env.PASCLAW_PROFILE;
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: path.join(home, "workspace"), env, stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  let browser;
  let seq = 0;
  /* One turn: the calls in order. Resolves with each call's result. */
  async function turn(calls) {
    const id = "s" + (++seq);
    const r = await fetch(base + "/v1/chat", { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ message: "SCRIPT " + JSON.stringify({ id, calls }) }) });
    await r.text();
    return RESULTS[id] || [];
  }
  const post = (p, body) => fetch(base + p, { method: "POST", headers: { "content-type": "application/json" },
    body: JSON.stringify(body) }).then(r => r.status);

  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    const toolsBefore = await (await fetch(base + "/v1/tools")).text();
    check(!toolsBefore.includes("ui_tree"), "no screen tools before a desktop is open",
      "ui_tree is listed with no desktop connected");

    browser = await chromium.launch();
    const ctx = await browser.newContext({ viewport: { width: 1280, height: 800 } });
    const page = await ctx.newPage();
    page.on("pageerror", e => fail("page error: " + e.message));
    await page.goto(base + "/desktop");
    await until(() => page.evaluate(() => typeof S === "object" && typeof MY_CLIENT === "string" && !!MY_CLIENT),
      "the desktop on the event feed");
    await sleep(300);

    /* A window whose controls the test knows: one that changes the screen,
       one whose handler runs and changes nothing, a field. */
    await page.evaluate(() => {
      window.__clicks = { live: 0, dead: 0 };
      const w = createWindow({ key: "bench", title: "Bench", width: 380, height: 220, x: 420, y: 120 });
      const out = el("div", null, "Count: 0"); out.id = "b-out";
      const live = el("button", "btn", "Count"); live.id = "b-live";
      live.addEventListener("click", () => { window.__clicks.live++; out.textContent = "Count: " + window.__clicks.live; });
      const dead = el("button", "btn", "Dead"); dead.id = "b-dead";
      dead.addEventListener("click", () => { window.__clicks.dead++; });
      const name = el("input", "fld"); name.id = "b-name"; name.placeholder = "Name";
      [out, live, dead, name].forEach(n => w.body.appendChild(n));
    });
    const clicks = () => page.evaluate(() => Object.assign({}, window.__clicks));
    const client = await page.evaluate(() => MY_CLIENT);

    /* ---- offered, and readable ---- */
    await until(async () => (await (await fetch(base + "/v1/tools")).text()).includes("ui_tree"), "the screen tools", 8000)
      .catch(() => {});
    const tools = await (await fetch(base + "/v1/tools")).text();
    check(["ui_tree", "ui_click", "ui_type", "ui_point"].every(n => tools.includes('"' + n + '"')),
      "the browser desktop brings ui_tree, ui_click, ui_type and ui_point",
      "the browser desktop did not bring the four screen tools");
    check((await post("/v1/desktop/screen-auto", { client, on: true })) === 200,
      "the desktop's switch is set to allowed for the checks that are not about asking",
      "the gateway refused the desktop's screen switch");

    let res = await turn([{ name: "ui_tree", args: { window: "Bench" } }]);
    check(res.length === 1 && /^window "Bench" at \d+,\d+ \d+x\d+ active/m.test(res[0]) &&
          /^  button "Count" at /m.test(res[0]) && /^  button "Dead" at /m.test(res[0]) &&
          /^  edit "Name" at .* value=""/m.test(res[0]) && /^  titlebutton "Close" at /m.test(res[0]) &&
          /^  text "Count: 0" at /m.test(res[0]),
      "ui_tree lists the window, its title buttons, its buttons, its field and its text",
      "ui_tree's list: " + JSON.stringify(res));
    check(!/\[\d+\]/.test(res[0] || "") && (await page.locator("#ui-overlay .ui-badge").count()) === 0,
      "a plain ui_tree numbers nothing and draws nothing", "a plain ui_tree drew numbers: " + res[0]);

    /* ---- point: a ring, no click ---- */
    res = await turn([{ name: "ui_point", args: { name: "Dead", window: "Bench" } }]);
    check(/Pointing at button "Dead" in "Bench"/.test(res[0] || "") && /Nothing was clicked/.test(res[0] || ""),
      "ui_point says which control it is pointing at, and that nothing was clicked",
      "ui_point's answer: " + JSON.stringify(res));
    const ring = await page.evaluate(() => {
      const r = document.querySelector("#ui-overlay .ui-ring");
      if (!r) return null;
      const a = r.getBoundingClientRect(), b = document.querySelector("#b-dead").getBoundingClientRect();
      const o = document.querySelector("#b-live").getBoundingClientRect();
      return { round: a.left <= b.left && a.top <= b.top && a.right >= b.right && a.bottom >= b.bottom &&
                      a.width <= b.width + 12 && a.height <= b.height + 12,
               other: a.left <= o.left && a.right >= o.right && a.top <= o.top && a.bottom >= o.bottom };
    });
    check(ring && ring.round && !ring.other, "a ring is drawn round that control and no other",
      "the ring: " + JSON.stringify(ring));
    let c = await clicks();
    check(c.dead === 0 && c.live === 0, "pointing clicked nothing", "pointing clicked: " + JSON.stringify(c));
    await until(() => page.locator("#ui-overlay .ui-ring").count().then(n => n === 0), "the ring to go", 6000)
      .then(() => ok("the ring goes after a few seconds"), e => fail(e.message));

    /* ---- numbers: the answer's are the badges' ---- */
    const numbersIn = text => {
      const out = {};
      for (const m of text.matchAll(/^\s*\[(\d+)\] (\w+) "((?:[^"\\]|\\.)*)"/gm)) out[m[1]] = { role: m[2], name: m[3] };
      return out;
    };
    const badges = () => page.evaluate(() => [...document.querySelectorAll("#ui-overlay .ui-badge")].map(b => {
      const t = b.__el, r = t.getBoundingClientRect(), br = b.getBoundingClientRect();
      return { n: b.dataset.n, shown: b.textContent, id: t.id, title: t.title || "",
               text: (t.textContent || "").replace(/\s+/g, " ").trim(), placeholder: t.placeholder || "",
               near: Math.abs(br.left - (r.left - 7)) <= 2 && Math.abs(br.top - (r.top - 7)) <= 2 };
    }));
    res = await turn([{ name: "ui_tree", args: { window: "Bench", numbered: true } }]);
    let nums = numbersIn(res[0] || "");
    let bs = await badges();
    const numOf = (name, m = nums) => Number(Object.keys(m).find(k => m[k].name === name) || 0);
    const sameNumbers = (m, list) => list.length > 0 && list.length === Object.keys(m).length && list.every(b =>
      m[b.n] && b.shown === b.n && b.near && [b.text, b.placeholder, b.title].includes(m[b.n].name));
    check(numOf("Count") > 0 && numOf("Dead") > 0 && numOf("Name") > 0 && /Numbered 1 to \d+/.test(res[0]),
      "numbered ui_tree gives Count, Dead and Name a number each (" +
        ["Count", "Dead", "Name"].map(n => numOf(n) + "=" + n).join(", ") + ")",
      "numbered ui_tree's answer: " + JSON.stringify(res));
    check(sameNumbers(nums, bs),
      "every number in the answer is a badge on the desktop, drawn beside the control the answer names (" + bs.length + " badges)",
      "the badges do not match the answer: " + JSON.stringify({ nums, bs }));
    check(bs.find(b => b.id === "b-live") && Number(bs.find(b => b.id === "b-live").n) === numOf("Count"),
      "the badge on the Count button carries Count's number", "Count's badge: " + JSON.stringify(bs.find(b => b.id === "b-live")));
    check(!/\[\d+\] (window|text|area)/.test(res[0]), "windows, areas and text get no number",
      "something that is not a control was numbered: " + res[0]);

    /* ---- click by number ---- */
    res = await turn([{ name: "ui_click", args: { number: numOf("Count") } }]);
    c = await clicks();
    check(c.live === 1 && c.dead === 0 && /Clicked button "Count" in "Bench"\./.test(res[0] || ""),
      "ui_click by number clicked the control with that number", "click by number: " + JSON.stringify({ c, res }));
    check(/The screen changed after it/.test(res[0] || "") && /text "Count: 1"/.test(res[0] || ""),
      "and says the screen changed, with the screen after it", "the click's answer: " + JSON.stringify(res));
    nums = numbersIn(res[0] || ""); bs = await badges();
    check(sameNumbers(nums, bs), "a click by number numbers the screen anew, answer and badges alike",
      "after a click by number: " + JSON.stringify({ nums, bs }));

    /* ---- a number sticks to its control; a stale one is refused ---- */
    const deadWas = numOf("Dead");
    await page.evaluate(() => {      /* the list shifts: a control appears before Dead */
      const extra = el("button", "btn", "Extra"); extra.id = "b-extra";
      WINS.get("bench").body.insertBefore(extra, document.querySelector("#b-live"));
    });
    c = await clicks();
    res = await turn([{ name: "ui_click", args: { number: deadWas } }]);
    let c2 = await clicks();
    check(/Clicked button "Dead"/.test(res[0] || "") && c2.dead === c.dead + 1 && c2.live === c.live,
      "a number stays on its control when the list around it shifts",
      "after a control was added before it: " + JSON.stringify({ res, c, c2 }));
    /* that click numbered the screen anew; now the control itself goes */
    nums = numbersIn(res[0] || "");
    const deadNow = numOf("Dead");
    await page.evaluate(() => {      /* replaced by another button of the same name */
      const old = document.querySelector("#b-dead");
      const neu = el("button", "btn", "Dead"); neu.id = "b-dead";
      neu.addEventListener("click", () => { window.__clicks.dead++; });
      old.replaceWith(neu);
    });
    c = await clicks();
    res = await turn([{ name: "ui_click", args: { number: deadNow } }]);
    c2 = await clicks();
    check(/Number \d+ is stale/.test(res[0] || "") && /Nothing was done/.test(res[0] || "") &&
          c2.dead === c.dead && c2.live === c.live,
      "a number whose control was replaced is refused as stale, and nothing is clicked",
      "a stale number: " + JSON.stringify({ res, c, c2 }));
    const countNow = numOf("Count");
    await page.evaluate(() => { document.querySelector("#b-live").textContent = "Reset"; });
    res = await turn([{ name: "ui_click", args: { number: countNow } }]);
    c2 = await clicks();
    check(/Number \d+ is stale/.test(res[0] || "") && c2.live === c.live,
      "so is one whose control now says something else", "a renamed control's number: " + JSON.stringify({ res, c, c2 }));
    await page.evaluate(() => { document.querySelector("#b-live").textContent = "Count"; });
    res = await turn([{ name: "ui_tree", args: { window: "Bench", numbered: true } },
                      { name: "ui_click", args: { number: 999 } }]);
    check(/There is no number 999/.test(res[1] || ""), "a number that was never given out is refused",
      "number 999: " + JSON.stringify(res[1]));
    nums = numbersIn(res[0] || "");
    c = await clicks();
    res = await turn([{ name: "ui_click", args: { number: numOf("Dead") } }]);
    c2 = await clicks();
    check(c2.dead === c.dead + 1 && /Clicked button "Dead"/.test(res[0] || ""),
      "numbered again, the new number clicks", "after renumbering: " + JSON.stringify({ res, c2 }));

    /* ---- did the click change anything ---- */
    check(/Nothing on the screen changed after it/.test(res[0] || "") && /do not go on as if it worked/.test(res[0] || ""),
      "a click that ran and changed nothing says so", "the dead button's answer: " + JSON.stringify(res));
    c = await clicks();
    res = await turn([{ name: "ui_click", args: { name: "Count", window: "Bench" } }]);
    c2 = await clicks();
    check(c2.live === c.live + 1 && /The screen changed after it/.test(res[0] || "") &&
          !/Nothing on the screen changed/.test(res[0] || ""),
      "a click that changed the screen says that instead", "the live button's answer: " + JSON.stringify(res));
    check((await page.locator("#ui-overlay .ui-badge").count()) === 0,
      "a click by name takes the old numbers down", "badges were left up after a click by name");

    /* ---- the person takes over ---- */
    const barAt = async () => {
      const b = await page.locator(".win .titlebar .t", { hasText: "Bench" }).boundingBox();
      return [b.x + 30, b.y + b.height / 2];
    };
    c = await clicks();
    const running = turn([
      { name: "ui_tree", args: { window: "Bench" } },
      { name: "ui_click", args: { name: "Count", window: "Bench" }, gate: "person" },
      { name: "ui_click", args: { name: "Count", window: "Bench" } },
      { name: "ui_click", args: { name: "Count", window: "Bench" }, gate: "quiet" },
    ]);
    await until(() => gate("person").waiting, "the turn to have read the screen");
    await page.mouse.click(...(await barAt()));           /* the person, on their own desktop */
    const tookAt = Date.now();
    gate("person").open();
    await until(() => gate("quiet").waiting, "the two refused clicks");
    const midway = await clicks();
    const waited = Date.now() - tookAt;
    await sleep(Math.max(0, 4400 - waited));              /* the quiet period, with a margin */
    gate("quiet").open();
    res = await running;
    c2 = await clicks();
    check(/The person took control/.test(res[1] || "") && /Stop here/.test(res[1] || "") && midway.live === c.live,
      "a real click while the turn is working the screen refuses its next click, which says the person took control",
      "after the person's click: " + JSON.stringify({ r: res[1], c, midway }));
    check(/The person took control/.test(res[2] || "") && /stay paused/.test(res[2] || ""),
      "the click after that is refused too: still inside the quiet period (" + waited + " ms in)",
      "the second click after the person's: " + JSON.stringify(res[2]));
    check(/Clicked button "Count"/.test(res[3] || "") && c2.live === c.live + 1,
      "once the person has been quiet for the period, the turn clicks again",
      "after the quiet period: " + JSON.stringify({ r: res[3], c, c2 }));

    c = await clicks();
    await page.mouse.click(...(await barAt()));           /* as the click that sends a message would be */
    res = await turn([{ name: "ui_click", args: { name: "Count", window: "Bench" } }]);
    c2 = await clicks();
    check(/Clicked button "Count"/.test(res[0] || "") && c2.live === c.live + 1,
      "a click from before the turn began pauses nothing",
      "a click before the turn: " + JSON.stringify({ r: res[0], c, c2 }));

    /* ---- ask first: answering is not taking over, and keeps the numbers ---- */
    await post("/v1/desktop/screen-auto", { client, on: false });
    c = await clicks();
    const wasCount = numOf("Count");          /* Bench has not changed since it was last numbered */
    const asked = turn([{ name: "ui_tree", args: { window: "Bench", numbered: true } },
                        { name: "ui_click", args: { number: wasCount } }]);
    const q1 = await page.locator("#tb-needs").waitFor({ state: "visible", timeout: 15000 }).then(() => true, () => false);
    if (q1) {
      await page.click("#tb-needs");                      /* the person opens Needs you ... */
      await page.locator(".win button", { hasText: "Allow once" }).first()
        .click({ timeout: 10000 }).catch(e => fail("no Allow once in Needs you: " + e.message));   /* ... and answers */
    } else {
      /* nobody will answer: let the turn end rather than hang the run */
      const pend = await (await fetch(base + "/v1/permissions")).json().catch(() => ({}));
      for (const q of pend.pending || []) await post("/v1/permissions/" + q.id, { answer: "deny" });
    }
    res = await asked;
    c2 = await clicks();
    check(numOf("Count", numbersIn(res[0] || "")) === wasCount, "the same screen numbers the same way",
      "Count's number moved: " + JSON.stringify(res[0]));
    check(q1, "with the switch off, a click asks in Needs you", "no question appeared in Needs you");
    check(/Clicked button "Count"/.test(res[1] || "") && !/took control|stale/.test(res[1] || "") && c2.live === c.live + 1,
      "the person answering in Needs you is not taking over, and does not make the number stale",
      "an asked click by number: " + JSON.stringify({ r: res[1], c, c2 }));
    await post("/v1/desktop/screen-auto", { client, on: true });
    await page.evaluate(() => { const w = WINS.get("needs"); if (w) closeWindow(w); });

    /* ---- the person's own row ---- */
    const autoBefore = await page.evaluate(() => SCREEN.auto);
    res = await turn([{ name: "ui_click", args: { name: "PasClaw", role: "button" } },
                      { name: "ui_click", args: { name: "Agent clicks and typing" } }]);
    check(/only they can change it/.test(res[1] || "") && (await page.evaluate(() => SCREEN.auto)) === autoBefore,
      "the \"Agent clicks and typing\" row is refused, and the switch stays as it was",
      "the switch row: " + JSON.stringify(res));
    await page.evaluate(() => document.querySelector("#menu").classList.remove("on"));

    /* ---- Needs you is the person's, and so are their answers ---- */
    await page.evaluate(() => openNeedsYou());
    res = await turn([{ name: "ui_click", args: { name: "Close", window: "Needs you" } }]);
    check(/Needs you is for the person/.test(res[0] || "") && (await page.evaluate(() => WINS.has("needs"))),
      "a click on anything in Needs you is refused", "a click in Needs you: " + JSON.stringify(res));
    await page.evaluate(() => closeWindow(WINS.get("needs")));
    const answer = () => page.evaluate(async () => {
      try { await api("/v1/permissions/ask-nobody-made", { method: "POST", body: { answer: "allow" } }); return "sent"; }
      catch (e) { return e.message; }
    });
    await turn([{ name: "ui_click", args: { name: "Dead", window: "Bench" } }]);     /* the last click is the agent's */
    const afterAgent = await answer();
    await page.mouse.click(...(await barAt()));                                      /* now the person's */
    const afterPerson = await answer();
    check(/Only the person can do that/.test(afterAgent) && !/Only the person/.test(afterPerson),
      "the page will not send a permission answer on the strength of the agent's click, and will on the person's",
      "answers after the agent's click and the person's: " + JSON.stringify({ afterAgent, afterPerson }));

    /* ---- typing ---- */
    res = await turn([{ name: "ui_type", args: { name: "Name", window: "Bench", text: "hello there" } }]);
    check(/Typed into edit "Name" in "Bench"\./.test(res[0] || "") && /The screen changed after it/.test(res[0] || "") &&
          (await page.inputValue("#b-name")) === "hello there" && /value="hello there"/.test(res[0] || ""),
      "ui_type types into the field, and the screen after shows it", "ui_type: " + JSON.stringify(res));

    /* ---- the agent's own keys and clicks are not the person's ---- */
    c = await clicks();
    res = await turn([{ name: "ui_type", args: { name: "Name", window: "Bench", text: "again", submit: true } },
                      { name: "ui_click", args: { name: "Count", window: "Bench", double: true } },
                      { name: "ui_click", args: { name: "Count", window: "Bench" } }]);
    c2 = await clicks();
    check(/Pressed Enter/.test(res[0] || "") && /Double-clicked button "Count"/.test(res[1] || "") &&
          /Clicked button "Count"/.test(res[2] || "") && !/took control/.test(res.join(" ")) && c2.live === c.live + 3,
      "what the tools type and click themselves never pauses them: only the person's input does",
      "a turn's own typing and clicks: " + JSON.stringify({ res: res.map(x => x.slice(0, 160)), c, c2 }));
  } catch (e) {
    fail(e.stack || e.message);
  } finally {
    if (browser) await browser.close().catch(() => {});
    gw.kill();
    model.close();
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) {
    console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-30).join("\n"));
    console.log(`desktop_screen_e2e: ${failures} check(s) FAILED`);
    process.exit(1);
  }
  console.log("desktop_screen_e2e: all checks passed");
  process.exit(0);
})();
