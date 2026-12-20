#!/usr/bin/env node
/* The web UI's setup wizard, against the real gateway.

   A fake OpenAI-compatible server (its /v1/models lists two models) stands
   in for a local vLLM, and a fake pasclaw.dev directory
   (PASCLAW_MCP_HUB_URL) lists MCP servers. Through headless Chromium:

   First boot -- a gateway with no provider; config.json holds a server
   whose env is a ${VAR} marker for a secret set in the gateway's
   environment:
     - the wizard opens by itself, its steps listed;
     - Provider: vLLM shows the URL field, not a key; an empty URL is
       refused and nothing is saved; saved, config.json has the provider as
       the default;
     - Model: the list is the server's own; the main model and a smaller
       one of the same provider, for simple turns and rate limits, land in
       default_model, the router and the fallbacks;
     - Profile: Stock first, Recommended and picked; low-token lists what it
       sets; Customize adds a step and taking it back removes it; saved;
     - MCP: the directory's servers; two picked are added to mcp_servers
       (a key as a ${VAR} marker), and the summary says how they read it;
     - Memory: search and reranking saved through the memory route, which
       writes neither the profile's values nor the secret's value into
       config.json (the marker stays); a fact setting; a document uploaded
       to the knowledge base;
     - Safety: the Docker image only with Docker, the interval only with
       the heartbeat; saved;
     - Done: what was saved, and what waits for a restart; Start chatting
       closes it.

   Again, on a gateway that has a provider -- it does not open by itself;
   Settings › Run setup opens it on the saved provider; Skip saves nothing;
   with config.json setting a value low-token sets its own way, the profile
   step starts on Customize, says so for low-token, and clears it when
   saved; Escape closes it. Then /onboard: Customize takes the profile out
   and saves a setting of its own; Back to the profile, security; under
   it the safety step shows restrict-to-workspace on (the profile's), and
   turning it off is reported as kept by the profile, with no sandbox block
   written.

   SHOTS=<dir> saves screenshots of each step.

   Needs node with Playwright and a Chromium; skips without them.
   usage: node webui_onboard_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_onboard_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
const FAKE_MCP = path.join(__dirname, "fake_mcp_server.py");
const PY = process.env.PYTHON || "python3";
const SECRET = "s3cret-onboard-value-41";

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

/* The model server: GET .../models lists two. */
let modelBase = "";
async function startModels() {
  const port = await freePort();
  const srv = http.createServer((req, res) => {
    if (/\/models$/.test(new URL(req.url, "http://x").pathname)) {
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify({ object: "list", data: [{ id: "big-model", object: "model" }, { id: "small-model", object: "model" }] }));
    }
    res.writeHead(404); res.end();
  });
  await new Promise(r => srv.listen(port, "127.0.0.1", r));
  modelBase = `http://127.0.0.1:${port}/v1`;
  return srv;
}

/* A fake pasclaw.dev directory. */
const HUB = {
  "fake-stdio": { slug: "fake-stdio", displayName: "Fake stdio server", summary: "The scripted fake server, started as a command.",
                  transport: "stdio", command: PY, args: [FAKE_MCP, "--era", "modern"], envSchema: [] },
  tokened: { slug: "tokened", displayName: "Tokened", summary: "Wants a key.", transport: "http",
             endpointUrl: "http://127.0.0.1:9/mcp", envSchema: [{ name: "TOKENED_KEY", required: true }] },
  pulado: { slug: "pulado", displayName: "Pulado Arcade Studio", summary: "Build games.", transport: "http",
            endpointUrl: "https://www.pulado.example/mcp", envSchema: [] } };
let hubBase = "";
async function startHub() {
  const port = await freePort();
  const srv = http.createServer((req, res) => {
    const u = new URL(req.url, "http://x");
    const send = (code, o) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(o)); };
    if (u.pathname === "/api/public/v1/mcp")
      return send(200, { results: Object.values(HUB).map(e => ({ slug: e.slug, displayName: e.displayName, summary: e.summary, transport: e.transport })) });
    const m = /^\/api\/public\/v1\/mcp\/([^/]+)$/.exec(u.pathname);
    if (m && HUB[m[1]]) return send(200, HUB[m[1]]);
    send(404, { error: "not found" });
  });
  await new Promise(r => srv.listen(port, "127.0.0.1", r));
  hubBase = `http://127.0.0.1:${port}/api/public/v1`;
  return srv;
}

/* A fake Replicate: the speech prediction answers at once with a file it
   serves (a short silent WAV, so the browser can really play it). */
