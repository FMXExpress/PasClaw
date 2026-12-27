#!/usr/bin/env node
/* A workflow edited in the web UI opens the same in Studio, and back.

   Against the real gateway, through headless Chromium:

     1. a workflow with typed inputs (one not required), a typed output, a
        loop (max, until, feedback), a step with an await block, steps with
        and without places, and moved INPUT/OUTPUT boxes is saved through
        the API, opened in the web editor, and edited there the ways only
        the canvas offers: a step's output dragged onto an OUTPUT field
        (which rewrites that output's template) and onto the OUTPUT box
        (which declares a new output). The web's Save body is captured --
        the web editor's own output;
     2. Studio's editor logic (studio_workflow_rt: PasclawWorkflowEdit's
        WfDocFromSpec then WfSpecFromDoc, what Studio's Designer does on
        open and on Save) turns that body into Studio's Save body: the two
        must be the same JSON;
     3. Studio's body is saved through the API and opened in the web editor
        again: its fields (name, inputs, outputs, loop), its steps' places,
        its boxes' places and the body it would save are the same as after
        the web's own save.

   WF_FIXTURE_OUT=<dir> also writes the web's body there (the fixtures
   src/tests/studio_workflow_tests.pas reads came from this).
   usage: node studio_workflow_roundtrip_e2e.js <pasclaw-binary> <studio_workflow_rt> */
const fs = require("fs");
const os = require("os");
const path = require("path");
const { execFileSync } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: studio_workflow_roundtrip_e2e needs Playwright"); process.exit(0); }
const binary = process.argv[2] && path.resolve(process.argv[2]);
const rt = process.argv[3] && path.resolve(process.argv[3]);
if (!binary || !fs.existsSync(binary) || !rt || !fs.existsSync(rt)) {
  console.log("  skip: needs the pasclaw binary and studio_workflow_rt"); process.exit(0);
}
const W = require("./webui_workflow_e2e.js");
W.setBinary(binary);

let failures = 0;
const fail = msg => { console.log("FAIL: " + msg); failures++; throw new Error(msg); };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(50); }
  fail("timed out waiting for " + what);
}
/* Key order is not part of JSON's meaning: compare sorted. */
const canon = v => Array.isArray(v) ? v.map(canon)
  : (v && typeof v === "object") ? Object.keys(v).sort().reduce((o, k) => (o[k] = canon(v[k]), o), {}) : v;
const same = (a, b) => JSON.stringify(canon(a)) === JSON.stringify(canon(b));

const SEED = {
  id: "rt", name: "rt", description: "Draft, judge, repeat.",
  inputs: [{ name: "prompt", type: "string", required: true },
           { name: "tone", type: "string", required: false }],
  outputs: [{ name: "summary", value: "{{nodes.judge}}", type: "text" }],
  nodes: [
    { id: "draft", tool: "llm", args: { provider: "", model: "", prompt: "Write about {{inputs.prompt}} in a {{inputs.tone}} tone" }, x: 216, y: 48 },
    { id: "judge", tool: "llm", args: { prompt: "Is this done? {{nodes.draft}}" }, x: 456, y: 48 },
    { id: "gen", tool: "replicate__create_predictions", args: { version: "v1", input: { prompt: "{{nodes.draft}}" } },
      await: { tool: "replicate__get_predictions", id_selector: "id", status_selector: "status" } }
  ],
  edges: [{ from: "draft", to: "judge" }, { from: "draft", to: "gen" }],
  loop: { max: 3, until: "{{nodes.judge.done}}", feedback: [{ output: "summary", input: "prompt" }] },
  ui: { in_x: 24, in_y: 24, out_x: 720, out_y: 48 }
};

