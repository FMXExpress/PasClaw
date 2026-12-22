#!/usr/bin/env node
/* The scripted stand-in model for the desktop screenshots.

   It speaks the chat-completions shape (streamed or not) and plays
   back playbook.json: each entry is matched by a phrase in the turn's user
   message and is a list of steps, one per request -- a step makes tool
   calls (which the gateway really runs: that is how the demo apps get
   written) and the last step is the reply. Nothing here is generated: no
   model is called, no key is needed, and the same playbook gives the same
   conversation every time.

     {"match": "phrase in the user's message",
      "steps": [
        {"say": "optional text before the calls",
         "calls": [{"name": "project", "args": {...}}],
         "hold": "name"},          // wait for GET /release?name= first
        {"say": "the reply"}
      ]}

   An argument {"$file": "seed/apps/x/index.html"} is replaced by that
   file's text (relative to this directory), so the apps the agent "writes"
   are ordinary files next to this script.

   usage: node model.js <port>      (capture.js starts it in-process) */
const http = require("http");
const fs = require("fs");
const path = require("path");

const HERE = __dirname;
const sleep = ms => new Promise(r => setTimeout(r, ms));

function loadPlaybook() {
  const fill = v => {
    if (Array.isArray(v)) return v.map(fill);
    if (v && typeof v === "object") {
      if (typeof v.$file === "string") return fs.readFileSync(path.join(HERE, v.$file), "utf8");
      const o = {};
      for (const k of Object.keys(v)) o[k] = fill(v[k]);
      return o;
    }
    return v;
  };
  return fill(JSON.parse(fs.readFileSync(path.join(HERE, "playbook.json"), "utf8")));
}

const textOf = m => typeof m.content === "string" ? m.content
  : Array.isArray(m.content) ? m.content.map(p => p.text || "").join("") : "";

function createModel(opts = {}) {
  const playbook = loadPlaybook();
  const holds = new Map();       /* name -> {released, waiters[]} */
  const seen = [];               /* what was asked, for capture.js to wait on */
  const hold = name => {
    if (!holds.has(name)) holds.set(name, { released: false, waiters: [] });
    return holds.get(name);
  };
  const release = name => { const h = hold(name); h.released = true; h.waiters.splice(0).forEach(f => f()); };
  const waitHold = name => { const h = hold(name); return h.released ? Promise.resolve() : new Promise(r => h.waiters.push(r)); };

  /* Which entry answers this request, and which of its steps. "match" is
     looked for in the turn's user message; "agent" (optional) in the system
     prompt, which is how a team member's turn is told from another's --
     their user message is the same wake-up line. An entry with "once" answers
     one turn only; the next turn that fits goes to the next entry that
     fits. */
  function pick(body) {
    const msgs = body.messages || [];
    let last = -1;
    msgs.forEach((m, i) => { if (m.role === "user") last = i; });
    const user = last >= 0 ? textOf(msgs[last]) : "";
    const system = msgs.filter(m => m.role === "system").map(textOf).join("\n");
    const done = msgs.slice(last + 1).filter(m => m.role === "assistant").length;
    /* the gateway stamps each user message with its time, so this names the turn */
    const key = last + ":" + user;
    const entry = playbook.find(e => user.includes(e.match || "") && (!e.agent || system.includes(e.agent))
      && (!e.once || !e.turn || e.turn === key));
    if (!entry) return { user, step: null };
    if (entry.once && !entry.turn) entry.turn = key;
    return { user, entry, step: entry.steps[Math.min(done, entry.steps.length - 1)], index: done };
  }

  async function answer(req, res, raw) {
    let body = {};
    try { body = JSON.parse(raw || "{}"); } catch {}
    if (opts.log) opts.log(body);
    const { user, entry, step, index } = pick(body);
    /* Anything the playbook does not know -- a title, a memory pass -- gets
       one short neutral line, so no side request can stall a capture. */
    const say = step ? (step.say || "") : "Noted.";
    const calls = step && step.calls ? step.calls : [];
    seen.push({ match: entry ? entry.match : null, index, user: user.slice(0, 200) });
    if (step && step.hold) { hold(step.hold).waiting = true; await waitHold(step.hold); }
    const toolCalls = calls.map((c, k) => ({ id: "call_" + (index || 0) + "_" + k, type: "function",
      function: { name: c.name, arguments: JSON.stringify(c.args || {}) } }));
    const finish = toolCalls.length ? "tool_calls" : "stop";
    const usage = { prompt_tokens: 1200 + 90 * (body.messages || []).length, completion_tokens: 40 + (say.length >> 2) };
    if (!body.stream) {
      const message = { role: "assistant", content: say || null };
      if (toolCalls.length) message.tool_calls = toolCalls;
      const out = JSON.stringify({ id: "demo", object: "chat.completion", model: "demo-model",
        choices: [{ index: 0, finish_reason: finish, message }], usage });
      res.writeHead(200, { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(out) });
      return res.end(out);
    }
    res.writeHead(200, { "Content-Type": "text/event-stream", "Cache-Control": "no-cache" });
    const chunk = (delta, fin) => res.write("data: " + JSON.stringify({ id: "demo", object: "chat.completion.chunk",
      model: "demo-model", choices: [{ index: 0, delta, finish_reason: fin || null }] }) + "\n\n");
    chunk({ role: "assistant", content: "" });
    const words = say.match(/\S+\s*/g) || [];
    const pace = step && step.pace != null ? step.pace : (opts.pace != null ? opts.pace : 8);
    for (let i = 0; i < words.length; i += 3) {
      chunk({ content: words.slice(i, i + 3).join("") });
      if (pace) await sleep(pace);
      /* "stopAt": hold the stream part-way, for a picture of a reply arriving */
      if (step && step.stopAt && i >= step.stopAt && step.stopHold) { await waitHold(step.stopHold); step.stopHold = null; }
    }
    toolCalls.forEach((t, k) => chunk({ tool_calls: [{ index: k, id: t.id, type: "function",
      function: { name: t.function.name, arguments: t.function.arguments } }] }));
    chunk({}, finish);
    res.write("data: " + JSON.stringify({ id: "demo", object: "chat.completion.chunk", model: "demo-model",
      choices: [], usage }) + "\n\n");
    res.write("data: [DONE]\n\n");
    res.end();
  }

  const server = http.createServer((req, res) => {
    const u = new URL(req.url, "http://x");
    if (req.method === "GET" && u.pathname === "/release") {
      release(u.searchParams.get("name") || "");
      res.writeHead(200, { "Content-Length": 2 }); return res.end("ok");
    }
    if (req.method === "GET") {
      const out = JSON.stringify({ object: "list", data: [{ id: "demo-model", object: "model" }] });
      res.writeHead(200, { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(out) });
      return res.end(out);
    }
    let raw = "";
    req.on("data", d => raw += d);
    req.on("end", () => answer(req, res, raw).catch(e => { try { res.end(); } catch {} console.error("model: " + e.message); }));
  });
  return { server, release, seen, waiting: name => !!hold(name).waiting };
}

module.exports = { createModel };

if (require.main === module) {
  const port = parseInt(process.argv[2] || "32181", 10);
  createModel().server.listen(port, "127.0.0.1", () => console.log("scripted model on http://127.0.0.1:" + port));
}
