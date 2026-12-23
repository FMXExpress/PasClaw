#!/usr/bin/env node
/* The chat composer's bar in the web UI, against the real gateway.

   Through headless Chromium:

     - at 1400, 1000, 760, 600, 420 and 360 px, with the side columns shut
       and with both open (the chat list and the details column at once),
       nothing in the bar runs past the composer's box: Send's right edge
       is inside it, and so is every other control;
     - Dictate and Voice are icons only, named by aria-label, and sit
       immediately left of Send (model, thinking level, Dictate, Voice, Send);
     - the reply-audio button opens a menu of Off, Tones, Droid and Read aloud
       with the current one checked; the keyboard opens it (ArrowDown),
       moves in it and picks (Enter), Escape closes it; a click picks too;
       the choice is kept across a reload and written to both of the old
       keys (pc.autoread and pasclaw.sounds.v1) so they agree;
     - a browser left with both old switches on comes back as Read aloud,
       and the sounds key is turned off to match;
     - the computer-use button (an icon, beside the model picker) picks
       Off / See the screen / See and use mouse and keyboard: config.json's
       computer_use.enabled / control follow, the gateway's tool list gains
       and loses screen_capture / screen_click, mouse and keyboard asks the
       first time only, the choice survives a reload, Settings' switches
       show it, and a change saved there shows on the button.

   What each mode plays is tested where it was before: webui_sounds_e2e.js
   (Tones, Droid) and webui_speak_e2e.js (Read aloud reads only what a reply
   said after its tool lines).

   usage: webui_composer_e2e.js <pasclaw-binary> */
const fs = require("fs"), os = require("os"), path = require("path"), http = require("http");
const { spawn } = require("child_process");
const { chromium } = require("playwright");

const binary = path.resolve(process.argv[2] || "build/pasclaw");
let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(100); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

/* where each control of the bar ends, against the box's inner right edge */
function measure() {
  const f = document.querySelector("form.send"), fr = f.getBoundingClientRect();
  const inner = fr.right - parseFloat(getComputedStyle(f).borderRightWidth || "0");
  const out = { inner: inner, over: [], send: null };
  for (const el of document.querySelectorAll("form.send .composer-bar > *")) {
    const r = el.getBoundingClientRect();
    if (!r.width) continue;
    if (r.right > inner + 0.5) out.over.push((el.id || el.className) + " ends at " + r.right.toFixed(1));
  }
  const s = document.querySelector("#b").getBoundingClientRect();
  out.send = { left: s.left, right: s.right, width: s.width };
  return out;
}

