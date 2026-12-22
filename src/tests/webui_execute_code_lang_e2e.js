#!/usr/bin/env node
/* Settings › Tools & sandbox › "Code language for execute_code", against the
   real gateway, through headless Chromium:

     - the row is there with its label, key and the five choices, starting
       at Automatic;
     - under it, what Automatic means on this machine and which interpreters
       were found (GET /v1/execute-code/langs);
     - picking Python and saving sends execute_code.default_lang, counts as
       applied now (no restart banner), lands in config.json, and the
       gateway's GET /v1/execute-code/langs and execute_code's description
       (GET /v1/tools) follow at once;
     - back to Automatic drops the key from the file; with a Python here,
       Automatic is Python (the line says why, and the description is
       Python's, with bash still offered by `lang`), else the shell;
     - a second gateway started with "Restrict to the workspace" on: the
       line says Automatic is the shell there and why, and which languages
       ask first; the two rows' help says the same.

   Needs node with Playwright and a Chromium; skips without them.
   usage: node webui_execute_code_lang_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn, execSync } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
let havePython = true;
try { execSync("command -v python3 || command -v python", { stdio: "ignore", shell: "/bin/sh" }); } catch { havePython = false; }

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

(async () => {
  const gport = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-eclang-e2e-"));
  const cfgPath = path.join(home, "config.json");
  fs.writeFileSync(cfgPath, JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: "http://127.0.0.1:9/v1", api_key: "sk-x", model: "m" }],
    default_provider: "fake", default_model: "m",
    gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");

  const browser = await chromium.launch();
  const page = await (await browser.newContext({ viewport: { width: 1280, height: 900 } })).newPage();
  page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
  const puts = [];
  page.on("request", r => { if (r.method() === "PUT" && /\/v1\/config$/.test(r.url())) puts.push(JSON.parse(r.postData() || "null")); });
  const P = "execute_code.default_lang";
  const row = page.locator(`#config-form .set-row[data-path="${P}"]`);
  const status = () => page.textContent("#config-status");
  const execDesc = async () => {
    const j = await (await fetch(base + "/v1/tools")).json();
    const t = (j.tools || []).find(t => t.name === "execute_code");
    return t ? (t.description || "") : "";
  };
  try {
    await page.goto(base + "/#settings");
    await page.waitForSelector('#config-form .set-row[data-path="default_provider"]');
    await page.click('#set-nav button[data-sec="tools"]');
    await until(async () => await row.isVisible(), "the code language row");
    if ((await row.locator(".set-label").textContent()) !== "Code language for execute_code") fail("the row's label");
    if ((await row.locator(".set-key").textContent()) !== P) fail("the row's key");
    const sel = row.locator("select");
    const opts = await sel.locator("option").evaluateAll(os => os.map(o => o.value));
    if (JSON.stringify(opts) !== JSON.stringify(["auto", "python", "bash", "powershell", "node", "php", "pascal"])) fail("choices: " + opts);
    if ((await sel.inputValue()) !== "auto") fail("should start at auto, got " + await sel.inputValue());
    /* Automatic is Python when one runs here, and the line says why. */
    const autoRe = havePython ? /Automatic is python \((\S*python3?(\.exe)?|\S*py(\.exe)? -3) was found; without Python, (bash|powershell)\)\. Installed: /
                              : /Automatic is (bash|powershell) \(no working Python was found\)\. Installed: /;
    await until(async () => autoRe.test(await row.locator(".set-langs").textContent()),
                "the status line under the select, " + autoRe);
    const line = await row.locator(".set-langs").textContent();
    if (havePython && !/python \([^)]*python3?(\.exe)?\)|python(,|\.)/.test(line)) fail("python should be listed as installed: " + line);
    ok("the row, its seven choices and the line under it: " + line);

    if (!havePython) { console.log("  skip: no python here for the save half"); }
    else {
      await sel.selectOption("python");
      await until(async () => /^1 unsaved change$/.test(await status()), "1 unsaved change, got: " + await status());
      await page.click("#config-save");
      await until(() => puts.length === 1, "the PUT");
      await until(async () => /^Saved\./.test(await status()), "saved, got: " + await status());
      const put = puts[0];
      if (!put.execute_code || put.execute_code.default_lang !== "python") fail("PUT should carry execute_code.default_lang python: " + JSON.stringify(put.execute_code));
      if (!/1 change applied now/.test(await status())) fail("should apply now, not after a restart: " + await status());
      const disk = JSON.parse(fs.readFileSync(cfgPath, "utf8"));
      if (!disk.execute_code || disk.execute_code.default_lang !== "python") fail("disk: " + JSON.stringify(disk.execute_code));
      const langs = await (await fetch(base + "/v1/execute-code/langs")).json();
      if (langs.default !== "python" || langs.effective !== "python") fail("langs after save: " + JSON.stringify(langs));
      if (!/Python 3 script/.test(await execDesc())) fail("execute_code's description should now be Python's: " + (await execDesc()).slice(0, 200));
      ok("Python saved: PUT carries it, applied now, on disk, and the gateway's description follows");

      await sel.selectOption("auto");
      await page.click("#config-save");
      await until(() => puts.length === 2, "the PUT back");
      await until(async () => /^Saved\./.test(await status()), "saved again");
      const disk2 = JSON.parse(fs.readFileSync(cfgPath, "utf8"));
      if (disk2.execute_code) fail("auto should leave no execute_code key: " + JSON.stringify(disk2.execute_code));
      const d2 = await execDesc();
      if (!/Python 3 script/.test(d2) || !/Automatic: Python was found/.test(d2)) fail("back to Automatic, Python here: the description should say Automatic is Python: " + d2.slice(0, 300));
      if (!/a shell script still runs with `lang`:"bash"/.test(d2)) fail("and that bash is still there: " + d2.slice(0, 400));
      ok("back to Automatic: the key leaves config.json, the description says Automatic is Python here");
      const langs2 = await (await fetch(base + "/v1/execute-code/langs")).json();
      for (const id of ["php", "pascal"]) {
        const l = (langs2.langs || []).find(x => x.id === id);
        if (!l) fail("langs should list " + id);
        if (!l.available) { console.log("  skip: " + id + " is not installed here"); continue; }
        await sel.selectOption(id);
        const n = puts.length;
        await page.click("#config-save");
        await until(() => puts.length === n + 1, "the " + id + " PUT");
        await until(async () => /^Saved\./.test(await status()), "saved " + id);
        if (JSON.parse(fs.readFileSync(cfgPath, "utf8")).execute_code.default_lang !== id) fail("disk: " + id);
        if (!new RegExp("runs as " + id).test(await execDesc())) fail(id + ": the description should say so");
        ok(id + " saved: on disk, and execute_code's description says it");
      }
    }
    /* The row's own help says what the restriction changes. */
    const help = await row.locator(".set-desc:not(.set-langs)").textContent();
    if (!/Restrict to the workspace/.test(help) || !/ask you first/.test(help)) fail("the row's help should say what the restriction changes: " + help);
    if (/Ask first here/.test(await row.locator(".set-langs").textContent())) fail("unrestricted: nothing asks first: " + await row.locator(".set-langs").textContent());

    /* Restrict to the workspace on (read at start): Automatic is the shell. */
    const gport2 = await freePort();
    const home2 = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-eclang-e2e-r-"));
    fs.writeFileSync(path.join(home2, "config.json"), JSON.stringify({
      providers: [{ name: "fake", kind: "openai", api_base: "http://127.0.0.1:9/v1", api_key: "sk-x", model: "m" }],
      default_provider: "fake", default_model: "m",
      sandbox: { restrict_to_workspace: true },
      gateway: { port: gport2, bind_addr: "127.0.0.1" } }));
    const gw2 = spawn(binary, ["gateway", "--port", String(gport2), "--addr", "127.0.0.1", "--no-mcp"],
                      { cwd: home2, env: Object.assign({}, process.env, { PASCLAW_HOME: home2 }), stdio: ["ignore", "pipe", "pipe"] });
    gw2.stdout.on("data", d => gwLog += d); gw2.stderr.on("data", d => gwLog += d);
    try {
      const base2 = `http://127.0.0.1:${gport2}`;
      await until(async () => (await fetch(base2 + "/v1/health")).ok, "the restricted gateway");
      const page2 = await (await browser.newContext({ viewport: { width: 1280, height: 900 } })).newPage();
      page2.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
      await page2.goto(base2 + "/#settings");
      await page2.waitForSelector('#config-form .set-row[data-path="default_provider"]');
      await page2.click('#set-nav button[data-sec="tools"]');
      const row2 = page2.locator(`#config-form .set-row[data-path="${P}"]`);
      await until(async () => await row2.isVisible(), "the code language row, restricted");
      const re2 = /Automatic is (bash|powershell) \(restrict_to_workspace is on: the shell safety rules do not read Python scripts, so Python is not the automatic choice and asks first\)\. Installed: .*Ask first here: python, node, php, pascal\./;
      await until(async () => re2.test(await row2.locator(".set-langs").textContent()), "the restricted status line, " + re2);
      if ((await row2.locator("select").inputValue()) !== "auto") fail("restricted: still Automatic");
      const rhelp = await page2.locator('#config-form .set-row[data-path="sandbox.restrict_to_workspace"] .set-desc:not(.set-langs)').textContent();
      if (!/asks you first/.test(rhelp) || !/shell safety rules do not read/.test(rhelp)) fail("the restriction's help should say scripts ask: " + rhelp);
      const langsR = await (await fetch(base2 + "/v1/execute-code/langs")).json();
      if (langsR.auto_reason !== "local_restricted" || (langsR.gated_langs || []).join(",") !== "python,node,php,pascal") fail("restricted langs: " + JSON.stringify(langsR));
      const jr = await (await fetch(base2 + "/v1/tools")).json();
      const tr = (jr.tools || []).find(t => t.name === "execute_code");
      if (!tr || !/SHELL script/.test(tr.description) || !/restrict_to_workspace is on here/.test(tr.description)) fail("restricted: execute_code's description: " + (tr ? tr.description.slice(-300) : "none"));
      ok("Restrict to the workspace on: " + await row2.locator(".set-langs").textContent());
    } finally {
      gw2.kill();
      fs.rmSync(home2, { recursive: true, force: true });
    }
    if (failures) throw new Error(failures + " failure(s)");
    console.log("webui_execute_code_lang_e2e: OK");
  } catch (e) {
    if (!failures) console.log("FAIL: " + e.message);
    console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-25).join("\n"));
    process.exitCode = 1;
  } finally {
    await browser.close();
    gw.kill();
    fs.rmSync(home, { recursive: true, force: true });
  }
})();
