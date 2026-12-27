#!/usr/bin/env node
/* The web UI's MCP tab Try: a tool called through the gateway's own
   /v1/mcp/rpc, its whole result drawn the way a chat's tool card draws one.

   A gateway started with --mcp-allow-write has one stdio MCP server
   (fake_mcp_rpc_blocks.py). Through headless Chromium, on the MCP tab:

     - each tool in the server's list has Try; Try opens the arguments
       (the schema's required fields) and Call;
     - Call on "blocks" draws text, the JSON text as a tree, the image
       inline (a data: picture), the embedded text resource's text, the
       resource link as a link, and structuredContent;
     - Call on "broken" (isError) is marked as the tool's error: the card
       reads as an error, flagged, isError in the tree, with the server's text;
     - Call on "big" (a 5 MB image) shows the route's note that it was
       left out, and the blocks around it;
     - arguments that are not a JSON object are refused before any call;

   and on a gateway started without it, Call is refused with what to do:
   the page names --mcp-allow-write.

   SHOTS=<dir> saves screenshots of the results.
   Needs node with Playwright and a Chromium; skips without them.
   usage: node webui_mcp_try_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: webui_mcp_try_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
const FAKE = path.join(__dirname, "fake_mcp_rpc_blocks.py");
const PY = process.env.PYTHON || "python3";

let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 20000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(100); }
  fail("timed out waiting for " + what);
}
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

async function startGateway(tag, extra) {
  const port = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-webui-mcp-try-" + tag + "-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    gateway: { port, bind_addr: "127.0.0.1" },
    providers: [{ name: "fake", kind: "openai", api_base: "http://127.0.0.1:9/v1", api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m", mcp_codemode_default: false, mcp_progressive_disclosure: false,
    mcp_servers: [{ name: "blk", cmd: PY, args: `-I "${FAKE}"`, enabled: true, codemode: false }] }));
  const proc = spawn(binary, ["gateway", "--port", String(port), "--addr", "127.0.0.1"].concat(extra),
                     { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home, PASCLAW_GATEWAY_TOKEN: "" }),
                       stdio: ["ignore", "pipe", "pipe"] });
  proc.stdout.on("data", d => gwLog += d); proc.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${port}`;
  await until(async () => {
    const j = await (await fetch(base + "/v1/mcp")).json();
    return (j.servers || []).some(s => s.name === "blk" && s.state === "ready");
  }, "the " + tag + " gateway's MCP server ready");
  return { base, home, proc };
}

(async () => {
  const A = await startGateway("write", ["--mcp-allow-write"]);
  const B = await startGateway("readonly", []);
  const browser = await chromium.launch();
  const page = await (await browser.newContext({ viewport: { width: 1280, height: 1000 } })).newPage();
  page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
  const shots = process.env.SHOTS || "";
  if (shots) fs.mkdirSync(shots, { recursive: true });
  const shot = async (name, loc) => { if (shots) await (loc || page).screenshot({ path: path.join(shots, name) }); };
  const tool = name => page.locator(`#mcp-list .mcp-tool-list li[data-tool="blk__${name}"]`);
  async function call(name, args) {
    const li = tool(name);
    if (!(await li.locator(".mcp-try").count())) await li.locator("[data-mcp-try]").click();
    if (args !== undefined) await li.locator(".mcp-try textarea").fill(args);
    await li.locator("[data-mcp-call]").click();
    await until(async () => !/Calling/.test(await li.locator(".mcp-try-state").textContent()) &&
                            (await li.locator(".mcp-try-state").textContent()) !== "", "the call on " + name);
    return li;
  }

  try {
    await page.goto(A.base + "/#mcp");
    await until(async () => (await page.locator('#mcp-list .mcp-srv[data-name="blk"] .mcp-tools > summary').count()) === 1, "blk's tool list");
    await page.locator('#mcp-list .mcp-srv[data-name="blk"] .mcp-tools > summary').click();
    const tries = await page.locator("#mcp-list .mcp-tool-list [data-mcp-try]").evaluateAll(bs => bs.map(b => b.dataset.mcpTry));
    if (JSON.stringify(tries) !== JSON.stringify(["blk__blocks", "blk__broken", "blk__big", "blk__rpcfail"])) fail("Try buttons: " + JSON.stringify(tries));
    await tool("blocks").locator("[data-mcp-try]").click();
    if ((await tool("blocks").locator(".mcp-try textarea").inputValue()).trim() !== "{}") fail("the arguments do not start as the schema's (no required fields)");
    ok("each tool has Try; Try opens its arguments and Call");

    /* arguments that are not an object: refused before any call */
    await tool("blocks").locator(".mcp-try textarea").fill("[1, 2]");
    await tool("blocks").locator("[data-mcp-call]").click();
    if (!/must be a JSON object/.test(await tool("blocks").locator(".mcp-try-state").textContent())) fail("bad arguments were not refused");
    if (await tool("blocks").locator(".mcp-try-out *").count()) fail("bad arguments drew a result");
    ok("arguments that are not a JSON object are refused before any call");

    /* every kind of block */
    let li = await call("blocks", '{"query": "cats"}');
    const out = li.locator(".mcp-try-out");
    if (!/^Done/.test(await li.locator(".mcp-try-state").textContent())) fail("blocks: " + await li.locator(".mcp-try-state").textContent());
    const text = await out.textContent();
    for (const want of ["Found 2 for cats", "query", "the notes", "file:///notes.txt", "https://example.com/item/1", "structuredContent", "first", "second", "audio/wav"])
      if (!text.includes(want)) fail(`blocks: the drawn result lacks ${JSON.stringify(want)}: ${text.slice(0, 600)}`);
    const src = await out.locator("img.tv-img").first().getAttribute("src");
    if (!/^data:image\/png;base64,iVBOR/.test(src || "")) fail("blocks: the image is not drawn inline: " + src);
    const nat = await out.locator("img.tv-img").first().evaluate(i => i.complete && i.naturalWidth);
    if (nat !== 1) fail("blocks: the image did not load: " + nat);
    if ((await out.locator('a.tv-u[href="https://example.com/item/1"]').count()) !== 1) fail("blocks: the resource link is not a link");
    if (await out.locator(".tool-card.err").count()) fail("blocks: a plain result is marked as an error");
    await out.locator("[data-tv-raw]").click();
    const raw = JSON.parse(await out.locator(".tv-raw").textContent());
    if (raw.content.length !== 7 || !raw.structuredContent) fail("blocks: Raw is not the whole result: " + JSON.stringify(raw).slice(0, 300));
    await out.locator("[data-tv-raw]").click();
    await shot("mcp-try-blocks.png", li);
    ok("blocks: text, the JSON text as a tree, the image inline, the resource's text, the link, structuredContent; Raw has all 7 blocks");

    /* isError */
    li = await call("broken");
    if (!/reported an error/.test(await li.locator(".mcp-try-state").textContent())) fail("broken: the state does not say error");
    if ((await li.locator(".mcp-try-out .tool-card.err").count()) !== 1) fail("broken: the card is not marked as an error");
    if ((await li.locator(".mcp-try-out .mcp-try-flag").textContent()) !== "tool error") fail("broken: no tool-error flag");
    if (!(await li.locator(".mcp-try-out .tv-k", { hasText: "isError" }).count())) fail("broken: the tree does not show isError");
    if (!(await li.locator(".mcp-try-out").textContent()).includes("the backend is down")) fail("broken: the server's text is missing");
    await shot("mcp-try-broken.png", li);
    ok("broken: marked as the tool's error, flagged, isError in the tree, with the server's text");

    /* a block too big to pass on */
    li = await call("big");
    const bt = await li.locator(".mcp-try-out").textContent();
    if (!/image \(image\/png, 3\.8 MB\) left out/.test(bt) || !bt.includes("a big picture follows") || !bt.includes("https://example.com/big.png"))
      fail("big: " + bt.slice(0, 400));
    if (await li.locator('.mcp-try-out img[src^="data:"]').count()) fail("big: the left-out image was drawn");
    ok("big: the route's note that the 5 MB image was left out, and the blocks around it");

    /* the read-only gateway */
    await page.goto(B.base + "/#mcp");
    await until(async () => (await page.locator('#mcp-list .mcp-srv[data-name="blk"] .mcp-tools > summary').count()) === 1, "blk's tool list on the read-only gateway");
    await page.locator('#mcp-list .mcp-srv[data-name="blk"] .mcp-tools > summary').click();
    li = await call("blocks");
    const rf = li.locator(".mcp-try-refused");
    if ((await rf.count()) !== 1) fail("read-only: no refusal box");
    const rt = await rf.textContent();
    if (!rt.includes("--mcp-allow-write") || !rt.includes("blk__blocks") ||
        (await rf.locator("b").textContent()) !== "This gateway serves only read-only tools over MCP." ||
        !rt.includes("A chat can use it either way")) fail("read-only: the refusal: " + rt);
    if (!/^Refused/.test(await li.locator(".mcp-try-state").textContent())) fail("read-only: the state");
    await shot("mcp-try-refused.png", li);
    ok("without --mcp-allow-write: refused with what to do: " + JSON.stringify(rt.trim().slice(0, 90)) + "…");
  } catch (e) {
    if (!failures) { console.log("FAIL: " + e.message); failures++; }
  } finally {
    await browser.close();
    for (const g of [A, B]) { g.proc.kill(); fs.rmSync(g.home, { recursive: true, force: true }); }
  }
  if (failures) { console.log(gwLog.slice(-3000)); process.exit(1); }
  console.log("webui_mcp_try_e2e: OK");
})();