const RKEY = "r8_onboardkey_x3";
const ttsHits = [];
let ttsBase = "";
function silentWav() {
  const n = 800, b = Buffer.alloc(44 + n);
  b.write("RIFF", 0); b.writeUInt32LE(36 + n, 4); b.write("WAVEfmt ", 8); b.writeUInt32LE(16, 16);
  b.writeUInt16LE(1, 20); b.writeUInt16LE(1, 22); b.writeUInt32LE(8000, 24); b.writeUInt32LE(8000, 28);
  b.writeUInt16LE(1, 32); b.writeUInt16LE(8, 34); b.write("data", 36); b.writeUInt32LE(n, 40); b.fill(128, 44);
  return b;
}
async function startReplicate() {
  const port = await freePort();
  const srv = http.createServer((req, res) => {
    let body = "";
    req.on("data", d => body += d);
    req.on("end", () => {
      if (req.method === "POST" && /\/predictions$/.test(req.url)) {
        ttsHits.push({ auth: req.headers.authorization || "", input: (JSON.parse(body || "{}").input) || {} });
        res.writeHead(201, { "content-type": "application/json" });
        return res.end(JSON.stringify({ id: "p", status: "succeeded", output: ttsBase + "/out.wav" }));
      }
      if (req.url === "/out.wav") { res.writeHead(200, { "content-type": "audio/wav" }); return res.end(silentWav()); }
      res.writeHead(404); res.end();
    });
  });
  await new Promise(r => srv.listen(port, "127.0.0.1", r));
  ttsBase = `http://127.0.0.1:${port}`;
  return srv;
}

