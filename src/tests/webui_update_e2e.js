#!/usr/bin/env node
/* Updating PasClaw from the web UI, against the real gateway, on Linux.

   A fake GitHub API (PASCLAW_UPDATE_API) lists a release, v99.0.0, whose
   Linux tarball holds this very binary with a marker appended (an ELF runs
   with trailing bytes), so the restart can be seen to run the new file.
   Through headless Chromium, on a copy of the binary:

     - Settings shows "PasClaw v99.0.0 is out" by itself, with What's new
       and Update now;
     - Update now (confirmed) installs it: the binary on disk is the
       release's, and the banner offers Restart now;
     - Restart now restarts the gateway in the same process, running the
       new binary, and the page reloads once it answers;
     - in a container (PASCLAW_IN_CONTAINER=1) the banner names the
       image instead of offering Update now;
     - "Check for updates" with nothing newer says the version is up to
       date.

   SHOTS=<dir> saves screenshots.
   Needs node with Playwright and a Chromium; skips without them.
   usage: node webui_update_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const zlib = require("zlib");
const crypto = require("crypto");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_update_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
const arch = { x64: "x86_64", arm64: "aarch64" }[process.arch];
if (process.platform !== "linux" || !arch) { console.log("  skip: webui_update_e2e is Linux x86_64/aarch64 only"); process.exit(0); }

let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 20000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(150); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

/* A ustar tarball with one file, gzipped. */
function tarGz(name, data) {
  const h = Buffer.alloc(512);
  h.write(name, 0, 100);
  h.write("0000755\0", 100); h.write("0000000\0", 108); h.write("0000000\0", 116);
  h.write(data.length.toString(8).padStart(11, "0") + "\0", 124);
  h.write("00000000000\0", 136);
  h.write("        ", 148);
  h.write("0", 156);
  h.write("ustar\0", 257); h.write("00", 263);
  let sum = 0; for (const b of h) sum += b;
  h.write(sum.toString(8).padStart(6, "0") + "\0 ", 148);
  const pad = Buffer.alloc((512 - data.length % 512) % 512);
  return zlib.gzipSync(Buffer.concat([h, data, pad, Buffer.alloc(1024)]));
}

const MARKER = Buffer.from("\n#pasclaw-webui-update-e2e-v99\n");
let release = null, files = {};
async function startGitHub() {
  const port = await freePort();
  const base = `http://127.0.0.1:${port}`;
  const srv = http.createServer((req, res) => {
    if (req.url === "/repos/FMXExpress/PasClaw/releases/latest") {
      res.writeHead(200, { "content-type": "application/json" }); return res.end(JSON.stringify(release));
    }
    const f = files[req.url.slice(4)];
    if (req.url.startsWith("/dl/") && f) { res.writeHead(200, { "content-type": "application/octet-stream" }); return res.end(f); }
    res.writeHead(404); res.end();
  });
  await new Promise(r => srv.listen(port, "127.0.0.1", r));
  const newBin = Buffer.concat([fs.readFileSync(binary), MARKER]);
  const name = `pasclaw-99.0.0-linux-${arch}.tar.gz`;
  const tgz = tarGz(`pasclaw-99.0.0-linux-${arch}/pasclaw`, newBin);
  files = { [name]: tgz };
  release = { tag_name: "v99.0.0", html_url: "https://example.invalid/releases/v99.0.0",
              assets: [{ name, size: tgz.length, browser_download_url: base + "/dl/" + name,
                         digest: "sha256:" + crypto.createHash("sha256").update(tgz).digest("hex") }] };
  return { srv, base, newBin };
}

