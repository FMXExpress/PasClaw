#!/usr/bin/env node
/* The message format the chat composers' attachments use, without a
   browser: ChatAttach.parse must read back exactly what the composer
   wrote, so a stored turn draws the same cards it drew live.

   Loaded from each page's generated copy (webui.html, desktop.html), so
   a page whose copy drifted from src/pkg/gateway/chat-attach.js fails
   here too. Checked, for both pages:
     - an inlined text file round-trips byte for byte, including contents
       with ``` lines (a longer fence), an empty file, a trailing newline,
       CRLF and a line that looks like a header;
     - a file saved in the workspace round-trips: path, type and size;
     - several blocks, then what was typed;
     - the older shape (a bare ``` fence) still reads;
     - text that is not a block -- typed prose that starts with the words,
       an unclosed fence, "Attached file:" further down -- stays text;
     - summary() names the files for a one-line echo.

   usage: node chat_attach_test.js [repo-root] */
const fs = require("fs");
const path = require("path");
const vm = require("vm");

const root = process.argv[2] || path.resolve(__dirname, "../..");
let failures = 0;
const fail = msg => { console.log("FAIL: " + msg); failures++; };
const eq = (got, want, msg) => {
  if (JSON.stringify(got) !== JSON.stringify(want))
    fail(msg + "\n    got:  " + JSON.stringify(got) + "\n    want: " + JSON.stringify(want));
};

function load(page) {
  const html = fs.readFileSync(path.join(root, "src/pkg/gateway", page), "utf8");
  const a = html.indexOf("/* BEGIN GENERATED CHAT ATTACH */"), b = html.indexOf("/* END GENERATED CHAT ATTACH */");
  if (a < 0 || b < 0) { fail(page + ": no generated chat attach block"); return null; }
  const ctx = { TextDecoder, Blob, console };
  vm.createContext(ctx);
  vm.runInContext(html.slice(a, b) + "\n;this.ChatAttach = ChatAttach;", ctx, { timeout: 2000 });
  return ctx.ChatAttach;
}

for (const page of ["webui.html", "desktop.html"]) {
  const CA = load(page);
  if (!CA) continue;
  const before = failures;
  const roundTrip = (content, msg) => {
    const text = CA.inlineBlock("notes.txt", content) + "\n\ntyped";
    const p = CA.parse(text);
    eq(p.atts.map(a => [a.type, a.name, a.content]), [["text", "notes.txt", content]], page + ": " + msg);
    eq(p.text, "typed", page + ": " + msg + " (the typed text)");
  };
  roundTrip("hello\nworld", "plain text");
  roundTrip("a\n```js\nx\n```\nb", "contents with ``` lines");
  roundTrip("````\n```\n``", "contents with ```` lines");
  roundTrip("", "an empty file");
  roundTrip("ends with a newline\n", "a trailing newline");
  roundTrip("crlf\r\nlines\r\n", "CRLF contents");
  roundTrip("Attached file: inner.txt\n```\nnot a block\n```", "contents that look like a block");
  if (!/^````\n/m.test(CA.inlineBlock("x", "a\n```\nb").split("\n").slice(1).join("\n")))
    fail(page + ": contents with ``` are not fenced with ````");

  const vid = CA.pathBlock("uploads/desktop-demo/clip.mp4", "video/mp4", 12.3 * 1048576);
  eq(vid, "Attached file: uploads/desktop-demo/clip.mp4 (video/mp4, 12.3 MB) -- saved in the workspace at that path",
     page + ": the path line");
  let p = CA.parse(vid + "\n\nmake a trailer");
  eq(p.atts, [{ type: "file", path: "uploads/desktop-demo/clip.mp4", name: "clip.mp4", mime: "video/mp4", size: "12.3 MB" }],
     page + ": a saved file reads back");
  eq(p.text, "make a trailer", page + ": the text after a saved file");

  p = CA.parse(CA.inlineBlock("a.md", "# A") + "\n\n" + vid + "\n\n" + CA.inlineBlock("b.log", "x\ny"));
  eq(p.atts.map(a => a.name), ["a.md", "clip.mp4", "b.log"], page + ": several blocks");
  eq(p.text, "", page + ": several blocks and nothing typed");

  p = CA.parse("Attached file: old.log\n```\nline\n```\n\nold shape");
  eq([p.atts.length, p.atts[0] && p.atts[0].content, p.text], [1, "line", "old shape"], page + ": the older bare fence");

  for (const [t, why] of [
    ["Attached file: is how I would start this email", "prose that starts with the words"],
    ["Attached file: x\n```\nnever closed", "an unclosed fence"],
    ["Attached file: x\nno fence here", "no fence"],
    ["hello\n\nAttached file: x\n```\ny\n```", "a block further down"],
    ["Attached file: uploads/a b.mp4 (video/mp4, 1 KB) -- saved in the workspace at that path", "a path with a space"],
  ]) {
    p = CA.parse(t);
    eq([p.atts.length, p.text], [0, t], page + ": " + why + " stays text");
  }

  eq(CA.summary(CA.inlineBlock("notes.txt", "x") + "\n\nfix it"), "fix it  [attached: notes.txt]", page + ": summary, one file");
  eq(CA.summary(CA.inlineBlock("a", "x") + "\n\n" + vid), "[attached: 2 files]", page + ": summary, two files");
  eq(CA.summary("no files"), "no files", page + ": summary, none");
  eq(CA.kindOf("clip.mp4", "video/mp4"), "video", page + ": kind of a video");
  eq(CA.kindOf("unit.pas", ""), "code", page + ": kind of Pascal source");
  eq(CA.kindOf("shot.PNG", ""), "image", page + ": kind by extension");
  eq(CA.fmtSize(1536), "1.5 KB", page + ": sizes");
  if (failures === before) console.log("  ok: " + page + "'s attachment blocks round-trip");
}
if (failures) { console.log("chat_attach_test: " + failures + " failure(s)"); process.exit(1); }
console.log("ok - chat attachment format tests passed");