async function startGateway(cfg, tag) {
  const port = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-onboard-" + tag + "-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify(Object.assign({ gateway: { port, bind_addr: "127.0.0.1" } }, cfg)));
  const proc = spawn(binary, ["gateway", "--port", String(port), "--addr", "127.0.0.1"],
                     { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_MCP_HUB_URL: hubBase, OB_SECRET: SECRET, PASCLAW_PROFILE: "",
                                                             REPLICATE_API_BASE: ttsBase, REPLICATE_API_TOKEN: "" }),
                       stdio: ["ignore", "pipe", "pipe"] });
  proc.stdout.on("data", d => gwLog += d); proc.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${port}`;
  await until(async () => (await fetch(base + "/v1/health")).status < 500, "the " + tag + " gateway");
  return { base, home, proc };
}

(async () => {
  const modelSrv = await startModels(), hubSrv = await startHub(), ttsSrv = await startReplicate();
  const A = await startGateway({ providers: [], default_provider: "", default_model: "",
    mcp_servers: [{ name: "keep", cmd: "/bin/false", args: "", env: "TOKEN=${OB_SECRET}", enabled: false }] }, "first");
  const B = await startGateway({ providers: [{ name: "vllm", kind: "vllm", api_base: modelBase, api_key: "", model: "big-model" }],
    default_provider: "vllm", default_model: "big-model", tool_output_cap: 1000, condense_reversible: true }, "again");
  /* C: never a provider, but set up already (by the CLI); D: a fresh one, for the web desktop. */
  const C = await startGateway({ providers: [], default_provider: "", default_model: "",
    onboarding: { done_at: "2026-12-01T09:00:00Z", by: "cli" } }, "done");
  const D = await startGateway({ providers: [], default_provider: "", default_model: "" }, "desktop");
  const raw = g => fs.readFileSync(path.join(g.home, "config.json"), "utf8");
  const disk = g => JSON.parse(raw(g));

  const browser = await chromium.launch();
  const page = await (await browser.newContext({ viewport: { width: 1280, height: 900 } })).newPage();
  page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
  const shots = process.env.SHOTS || "";
  if (shots) fs.mkdirSync(shots, { recursive: true });
  const shot = async name => { if (shots) await page.screenshot({ path: path.join(shots, name) }); };
  const heading = () => page.textContent("#ob-step-h");
  const pills = () => page.$$eval("#ob-steps li", ls => ls.map(l => l.textContent));
  const err = () => page.textContent("#onboard-err");
  const atStep = async t => {
    const t0 = Date.now();
    while (Date.now() - t0 < 15000) { if ((await heading()) === t) return; await sleep(100); }
    fail("the step " + JSON.stringify(t) + ": at " + JSON.stringify(await heading()) + ", error " + JSON.stringify(await err()));
  };
  const next = () => page.click("#onboard-next");

  try {
    /* ---- first boot: it opens by itself ---- */
    await page.goto(A.base + "/");
    await until(() => page.isVisible("#onboard-overlay"), "the wizard on a gateway with no provider");
    await atStep("Pick a provider");
    const p0 = await pills();
    if (JSON.stringify(p0) !== JSON.stringify(["Provider", "Model", "Profile", "MCP", "Memory", "Voice", "Safety", "Done"])) fail("steps: " + JSON.stringify(p0));
    ok("no usable provider: the wizard opens by itself, steps " + p0.join(" › "));

    /* ---- provider ---- */
    await page.selectOption("#ob-provider", "vllm");
    if (!(await page.isVisible("#ob-base")) || await page.isVisible("#ob-key")) fail("vLLM: the URL field, not the key");
    await page.fill("#ob-base", "");
    await next();
    await until(async () => /API base URL is required/.test(await err()), "the empty URL refused");
    if ((disk(A).providers || []).length) fail("an empty URL was saved");
    await page.fill("#ob-base", modelBase);
    await shot("1-provider.png");
    await next();
    await atStep("Pick a model");
    let c = disk(A);
    const prov = (c.providers || []).find(p => p.name === "vllm");
    if (!prov || prov.kind !== "vllm" || prov.api_base !== modelBase || c.default_provider !== "vllm") fail("provider saved: " + JSON.stringify(c.providers) + " " + c.default_provider);
    ok("Provider: an empty URL is refused; vLLM with its URL saved as the default provider");

    /* ---- model ---- */
    await until(async () => (await page.$$eval("#ob-model-pick option", os => os.map(o => o.value))).includes("small-model"), "the server's models");
    const opts = await page.$$eval("#ob-model-pick option", os => os.map(o => o.textContent));
    if (!opts.includes("big-model") || !/2 models/.test(await page.textContent("#ob-model-note"))) fail("the list: " + JSON.stringify(opts));
    await page.selectOption("#ob-model-pick", "big-model");
    await page.selectOption("#ob2-provider", "vllm");
    if (await page.isVisible("#ob2-base")) fail("the same provider's second model asks for its URL again");
    /* The same provider's second model is picked from its list, as the
       main one is -- a smaller tier picked already -- not typed. */
    if (!(await page.isVisible("#ob2-model-pick")) || await page.isVisible("#ob2-model")) fail("the second model is not a list");
    const opts2 = await page.$$eval("#ob2-model-pick option", os => os.map(o => o.value));
    if (!opts2.includes("big-model") || !opts2.includes("small-model")) fail("the second model's list: " + JSON.stringify(opts2));
    if ((await page.inputValue("#ob2-model-pick")) !== "small-model") fail("the smaller tier is not picked: " + await page.inputValue("#ob2-model-pick"));
    await page.selectOption("#ob2-model-pick", { label: "Another model…" });
    if (!(await page.isVisible("#ob2-model"))) fail("Another model… shows no field to type it");
    await page.selectOption("#ob2-model-pick", "small-model");
    if (await page.isVisible("#ob2-model")) fail("picking from the list again leaves the typed field");
    /* Which model is picked first: a smaller tier of the same family. */
    const guess = (list, main) => page.evaluate(([l, m]) => obGuessSmall(l.map(id => ({ id })), m), [list, main]);
    const gem = ["gemini-3.5-pro", "gemini-3.5-flash", "gemini-3.5-flash-lite"];
    if ((await guess(gem, "gemini-3.5-flash")) !== "gemini-3.5-flash-lite") fail("Gemini, main flash: " + await guess(gem, "gemini-3.5-flash"));
    if ((await guess(gem, "gemini-3.5-pro")) !== "gemini-3.5-flash-lite") fail("Gemini, main pro: " + await guess(gem, "gemini-3.5-pro"));
    if ((await guess(["claude-opus-5-5", "claude-haiku-5-5", "claude-sonnet-5-5"], "claude-opus-5-5")) !== "claude-haiku-5-5") fail("Anthropic: haiku");
    if ((await guess(["gpt-5", "gpt-5-mini", "gpt-5-nano"], "gpt-5")) !== "gpt-5-mini") fail("OpenAI: mini first");
    if ((await guess(["MiniMax-M2", "gpt-5", "gpt-5-mini"], "gpt-5")) !== "gpt-5-mini") fail("MiniMax is not a mini: " + await guess(["MiniMax-M2", "gpt-5", "gpt-5-mini"], "gpt-5"));
    if ((await guess(["only-model"], "only-model")) !== "") fail("a list of one: nothing else to pick");
    await page.check("#ob2-fallback");
    await shot("2-model.png");
    await next();
    await atStep("Pick a profile");
    c = disk(A);
    if (c.default_model !== "big-model" || c.providers.find(p => p.name === "vllm").model !== "big-model") fail("the model: " + c.default_model);
    if (!c.auto_router || c.auto_router.easy_provider !== "vllm" || c.auto_router.easy_model !== "small-model") fail("the router: " + JSON.stringify(c.auto_router));
    if (JSON.stringify(c.fallbacks) !== '["vllm"]' || JSON.stringify(c.fallback_models) !== '["small-model"]') fail("the fallbacks: " + JSON.stringify([c.fallbacks, c.fallback_models]));
    ok("Model: the server's own list for both; big-model the default, small-model (picked already, from the list) for simple turns and rate limits");

    /* ---- profile ---- */
    await until(async () => (await page.locator("#ob-profiles .ob-prof").count()) > 2, "the profile cards");
    const first = await page.textContent("#ob-profiles .ob-prof:first-child");
    if (!/^stock/.test(first) || !/Recommended/.test(first)) fail("the first card: " + first);
    if ((await page.$eval('input[name="ob-prof"]:checked', r => r.value)) !== "stock") fail("Stock is not the pick");
    await page.check('input[name="ob-prof"][value=""]');
    if (!(await pills()).includes("Settings")) fail("Customize adds no step");
    await page.check('input[name="ob-prof"][value="low-token"]');
    if ((await pills()).includes("Settings")) fail("a profile keeps the Customize step");
    if (!/What low-token sets/.test(await page.textContent("#ob-prof-more")) || !/tool_output_cap/.test(await page.textContent("#ob-prof-more")))
      fail("what low-token sets: " + await page.textContent("#ob-prof-more"));
    await shot("3-profile.png");
    await next();
    await atStep("Add MCP servers");
    if (disk(A).profile !== "low-token") fail("profile: " + disk(A).profile);
    ok("Profile: Stock first, Recommended and picked; Customize adds a step; low-token lists what it sets and is saved");

    /* ---- MCP ---- */
    await until(async () => (await page.locator("#ob-mcp .ob-mcp-row").count()) === 3, "the directory's three servers");
    if (!/3 servers from 127\.0\.0\.1/.test(await page.textContent("#ob-mcp-src"))) fail("where they came from: " + await page.textContent("#ob-mcp-src"));
    await page.check('#ob-mcp input[value="fake-stdio"]');
    await page.check('#ob-mcp input[value="tokened"]');
    await shot("4-mcp.png");
    await next();
    await atStep("Memory and knowledge");
    c = disk(A);
    const fs1 = c.mcp_servers.find(s => s.name === "fake-stdio"), tk = c.mcp_servers.find(s => s.name === "tokened");
    if (!fs1 || fs1.cmd !== PY || !tk || !/\$\{TOKENED_KEY\}/.test(tk.env || "")) fail("mcp_servers: " + JSON.stringify(c.mcp_servers));
    if (!c.mcp_servers.find(s => s.name === "keep")) fail("the server already there was lost");
    ok("MCP: two directory servers added, the key as ${TOKENED_KEY}; the one there kept");

    /* ---- memory ---- */
    if (!(await page.isChecked("#ob-mem-vector"))) fail("search starts off");
    if ((await page.inputValue("#ob-mem-backend")) !== "local") fail("self-hosted: reranking suggested " + await page.inputValue("#ob-mem-backend"));
    await page.uncheck("#ob-mem-vector");               // no downloads in a test
    await page.selectOption("#ob-mem-backend", "off");
    await page.check('[data-path="memory_distill_enabled"]');
    const doc = path.join(A.home, "notes-for-kb.md");
    fs.writeFileSync(doc, "# Notes\n\nThe wizard uploaded this.\n");
    await page.setInputFiles("#ob-kb-files", doc);
    await shot("5-memory.png");
    await next();
    await atStep("Reading aloud");
    const text = raw(A);
    c = JSON.parse(text);
    if (c.vector_search_enabled !== false || c.memory_distill_enabled !== true) fail("memory: " + JSON.stringify([c.vector_search_enabled, c.memory_distill_enabled]));
    if (c.profile !== "low-token") fail("the memory save lost the profile");
    if ("tool_output_cap" in c || "condense_reversible" in c) fail("the memory save wrote low-token's values into config.json");
    if (text.includes(SECRET)) fail("the memory save wrote the secret's value into config.json");
    if (!text.includes("${OB_SECRET}")) fail("the memory save lost the ${OB_SECRET} marker");
    const kbFile = path.join(A.home, "workspace", "kb-files", "notes-for-kb.md");
    await until(() => fs.existsSync(kbFile), "the document in workspace/kb-files");
    ok("Memory: saved through the memory route with the profile left out and ${OB_SECRET} kept; a fact setting; a document indexed");

    /* ---- voice ---- */
    await until(async () => (await page.locator("#ob-tts-voice option").count()) > 3, "the voices");
    if ((await page.inputValue("#ob-tts-engine")) !== "auto") fail("the engine starts at " + await page.inputValue("#ob-tts-engine"));
    if (!/replicate\.com\/account\/api-tokens/.test(await page.textContent("#ob-tts-key-note"))) fail("no key: the note says " + await page.textContent("#ob-tts-key-note"));
    await page.selectOption("#ob-tts-engine", "off");
    if (await page.isVisible("#ob-tts-key") || await page.isVisible("#ob-tts-test")) fail("Off still shows the key and the test");
    await page.selectOption("#ob-tts-engine", "auto");
    await page.click("#ob-tts-test");
    /* no key and nothing else set up: Automatic speaks with the Darian voice built in */
    await until(async () => /^Playing/.test(await page.textContent("#ob-tts-note")), "the test without a key playing the built-in voice, at " + await page.textContent("#ob-tts-note"));
    if (ttsHits.length) fail("a test without a key called Replicate");
    await page.fill("#ob-tts-key", RKEY);
    await page.selectOption("#ob-tts-voice", "Calm_Woman");
    await page.click("#ob-tts-test");
    await until(async () => /^Playing/.test(await page.textContent("#ob-tts-note")), "the test voice playing, at " + await page.textContent("#ob-tts-note"));
    if (ttsHits.length !== 1 || ttsHits[0].auth !== "Bearer " + RKEY || ttsHits[0].input.voice_id !== "Calm_Woman")
      fail("what Replicate was asked: " + JSON.stringify(ttsHits.map(h => [h.auth.slice(0, 10), h.input.voice_id])));
    if ((await page.inputValue("#ob-tts-key")) !== "" || !/saved in config\.json/.test(await page.textContent("#ob-tts-key-note"))) fail("the key field after saving");
    if ((await page.content()).includes(RKEY)) fail("the page still holds the Replicate key");
    await shot("5b-voice.png");
    await next();
    await atStep("Safety and background work");
    c = disk(A);
    if (!c.tts || c.tts.replicate_api_key !== RKEY || c.tts.voice !== "Calm_Woman" || c.tts.engine !== "replicate") fail("a key saved on Automatic chooses Replicate, and Save keeps it -- tts in config.json: " + JSON.stringify(c.tts));
    if (c.profile !== "low-token" || !raw(A).includes("${OB_SECRET}")) fail("the voice save lost the profile or a ${VAR} marker");
    ok("Voice: Off hides the key; no key plays the built-in voice without a call; a key and a voice are saved and the test plays through Replicate");

    /* ---- safety ---- */
    const vis = p => page.isVisible(`#ob-safety .ob-row[data-for="${p}"]`);
    if (await vis("shell_backend_docker.image") || await vis("heartbeat.interval_mins")) fail("dependent rows show at first");
    await page.selectOption('[data-path="shell_backend"]', "docker");
    if (!(await vis("shell_backend_docker.image"))) fail("Docker: no image row");
    await page.selectOption('[data-path="shell_backend"]', "local");
    await page.check('[data-path="heartbeat.enabled"]');
    if (!(await vis("heartbeat.interval_mins"))) fail("heartbeat on: no interval row");
    await page.fill('[data-path="heartbeat.interval_mins"]', "45");
    await page.uncheck('[data-path="checkpoints_enabled"]');
    await shot("6-safety.png");
    await next();
    await atStep("You're set");
    c = disk(A);
    if (!c.heartbeat || c.heartbeat.enabled !== true || c.heartbeat.interval_mins !== 45 || c.checkpoints_enabled !== false) fail("safety: " + JSON.stringify([c.heartbeat, c.checkpoints_enabled]));
    if ("shell_backend" in c) fail("an unchanged shell_backend was written");
    ok("Safety: the Docker image only with Docker, the interval only with the heartbeat; saved");

    /* ---- done ---- */
    const sum = await page.$$eval("#ob-summary li", ls => ls.map(l => l.textContent));
    for (const k of ["Provider:", "Model:", "Profile:", "MCP servers:", "Memory:", "Knowledge base:", "Reading aloud:", "Safety:"])
      if (!sum.some(l => l.startsWith(k))) fail("the summary lacks " + k + " " + JSON.stringify(sum));
    if (!sum.some(l => /TOKENED_KEY where the gateway runs/.test(l))) fail("the summary does not say where the key comes from");
    if (!/next starts/.test(await page.textContent("#ob-restart-note"))) fail("no restart note");
    await until(async () => ((disk(A).onboarding || {}).by === "web") && await page.isVisible("#ob-shared-note"), "setup recorded as done by the web UI");
    await shot("7-done.png");
    await page.click("#onboard-next");
    await until(async () => !(await page.isVisible("#onboard-overlay")), "Start chatting closing it");
    ok("Done: " + sum.length + " lines saved, a restart note; Start chatting closes it");

    /* ---- again: a gateway with a provider ---- */
    await page.goto(B.base + "/#settings");
    await until(() => page.isVisible("#config-setup"), "Settings › Run setup");
    await sleep(800);
    if (await page.isVisible("#onboard-overlay")) fail("the wizard opened by itself with a usable provider");
    await page.click("#config-setup");
    await atStep("Pick a provider");
    if ((await page.inputValue("#ob-provider")) !== "vllm" || (await page.inputValue("#ob-base")) !== modelBase) fail("not on the saved provider");
    const before = raw(B);
    await page.click("#onboard-skip");
    await atStep("Pick a model");
    await until(async () => (await page.inputValue("#ob-model-pick")) === "big-model", "the saved model picked");
    await page.click("#onboard-skip");
    await atStep("Pick a profile");
    if (raw(B) !== before) fail("Skip saved something");
    await until(async () => (await page.locator("#ob-profiles .ob-prof").count()) > 2, "the profile cards");
    if ((await page.$eval('input[name="ob-prof"]:checked', r => r.value)) !== "") fail("config.json's own values: not on Customize");
    await page.check('input[name="ob-prof"][value="low-token"]');
    const more = await page.textContent("#ob-prof-more");
    if (!/config\.json: 1000/.test(more) || !(await page.isChecked("#ob-prof-reset"))) fail("the clash: " + more);
    await next();
    await atStep("Add MCP servers");
    c = disk(B);
    if (c.profile !== "low-token" || "tool_output_cap" in c || c.condense_reversible !== true) fail("profile with the clash cleared: " + JSON.stringify([c.profile, c.tool_output_cap, c.condense_reversible]));
    await page.keyboard.press("Escape");
    await until(async () => !(await page.isVisible("#onboard-overlay")), "Escape closing it");
    ok("With a provider: Run setup opens it on the saved one; Skip saves nothing; low-token clears config.json's own tool_output_cap; Escape closes");

    /* ---- /onboard: Customize, then back to security ---- */
    await page.goto(B.base + "/");
    await page.fill("#m", "/onboard");
    await page.press("#m", "Enter");
    await atStep("Pick a provider");
    await page.click("#onboard-skip");
    await atStep("Pick a model");
    await page.click("#onboard-skip");
    await atStep("Pick a profile");
    await until(async () => (await page.locator('input[name="ob-prof"]:checked').count()) === 1, "a pick");
    if ((await page.$eval('input[name="ob-prof"]:checked', r => r.value)) !== "low-token") fail("not on the saved profile");
    await page.check('input[name="ob-prof"][value=""]');
    await next();
    await atStep("Set each one");
    if ("profile" in disk(B)) fail("Customize kept the profile");
    if ((await page.inputValue('[data-path="tool_output_cap"]')) !== "24576") fail("tool_output_cap shows " + await page.inputValue('[data-path="tool_output_cap"]'));
    if (!(await page.isChecked('[data-path="condense_reversible"]'))) fail("config.json's condense_reversible not shown");
    await page.uncheck('[data-path="hashline_enabled"]');
    await shot("8-custom.png");
    await next();
    await atStep("Add MCP servers");
    if (disk(B).hashline_enabled !== false) fail("hashline_enabled not saved");
    await page.click("#ob-back");
    await atStep("Set each one");
    await page.click("#ob-back");
    await atStep("Pick a profile");
    await page.check('input[name="ob-prof"][value="security"]');
    await next();
    await atStep("Add MCP servers");
    if ((await pills()).includes("Settings")) fail("security keeps the Customize step");
    await page.click("#onboard-skip");
    await atStep("Memory and knowledge");
    await page.click("#onboard-skip");
    await atStep("Reading aloud");
    await page.click("#onboard-skip");
    await atStep("Safety and background work");
    const rw = '[data-path="sandbox.restrict_to_workspace"]';
    if (!(await page.isChecked(rw))) fail("security's restrict-to-workspace not shown on");
    await page.uncheck(rw);
    await next();
    await atStep("You're set");
    c = disk(B);
    if (c.profile !== "security" || c.hashline_enabled !== false || "sandbox" in c) fail("security: " + JSON.stringify([c.profile, c.hashline_enabled, c.sandbox]));
    const warn = await page.$$eval("#ob-summary li.ob-warn", ls => ls.map(l => l.textContent));
    if (!warn.some(w => /Restrict to the workspace stays on/.test(w))) fail("no word on the profile keeping it: " + JSON.stringify(warn));
    ok("/onboard: Customize takes the profile out and saves hashline off; security's restrict stays on, and says so; no sandbox block written");

    /* ---- a profile of the operator's own: a key, a model, reranking ---- */
    const PKEY = "sk-profile-secret-55", PTOK = "tok-profile-secret-66";
    fs.mkdirSync(path.join(B.home, "profiles"), { recursive: true });
    fs.writeFileSync(path.join(B.home, "profiles", "keyed.json"), JSON.stringify({
      _description: "Mine: a key, another model, reranking with the chat model.",
      providers: [{ name: "vllm", kind: "vllm", api_base: modelBase, api_key: PKEY, model: "other-model" }],
      gateway: { token: PTOK }, default_model: "other-model",
      rerank_search_enabled: true, rerank_backend: "llm", vector_search_enabled: false }));
    const profJSON = await (await fetch(B.base + "/v1/profiles")).text();
    if (profJSON.includes(PKEY) || profJSON.includes(PTOK)) fail("/v1/profiles gives a profile's secrets");
    if (!/"keyed"/.test(profJSON)) fail("the operator's profile is not listed");
    await page.goto(B.base + "/");
    await page.fill("#m", "/onboard");
    await page.press("#m", "Enter");
    await atStep("Pick a provider");
    await page.click("#onboard-skip");
    await atStep("Pick a model");
    await page.click("#onboard-skip");
    await atStep("Pick a profile");
    await until(async () => (await page.locator('input[name="ob-prof"][value="keyed"]').count()) === 1, "the keyed card");
    await page.check('input[name="ob-prof"][value="keyed"]');
    const keyedMore = await page.textContent("#ob-prof-more");
    if (await page.locator("#ob-prof-reset").count()) fail("the profile's model or providers offered to clear from config.json: " + keyedMore);
    if ((await page.content()).includes(PKEY)) fail("the page holds the profile's key");
    await next();
    await atStep("Add MCP servers");
    c = disk(B);
    if (c.profile !== "keyed" || c.default_model !== "big-model" || !(c.providers || []).some(p => p.name === "vllm")) fail("keyed: " + JSON.stringify([c.profile, c.default_model, c.providers]));
    await page.click("#onboard-skip");
    await atStep("Memory and knowledge");
    await until(async () => (await page.inputValue("#ob-mem-backend")) === "llm", "the profile's reranking shown, at " + await page.inputValue("#ob-mem-backend"));
    if (await page.isChecked("#ob-mem-vector")) fail("the profile's search off is shown on");
    const memBefore = disk(B);
    await next();
    await atStep("Reading aloud");
    await page.click("#onboard-skip");
    await atStep("Safety and background work");
    c = disk(B);
    if ("rerank_backend" in c || "rerank_search_enabled" in c) fail("the profile's reranking was written into config.json: " + JSON.stringify([c.rerank_search_enabled, c.rerank_backend]));
    if ("rerank_model" in c && !("rerank_model" in memBefore)) fail("a reranker model was written for a chat-model reranker");
    await page.keyboard.press("Escape");
    ok("an operator's profile: its key and token masked on /v1/profiles and off the page; its model and providers not offered to clear; its llm reranking shown and left to it");

    /* ---- setup done elsewhere: neither web client opens it by itself ---- */
    const onb = await (await fetch(C.base + "/v1/onboarding")).json();
    if (!onb.done || onb.by !== "cli" || onb.usable) fail("GET /v1/onboarding: " + JSON.stringify(onb));
    /* The chat list answers last, as it did when this flaked: drawing the
       chat clears the transcript, and a note written before that was gone. */
    await page.route("**/v1/sessions*", async r => { await sleep(800); await r.continue(); });
    await page.goto(C.base + "/");
    await until(async () => /No provider can be used yet/.test(await page.textContent("#log")), "the note on a set-up gateway with no provider");
    await sleep(1200);
    if (!/No provider can be used yet/.test(await page.textContent("#log"))) fail("the note was cleared by the chat drawn after it");
    await page.unroute("**/v1/sessions*");
    if (await page.isVisible("#onboard-overlay")) fail("the web UI opened setup though the CLI did it");
    await page.goto(C.base + "/desktop");
    await until(() => page.evaluate(() => typeof WINS !== "undefined" && document.querySelector("#taskbar") !== null), "the desktop");
    await sleep(1500);
    if (await page.evaluate(() => WINS.has("setup"))) fail("the web desktop opened setup though the CLI did it");
    ok("set up by the CLI, no provider: the web UI says so instead of opening setup, and the web desktop leaves it shut");

    /* ---- the web desktop: its Setup window is the web UI's wizard ---- */
    await page.goto(D.base + "/desktop");
    await until(() => page.evaluate(() => typeof WINS !== "undefined" && WINS.has("setup")), "the Setup window on a fresh gateway");
    const frameOf = () => page.frames().find(f => /\?setup=desktop/.test(f.url()));
    await until(() => !!frameOf(), "the setup page in the window");
    const fr = frameOf();
    const fStep = async t => until(async () => (await fr.textContent("#ob-step-h")) === t, "the desktop's setup at " + JSON.stringify(t));
    await fStep("Pick a provider");
    await fr.selectOption("#ob-provider", "vllm");
    await fr.fill("#ob-base", modelBase);
    await shot("9-desktop-setup.png");
    await fr.click("#onboard-next");
    await fStep("Pick a model");
    if ((disk(D).providers || [])[0]?.api_base !== modelBase) fail("the desktop's setup did not save the provider");
    for (const t of ["Pick a profile", "Add MCP servers", "Memory and knowledge", "Reading aloud", "Safety and background work", "You're set"]) {
      await fr.click("#onboard-skip");
      await fStep(t);
    }
    await until(() => (disk(D).onboarding || {}).by === "desktop", "setup recorded as done by the desktop");
    if (await fr.isVisible("#ob-settings")) fail("Open Settings shows inside the desktop");
    await fr.click("#onboard-next");
    await until(() => page.evaluate(() => !WINS.has("setup") && WINS.has("shell")), "Start chatting closing Setup and opening Ask");
    await page.click("#startbtn");
    await page.click('#menu .mi:has-text("Set up PasClaw")');
    await until(() => page.evaluate(() => WINS.has("setup")), "Setup from the menu");
    await until(() => !!frameOf(), "the setup page again");
    await until(async () => (await frameOf().textContent("#ob-step-h")) === "Pick a provider", "the menu's setup on its first step");
    await frameOf().press("#ob-provider", "Escape");
    await until(() => page.evaluate(() => !WINS.has("setup")), "Escape closing the Setup window");
    await page.reload();
    await until(() => page.evaluate(() => typeof WINS !== "undefined" && document.querySelector("#taskbar") !== null), "the desktop again");
    await sleep(1500);
    if (await page.evaluate(() => WINS.has("setup"))) fail("Setup opened again after it was done");
    ok("the web desktop: Setup opens on a fresh gateway with the web UI's wizard, saves, is recorded by the desktop, Start chatting opens Ask; the menu reopens it, Escape closes it, and it stays shut once done");

    /* ---- the wizard alone, top level (the FireMonkey desktop's web view):
       no page around it, so closing is a navigation the host watches ---- */
    await page.goto(D.base + "/?setup=fmx-desktop");
    await until(async () => (await page.textContent("#ob-step-h")) === "Pick a provider", "the wizard alone");
    if (await page.isVisible("#onboard-head")) fail("the hosted wizard shows its own header");
    await page.press("#ob-provider", "Escape");
    await until(() => /[?&]closed=close\b/.test(page.url()) && /setup=fmx-desktop/.test(page.url()), "Escape navigating to ...&closed=close, at " + page.url());
    await until(async () => (await page.textContent("#ob-step-h")) === "Setup is closed", "the closed page");
    if (await page.isVisible("#onboard-next")) fail("the closed page still has the wizard's buttons");
    await page.goto(D.base + "/?setup=fmx-desktop");
    await until(async () => (await page.textContent("#ob-step-h")) === "Pick a provider", "the wizard alone again");
    for (const t of ["Pick a model", "Pick a profile", "Add MCP servers", "Memory and knowledge", "Reading aloud", "Safety and background work", "You're set"]) {
      await page.click("#onboard-skip");
      await until(async () => (await page.textContent("#ob-step-h")) === t, "the hosted wizard at " + t);
    }
    if (!/setup=fmx-desktop$/.test(page.url())) fail("Done navigated away: " + page.url());
    await until(() => (disk(D).onboarding || {}).by === "fmx-desktop", "setup recorded by fmx-desktop");
    await page.click("#onboard-next");
    await until(() => /[?&]closed=chat\b/.test(page.url()), "Start chatting navigating to ...&closed=chat");
    ok("the wizard alone at top level: Escape and Start chatting navigate to ...&closed=close|chat, which says to close the window; Done stays and records by the host's name");

    if (failures) throw new Error(failures + " failure(s)");
    console.log("webui_onboard_e2e: OK");
  } catch (e) {
    if (!failures) console.log("FAIL: " + e.message);
    console.log("---- gateway log (tail) ----\n" + gwLog.split("\n").slice(-25).join("\n"));
    process.exitCode = 1;
  } finally {
    await browser.close();
    for (const g of [A, B, C, D]) { g.proc.kill(); fs.rmSync(g.home, { recursive: true, force: true }); }
    modelSrv.close();
    hubSrv.close();
    ttsSrv.close();
  }
})();
