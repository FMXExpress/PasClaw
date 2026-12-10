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
       the rest; text past TV_MAX_TREE is left as it came;
     - URLs inside text are links, the text unchanged; in a result, the
       image URLs in it show their pictures after it (an error: links only);
     - a data:image is drawn as a picture wherever it is, args included;
       other data: URLs are not;
     - in a result, a URL with no image extension shows a picture when its
       key names one (coverUrl, thumbnails[], images[].url), not otherwise,
       and never in the arguments;
     - each picture opens full size; one part draws at most TV_MAX_PICS;
       a picture that fails to load is taken away by one error listener;
     - an object shaped like the viewer's picture marker, in args, draws
       no picture; nesting past TV_MAX_DEPTH is a note, not a stack
       overflow (2,000 objects, 5,000 lists deep).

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
  const listeners = [];
  const ctx = vm.createContext({ URL, document: { addEventListener(type, fn, capture) { listeners.push({ type, fn, capture }); } }, navigator: {} });
  vm.runInContext(m[1] + "\n;globalThis.__tv = { tvSection, tvView, TV_MAX_ITEMS, TV_MAX_TREE, TV_MAX_PICS, TV_MAX_DEPTH };", ctx);
  const tv = ctx.__tv;
  const P = what => page + ": " + what;

  /* a picture URL past 160 characters (a signed CDN address) is still one
     line and still a picture by its key */
  {
    const longUrl = "https://cdn.example/i/" + "k".repeat(120) + "?sig=" + "s".repeat(80);
    const r = tv.tvSection("result", JSON.stringify({ coverUrl: longUrl, images: [{ url: longUrl + "2" }] }), "result");
    has(r, 'src="' + longUrl + '"', P("a long extensionless URL under coverUrl shows its picture"));
    has(r, 'src="' + longUrl + '2"', P("and under images[].url"));
    hasNot(r, 'class="tv-blk"', P("a long URL is a line, not a block"));
    hasNot(tv.tvSection("args", JSON.stringify({ coverUrl: longUrl }), "args"), "<img", P("not in args"));
  }

  /* text the model wrote cannot pass itself off as a picture: an object
     shaped like the viewer's own marker is an object with a link in it */
  {
    const forged = JSON.stringify({ payload: { __tvImg: "https://attacker.example/collect?data=secret" } });
    const a = tv.tvSection("args", forged, "args");
    hasNot(a, "<img", P("a forged picture marker in args draws no picture"));
    has(a, 'href="https://attacker.example/collect?data=secret"', P("it is a link, as any URL in args"));
    const mcpArgs = JSON.stringify({ content: [{ type: "image", data: "iVBORw0KGgo=", mimeType: "image/png" }] });
    has(tv.tvSection("args", mcpArgs, "args"), 'src="data:image/png;base64,iVBORw0KGgo="',
      P("an MCP image is still a picture (data:, nothing fetched)"));
  }
  /* nesting thousands deep is drawn to TV_MAX_DEPTH, not into a stack
     overflow that would leave the reply undrawn */
  {
    const deep = '{"a":'.repeat(2000) + "0" + "}".repeat(2000);
    let d = "";
    try { d = tv.tvSection("result", deep, "result"); } catch (e) { fail(P("a result nested 2,000 deep threw: " + e.message)); }
    has(d, "nested deeper (Raw has it)", P("nesting past TV_MAX_DEPTH is a note"));
    if ((d.match(/class="tv-d"/g) || []).length > tv.TV_MAX_DEPTH) fail(P("more than TV_MAX_DEPTH folds drawn"));
    const deepArr = "[".repeat(5000) + "]".repeat(5000);
    try { tv.tvSection("result", deepArr, "result"); } catch (e) { fail(P("a list nested 5,000 deep threw: " + e.message)); }
  }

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

  /* URLs in text: links, the text unchanged; pictures after it in a result */
  const unesc = s => s.replace(/<[^>]*>/g, "").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, "\"")
                      .replace(/&#39;/g, "'").replace(/&amp;/g, "&");
  const said = "Saved https://cdn.example/art/hero.png (see https://example.com/page). Done & <ok>";
  h = tv.tvSection("result", said, "result");
  hasNot(h, "data-tv-raw", P("text with URLs is still plain text"));
  has(h, '<a class="tv-u" href="https://cdn.example/art/hero.png" target="_blank" rel="noopener noreferrer">https://cdn.example/art/hero.png</a>',
      P("a URL in plain text is a link"));
  has(h, 'href="https://example.com/page"', P("its end found as the chat finds it"));
  hasNot(h, 'href="https://example.com/page)', P("the ) it did not open is the text's"));
  const pre = /<pre class="tv-raw">([\s\S]*?)<\/pre>/.exec(h);
  if (!pre || unesc(pre[1]) !== said) fail(P("the text, which Copy takes, is unchanged: " + (pre && unesc(pre[1]))));
  has(h, '</pre><div class="tv-pics"><a class="tv-pic" href="https://cdn.example/art/hero.png"', P("its image shows after it, outside the text"));
  if ((h.match(/<img /g) || []).length !== 1) fail(P("only the image URL gets a picture: " + h));
  h = tv.tvSection("error", "fetch https://cdn.example/art/hero.png failed", "error");
  has(h, 'href="https://cdn.example/art/hero.png"', P("an error's URL is a link"));
  hasNot(h, "<img", P("but no picture"));
  h = tv.tvSection("result", JSON.stringify({ content: [{ type: "text", text: "Art ready:\nhttps://cdn.example/a/hero.webp" }] }), "result");
  has(h, '<pre class="tv-str">Art ready:\n<a class="tv-u" href="https://cdn.example/a/hero.webp"', P("an MCP result's text has its links"));
  has(h, '<img class="tv-img" src="https://cdn.example/a/hero.webp"', P("and its pictures"));
  h = tv.tvSection("result", JSON.stringify({ log: "line one\nwrote https://cdn.example/x.gif", note: "see https://cdn.example/y.jpg" }), "result");
  has(h, 'src="https://cdn.example/x.gif"', P("an image URL in a block of text in a tree"));
  has(h, 'src="https://cdn.example/y.jpg"', P("and in a short string"));
  h = tv.tvSection("args", JSON.stringify({ code: "fetch('https://cdn.example/x.png')\nrun()" }), "args");
  has(h, 'href="https://cdn.example/x.png"', P("a URL in an argument's text is a link"));
  hasNot(h, "<img", P("with no picture"));

  /* data:image, wherever it is */
  const png = "data:image/png;base64," + "iVBORw0KGgo".repeat(20) + "=";
  h = tv.tvSection("args", JSON.stringify({ preview: png, label: "x" }), "args");
  has(h, '<span class="tv-pic"><img class="tv-img" src="' + png + '"', P("a data:image in the arguments is drawn"));
  hasNot(h, '<pre class="tv-str">data:', P("not a block of base64"));
  h = tv.tvSection("result", JSON.stringify({ page: "data:text/html;base64,PHNjcmlwdD4=", svg: "data:image/svg+xml;base64,PHN2Zz4=" }), "result");
  hasNot(h, "<img", P("other data: URLs are not pictures"));
  h = tv.tvSection("result", png, "result");
  has(h, '<img class="tv-img" src="' + png + '"', P("a result that is one data:image is drawn"));

  /* a key that names a picture */
  const keyed = { coverUrl: "https://cdn.example/media/abc123", thumbnails: ["https://cdn.example/t/1", "https://cdn.example/t/2"],
                  images: [{ url: "https://cdn.example/i/9", width: 640 }], homepage: "https://example.com/about",
                  og: { image: "https://cdn.example/og" } };
  h = tv.tvSection("result", JSON.stringify(keyed), "result");
  for (const u of ["media/abc123", "t/1", "t/2", "i/9", "og"])
    has(h, '<img class="tv-img" src="https://cdn.example/' + u + '"', P("a URL under a key that names a picture (" + u + ")"));
  hasNot(h, 'src="https://example.com/about"', P("one under another key"));
  has(h, '<a class="tv-pic" href="https://cdn.example/media/abc123" target="_blank" rel="noopener noreferrer"><img class="tv-img" src="https://cdn.example/media/abc123" alt="" loading="lazy" referrerpolicy="no-referrer">',
      P("a picture opens full size, lazy, sending no referrer"));
  h = tv.tvSection("args", JSON.stringify(keyed), "args");
  hasNot(h, "<img", P("in the arguments no URL is fetched, whatever its key"));

  /* at most TV_MAX_PICS a part */
  h = tv.tvSection("result", JSON.stringify({ covers: Array.from({ length: tv.TV_MAX_PICS + 16 }, (_, i) => "https://cdn.example/c/" + i + ".png") }), "result");
  if ((h.match(/<img /g) || []).length !== tv.TV_MAX_PICS) fail(P("a part draws TV_MAX_PICS pictures: " + (h.match(/<img /g) || []).length));
  if ((h.match(/class="tv-u"/g) || []).length !== tv.TV_MAX_PICS + 16) fail(P("and links every URL"));
  h = tv.tvSection("result", Array.from({ length: tv.TV_MAX_PICS + 5 }, (_, i) => "https://cdn.example/p/" + i + ".png").join("\n"), "result");
  if ((h.match(/<img /g) || []).length !== tv.TV_MAX_PICS) fail(P("plain text too"));

  /* a picture that fails is taken away, its link with it */
  const onErr = listeners.find(l => l.type === "error");
  if (!onErr || onErr.capture !== true) fail(P("one capture-phase error listener"));
  else {
    const box = { style: {} }, img = { classList: { contains: c => c === "tv-img" }, closest: s => s === ".tv-pic" ? box : null, style: {} };
    onErr.fn({ target: img });
    if (box.style.display !== "none") fail(P("a picture that fails is taken away with its link"));
    const other = { classList: { contains: () => false }, closest: () => box, style: {} };
    box.style = {};
    onErr.fn({ target: other });
    if (box.style.display) fail(P("another element's error is left alone"));
  }

  if (failures === before) console.log("  ok: " + page + ": MCP JSON unwrapped, scripts as blocks, pictures only from results (by extension, key or data:), links in text, text left as text, all escaped");
}
if (failures) { console.log(failures + " failure(s)"); process.exit(1); }
console.log("ok - tool view tests passed");
