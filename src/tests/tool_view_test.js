#!/usr/bin/env node
/* Tool card details, drawn for reading (src/pkg/gateway/tool-view.js).

   Loaded from the web UI page itself (the copy scripts/gen-tool-view.py
   wrote there, which `make lint-tool-view` keeps equal to tool-view.js)
   and run in node. Checked:
     - an MCP result whose text is JSON is drawn as that JSON: its keys,
       its values, no \" left -- the envelope taken off;
     - an image URL in a result shows its picture; in the arguments,
       which the model wrote, it is a link only;
     - a script in the arguments is a block with real line breaks,
       labelled with its lang;
     - text that is not JSON is left as text (no Raw toggle), ANSI
       colours taken out; an error is text;
     - everything is escaped: a <script> in a value stays text;
     - an MCP error keeps isError; an object that only looks like an MCP
       result (other keys, items without a type) is left as it is;
     - a short list is one line; a long one shows TV_MAX_ITEMS and counts
       the rest; text past TV_MAX_TREE is left as it came.

   usage: node tool_view_test.js [repo-root] */
const fs = require("fs");
const path = require("path");
const vm = require("vm");

const root = process.argv[2] || path.resolve(__dirname, "../..");
let failures = 0;
const fail = m => { console.log("FAIL: " + m); failures++; };
const has = (h, want, what) => { if (!h.includes(want)) fail(what + ": no " + JSON.stringify(want) + " in " + JSON.stringify(h).slice(0, 400)); };
const hasNot = (h, bad, what) => { if (h.includes(bad)) fail(what + ": " + JSON.stringify(bad) + " in " + JSON.stringify(h).slice(0, 400)); };

for (const page of ["src/pkg/gateway/webui.html", "src/pkg/gateway/desktop.html"]) {
  const before = failures;
  const html = fs.readFileSync(path.join(root, page), "utf8");
  const m = /\/\* BEGIN GENERATED TOOL VIEW \*\/([\s\S]*?)\/\* END GENERATED TOOL VIEW \*\//.exec(html);
  if (!m) { fail(page + ": no generated tool view block"); continue; }
  const ctx = vm.createContext({ URL, document: { addEventListener() {} }, navigator: {} });
  vm.runInContext(m[1] + "\n;globalThis.__tv = { tvSection, tvView, TV_MAX_ITEMS, TV_MAX_TREE };", ctx);
  const tv = ctx.__tv;
  const P = what => page + ": " + what;

  /* the Pulado shape: an MCP result whose text is JSON with nested lists */
  const games = { games: [{ id: 7, name: "Knight Run", cover: "https://cdn.example/covers/knight.png",
                            tags: ["platformer", "retro"], published: true, notes: null }], total: 1 };
  const mcp = JSON.stringify({ content: [{ type: "text", text: JSON.stringify(games) }] });
  let h = tv.tvSection("result", mcp, "result");
  has(h, '<span class="tv-k">games</span>', P("an MCP result's JSON text is drawn as JSON"));
  has(h, '<span class="tv-s">Knight Run</span>', P("its values"));
  has(h, '<span class="tv-num">7</span>', P("numbers"));
  has(h, '<span class="tv-lit">true</span>', P("booleans"));
  has(h, '<span class="tv-lit">null</span>', P("null"));
  hasNot(h, '<span class="tv-k">content</span>', P("the envelope is taken off"));
  hasNot(h.split('<pre class="tv-raw"')[0], "\\&quot;", P("no escaped quotes in the drawing"));
  has(h, '<img class="tv-img" src="https://cdn.example/covers/knight.png"', P("an image URL in a result shows its picture"));
  has(h, "platformer</span>", P("a short list"));
  has(h, "data-tv-raw", P("a drawn part has Raw"));
  has(h, '<pre class="tv-raw" hidden>' + mcp.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;"),
      P("and Raw holds the text as it came"));

  h = tv.tvSection("args", JSON.stringify({ url: "https://cdn.example/a.png" }), "args");
  has(h, 'href="https://cdn.example/a.png"', P("a URL in the arguments is a link"));
  hasNot(h, "<img", P("but no picture: the model wrote it"));

  h = tv.tvSection("args", JSON.stringify({ code: "$x = 1\nWrite-Output $x", lang: "powershell" }), "args");
  has(h, '<pre class="tv-str">$x = 1\nWrite-Output $x</pre>', P("a script is a block with real line breaks"));
  has(h, '<span class="tv-lang">powershell</span>', P("labelled with its lang"));
  hasNot(h, '<span class="tv-k">lang</span>', P("which is not drawn again"));

  h = tv.tvSection("result", "\x1b[32mok\x1b[0m: 3 files\nall done", "result");
  hasNot(h, "data-tv-raw", P("plain text has no Raw toggle"));
  has(h, '<pre class="tv-raw">ok: 3 files\nall done</pre>', P("plain text stays text, ANSI colours out"));
  h = tv.tvSection("error", '{"error":"no"}', "error");
  has(h, '<pre class="tv-raw">{&quot;error&quot;:&quot;no&quot;}</pre>', P("an error is text"));

  h = tv.tvSection("result", JSON.stringify({ note: "<script>alert(1)</script>" }), "result");
  hasNot(h, "<script>", P("a <script> in a value"));
  has(h, "&lt;script&gt;alert(1)&lt;/script&gt;", P("stays text"));

  h = tv.tvSection("result", JSON.stringify({ content: [{ type: "text", text: "boom" }], isError: true }), "result");
  has(h, '<span class="tv-k">isError</span>', P("an MCP error keeps isError"));
  h = tv.tvSection("result", JSON.stringify({ content: [{ type: "text", text: "x" }], role: "user" }), "result");
  has(h, '<span class="tv-k">role</span>', P("an object with other keys is not taken for an MCP result"));
  h = tv.tvSection("result", JSON.stringify({ content: [{ kind: "note" }] }), "result");
  has(h, '<span class="tv-k">kind</span>', P("nor one whose items have no MCP type"));

  const many = JSON.stringify({ rows: Array.from({ length: tv.TV_MAX_ITEMS + 20 }, (_, i) => ({ i })) });
  h = tv.tvSection("result", many, "result");
  has(h, "… 20 more", P("a long list shows TV_MAX_ITEMS and counts the rest"));
  const huge = JSON.stringify({ blob: "x".repeat(tv.TV_MAX_TREE + 10) });
  if (tv.tvView(huge, "result") !== null) fail(P("text past TV_MAX_TREE is left as it came"));
  const long = JSON.stringify({ s: "y".repeat(5000) });
  has(tv.tvSection("result", long, "result"), "1,000 more characters", P("a long string is cut in the drawing"));

  if (failures === before) console.log("  ok: " + page + ": MCP JSON unwrapped, scripts as blocks, pictures only from results, text left as text, all escaped");
}
if (failures) { console.log(failures + " failure(s)"); process.exit(1); }
console.log("ok - tool view tests passed");