(async () => {
  const gport = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-composer-e2e-"));
  /* a long model name: the picker is as wide as it may be */
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: "http://127.0.0.1:9/v1", api_key: "sk-test", model: "a-rather-long-model-name-2026-12" }],
    default_provider: "fake", default_model: "a-rather-long-model-name-2026-12", onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" },
    gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
    { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_PROFILE: "" }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  let browser;
  try {
    await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
    browser = await chromium.launch();

    /* ---- nothing past the box, at any width ---- */
    for (const panels of [false, true]) {
      for (const w of [1400, 1000, 760, 600, 420, 360]) {
        const ctx = await browser.newContext({ viewport: { width: w, height: 800 } });
        const page = await ctx.newPage();
        page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
        await page.goto(base + "/");
        await page.waitForSelector("#b");
        await sleep(400);
        if (panels) {
          /* both side columns at once, the chat squeezed between them */
          await page.evaluate(() => {
            for (const s of ["aside.sessions", "#chat-splitter", "#rc-col", "#rc-splitter"]) {
              const e = document.querySelector(s); if (e) e.classList.remove("collapsed");
            }
          });
          await sleep(300);
        }
        /* the longest mode label and a reply-audio label shown */
        await page.evaluate(() => {
          const m = document.querySelector("#mode-btn"); if (m) m.textContent = "Improve";
          try { localStorage.setItem("pc.autoread", "1"); } catch {}
          if (typeof replyAudioPaint === "function") { autoRead.on = true; replyAudioPaint(); }
        });
        await sleep(150);
        const m = await page.evaluate(measure);
        const where = w + " px" + (panels ? " with both side columns open" : "");
        if (m.send.right > m.inner + 0.5) fail("Send runs past the composer at " + where + ": " + m.send.right.toFixed(1) + " > " + m.inner.toFixed(1));
        if (m.over.length) fail("past the composer at " + where + ": " + m.over.join(", "));
        if (m.send.width < 28) fail("Send was squeezed at " + where + ": " + m.send.width.toFixed(1) + " px");
        await ctx.close();
      }
    }
    ok("Send and every other control stay inside the composer at 1400-360 px, side columns shut and open");

    const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 } });
    const page = await ctx.newPage();
    page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
    await page.goto(base + "/");
    await page.waitForSelector("#reply-audio-btn");

    /* ---- Dictate and Voice: icons, left of Send ---- */
    const bar = await page.evaluate(() => {
      const ids = [...document.querySelectorAll("form.send .composer-bar > *")].filter(e => e.getBoundingClientRect().width).map(e => e.id || e.className);
      const info = id => { const b = document.getElementById(id), r = b.getBoundingClientRect(), l = b.querySelector(".lbl");
        return { label: b.getAttribute("aria-label"), width: r.width, left: r.left, right: r.right,
                 lblShown: !!(l && l.getBoundingClientRect().width), text: (b.innerText || "").trim() }; };
      return { ids, dictate: info("dictate-btn"), voice: info("voice-btn"), send: info("b"), model: info("model-sel") };
    });
    const tail = bar.ids.slice(-5).join(",");
    if (tail !== "model-sel,think-btn,dictate-btn,voice-btn,b") fail("the bar should end model, thinking level, Dictate, Voice, Send: " + bar.ids.join(","));
    for (const [name, b, want] of [["Dictate", bar.dictate, "Dictate"], ["Voice", bar.voice, "Voice conversation"]]) {
      if (b.lblShown || b.text) fail(name + " should be an icon only, shows " + JSON.stringify(b.text));
      if (b.width > 40) fail(name + " is " + b.width + " px wide: an icon button is narrower");
      if (b.label !== want) fail(name + "'s aria-label: " + b.label);
    }
    if (!(bar.model.right <= bar.dictate.left && bar.dictate.right <= bar.voice.left && bar.voice.right <= bar.send.left))
      fail("Dictate and Voice are not left of Send in order: " + JSON.stringify(bar));
    ok("Dictate and Voice are icons named by aria-label, immediately left of Send");

    /* the voice button names its phase */
    const phase = await page.evaluate(() => { voice.on = true; voicePhase("hear");
      const b = document.getElementById("voice-btn"); const r = [b.getAttribute("aria-label"), b.title, getComputedStyle(b).color];
      voice.on = false; voicePhase(""); return r; });
    if (phase[0] !== "Voice conversation: hearing you" || !/hearing you/.test(phase[1])) fail("Voice's phase is not named: " + JSON.stringify(phase));
    ok("Voice's phase is in its aria-label and tooltip");

    /* ---- the reply-audio menu ---- */
    const btn = page.locator("#reply-audio-btn"), menu = page.locator("#reply-audio-menu");
    const keys = () => page.evaluate(() => [localStorage.getItem("pc.autoread"), localStorage.getItem("pasclaw.sounds.v1")]);
    if ((await btn.getAttribute("data-mode")) !== "off" || (await btn.getAttribute("aria-label")) !== "Reply audio: off") fail("reply audio should start Off");
    if (await menu.isVisible()) fail("the menu should start shut");
    await btn.focus();
    await page.keyboard.press("ArrowDown");
    await until(() => menu.isVisible(), "the menu opening on ArrowDown");
    if ((await btn.getAttribute("aria-expanded")) !== "true") fail("aria-expanded should be true while open");
    const items = await menu.locator("[role=menuitemradio]").evaluateAll(a => a.map(i => [i.dataset.mode, i.getAttribute("aria-checked"), i.querySelector("b").textContent]));
    if (JSON.stringify(items) !== JSON.stringify([["off", "true", "Off"], ["tones", "false", "Tones"], ["droid", "false", "Droid"], ["read", "false", "Read aloud"]]))
      fail("the menu's items: " + JSON.stringify(items));
    if ((await page.evaluate(() => document.activeElement.dataset.mode)) !== "off") fail("the checked item should have the focus");
    await page.keyboard.press("ArrowDown");
    await page.keyboard.press("Enter");
    await until(async () => (await btn.getAttribute("data-mode")) === "tones", "Tones picked with the keyboard");
    if (await menu.isVisible()) fail("picking should shut the menu");
    if ((await page.evaluate(() => document.activeElement.id)) !== "reply-audio-btn") fail("the focus should come back to the button");
    if (JSON.stringify(await keys()) !== JSON.stringify(["0", "tones"])) fail("Tones stored as " + JSON.stringify(await keys()));
    ok("the keyboard opens the menu on the checked item, moves, picks Tones; it shuts and the focus returns");

    await page.keyboard.press("ArrowDown");
    await until(() => menu.isVisible(), "the menu opening again");
    await page.keyboard.press("Escape");
    await until(async () => !(await menu.isVisible()), "Escape shutting the menu");
    if ((await btn.getAttribute("data-mode")) !== "tones") fail("Escape should change nothing");
    await btn.click();
    await until(() => menu.isVisible(), "the menu opening on a click");
    await page.mouse.click(5, 5);
    await until(async () => !(await menu.isVisible()), "a click elsewhere shutting the menu");
    ok("Escape and a click elsewhere shut it without a change");

    await btn.click();
    await menu.locator("[data-mode=read]").click();
    await until(async () => (await btn.getAttribute("data-mode")) === "read", "Read aloud picked with a click");
    if (JSON.stringify(await keys()) !== JSON.stringify(["1", "off"])) fail("Read aloud stored as " + JSON.stringify(await keys()));
    if ((await btn.getAttribute("aria-label")) !== "Reply audio: read aloud" || !(await btn.textContent()).includes("Read aloud")) fail("the button should say Read aloud");
    await page.reload();
    await until(async () => (await page.locator("#reply-audio-btn").getAttribute("data-mode")) === "read", "Read aloud after a reload");
    await page.locator("#reply-audio-btn").click();
    if ((await menu.locator("[aria-checked=true]").getAttribute("data-mode")) !== "read") fail("Read aloud should be the checked item");
    await menu.locator("[data-mode=droid]").click();
    await until(async () => (await btn.getAttribute("data-mode")) === "droid", "Droid picked");
    if (JSON.stringify(await keys()) !== JSON.stringify(["0", "droid"])) fail("Droid stored as " + JSON.stringify(await keys()));
    if ((await btn.getAttribute("aria-label")) !== "Reply audio: Droid" || !(await btn.textContent()).includes("Droid")) fail("the button should say Droid");
    ok("a click picks; the choice is kept across a reload, both keys agreeing");

    /* ---- an older page's settings: both on ---- */
    await page.evaluate(() => { localStorage.setItem("pc.autoread", "1"); localStorage.setItem("pasclaw.sounds.v1", "tones"); });
    await page.reload();
    await until(async () => (await page.locator("#reply-audio-btn").getAttribute("data-mode")) === "read", "Read aloud winning");
    if (JSON.stringify(await keys()) !== JSON.stringify(["1", "off"])) fail("both on should settle as Read aloud: " + JSON.stringify(await keys()));
    ok("both old switches on comes back as Read aloud, and the keys agree");

    /* ---- computer use ---- */
    const cuBtn = page.locator("#cu-btn"), cuMenu = page.locator("#cu-menu");
    const cuCfg = () => page.evaluate(async () => (await (await gwFetch("/v1/config?source=file")).json()).computer_use || {});
    const tools = () => page.evaluate(async () => ((await (await gwFetch("/v1/tools")).json()).tools || []).map(t => t.name || (t.function && t.function.name) || t));
    const cuPick = async mode => {
      await cuBtn.click();
      await until(() => cuMenu.isVisible(), "the computer-use menu");
      await cuMenu.locator("[data-mode=" + mode + "]").click();
    };
    const pos = await page.evaluate(() => {
      const ids = [...document.querySelectorAll("form.send .composer-bar > *")].filter(e => e.getBoundingClientRect().width).map(e => e.id || e.className);
      const b = document.getElementById("cu-btn");
      return { ids, w: b.getBoundingClientRect().width, text: b.innerText.trim() };
    });
    if (pos.ids[pos.ids.indexOf("model-sel") - 1] !== "cu-btn") fail("the computer-use button should sit just left of the model picker: " + pos.ids.join(","));
    if (pos.w > 40 || pos.text) fail("the computer-use button should be an icon: " + JSON.stringify(pos));
    if ((await cuBtn.getAttribute("aria-label")) !== "Computer use: off") fail("computer use should start off: " + await cuBtn.getAttribute("aria-label"));
    const cuItems = await cuMenu.locator("[role^=menuitem]").evaluateAll(a => a.map(i => i.querySelector("b").textContent));
    if (JSON.stringify(cuItems) !== JSON.stringify(["Off", "See the screen", "See and use mouse and keyboard", "Computer use settings\u2026"]))
      fail("the computer-use menu: " + JSON.stringify(cuItems));
    const before = await tools();
    await cuPick("look");
    await until(async () => (await cuBtn.getAttribute("data-mode")) === "look", "looking");
    let c = await cuCfg();
    if (c.enabled !== true || c.control !== false) fail("See the screen saved as " + JSON.stringify(c));
    if ((await cuBtn.getAttribute("aria-label")) !== "Computer use: looking") fail("the button should say looking");
    const looking = await tools();
    const screenOffered = looking.includes("screen_capture");
    if (before.includes("screen_capture")) fail("screen_capture offered while computer use was off");
    if (screenOffered && looking.includes("screen_click")) fail("screen_click offered for looking only");
    let asked = 0;
    page.on("dialog", d => { asked++; if (!/click and type/.test(d.message())) fail("the confirmation should name the risk: " + d.message()); d.accept(); });
    await cuPick("control");
    await until(async () => (await cuBtn.getAttribute("data-mode")) === "control", "mouse and keyboard");
    if (asked !== 1) fail("mouse and keyboard should ask the first time, asked " + asked);
    c = await cuCfg();
    if (c.enabled !== true || c.control !== true) fail("mouse and keyboard saved as " + JSON.stringify(c));
    if ((await cuBtn.getAttribute("aria-label")) !== "Computer use: using mouse and keyboard") fail("the button should say mouse and keyboard");
    if (screenOffered && !(await tools()).includes("screen_click")) fail("screen_click not offered with mouse and keyboard on");
    await cuPick("look");
    await until(async () => (await cuBtn.getAttribute("data-mode")) === "look", "back to looking");
    await cuPick("control");
    await until(async () => (await cuBtn.getAttribute("data-mode")) === "control", "mouse and keyboard again");
    if (asked !== 1) fail("the second time should not ask again");
    ok("computer use: Off / looking / mouse and keyboard written to computer_use, asked once" +
       (screenOffered ? ", the screen tools come and go" : " (this gateway offers no screen tools here)"));

    await page.reload();
    await until(async () => (await page.locator("#cu-btn").getAttribute("data-mode")) === "control", "mouse and keyboard after a reload");
    await page.evaluate(() => { try { localStorage.setItem("pasclaw.settings.section", "tools"); } catch {} });
    await page.goto(base + "/#settings");
    const sw = p => page.locator('[data-path="' + p + '"] input[type=checkbox]').first();
    await until(async () => (await sw("computer_use.enabled").count()) === 1, "the Settings switches");
    if (!(await sw("computer_use.enabled").isChecked()) || !(await sw("computer_use.control").isChecked()))
      fail("Settings should show both computer-use switches on");
    /* and the other way: saved from Settings (the same PUT), shown on the button */
    await page.evaluate(async () => {
      const cur = await (await gwFetch("/v1/config?source=file")).json();
      cur.computer_use = Object.assign({}, cur.computer_use, { enabled: false, control: false });
      await gwFetch("/v1/config", { method: "PUT", headers: { "content-type": "application/json" }, body: JSON.stringify(cur) });
    });
    await page.evaluate(() => showTab("chat"));
    await until(async () => (await page.locator("#cu-btn").getAttribute("data-mode")) === "off", "the button following Settings");
    if ((await tools()).includes("screen_capture")) fail("screen_capture still offered once computer use is off");
    ok("kept across a reload; Settings shows it, and a change saved there shows on the button");

    /* a failed settings read is never sent back as the whole config */
    const marker = await page.evaluate(async () => {
      const cur = await (await gwFetch("/v1/config?source=file")).json();
      return JSON.stringify(cur.providers || cur.agents || Object.keys(cur));
    });
    let puts = 0;
    await page.route("**/v1/config?source=file", r => r.fulfill({ status: 500, contentType: "application/json", body: '{"error":"read failed"}' }));
    const onReq = q => { if (q.method() === "PUT" && /\/v1\/config/.test(q.url())) puts++; };
    page.on("request", onReq);
    await page.evaluate(() => cuSet("look"));
    await page.unroute("**/v1/config?source=file");
    page.off("request", onReq);
    if (puts) fail("a failed config read was followed by a PUT (" + puts + ")");
    const after = await page.evaluate(async () => {
      const cur = await (await gwFetch("/v1/config?source=file")).json();
      return JSON.stringify(cur.providers || cur.agents || Object.keys(cur));
    });
    if (after !== marker) fail("the config changed after a failed read: " + after);
    if ((await page.locator("#cu-btn").getAttribute("data-mode")) !== "off") fail("the button should stay off after a failed read");
    ok("a failed settings read stops the change: nothing is written");

    /* a sound waiting for its setting does not play once the mode changed */
    let held, played = 0;
    await page.route("**/v1/sounds", r => { held = r; });
    await page.route("**/v1/sounds/*", r => { played++; r.fulfill({ status: 404, body: "" }); });
    await page.evaluate(() => { soundsForget(); replyAudioSet("tones"); window.__cue = soundsCue("done", "on_reply", ""); });
    await until(async () => !!held, "the held sounds setting");
    await page.evaluate(() => replyAudioSet("read"));
    await held.fulfill({ status: 200, contentType: "application/json", body: "{}" });
    await page.evaluate(() => window.__cue);
    await sleep(300);
    await page.unroute("**/v1/sounds");
    await page.unroute("**/v1/sounds/*");
    if (played) fail("a sound waiting for its setting played after switching to Read aloud (" + played + ")");
    await page.evaluate(() => replyAudioSet("off"));
    ok("a sound waiting for its setting does not play after the mode changed");
    await ctx.close();
  } catch (e) {
    if (!failures) { console.log("FAIL: " + (e && e.stack || e)); failures++; }
  } finally {
    if (browser) await browser.close();
    gw.kill();
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) { console.log(gwLog.split("\n").slice(-20).join("\n")); console.log(failures + " failure(s)"); process.exit(1); }
  console.log("PASS: webui composer");
})();