async function startGateway(api, tag, extraEnv) {
  const port = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-update-" + tag + "-"));
  fs.mkdirSync(path.join(home, "bin")); fs.mkdirSync(path.join(home, "tmp"));
  const exe = path.join(home, "bin", "pasclaw");
  fs.copyFileSync(binary, exe); fs.chmodSync(exe, 0o755);
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "f", kind: "openai", api_base: "http://127.0.0.1:9/v1", api_key: "k", model: "m" }],
    default_provider: "f", default_model: "m", gateway: { port, bind_addr: "127.0.0.1" },
    onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" } }));
  const env = Object.assign({}, process.env, { PASCLAW_HOME: home, HOME: home, TMPDIR: path.join(home, "tmp"),
                                               PASCLAW_UPDATE_API: api, PASCLAW_PROFILE: "" }, extraEnv);
  for (const k of ["HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy", "ALL_PROXY", "NO_PROXY", "no_proxy", "PASCLAW_GATEWAY_TOKEN", "PASCLAW_IN_CONTAINER"])
    if (!(k in (extraEnv || {}))) delete env[k];
  const proc = spawn(exe, ["gateway", "--port", String(port), "--addr", "127.0.0.1", "--no-mcp"],
                     { cwd: home, env, stdio: ["ignore", "pipe", "pipe"] });
  proc.stdout.on("data", d => gwLog += d); proc.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${port}`;
  await until(async () => (await fetch(base + "/v1/health")).status === 200, "the " + tag + " gateway");
  return { base, home, exe, proc };
}

(async () => {
  const gh = await startGitHub();
  const A = await startGateway(gh.base, "host", {});
  const B = await startGateway(gh.base, "container", { PASCLAW_IN_CONTAINER: "1" });
  const browser = await chromium.launch();
  const page = await (await browser.newContext({ viewport: { width: 1280, height: 900 } })).newPage();
  page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
  page.on("dialog", d => d.accept());
  const shots = process.env.SHOTS || "";
  if (shots) fs.mkdirSync(shots, { recursive: true });
  const shot = async name => { if (shots) await page.screenshot({ path: path.join(shots, name) }); };
  const banner = () => page.textContent("#set-update");

  try {
    await page.goto(A.base + "/#settings");
    await until(async () => /PasClaw v99\.0\.0 is out/.test(await banner()), "the update banner");
    if (!(await page.isVisible("#update-install"))) fail("no Update now: " + await banner());
    if ((await page.getAttribute("#set-update a", "href")) !== release.html_url) fail("What's new does not link the release");
    await shot("1-available.png");
    ok("Settings says v99.0.0 is out by itself, with What's new and Update now");

    const pid = A.proc.pid;
    await page.click("#update-install");
    await until(async () => /Installed PasClaw v99\.0\.0/.test(await banner()), "the install");
    if (!fs.readFileSync(A.exe).equals(gh.newBin)) fail("the binary on disk is not the release's");
    if (!(await page.isVisible("#update-restart"))) fail("no Restart now: " + await banner());
    await shot("2-installed.png");
    ok("Update now: the release's binary is on disk, and Restart now is offered");

    const nav = page.waitForNavigation({ timeout: 60000 });
    await page.click("#update-restart");
    await nav;
    await until(() => (gwLog.match(/Gateway up\./g) || []).length >= 3, "the gateway up again");
    if (A.proc.exitCode !== null) fail("the gateway exited (code " + A.proc.exitCode + ")");
    const exe = fs.readFileSync("/proc/" + pid + "/exe");
    if (!exe.subarray(exe.length - MARKER.length).equals(MARKER)) fail("the process does not run the new binary");
    await until(async () => (await fetch(A.base + "/v1/health")).status === 200, "the restarted gateway");
    ok("Restart now: the same process (pid " + pid + ") runs the new binary, and the page reloaded");

    await page.goto(B.base + "/#settings");
    await until(async () => /PasClaw v99\.0\.0 is out/.test(await banner()), "the banner in a container");
    if (await page.isVisible("#update-install")) fail("Update now is offered in a container");
    if (!/container/.test(await banner()) || !/docker pull fmxexpress\/pasclaw/.test(await banner())) fail("the container banner: " + await banner());
    await shot("3-container.png");
    ok("in a container: the banner names the image to pull, no Update now");

    release.tag_name = "v0.0.1";
    await page.goto(B.base + "/?again=1#settings");   // a new load: the same URL with a hash would not reload
    await page.waitForSelector("#update-check");
    await sleep(800);
    if (await page.isVisible("#set-update")) fail("a banner with nothing newer: " + await banner());
    await page.click("#update-check");
    await until(async () => /is up to date/.test(await banner()), "Check for updates saying up to date");
    ok("nothing newer: no banner by itself; Check for updates says it is up to date");
  } catch (e) {
    if (!failures) { console.log("FAIL: " + e.message); failures++; }
  } finally {
    await browser.close();
    for (const g of [A, B]) { try { process.kill(g.proc.pid, "SIGTERM"); } catch {} }
    gh.srv.close();
    if (failures) console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-30).join("\n"));
    for (const g of [A, B]) fs.rmSync(g.home, { recursive: true, force: true });
  }
  if (failures) { console.log(failures + " failure(s)"); process.exit(1); }
  console.log("webui update e2e: OK");
  process.exit(0);
})();
