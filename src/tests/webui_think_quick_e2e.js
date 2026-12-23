#!/usr/bin/env node
/* The thinking level is one click from the chat's model picker.

   Against the real binary with "thinking": "medium" and a fake
   OpenAI-compatible provider in this script (two models: gpt-5-mini, which
   takes a reasoning effort, and gpt-4o, which takes none), driven through
   headless Chromium:

     - GET /v1/models says which level Settings holds, which model is the
       default, and per model whether a level changes what it is sent;
     - the button sits right after the model picker, shows the Settings
       level and says "as in Settings", and has a tooltip;
     - the keyboard opens its menu and picks a level: the chat's own level
       rides the next request as "thinking", reaches the model, and shows
       on the button as the chat's own;
     - the button and Parameters' Thinking select are one value: a pick in
       either shows in the other, and nothing else is stored;
     - a reload brings the chat's level back in both;
     - "As in Settings" sends no level and the button goes quiet again;
     - a level saved in Settings shows on a chat that follows it;
     - a model the gateway has no thinking setting for: the button is
       dimmed, says why, and its menu does not open; Parameters says why
       too; another model turns it back on;
     - /think steps to the next level, /think <level> sets one;
     - on a 420 px page the button keeps its sign and the composer's bar
       still fits its box.

   Needs node with Playwright and a Chromium; skips when Playwright is not
   installed. usage: node webui_think_quick_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_think_quick_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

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
const seen = [];              // every chat request body the model got
const provider = http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    if (req.method === "GET" && /\/models/.test(req.url)) {
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify({ object: "list", data: [
        { id: "gpt-5-mini", object: "model", created: 1, owned_by: "fake" },
        { id: "gpt-4o", object: "model", created: 1, owned_by: "fake" }] }));
    }
    let body = {};
    try { body = JSON.parse(raw || "{}"); } catch {}
    if (req.method !== "POST" || !Array.isArray(body.messages)) { res.writeHead(404); return res.end("{}"); }
    seen.push(body);
    const message = { role: "assistant", content: "Answered." };
    if (!body.stream) {
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify({ id: "c", object: "chat.completion", model: body.model,
        choices: [{ index: 0, finish_reason: "stop", message }], usage: { prompt_tokens: 3, completion_tokens: 3 } }));
    }
    res.writeHead(200, { "content-type": "text/event-stream" });
    const frame = o => res.write("data: " + JSON.stringify(o) + "\n\n");
    frame({ choices: [{ index: 0, delta: { role: "assistant", content: message.content } }] });
    frame({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] });
    frame({ choices: [], usage: { prompt_tokens: 3, completion_tokens: 3 } });
    res.end("data: [DONE]\n\n");
  });
});

function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

(async () => {
  const pport = await freePort(), gport = await freePort();
  await new Promise(r => provider.listen(pport, "127.0.0.1", r));
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-think-quick-e2e-"));
  const ws = path.join(home, "ws");
  fs.mkdirSync(ws);
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${pport}/v1`, api_key: "sk-test", model: "gpt-5-mini" }],
    default_provider: "fake", default_model: "gpt-5-mini", thinking: "medium",
    permissions_ask_before: "never", auto_router: { enabled: false }, tts: { engine: "beeps" },
    sandbox: { workspace: ws }, gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");

  const browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 860 }, colorScheme: "dark" });
  const page = await ctx.newPage();
  page.on("pageerror", e => fail("page error: " + e.message));
  page.on("dialog", d => d.accept());
  const chatBodies = [];
  page.on("request", r => {
    if (r.method() === "POST" && /\/v1\/chat\/completions$/.test(r.url())) chatBodies.push(JSON.parse(r.postData() || "{}"));
  });
  const button = async () => (await page.textContent("#b")).trim();
  const send = async text => {
    const n = chatBodies.length;
    await page.fill("#m", text); await page.press("#m", "Enter");
    await until(() => chatBodies.length > n, "the request for " + text);
    await sleep(150); await until(async () => (await button()) === "Send", "the reply to " + text);
    return chatBodies[chatBodies.length - 1];
  };
  /* what the button shows */
  const btn = () => page.evaluate(() => {
    const b = document.querySelector("#think-btn");
    if (!b) return null;
    return { level: b.dataset.level, eff: b.dataset.eff, own: b.classList.contains("own"),
             label: b.querySelector(".lbl").textContent, aria: b.getAttribute("aria-label"), title: b.title,
             disabled: b.getAttribute("aria-disabled"), expanded: b.getAttribute("aria-expanded"),
             after: b.previousElementSibling && b.previousElementSibling.id, tab: b.tabIndex,
             shown: b.getClientRects().length > 0 };
  });
  const store = () => page.evaluate(() => JSON.parse(localStorage.getItem("pasclaw.params.v1") || "{}"));

  try {
    /* ---- what the gateway says ---- */
    const models = await (await fetch(base + "/v1/models")).json();
    const flag = id => (models.data.find(x => x.id === id) || {}).thinking;
    if (models.thinking_level !== "medium") fail("/v1/models: thinking_level should be the configured level: " + models.thinking_level);
    if (models.default_model !== "gpt-5-mini") fail("/v1/models: default_model: " + models.default_model);
    if (flag("gpt-5-mini") !== true || flag("gpt-4o") !== false)
      fail("/v1/models: gpt-5-mini takes a level and gpt-4o does not: " + JSON.stringify(models.data));
    else ok("GET /v1/models names the Settings level, the default model, and which models take a level");

    await page.goto(base + "/");
    await page.waitForSelector("#m");
    await until(async () => (await page.locator("#model-sel option").count()) === 3, "the model list");

    /* ---- at rest: beside the model, following Settings ---- */
    await until(async () => (await btn()).label === "Medium", "the button to show the Settings level");
    let b = await btn();
    if (!b.shown || b.after !== "model-sel") fail("the button should sit right after the model picker: " + JSON.stringify(b));
    if (b.level !== "" || b.own) fail("a chat with no level of its own should not look overridden: " + JSON.stringify(b));
    if (b.aria !== "Thinking: medium, as in Settings") fail("its name should say the level and that it is the Settings one: " + b.aria);
    if (!/as in Settings/.test(b.title) || !/tokens/.test(b.title)) fail("its tooltip should say what it is: " + b.title);
    if (b.tab !== 0 || b.disabled !== "false") fail("it should be reachable by Tab and enabled: " + JSON.stringify(b));
    else ok("the button sits after the model picker, shows the Settings level, and has a tooltip");

    /* ---- the keyboard: open, move, pick ---- */
    await page.focus("#think-btn");
    await page.keyboard.press("ArrowDown");
    await page.waitForSelector("#think-menu:not([hidden])");
    const menu = await page.evaluate(() => ({
      items: [...document.querySelectorAll("#think-menu [role=menuitemradio]")].map(i => i.dataset.mode),
      checked: [...document.querySelectorAll("#think-menu [aria-checked=true]")].map(i => i.dataset.mode),
      focus: document.activeElement && document.activeElement.dataset.mode,
      cfg: document.querySelector("#think-menu-cfg").textContent }));
    if (menu.items.join(",") !== "inherit,default,off,low,medium,high") fail("the menu's levels: " + menu.items);
    if (menu.checked.join(",") !== "inherit" || menu.focus !== "inherit") fail("\"As in Settings\" should be checked and focused: " + JSON.stringify(menu));
    if (!/medium/.test(menu.cfg)) fail("the menu should name the Settings level: " + menu.cfg);
    await page.keyboard.press("End");
    await page.keyboard.press("Enter");
    b = await btn();
    if (b.level !== "high" || !b.own || b.label !== "High" || b.expanded !== "false")
      fail("after picking High the button should show it as the chat's own: " + JSON.stringify(b));
    if (b.aria !== "Thinking: high, for this chat") fail("its name: " + b.aria);
    if (!/Settings says medium/.test(b.title)) fail("its tooltip should still name the Settings level: " + b.title);
    if ((await page.evaluate(() => document.activeElement && document.activeElement.id)) !== "think-btn") fail("focus should return to the button");
    let body = await send("one");
    if (body.thinking !== "high") fail("the picked level should ride the request as thinking: " + JSON.stringify(body.thinking));
    if (seen[seen.length - 1].reasoning_effort !== "high") fail("and reach the model: " + seen[seen.length - 1].reasoning_effort);
    else ok("the keyboard opens the menu and picks High: the next request carries thinking: high");

    /* ---- one value, two views ---- */
    if ((await page.inputValue("#p-think")) !== "high") fail("Parameters' select should show the button's pick: " + await page.inputValue("#p-think"));
    await page.click("#params-toggle");
    await page.waitForSelector("#p-think", { state: "visible" });
    await page.selectOption("#p-think", "low");
    b = await btn();
    if (b.level !== "low" || b.label !== "Low" || !b.own) fail("the button should follow Parameters' select: " + JSON.stringify(b));
    body = await send("two");
    if (body.thinking !== "low") fail("the select's level should ride the request: " + body.thinking);
    await page.click("#think-btn");
    await page.waitForSelector("#think-menu:not([hidden])");
    if ((await page.getAttribute('#think-menu [data-mode="low"]', "aria-checked")) !== "true") fail("the menu should check the select's level");
    await page.click('#think-menu [data-mode="off"]');
    if ((await page.inputValue("#p-think")) !== "off") fail("the select should follow the menu: " + await page.inputValue("#p-think"));
    const st = await store();
    const kept = Object.values(st).map(v => Object.keys(v).sort().join(","));
    if (!kept.length || kept.some(k => k !== "maxtok,system,temp,think") || Object.values(st).some(v => v.think !== "off"))
      fail("the level is kept once, with the chat's parameters: " + JSON.stringify(st));
    else ok("the button and Parameters' select are one value, kept with the chat's parameters");

    /* ---- a reload ---- */
    await page.reload();
    await page.waitForSelector("#m");
    await until(async () => (await page.locator("#log .bub.md").count()) === 2, "the conversation after a reload");
    await until(async () => (await btn()).level === "off", "the chat's level after a reload")
      .then(async () => {
        b = await btn();
        if (b.label !== "Off" || !b.own || (await page.inputValue("#p-think")) !== "off") fail("after a reload both views should show Off: " + JSON.stringify(b));
        else ok("a reload brings the chat's level back in the button and in Parameters");
      })
      .catch(async e => fail(e.message + " -- got " + JSON.stringify(await btn())));
    body = await send("three");
    if (body.thinking !== "off") fail("the level kept across the reload should ride the request: " + body.thinking);

    /* ---- back to Settings ---- */
    await page.click("#think-btn");
    await page.click('#think-menu [data-mode="inherit"]');
    b = await btn();
    if (b.level !== "" || b.own || b.label !== "Medium") fail("\"As in Settings\" should quiet the button: " + JSON.stringify(b));
    if ((await page.inputValue("#p-think")) !== "") fail("and the select: " + await page.inputValue("#p-think"));
    body = await send("four");
    if ("thinking" in body) fail("following Settings sends no level of its own: " + body.thinking);
    if (seen[seen.length - 1].reasoning_effort !== "medium") fail("the Settings level reaches the model: " + seen[seen.length - 1].reasoning_effort);
    else ok("\"As in Settings\" sends no level and the button shows the Settings one");

    /* ---- Settings changes under a chat that follows it ---- */
    const cfg = await (await fetch(base + "/v1/config?source=file")).json();
    cfg.thinking = "high";
    const put = await fetch(base + "/v1/config", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(cfg) });
    if (!put.ok) fail("could not save the Settings level: HTTP " + put.status);
    await page.click("#think-btn");   /* a press reads the level again */
    await until(async () => (await btn()).label === "High", "the new Settings level on the button")
      .then(async () => {
        b = await btn();
        if (b.own || b.aria !== "Thinking: high, as in Settings") fail("it is still the Settings level, not the chat's: " + JSON.stringify(b));
        else ok("a level saved in Settings shows on a chat that follows it");
      })
      .catch(async e => fail(e.message + " -- got " + JSON.stringify(await btn())));
    await page.keyboard.press("Escape");

    /* ---- ... saved by another client, with nothing pressed here ---- */
    cfg.thinking = "low";
    const put2 = await fetch(base + "/v1/config", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(cfg) });
    if (!put2.ok) fail("could not save the Settings level again: HTTP " + put2.status);
    await sleep(2100);   /* past the page's own two seconds between reads */
    await page.evaluate(() => window.dispatchEvent(new Event("focus")));   /* the page is looked at again */
    await until(async () => (await btn()).label === "Low", "the level another client saved, once the page has the focus again")
      .then(() => ok("a level saved elsewhere shows when the page is looked at again"))
      .catch(async e => fail(e.message + " -- got " + JSON.stringify(await btn())));
    cfg.thinking = "medium";
    await fetch(base + "/v1/config", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(cfg) });
    await page.evaluate(() => document.activeElement && document.activeElement.blur());
    await page.focus("#think-btn");   /* the keyboard's way to the button */
    await until(async () => (await btn()).label === "Medium", "the level another client saved, once the button has the focus")
      .then(() => ok("and when the button takes the focus"))
      .catch(async e => fail(e.message + " -- got " + JSON.stringify(await btn())));

    /* ---- a model that takes no level ---- */
    await page.selectOption("#model-sel", "gpt-4o");
    b = await btn();
    if (b.disabled !== "true" || !/gpt-4o/.test(b.title) || !/no thinking setting/.test(b.title))
      fail("for a model with no thinking setting the button should be dimmed and say why: " + JSON.stringify(b));
    /* (Playwright will not click an aria-disabled button: a real click is dispatched) */
    await page.click("#think-btn", { force: true });
    await sleep(100);
    if (!(await page.evaluate(() => document.querySelector("#think-menu").hidden))) fail("a dimmed button's menu should not open on a click");
    await page.focus("#think-btn");
    await page.keyboard.press("ArrowDown");
    await sleep(100);
    if (!(await page.evaluate(() => document.querySelector("#think-menu").hidden))) fail("a dimmed button's menu should not open from the keyboard");
    const note = await page.evaluate(() => { const n = document.querySelector("#p-think-note"); return { hidden: n.hidden, text: n.textContent }; });
    if (note.hidden || !/gpt-4o/.test(note.text)) fail("Parameters should say why too: " + JSON.stringify(note));
    await page.selectOption("#model-sel", "gpt-5-mini");
    b = await btn();
    const note2 = await page.evaluate(() => document.querySelector("#p-think-note").hidden);
    if (b.disabled !== "false" || !note2) fail("a model that takes a level turns the button back on: " + JSON.stringify(b));
    else ok("a model the gateway has no thinking setting for dims the button, with the reason; another model turns it on");
    await page.selectOption("#model-sel", "");

    /* ---- /think ---- */
    await page.fill("#m", "/think low"); await page.press("#m", "Enter");
    await until(async () => (await btn()).level === "low", "/think low");
    await page.fill("#m", "/think"); await page.press("#m", "Enter");
    await until(async () => (await btn()).level === "medium", "/think stepping to the next level");
    if ((await page.inputValue("#p-think")) !== "medium") fail("/think should move Parameters' select too");
    await page.fill("#m", "/think settings"); await page.press("#m", "Enter");
    await until(async () => (await btn()).level === "", "/think settings");
    await page.fill("#m", "/think loud"); await page.press("#m", "Enter");
    await sleep(100);
    if ((await btn()).level !== "") fail("/think with an unknown level should change nothing");
    else ok("/think steps to the next level; /think <level> sets one; an unknown level changes nothing");

    /* ---- a narrow page ---- */
    await page.setViewportSize({ width: 420, height: 800 });
    await sleep(200);
    const fit = await page.evaluate(() => {
      const bar = document.querySelector(".composer-bar").getBoundingClientRect();
      const b = document.querySelector("#think-btn"), r = b.getBoundingClientRect();
      const send = document.querySelector("#b").getBoundingClientRect();
      return { bar: [bar.left, bar.right], btn: [r.left, r.right], send: [send.left, send.right],
               label: b.querySelector(".lbl").getClientRects().length, over: document.querySelector(".composer-bar").scrollWidth - document.querySelector(".composer-bar").clientWidth };
    });
    if (fit.label !== 0) fail("at 420 px the button should be its sign alone");
    if (fit.btn[0] < fit.bar[0] - .5 || fit.btn[1] > fit.send[0] + .5 || fit.send[1] > fit.bar[1] + .5 || fit.over > 1)
      fail("at 420 px the button and Send should stay inside the composer's bar: " + JSON.stringify(fit));
    else ok("at 420 px the button keeps its sign and the bar still fits");
  } catch (e) {
    fail(String(e && e.stack || e));
  } finally {
    await browser.close();
    gw.kill();
    provider.close();
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) { console.log(gwLog.split("\n").slice(-25).join("\n")); console.log(`webui_think_quick_e2e: ${failures} failure(s)`); process.exit(1); }
  console.log("webui_think_quick_e2e: all checks passed");
})();