(async () => {
  const pport = await W.freePort();
  await new Promise(r => W.provider.listen(pport, "127.0.0.1", r));
  const G = await W.startGateway(pport, "rt");
  const browser = await chromium.launch();
  const page = await (await browser.newContext({ viewport: { width: 1400, height: 900 } })).newPage();
  page.on("pageerror", e => { console.log("FAIL: page error: " + e.message); failures++; });
  page.on("dialog", d => d.accept());
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-studio-wf-rt-"));
  const sent = [];
  page.on("request", r => {
    if (r.method() === "POST" && new URL(r.url()).pathname === "/v1/workflows") sent.push(r.postData());
  });
  const fields = () => page.evaluate(() => ({
    name: document.getElementById("wfName").value, inputs: document.getElementById("wfInputs").value,
    outputs: document.getElementById("wfOutputs").value, loop: document.getElementById("wfLoop").value,
    nodes: wf.nodes.map(n => [n.id, n.tool, Math.round(n.x), Math.round(n.y), JSON.parse(n.args), n.await || null]),
    edges: wf.edges, io: wfIO }));
  let opened = 0;
  const open = async id => {
    await page.goto(G.base + "/?open=" + (++opened) + "#workflow");
    await until(async () => (await page.locator('#wfList .wf-row[data-id="' + id + '"]').count()) === 1, "the row");
    await page.click('#wfList .wf-row[data-id="' + id + '"] .wf-rname');
    await until(async () => (await page.locator("#wfCanvas .wf-node").count()) === 3, "the steps");
  };
  const dragOut = async (fromNode, targetSel) => {
    const p = await page.locator('#wfCanvas .wf-node[data-node="' + fromNode + '"] .wf-port.wf-out').boundingBox();
    const t = await page.locator(targetSel).boundingBox();
    await page.mouse.move(p.x + p.width / 2, p.y + p.height / 2);
    await page.mouse.down();
    await page.mouse.move(t.x + t.width / 2, t.y + t.height / 2, { steps: 8 });
    await page.mouse.up();
  };
  try {
    const [st] = await G.api("POST", "/v1/workflows", SEED);
    if (st !== 200) fail("seed: " + st);

    /* 1. the web editor's own output */
    await open("rt");
    await dragOut("draft", '#wfCanvas .wf-outfield[data-out="summary"]');
    await until(async () => (await page.inputValue("#wfOutputs")).includes("summary = {{nodes.draft}}"), "the dragged template");
    await dragOut("gen", '#wfCanvas .wf-io[data-kind="output"] .wf-io-head');
    await until(async () => (await page.inputValue("#wfOutputs")).includes("gen = {{nodes.gen.output[0]}}"), "the new output");
    ok("web: a drag onto an OUTPUT field rewrites its template; onto the box declares a new output");
    await page.click("#wfSave");
    await until(async () => (await page.textContent("#wf-state")) === "Saved", "the web save");
    if (!sent.length) fail("the web's save was not seen");
    const webBody = JSON.parse(sent[sent.length - 1]);
    const webFields = await fields();
    if (process.env.WF_FIXTURE_OUT) {
      fs.mkdirSync(process.env.WF_FIXTURE_OUT, { recursive: true });
      fs.writeFileSync(path.join(process.env.WF_FIXTURE_OUT, "web_saved.json"), JSON.stringify(webBody, null, 2) + "\n");
      const [, got] = await G.api("GET", "/v1/workflows/rt");
      fs.writeFileSync(path.join(process.env.WF_FIXTURE_OUT, "gateway_get.json"), JSON.stringify(got, null, 2) + "\n");
    }

    /* 2. Studio's editor on the web's body */
    const webFile = path.join(tmp, "web.json");
    fs.writeFileSync(webFile, JSON.stringify(webBody));
    const studioBody = JSON.parse(execFileSync(rt, [webFile]).toString());
    if (!same(studioBody, webBody))
      fail("Studio's save differs from the web's:\n web    " + JSON.stringify(canon(webBody)) +
           "\n studio " + JSON.stringify(canon(studioBody)));
    ok("Studio's save body is the web's, field for field (types, required, await, places, ui, loop)");
    /* and on what the gateway hands back for it (GET), as Studio opens it */
    const [, gotSpec] = await G.api("GET", "/v1/workflows/rt");
    const getFile = path.join(tmp, "get.json");
    fs.writeFileSync(getFile, JSON.stringify(gotSpec));
    const studioFromGet = JSON.parse(execFileSync(rt, [getFile]).toString());
    if (!same(studioFromGet, webBody)) fail("Studio's save of the GET differs from the web's:\n " +
      JSON.stringify(canon(studioFromGet)));
    ok("opened from GET /v1/workflows/rt, Studio saves the same body");

    /* 3. Studio's save, opened in the web editor */
    const [st2, j2] = await G.api("POST", "/v1/workflows", studioBody);
    if (st2 !== 200) fail("Studio's body refused: " + st2 + " " + JSON.stringify(j2));
    await open("rt");
    const again = await fields();
    if (!same(again, webFields)) fail("the web editor shows Studio's save differently:\n before " +
      JSON.stringify(webFields) + "\n after  " + JSON.stringify(again));
    const rebuilt = await page.evaluate(() => wfBuildSpec());
    if (!same(rebuilt, webBody)) fail("the web would save Studio's save differently: " + JSON.stringify(rebuilt));
    if ((await page.textContent("#wf-state")) !== "Saved") fail("opened as unsaved");
    ok("Studio's save opens in the web editor exactly as the web's own: fields, places, boxes, loop, body");
  } catch (e) {
    if (!failures) { console.log("FAIL: " + (e && e.stack || e)); failures++; }
  } finally {
    await browser.close();
    G.proc.kill(); W.provider.close();
    try { fs.rmSync(G.home, { recursive: true, force: true }); } catch {}
    try { fs.rmSync(tmp, { recursive: true, force: true }); } catch {}
  }
  if (failures) process.exit(1);
  console.log("studio_workflow_roundtrip_e2e: all checks passed");
})();
