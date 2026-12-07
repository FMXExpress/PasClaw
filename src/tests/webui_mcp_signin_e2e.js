#!/usr/bin/env node
/* Signing in to an OAuth MCP server from the web UI and the web desktop, in
   Chromium, against mcp_signin_e2e.py's fake (a Supabase-shaped
   authorization server whose authorize endpoint consents at once, and an
   MCP endpoint that wants its token). Checked:

     - the MCP tab: Add server with a URL opens a tab in the click; once the
       first connect asks for a sign-in, that tab goes to the login page,
       comes back to the gateway's loopback redirect ("authorization
       received"), and the server turns Ready with its tool -- no restart;
     - a server waiting for a sign-in shows "Needs sign-in" and a Sign in
       button, not "Failed"; Sign in does the same round trip;
     - the web desktop's Needs you lists a server waiting for a sign-in
       under "Sign in to MCP servers", and its Sign in does the round trip;
       the entry is gone afterwards.

   SHOTS=<dir> saves screenshots. Needs node with Playwright and python3;
   skips without Playwright.

   usage: node webui_mcp_signin_e2e.js <pasclaw-binary> */
"use strict";
const fs = require("fs");
const os = require("os");
const path = require("path");
const net = require("net");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_mcp_signin_e2e needs Playwright"); process.exit(0); }

const BIN = path.resolve(process.argv[2] || "build/pasclaw");
const SHOTS = process.env.SHOTS || "";
const fail = m => { console.log("FAIL: " + m); cleanup(); process.exit(1); };
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 40000) {
  const end = Date.now() + ms;
  while (Date.now() < end) { try { if (await fn()) return; } catch {} await sleep(250); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(res => { const s = net.createServer(); s.listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => res(p)); }); });
}

const kids = [];
let home = "";
function cleanup() {
  for (const k of kids) { try { k.kill(); } catch {} }
  if (home && !process.env.KEEP_HOME) fs.rmSync(home, { recursive: true, force: true });
}

