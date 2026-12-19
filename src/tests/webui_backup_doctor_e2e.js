#!/usr/bin/env node
/* Settings › Diagnostics "Check this install" and Settings › Backup &
   transfer "Archives", against the real gateway, in headless Chromium.

   A gateway starts on a seeded home: config.json with a provider key, and a
   workspace holding notes/plan.md. Through the page:

     - Diagnostics: "Run the checks" lists every check GET /v1/doctor gives,
       each with a Pass / Warn / Fail badge and its reason; config and
       workspace pass, memory warns (no MEMORY.md), the summary says nothing
       failed;
     - Backups: the list starts empty and "Include keys" follows
       backup.include_secrets; Back up now with keys off writes one archive
       to <home>/backups that holds plan.md and not the key, and the list
       shows it as "keys masked";
     - Download hands over that zip (PK, plan.md inside);
     - after plan.md is changed on disk, Restore asks first (the text names
       the overlay and the restart), a dismissed confirm changes nothing, and
       an accepted one brings plan.md back;
     - Upload an archive puts the downloaded zip back in the list under a
       fresh name (its own is taken);
     - Delete asks first; dismissed keeps the archive, accepted removes it
       from the list and the disk;
     - the routes refuse names that are not backups (traversal, foreign
       names) with 404, and a restore without force is a 409;
     - light theme and phone width: the panel takes the light surface and
       nothing scrolls sideways.

   Needs node with Playwright and a Chromium; skips without them.
   BACKUP_SHOTS=<dir> also writes screenshots there.
   usage: node webui_backup_doctor_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_backup_doctor_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
const shots = process.env.BACKUP_SHOTS || "";

let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 10000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(50); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}
const KEY = "sk-backup-e2e-31337";
const ORIGINAL = "# Plan\n\nthe original text\n";

(async () => {
  /* A provider that holds each chat request until told to answer: a turn
     that is still running when a restore is asked for. */
  let release = null;
  const held = [];
  const slow = http.createServer((req, res) => {
    let body = ""; req.on("data", d => body += d);
    req.on("end", () => {
      /* only a chat call is a turn; the model list and the like are not */
      if (req.method !== "POST" || !/chat\/completions/.test(req.url)) { res.writeHead(404); res.end("{}"); return; }
      const answer = () => { res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ id: "x", object: "chat.completion", model: "m",
          choices: [{ index: 0, message: { role: "assistant", content: "done" }, finish_reason: "stop" }],
          usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 } })); };
      if (release) answer(); else held.push(answer);
    });
  }).listen(0, "127.0.0.1");
  await new Promise(r => slow.on("listening", r));
  const slowPort = slow.address().port;
  const gport = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-backup-e2e-"));
  const plan = path.join(home, "workspace", "notes", "plan.md");
  fs.mkdirSync(path.dirname(plan), { recursive: true });
  fs.writeFileSync(plan, ORIGINAL);
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: `http://127.0.0.1:${slowPort}/v1`, api_key: KEY, model: "m" }],
    default_provider: "fake", default_model: "m",
    gateway: { port: gport, bind_addr: "127.0.0.1", log_level: "info" },
    maintenance: { auto: false } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");

  const browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, colorScheme: "dark", acceptDownloads: true });
  const page = await ctx.newPage();
  if (process.env.BK_DEBUG) { page.on("request", r => console.log(">> " + r.method() + " " + r.url())); page.on("requestfinished", r => console.log("<< " + r.url())); page.on("requestfailed", r => console.log("!! " + r.url() + " " + (r.failure() || {}).errorText)); }
  page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
  let dialogs = [], dialogAnswer = "dismiss";
  page.on("dialog", d => { dialogs.push(d.message()); dialogAnswer === "accept" ? d.accept() : d.dismiss(); });
  const shot = async name => { if (shots) await page.screenshot({ path: path.join(shots, name), fullPage: false }); };
  const secShown = async id => page.evaluate(id => { const s = document.querySelector(`.set-sec[data-sec="${id}"]`); return !!s && !s.hidden; }, id);
  const go = async id => { await page.click(`#set-nav button[data-sec="${id}"]`); await until(() => secShown(id), "section " + id); };
  const bkStatus = () => page.textContent("#bk-status");
  const items = () => page.$$eval("#bk-list .bk-item", l => l.map(li => ({ name: li.dataset.name, chip: li.querySelector(".set-chip").textContent })));
  const bdir = path.join(home, "backups");
  const onDisk = () => fs.existsSync(bdir) ? fs.readdirSync(bdir).filter(n => n.endsWith(".zip")).sort() : [];

  try {
    await page.goto(base + "/#settings");
    await page.waitForSelector('#config-form .set-row[data-path="default_provider"]');

    /* ---- Diagnostics: the doctor ---- */
    await go("diagnostics");
    await page.click("#doctor-run");
    await until(async () => (await page.$$("#doctor-list .dr-item")).length > 0, "the doctor's list");
    const checks = await page.$$eval("#doctor-list .dr-item", l => l.map(li => ({
      name: li.dataset.check, level: li.dataset.level, badge: li.querySelector(".dr-badge").textContent,
      cls: li.querySelector(".dr-badge").className, reason: li.querySelector(".dr-reason").textContent })));
    const api = await (await fetch(base + "/v1/doctor")).json();
    if (checks.length !== api.checks.length) fail("the page lists " + checks.length + " checks, the route " + api.checks.length);
    const by = Object.fromEntries(checks.map(c => [c.name, c]));
    for (const n of ["config", "workspace", "memory", "profile", "toolchain", "sessions"])
      if (!by[n]) fail("no " + n + " check in the list: " + checks.map(c => c.name));
    if (by.config.level !== "pass" || by.config.badge !== "Pass" || !/\bok\b/.test(by.config.cls)) fail("config should pass with a Pass badge: " + JSON.stringify(by.config));
    if (!/default provider "fake" resolves/.test(by.config.reason)) fail("config's reason: " + by.config.reason);
    if (by.workspace.level !== "pass" || !by.workspace.reason.includes(path.join(home, "workspace"))) fail("workspace should pass naming the dir: " + JSON.stringify(by.workspace));
    if (by.memory.level !== "warn" || by.memory.badge !== "Warn" || !/\bwarn\b/.test(by.memory.cls)) fail("memory should warn with a Warn badge: " + JSON.stringify(by.memory));
    if (!/^Nothing failed/.test(await page.textContent("#doctor-status"))) fail("the doctor's summary: " + await page.textContent("#doctor-status"));
    if (fs.readdirSync(path.join(home, "workspace")).some(n => n.startsWith(".pasclaw-doctor-probe"))) fail("the doctor left its probe file behind");
    await shot("web-ui-doctor.png");
    ok("Diagnostics: every check from /v1/doctor with a Pass / Warn badge and its reason, nothing failed");

    /* ---- Backups: empty, then Back up now ---- */
    await go("backup");
    await until(async () => (await page.textContent("#bk-list")).includes("No backups yet"), "the empty list");
    if (!(await page.isChecked("#bk-keys"))) fail("Include keys should follow backup.include_secrets (true by default)");
    if (!(await page.textContent("#bk-where")).includes(bdir)) fail("the panel should name the backup dir: " + await page.textContent("#bk-where"));
    await page.uncheck("#bk-keys");
    await page.click("#bk-now");
    await until(async () => /^Backed up/.test(await bkStatus()), "the backup, status: " + await bkStatus());
    await until(async () => (await items()).length === 1, "one archive in the list; list: " + await page.textContent("#bk-list") + " disk: " + onDisk() + " panels: " + (await page.$$("#bk-list")).length + " status: " + await bkStatus());
    let list = await items();
    if (!eqArr(onDisk(), [list[0].name])) fail("disk and list disagree: " + onDisk() + " / " + list[0].name);
    if (!/^pasclaw-workspace-\d{8}-\d{6}\.zip$/.test(list[0].name)) fail("archive name: " + list[0].name);
    if (list[0].chip !== "keys masked") fail("a backup without keys should say so: " + list[0].chip);
    const zipBytes = fs.readFileSync(path.join(bdir, list[0].name));
    if (!zipBytes.includes(Buffer.from("workspace/notes/plan.md"))) fail("the archive should hold workspace/notes/plan.md");
    if (zipBytes.includes(Buffer.from(KEY))) fail("the key went into an archive made with keys off");
    if (!/Keys masked: providers\[fake\]\.api_key/.test(await bkStatus())) fail("the status should list the masked key: " + await bkStatus());
    await shot("web-ui-backups.png");
    ok("Back up now (keys off): one archive on disk and in the list, plan.md inside, the key not, marked keys masked");

    /* ---- Download ---- */
    const [dl] = await Promise.all([page.waitForEvent("download"), page.click("#bk-list .bk-item .bk-dl")]);
    if (dl.suggestedFilename() !== list[0].name) fail("download name: " + dl.suggestedFilename());
    const dlPath = path.join(home, "downloaded.zip");
    await dl.saveAs(dlPath);
    const got = fs.readFileSync(dlPath);
    if (got[0] !== 0x50 || got[1] !== 0x4b || !got.equals(zipBytes)) fail("the download should be the archive's bytes");
    ok("Download hands over the archive, byte for byte");

    /* ---- Restore ---- */
    fs.writeFileSync(plan, "changed after the backup\n");
    dialogs = []; dialogAnswer = "dismiss";
    await page.click("#bk-list .bk-item .bk-restore");
    await until(() => dialogs.length === 1, "the restore confirm");
    if (!/replace your workspace files/.test(dialogs[0]) || !/files it does not have are kept/.test(dialogs[0]) || !/Restart PasClaw/.test(dialogs[0]))
      fail("the restore confirm should explain the overlay and the restart: " + dialogs[0]);
    await sleep(300);
    if (fs.readFileSync(plan, "utf8") !== "changed after the backup\n") fail("a dismissed restore changed the workspace");
    dialogs = []; dialogAnswer = "accept";
    await page.click("#bk-list .bk-item .bk-restore");
    await until(async () => /^Restored/.test(await bkStatus()), "the restore, status: " + await bkStatus());
    if (fs.readFileSync(plan, "utf8") !== ORIGINAL) fail("restore did not bring plan.md back: " + fs.readFileSync(plan, "utf8"));
    if (!/Re-enter these keys: providers\[fake\]\.api_key/.test(await bkStatus()) || !/Restart PasClaw/.test(await bkStatus())) fail("restore status: " + await bkStatus());
    if (JSON.parse(fs.readFileSync(path.join(home, "config.json"), "utf8")).providers[0].api_key !== KEY) fail("a keyless restore touched config.json");
    ok("Restore asks first (overlay + restart named), a dismissed one changes nothing, an accepted one brings plan.md back and lists the keys to re-enter");

    /* ---- Upload ---- */
    await page.setInputFiles("#bk-upload-file", dlPath);
    await until(async () => /^Uploaded as/.test(await bkStatus()), "the upload, status: " + await bkStatus());
    await until(async () => (await items()).length === 2, "two archives in the list");
    list = await items();
    const up = list.find(i => /^pasclaw-upload-/.test(i.name));
    if (!up || up.chip !== "keys masked") fail("the uploaded archive should be listed under a fresh name: " + JSON.stringify(list));
    if (!fs.readFileSync(path.join(bdir, up.name)).equals(zipBytes)) fail("the upload on disk should be the bytes sent");
    ok("Upload an archive: listed under a fresh name (its own was taken), bytes intact");

    /* ---- the routes' refusals ---- */
    for (const bad of ["..%2Fconfig.json", "foo.zip", "pasclaw-nope-20250101-000000.zip", encodeURIComponent(up.name) + "/zzz"]) {
      const r = await fetch(base + "/v1/backups/" + bad);
      if (r.status !== 404) fail("GET /v1/backups/" + bad + " should be 404, got " + r.status);
    }
    const nf = await fetch(base + "/v1/backups/" + up.name + "/restore", { method: "POST", headers: { "Content-Type": "application/json" }, body: "{}" });
    if (nf.status !== 409 || !(await nf.json()).needs_force) fail("a restore over an existing workspace without force should be 409");
    /* A restore while a conversation runs is refused, and goes through once it has ended. */
    const turn = fetch(base + "/v1/chat/completions", { method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ model: "m", messages: [{ role: "user", content: "hello" }] }) });
    await until(() => held.length > 0, "the turn reaching the provider");
    const busyR = await fetch(base + "/v1/backups/" + up.name + "/restore", { method: "POST", headers: { "Content-Type": "application/json" }, body: '{"force":true}' });
    const busyJ = await busyR.json();
    if (busyR.status !== 409 || busyJ.busy !== "turn") fail("a restore during a running turn should be 409 busy:turn, got " + busyR.status + " " + JSON.stringify(busyJ));
    release = true; held.splice(0).forEach(a => a());
    const turnR = await turn;
    if (!turnR.ok) fail("the held turn should finish: " + turnR.status);
    await turnR.text();
    const afterR = await fetch(base + "/v1/backups/" + up.name + "/restore", { method: "POST", headers: { "Content-Type": "application/json" }, body: '{"force":true}' });
    if (afterR.status !== 200) fail("the restore once the turn ended should go through, got " + afterR.status + " " + await afterR.text());
    ok("a restore while a conversation runs is refused (409), and goes through once it has ended");
    const notZip = await fetch(base + "/v1/backups/upload", { method: "POST", headers: { "Content-Type": "application/zip" }, body: "hello there" });
    if (notZip.status !== 400) fail("an upload that is not a zip should be 400, got " + notZip.status);
    ok("routes: non-backup names are 404, a restore without force is 409, a non-zip upload is 400");

    /* ---- the doctor reads the config as the gateway resolves it: a profile
       that supplies the providers is a working config, not a broken one ---- */
    {
      const home2 = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-doctor-profile-"));
      fs.mkdirSync(path.join(home2, "workspace"), { recursive: true });
      fs.mkdirSync(path.join(home2, "profiles"), { recursive: true });
      fs.writeFileSync(path.join(home2, "profiles", "team.json"), JSON.stringify({
        providers: [{ name: "corp", kind: "openai", api_base: `http://127.0.0.1:${slowPort}/v1`, api_key: "${CORP_KEY}", model: "m" }],
        default_provider: "corp", default_model: "m" }));
      const gport2 = await freePort();
      fs.writeFileSync(path.join(home2, "config.json"), JSON.stringify({ profile: "team", maintenance: { auto: false } }));
      const gw2 = spawn(binary, ["gateway", "--port", String(gport2), "--addr", "127.0.0.1", "--no-mcp"],
        { cwd: home2, env: Object.assign({}, process.env, { PASCLAW_HOME: home2, CORP_KEY: "k" }), stdio: "ignore" });
      try {
        const base2 = `http://127.0.0.1:${gport2}`;
        await until(async () => { try { return (await fetch(base2 + "/v1/health")).ok; } catch { return false; } }, "the profile gateway");
        const d = await (await fetch(base2 + "/v1/doctor")).json();
        const c = d.checks.find(x => x.name === "config");
        if (!c || c.level === "fail") fail("a profile that supplies the providers should not fail the config check: " + JSON.stringify(c));
        if (!/corp/.test(c.reason)) fail("the config check should name the profile's provider: " + c.reason);
      } finally { gw2.kill(); fs.rmSync(home2, { recursive: true, force: true }); }
    }
    ok("Diagnostics: a provider that comes from the profile counts, as the gateway resolves it");

    /* ---- Delete ---- */
    const sel = `#bk-list .bk-item[data-name="${up.name}"] .bk-del`;
    dialogs = []; dialogAnswer = "dismiss";
    await page.click(sel);
    await until(() => dialogs.length === 1, "the delete confirm");
    if (!/cannot be undone/.test(dialogs[0])) fail("the delete confirm: " + dialogs[0]);
    await sleep(300);
    if (!onDisk().includes(up.name)) fail("a dismissed delete removed the archive");
    dialogs = []; dialogAnswer = "accept";
    await page.click(sel);
    await until(async () => (await items()).length === 1, "one archive left");
    if (onDisk().includes(up.name) || onDisk().length !== 1) fail("delete should remove the file: " + onDisk());
    ok("Delete asks first; dismissed keeps it, accepted removes it from the list and the disk");

    /* ---- light theme, phone width ---- */
    await page.click("#theme-btn");
    const lite = await page.evaluate(() => [document.documentElement.classList.contains("lite"),
      getComputedStyle(document.querySelector("#bk-list")).backgroundColor, getComputedStyle(document.querySelector(".bk-when")).color]);
    if (!lite[0] || lite[1] === "rgba(0, 0, 0, 0)" || lite[2] === "rgb(255, 255, 255)") fail("light theme: " + lite);
    await shot("web-ui-backups-light.png");
    await page.click("#theme-btn");
    await page.setViewportSize({ width: 390, height: 844 });
    await sleep(150);
    for (const id of ["backup", "diagnostics"]) {
      await page.selectOption("#set-sec-select", id);
      await until(() => secShown(id), "section " + id + " from the select");
      const wide = await page.evaluate(() => { const m = document.getElementById("set-main"); return [document.documentElement.scrollWidth, m.scrollWidth, m.clientWidth]; });
      if (wide[0] > 390 || wide[1] > wide[2]) fail("sideways scroll at phone width in " + id + ": " + wide);
    }
    await page.selectOption("#set-sec-select", "backup");
    await shot("web-ui-backups-phone.png");
    ok("light theme takes the light surface; phone width has no sideways scroll");

    if (failures) throw new Error(failures + " failure(s)");
    console.log("webui_backup_doctor_e2e: OK");
  } catch (e) {
    if (!failures) console.log("FAIL: " + e.message);
    console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-25).join("\n"));
    process.exitCode = 1;
  } finally {
    await browser.close();
    gw.kill();
    slow.close();
    fs.rmSync(home, { recursive: true, force: true });
  }
})();

function eqArr(a, b) { return JSON.stringify(a) === JSON.stringify(b); }
