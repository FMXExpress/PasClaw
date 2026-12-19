#!/usr/bin/env node
/* The web UI's workspace switcher (the header, and Settings > Workspaces)
   and its Teams tab, against the real gateway, in headless Chromium.

   A gateway starts on a fresh home with a stand-in provider: an http server
   answering chat/completions (only a POST there is a turn; anything else,
   the model list included, is a 404), which can hold its answers to keep a
   turn running. Through the page:

     - the header shows the active workspace; its menu lists the workspaces,
       makes a new one (named in a prompt), and switches to it after a
       confirm that names what changes; the label follows, the chat list
       follows (the first workspace's chat is gone, a chat made here is
       here and on disk under workspace2/sessions), and Settings >
       Workspaces switches back, its list marking the current one;
     - a switch is refused while this page runs a turn (no confirm, the
       reason in the menu) and while the gateway runs one for someone else
       (the gateway's 409 reason in the menu); either way nothing changed;
     - after a switch, Settings holds the new active_workspace, so saving
       it does not switch back;
     - Settings > Workspaces makes a new one too;
     - Teams: the empty state, the template picker with every template the
       gateway lists, a start with neither goal nor board refused in the
       form, a start on a goal: the team in the list on its new board, the
       lead working (its turn held at the provider), the kickoff in the
       timeline; Remove while a member is mid-turn is the gateway's 409,
       said in the pane; Park (state "parked", Resume offered), the held
       turn released, Resume (back on), Pause all agents / Resume agents,
       Park again and Remove after a confirm (gone from the list and the
       status route, its board kept);
     - the routes' refusals: an unknown template is a 404 that names the
       templates, an unknown team a 404;
     - light theme and phone width: nothing scrolls sideways with the menu,
       the Teams tab or Settings > Workspaces open.

   Needs node with Playwright and a Chromium; skips without them.
   WS_SHOTS=<dir> also writes screenshots there.
   usage: node webui_workspace_team_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_workspace_team_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
const shots = process.env.WS_SHOTS || "";

let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; const e = new Error(msg); e.counted = true; throw e; };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(60); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

(async () => {
  /* The stand-in provider. hold = true parks each turn until release(). */
  let hold = false, turns = 0;
  const held = [];
  const prov = http.createServer((req, res) => {
    let body = ""; req.on("data", d => body += d);
    req.on("end", () => {
      if (req.method !== "POST" || !/chat\/completions/.test(req.url)) { res.writeHead(404); res.end("{}"); return; }
      turns++;
      let stream = false;
      try { stream = !!JSON.parse(body).stream; } catch {}
      const answer = () => {
        if (res.destroyed) return;
        if (!stream) {
          res.writeHead(200, { "Content-Type": "application/json" });
          res.end(JSON.stringify({ id: "x", object: "chat.completion", model: "m",
            choices: [{ index: 0, message: { role: "assistant", content: "done" }, finish_reason: "stop" }],
            usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } }));
          return;
        }
        res.writeHead(200, { "Content-Type": "text/event-stream" });
        const frame = o => res.write("data: " + JSON.stringify(o) + "\n\n");
        frame({ choices: [{ index: 0, delta: { role: "assistant", content: "done" } }] });
        frame({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] });
        frame({ choices: [], usage: { prompt_tokens: 1, completion_tokens: 1 } });
        res.end("data: [DONE]\n\n");
      };
      if (hold) held.push(answer); else answer();
    });
  }).listen(0, "127.0.0.1");
  await new Promise(r => prov.on("listening", r));
  const release = () => { hold = false; held.splice(0).forEach(a => a()); };

  const gport = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-ws-team-e2e-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${prov.address().port}/v1`, api_key: "sk-ws-e2e", model: "m" }],
    default_provider: "fake", default_model: "m",
    gateway: { port: gport, bind_addr: "127.0.0.1", log_level: "info" },
    maintenance: { auto: false } }, null, 2));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_WORKSPACE: "" }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
  const api = async (p, o) => { const r = await fetch(base + p, o); let j = {}; try { j = await r.json(); } catch {} return { status: r.status, j }; };

  const browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, colorScheme: "dark" });
  const page = await ctx.newPage();
  if (process.env.WS_DEBUG) page.on("request", r => { if (r.method() !== "GET") console.log(">> " + r.method() + " " + r.url() + " " + (r.postData() || "")); });
  page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
  let dialogs = [], answer = "accept", promptText = "";
  page.on("dialog", d => { dialogs.push(d.type() + ": " + d.message()); answer === "accept" ? d.accept(promptText) : d.dismiss(); });
  const shot = async name => { if (shots) await page.screenshot({ path: path.join(shots, name), fullPage: false }); };
  const label = () => page.textContent("#ws-lbl");
  const chats = () => page.$$eval("#session-list li:not(.muted) span:first-child", l => l.map(x => x.textContent));
  const menuItems = () => page.$$eval("#ws-menu button.ws-item[data-ws]", l => l.map(b => ({ ws: b.dataset.ws, name: b.querySelector(".ws-name").textContent, cur: b.getAttribute("aria-checked") === "true" })));
  const openMenu = async () => { if (await page.$eval("#ws-menu", m => m.hidden)) await page.click("#ws-btn"); await page.waitForSelector("#ws-menu:not([hidden]) button.ws-item"); };
  const menuStatus = () => page.textContent("#ws-status");
  const active = async () => (await api("/v1/workspaces")).j.active;
  const send = async text => {
    await page.fill("#m", text); await page.press("#m", "Enter");
  };
  const idle = () => page.evaluate(() => runs.size === 0);
  const noSideScroll = async what => {
    const [sw, iw] = await page.evaluate(() => [document.documentElement.scrollWidth, window.innerWidth]);
    if (sw > iw + 1) fail(what + " scrolls sideways: " + sw + " > " + iw);
  };

  try {
    await page.goto(base + "/#chat");
    await until(async () => (await label()) === "Workspace 1", "the header to name workspace 1");
    ok("the header names the active workspace (" + await label() + ")");

    /* A chat in workspace 1. */
    await send("first world note");
    await until(async () => (await chats()).includes("first world note") && await idle(), "the first chat saved");

    /* ---- the header's menu: new, then switch ---- */
    await openMenu();
    let items = await menuItems();
    if (items.length !== 1 || !items[0].cur || items[0].ws !== "workspace") fail("menu should list only workspace 1, current: " + JSON.stringify(items));
    dialogs = []; answer = "accept"; promptText = "Side business";
    await page.click("#ws-menu-new");
    await until(async () => (await menuItems()).length === 2, "the new workspace in the menu");
    if (!/^prompt: Name for the new workspace/.test(dialogs[0] || "")) fail("New workspace should ask for a name: " + dialogs);
    if (!/Made Side business/.test(await menuStatus())) fail("the menu should say it was made: " + await menuStatus());
    if (await active() !== "workspace") fail("making a workspace must not switch to it");
    if (!fs.existsSync(path.join(home, "workspace2", "sessions"))) fail("workspace2 should exist on disk with its layout");
    ok("New workspace… asks for a name, lists it, and does not switch");
    await shot("web-ui-workspace-menu.png");

    /* dismissing the confirm changes nothing */
    dialogs = []; answer = "dismiss";
    await page.click('#ws-menu button.ws-item[data-ws="workspace2"]');
    await until(() => dialogs.length === 1, "the switch confirm");
    if (!/^confirm: Switch to Side business\?/.test(dialogs[0]) || !/chats/.test(dialogs[0]) || !/Nothing is deleted/.test(dialogs[0])) fail("the confirm should name what changes: " + dialogs[0]);
    await sleep(300);
    if (await active() !== "workspace" || await label() !== "Workspace 1") fail("a dismissed switch changed the workspace");
    dialogs = []; answer = "accept";
    await page.click('#ws-menu button.ws-item[data-ws="workspace2"]');
    await until(async () => (await label()) === "Side business", "the label to follow the switch");
    if (await active() !== "workspace2") fail("the gateway should be in workspace2: " + await active());
    if (!(await page.$eval("#ws-menu", m => m.hidden))) fail("the menu should close after a switch");
    await until(async () => !(await chats()).includes("first world note"), "the chat list to follow");
    if ((await chats()).length) fail("workspace2 should have no chats: " + await chats());
    ok("switching asks first (dismissed: nothing), then the label and the chat list follow");

    await send("second world note");
    await until(async () => (await chats()).includes("second world note") && await idle(), "the second chat saved");
    const ws2Sessions = fs.readdirSync(path.join(home, "workspace2", "sessions")).filter(n => n.endsWith(".json"));
    if (!ws2Sessions.length) fail("the chat made in workspace2 should be saved there");
    ok("a chat made after the switch is saved in workspace2");

    /* ---- refusals ---- */
    hold = true;
    await send("a long one");
    await until(() => held.length > 0, "the page's turn reaching the provider");
    await openMenu();
    dialogs = [];
    await page.click('#ws-menu button.ws-item[data-ws="workspace"]');
    await until(async () => /A conversation is running/.test(await menuStatus()), "the page's own refusal");
    if (dialogs.length) fail("a refused switch should not ask first: " + dialogs);
    if (await active() !== "workspace2") fail("the refused switch changed the workspace");
    release();
    await until(idle, "the page's turn to finish");
    ok("no switch while this page runs a turn: said in the menu, nothing asked, nothing changed");

    hold = true;
    const other = fetch(base + "/v1/chat/completions", { method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ model: "m", messages: [{ role: "user", content: "someone else's turn" }] }) });
    await until(() => held.length > 0, "another client's turn reaching the provider");
    dialogs = []; answer = "accept";
    await page.click('#ws-menu button.ws-item[data-ws="workspace"]');
    await until(async () => /a conversation is running; switch workspaces when it has finished/i.test(await menuStatus()), "the gateway's refusal");
    if (dialogs.length !== 1) fail("the gateway's refusal comes after the confirm: " + dialogs);
    if (await active() !== "workspace2" || await label() !== "Side business") fail("the gateway's refusal changed something");
    const direct = await api("/v1/workspaces/activate", { method: "POST", headers: { "Content-Type": "application/json" }, body: '{"name":"workspace"}' });
    if (direct.status !== 409 || direct.j.busy !== "turn") fail("activate during a turn should be 409 busy:turn: " + JSON.stringify(direct));
    release();
    if (!(await other).ok) fail("the other client's turn should finish");
    ok("no switch while the gateway runs someone else's turn: its 409 reason in the menu");
    await page.keyboard.press("Escape");

    /* ---- an open workflow is the old workspace's: asked about, then closed ---- */
    await page.click('#tabs button[data-tab="workflow"]');
    await page.click("#wfNew");
    await page.waitForSelector("#wf-editor:not([hidden])");
    await page.fill("#wfName", "draft from workspace2");
    if (!(await page.evaluate(() => wfIsDirty()))) fail("a named new workflow should count as unsaved");
    dialogs = []; answer = "dismiss";
    const kept = await page.evaluate(() => wsSwitch("workspace", false));
    if (!kept.cancelled || dialogs.length !== 1 || !/draft from workspace2 has unsaved changes/.test(dialogs[0]) || !/Switching workspaces closes it/.test(dialogs[0]))
      fail("unsaved workflow edits should be asked about before a switch: " + JSON.stringify(kept) + " " + dialogs);
    if (await active() !== "workspace2" || await page.$eval("#wf-editor", e => e.hidden)) fail("a dismissed ask should leave the switch and the editor alone");
    dialogs = []; answer = "accept";
    const went = await page.evaluate(() => wsSwitch("workspace", false));
    if (!went.ok || await active() !== "workspace") fail("accepted, the switch should go through: " + JSON.stringify(went));
    await until(async () => await page.$eval("#wf-editor", e => e.hidden), "the editor to close");
    if (await page.evaluate(() => wf.current !== null || wf.savedSig !== null || document.getElementById("wfName").value !== ""))
      fail("the old workspace's workflow should be cleared from the editor");
    const back = await page.evaluate(() => wsSwitch("workspace2", false));
    if (!back.ok || await active() !== "workspace2") fail("switching back for the rest of the test: " + JSON.stringify(back));
    ok("an open workflow with unsaved edits is asked about before a switch, and the switch closes it");

    /* ---- Settings > Workspaces: back to 1, and a new one ---- */
    await page.goto(base + "/#settings");
    await page.waitForSelector('#set-nav button[data-sec="workspaces"]');
    await page.click('#set-nav button[data-sec="workspaces"]');
    await page.waitForSelector("#ws-list .ws-row");
    const rows = await page.$$eval("#ws-list .ws-row", l => l.map(li => ({ ws: li.dataset.ws, cur: !!li.querySelector(".ws-cur"), btn: !!li.querySelector(".ws-use") })));
    if (rows.length !== 2 || !rows.find(r => r.ws === "workspace2").cur || !rows.find(r => r.ws === "workspace").btn) fail("Settings should list both, workspace2 current: " + JSON.stringify(rows));
    await shot("web-ui-settings-workspaces.png");
    dialogs = []; answer = "accept";
    await page.click('#ws-list .ws-row[data-ws="workspace"] .ws-use');
    await until(async () => /Now in Workspace 1/.test(await page.textContent("#ws-set-status")), "Settings to say it switched");
    if (await active() !== "workspace" || await label() !== "Workspace 1") fail("Settings' switch should land in workspace 1");
    await until(async () => (await page.$$eval("#ws-list .ws-row", l => l.filter(li => li.querySelector(".ws-cur")).map(li => li.dataset.ws))).join() === "workspace", "the current mark to move");
    /* Settings holds the new active_workspace: nothing to save, and a save
       of another field keeps workspace 1. */
    if (!(await page.$eval("#config-save", b => b.disabled))) fail("a switch should not leave Settings with unsaved changes");
    const cfg = JSON.parse(fs.readFileSync(path.join(home, "config.json"), "utf8"));
    if (cfg.active_workspace !== "workspace") fail("config.json should say workspace: " + cfg.active_workspace);
    await page.click('#set-nav button[data-sec="diagnostics"]');
    await page.click('.set-row[data-path="stats_collection_enabled"] input[type=checkbox]');
    await page.click("#config-save");
    await until(async () => JSON.parse(fs.readFileSync(path.join(home, "config.json"), "utf8")).stats_collection_enabled === false, "the save");
    await until(async () => /Saved/.test(await page.textContent("#config-status")), "the page to finish saving");
    const after = JSON.parse(fs.readFileSync(path.join(home, "config.json"), "utf8")).active_workspace;
    if (after !== "workspace" || await active() !== "workspace") fail("saving Settings after a switch must not switch back: config " + after + ", gateway " + await active());
    ok("Settings > Workspaces switches back; Settings then saves without undoing the switch");

    await page.click('#set-nav button[data-sec="workspaces"]');
    await page.fill("#ws-new-name", "Third");
    await page.click("#ws-new-go");
    await until(async () => (await page.$$("#ws-list .ws-row")).length === 3, "the third workspace listed");
    if (!/Made Third \(workspace3\)/.test(await page.textContent("#ws-set-status"))) fail("Settings should say what it made: " + await page.textContent("#ws-set-status"));
    if (await active() !== "workspace") fail("making one from Settings must not switch");
    ok("Settings > Workspaces makes a new one");

    await page.click('#tabs button[data-tab="chat"]');
    await until(async () => (await chats()).includes("first world note") && !(await chats()).includes("second world note"), "workspace 1's chats back");
    ok("back in workspace 1 the chat list is workspace 1's");

    /* ---- Teams ---- */
    const templates = (await api("/v1/teams")).j.teams || [];
    if (!templates.length) fail("the gateway lists no team templates");
    await page.click('#tabs button[data-tab="teams"]');
    await page.waitForSelector("#tm-form");
    if (!/No team is up/.test(await page.textContent("#tm-list"))) fail("the empty state: " + await page.textContent("#tm-list"));
    const opts = await page.$$eval("#tm-template option", l => l.map(o => o.value));
    if (opts.join() !== templates.map(t => t.name).join()) fail("the picker should offer every template: " + opts + " vs " + templates.map(t => t.name));
    if (!(await page.textContent("#tm-template-desc")).trim()) fail("the template's description should show");
    await page.click("#tm-start");
    await until(async () => /Give it a goal/.test(await page.textContent("#tm-form-status")), "the form's refusal");
    if ((await api("/v1/teams/status")).j.teams.length) fail("a refused start must not start a team");
    ok("Teams: empty state, every template offered, no start without a goal or a board");
    await shot("web-ui-teams-start.png");

    hold = true;
    const before = turns;
    await page.selectOption("#tm-template", "software-team");
    await page.fill("#tm-goal", "A habit tracker with streaks");
    await page.click("#tm-start");
    await page.waitForSelector('#tm-list .bg-item[data-team="software-team"]');
    await until(() => turns > before, "the lead's turn reaching the provider");
    await until(async () => (await page.textContent("#tm-state")) === "working", "the team shown working");
    const st1 = (await api("/v1/teams/status")).j.teams[0];
    if (!st1 || !st1.enabled || !st1.project) fail("the team should be up on a board: " + JSON.stringify(st1));
    if (!(await page.textContent("#tm-list")).includes(st1.project)) fail("the list should name its board");
    if (!(await page.$$eval("#tm-members .bg-chip.running", l => l.length))) fail("a member should show working");
    if (!(await page.$$eval("#tm-feed li.k-you", l => l.length))) fail("the kickoff should be in the timeline");
    ok("a team starts on a goal: listed on its new board, its lead working, the kickoff in the timeline");
    await shot("web-ui-teams-running.png");

    dialogs = []; answer = "accept";
    await page.click("#tm-remove");
    await until(async () => /^Not yet:/.test(await page.textContent("#tm-note")), "Remove refused mid-turn");
    if (!(await api("/v1/teams/status")).j.teams.length) fail("a refused remove removed the team");
    ok("Remove while a member is mid-turn: the gateway's 409, said in the pane");

    await page.click("#tm-park");
    await until(async () => (await page.textContent("#tm-state")) === "parked" && !!(await page.$("#tm-resume")), "parked");
    if ((await api("/v1/teams/status")).j.teams[0].enabled) fail("Park should stop the clock");
    release();
    await until(async () => !(await page.$$eval("#tm-members .bg-chip.running", l => l.length)), "the held turn to end", 20000);
    const t2 = turns;
    await page.click("#tm-resume");
    await until(async () => !!(await page.$("#tm-park")) && (await api("/v1/teams/status")).j.teams[0].enabled, "resumed");
    ok("Park stops the clock (Resume offered); Resume puts it back on its board");

    await page.click("#tm-pause-btn");
    await until(async () => (await api("/v1/agents/pause")).j.paused === true, "every agent paused");
    await until(async () => /Every agent is paused/.test(await page.textContent("#tm-pause")) && (await page.textContent("#tm-state")) === "paused", "the pause shown");
    await page.click("#tm-pause-btn");
    await until(async () => (await api("/v1/agents/pause")).j.paused === false, "agents resumed");
    ok("Pause all agents and Resume agents");

    await until(async () => !(await page.$$eval("#tm-members .bg-chip.running", l => l.length)), "no member mid-turn", 20000);
    await page.click("#tm-park");
    await until(async () => !!(await page.$("#tm-resume")), "parked again");
    dialogs = []; answer = "dismiss";
    await page.click("#tm-remove");
    await until(() => dialogs.length === 1, "the remove confirm");
    if (!/board, its tasks and the conversations are kept/.test(dialogs[0])) fail("the remove confirm should say what stays: " + dialogs[0]);
    await sleep(300);
    if (!(await api("/v1/teams/status")).j.teams.length) fail("a dismissed remove removed the team");
    dialogs = []; answer = "accept";
    await until(async () => { const b = await page.$("#tm-remove"); if (b && !(await b.isDisabled())) { await b.click(); return true; } return false; }, "the remove button");
    await until(async () => !(await page.$('#tm-list .bg-item[data-team="software-team"]')), "the team gone from the list");
    if ((await api("/v1/teams/status")).j.teams.length) fail("the team should be gone from the status route");
    const projects = (await api("/v1/projects")).j.names || [];
    if (!projects.includes(st1.project)) fail("the board should be kept: " + projects);
    if (turns <= t2) fail("Resume should have woken the lead");
    ok("Remove asks first (dismissed: kept), then the team goes and its board stays");

    const bad = await api("/v1/teams/up", { method: "POST", headers: { "Content-Type": "application/json" }, body: '{"template":"nope","goal":"x"}' });
    if (bad.status !== 404 || !/software-team/.test(bad.j.error || "")) fail("an unknown template should be a 404 naming them: " + JSON.stringify(bad));
    const gone = await api("/v1/teams/nope", { method: "DELETE" });
    if (gone.status !== 404) fail("removing an unknown team should be a 404: " + gone.status);
    ok("the routes refuse an unknown template (naming them) and an unknown team");

    /* ---- light theme, phone width ---- */
    await page.click("#theme-btn");
    const lite = await page.evaluate(() => [document.documentElement.classList.contains("lite"),
      getComputedStyle(document.querySelector("#tm-detail")).backgroundColor, getComputedStyle(document.querySelector("#ws-btn")).color]);
    if (!lite[0] || lite[2] === "rgb(255, 255, 255)") fail("light theme: " + lite);
    await openMenu();
    await shot("web-ui-workspace-menu-light.png");
    await page.keyboard.press("Escape");
    await page.setViewportSize({ width: 390, height: 844 });
    await sleep(200);
    await noSideScroll("the Teams tab at phone width");
    await openMenu();
    const box = await page.$eval("#ws-menu", m => { const r = m.getBoundingClientRect(); return [r.left, r.right, window.innerWidth]; });
    if (box[0] < 0 || box[1] > box[2]) fail("the menu should fit the phone: " + box);
    await noSideScroll("the workspace menu at phone width");
    await shot("web-ui-workspace-menu-phone.png");
    await page.keyboard.press("Escape");
    await page.click("#tm-new");
    await until(async () => await page.$eval("#tab-teams", t => t.classList.contains("tm-open")), "the start form opened on the phone");
    await noSideScroll("the start form at phone width");
    await shot("web-ui-teams-phone.png");
    await page.goto(base + "/#settings");
    await page.waitForSelector("#set-sec-select");
    await page.selectOption("#set-sec-select", "workspaces");
    await page.waitForSelector("#ws-list .ws-row");
    await noSideScroll("Settings > Workspaces at phone width");
    await shot("web-ui-settings-workspaces-phone.png");
    ok("light theme; nothing scrolls sideways at phone width (menu, Teams, Settings)");
  } catch (e) {
    if (!e.counted) { console.log("FAIL: " + (e.stack || e)); failures++; }
  } finally {
    await browser.close();
    gw.kill();
    prov.close();
    if (failures) console.log(gwLog.split("\n").slice(-40).join("\n"));
    fs.rmSync(home, { recursive: true, force: true });
  }
  if (failures) { console.log("webui_workspace_team_e2e: " + failures + " failure(s)"); process.exit(1); }
  console.log("webui_workspace_team_e2e: OK");
})();