async function main() {
  home = fs.mkdtempSync(path.join(os.tmpdir(), "webui-mcp-signin-"));
  const portFile = path.join(home, "fake.port");
  const fake = spawn("python3", ["-I", path.join(__dirname, "mcp_signin_e2e.py"), "--fake", portFile], { stdio: "ignore" });
  kids.push(fake);
  await until(() => fs.existsSync(portFile), "the fake");
  const FAKE = "http://127.0.0.1:" + fs.readFileSync(portFile, "utf8").trim();

  const gport = await freePort();
  const BASE = "http://127.0.0.1:" + gport;
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: FAKE, api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m",
    mcp_servers: [{ name: "arcade2", cmd: FAKE + "/mcp2", enabled: true, codemode: false }],
  }));
  const gw = spawn(BIN, ["gateway", "--port", String(gport), "--addr", "127.0.0.1"], {
    cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_GATEWAY_TOKEN: "", NO_COLOR: "1" }),
    stdio: ["ignore", fs.openSync(path.join(home, "gateway.log"), "w"), fs.openSync(path.join(home, "gateway.log"), "a")],
  });
  kids.push(gw);
  const get = async p => { const r = await fetch(BASE + p); return r.ok ? r.json() : null; };
  const srv = async n => (((await get("/v1/mcp")) || {}).servers || []).find(s => s.name === n) || {};
  await until(async () => (await srv("arcade2")).needs_auth === true, "arcade2 to want a sign-in");

  const browser = await chromium.launch();
  const ctx = await browser.newContext({ viewport: { width: 1280, height: 900 }, deviceScaleFactor: SHOTS ? 2 : 1 });
  const page = await ctx.newPage();
  const errors = [];
  page.on("pageerror", e => errors.push(String(e)));
  const shot = async (p, name) => { if (SHOTS) await p.screenshot({ path: path.join(SHOTS, name) }); };
  /* the login tab: wait for it to land on the loopback redirect */
  const loginRoundTrip = async (click, what) => {
    const popup = ctx.waitForEvent("page", { timeout: 30000 });
    await click();
    const tab = await popup;
    await until(async () => /^http:\/\/127\.0\.0\.1:\d+\/cb\?/.test(tab.url()), what + ": the login tab coming back to the gateway");
    await until(async () => /authorization received/i.test(await tab.textContent("body")), what + ": the redirect page");
    await tab.close();
  };

  try {
    /* 1. the waiting server's card */
    await page.goto(BASE + "/#mcp");
    const row = n => page.locator(`#mcp-list .mcp-srv[data-name="${n}"]`);
    await until(() => row("arcade2").isVisible(), "the arcade2 card");
    const pill = (await row("arcade2").locator(".mcp-state").textContent()).trim();
    if (pill !== "Needs sign-in") fail("a server waiting for a sign-in shows " + JSON.stringify(pill));
    if (!(await row("arcade2").locator(".mcp-auth button[data-mcp-signin]").isVisible())) fail("no Sign in button on the card");
    if (await row("arcade2").locator(".mcp-err").count()) fail("the sign-in is shown as an error");
    await shot(page, "mcp-signin-card.png");
    console.log("  ok: a server waiting for a sign-in shows Needs sign-in and a Sign in button");

    /* 1b. a sign-in link that is not a web address is never followed: the
       tab opened in the click is on this page's origin until it navigates,
       so a "javascript:" one would run here (the gateway refuses them; the
       page checks again). */
    const evil = "javascript:opener.document.title='PWNED'//";
    const hostile = async (p, click) => {
      await p.route("**/v1/mcp/auth", route => route.request().method() === "POST"
        ? route.fulfill({ status: 200, contentType: "application/json",
                          body: JSON.stringify({ name: "arcade2", state: "pending", authorize_url: evil }) })
        : route.continue());
      const before = await p.title();
      await click();
      await sleep(1500);
      if ((await p.title()) !== before) fail("a javascript: sign-in link ran in the page");
      await p.unroute("**/v1/mcp/auth");
    };
    await hostile(page, () => row("arcade2").locator(".mcp-auth button[data-mcp-signin]").click());
    if (!/not a web address/.test(await page.textContent("#mcp-flash")))
      fail("the MCP tab did not say why the sign-in was refused: " + await page.textContent("#mcp-flash"));
    console.log("  ok: the MCP tab refuses a sign-in link that is not a web address");

    /* 2. Add server: the click opens the tab, the tab signs in */
    await page.click("#mcp-add");
    await until(() => page.isVisible("#mcp-panel #mcp-form"), "the add panel");
    await page.locator('#mcp-form label', { has: page.locator('input[type=radio][value=url]') }).click();
    await page.fill("#mcp-f-name", "arcade");
    await page.fill("#mcp-f-cmd", FAKE + "/mcp");
    await loginRoundTrip(() => page.click("#mcp-save"), "Add server");
    await until(async () => (await srv("arcade")).state === "ready", "arcade to connect after the sign-in");
    await until(async () => (await row("arcade").locator(".mcp-state").textContent()).trim() === "Ready", "arcade's card to say Ready", 20000);
    const tools = JSON.stringify(await get("/v1/mcp/tools"));
    if (!tools.includes("arcade__make_game")) fail("arcade's tool was not registered: " + tools.slice(0, 300));
    if (!fs.existsSync(path.join(home, "oauth", "arcade.json"))) fail("no token stored for arcade");
    await shot(page, "mcp-signin-added.png");
    console.log("  ok: Add server opens the login page in a new tab; signed in, the server is Ready with its tool");

    /* 3. the web desktop: Needs you lists arcade2, and signs in */
    const desk = await ctx.newPage();
    desk.on("pageerror", e => errors.push(String(e)));
    await desk.goto(BASE + "/desktop");
    await until(() => desk.isVisible("#tb-needs"), "the Needs you button");
    await desk.click("#tb-needs");
    const signBtn = desk.locator('.win button.btn', { hasText: "Sign in" });
    await until(() => signBtn.first().isVisible(), "Sign in in Needs you");
    const text = await desk.locator(".win", { hasText: "Sign in to MCP servers" }).first().textContent();
    if (!/arcade2 needs you to sign in/.test(text)) fail("Needs you does not name arcade2: " + text.slice(0, 300));
    await shot(desk, "desktop-needs-signin.png");
    desk.on("dialog", d => d.dismiss().catch(() => {}));
    await hostile(desk, () => signBtn.first().click());
    console.log("  ok: the desktop's Needs you refuses a sign-in link that is not a web address");
    await until(() => signBtn.first().isEnabled(), "Sign in to be enabled again");
    await loginRoundTrip(() => signBtn.first().click(), "Needs you");
    await until(async () => (await srv("arcade2")).state === "ready", "arcade2 to connect after the sign-in");
    await until(async () => !(((await get("/v1/needs-you")) || {}).sign_ins || []).length, "Needs you to be empty");
    console.log("  ok: the desktop's Needs you lists the server and its Sign in signs in");

    if (errors.length) fail("page errors: " + errors.join(" | "));
  } finally {
    await browser.close();
  }
  cleanup();
  console.log("webui_mcp_signin_e2e: OK");
}

main().catch(e => fail(e && e.stack || String(e)));
