#!/usr/bin/env node
/* PasClaw.Client.Attach against chat-attach.js, case for case.

   The FMX desktop writes attachments into a message with the Pascal unit;
   the web desktop and the web UI write and read them with chat-attach.js.
   A conversation is one record that all of them show, so the two must
   agree to the byte. This runs one list of cases through both and fails
   on any difference:
     - sizes ("6.2 KB"), extensions, types, kinds and type labels, and
       which extensions say text or binary -- every extension in
       chat-attach.js's own lists;
     - the text sniff: plain and multi-byte UTF-8, a character cut off at
       the end, overlongs, surrogates, code points past U+10FFFF, control
       characters, NULs;
     - fences, inline and path blocks, and parse / summary on composed
       messages, malformed ones and the older bare-fence shape;
     - classify() for a file with no type, the way a native picker gives
       one, per extension and sniffed head;
     - the whole decision for a file on disk, invalid UTF-8 included: chat-attach.js's tray
       (classify, read, upload with a stub XMLHttpRequest, compose) against
       AttachPrepare plus the block it leads to.

   usage: node client_attach_parity.js <client_attach_tests binary> [repo-root] */
"use strict";
const fs = require("fs");
const os = require("os");
const path = require("path");
const vm = require("vm");
const { execFileSync } = require("child_process");

const bin = process.argv[2];
const root = process.argv[3] || path.resolve(__dirname, "../..");
if (!bin) { console.log("usage: node client_attach_parity.js <client_attach_tests> [repo-root]"); process.exit(2); }

let failures = 0;
const fail = msg => { console.log("FAIL: " + msg); failures++; };

/* ---- chat-attach.js, with the internals the cases need ---- */
function stubDom() {
  const node = () => {
    const n = {
      className: "", textContent: "", title: "", hidden: false, type: "", children: [],
      dataset: {}, style: {}, parentNode: null,
      classList: { add() {}, remove() {}, contains() { return false; } },
      appendChild(c) { this.children.push(c); c.parentNode = this; return c; },
      addEventListener() {}, setAttribute() {}, remove() {}, replaceWith() {},
      querySelectorAll() { return []; }, click() {},
    };
    return n;
  };
  return {
    document: { createElement: node, body: node() },
    window: { addEventListener() {} },
    node,
  };
}
/* Uploads answer at once with the path the gateway would give. */
class StubXHR {
  constructor() { this.upload = {}; this.status = 0; this.responseText = ""; }
  open(method, url) { this.url = url; }
  setRequestHeader() {}
  send(file) {
    const name = new URL(this.url, "http://x").searchParams.get("name");
    setImmediate(() => {
      this.status = 200;
      this.responseText = JSON.stringify({ path: "uploads/chat/" + name, name, bytes: file.size });
      this.onload();
    });
  }
}
function loadChatAttach() {
  let src = fs.readFileSync(path.join(root, "src/pkg/gateway/chat-attach.js"), "utf8");
  const ret = "return { createTray, parse,";
  if (src.indexOf(ret) < 0) { fail("chat-attach.js: its export line moved; update this test"); return null; }
  src = src.replace(ret, "return { extOf, mimeOf, typeLabel, looksBinary, classify, fenceFor, " +
                         "lineCount, TEXT_EXT, BINARY_EXT, MIME_BY_EXT, createTray, parse,");
  const dom = stubDom();
  const ctx = {
    TextDecoder, Blob, File, URL: { createObjectURL: () => "blob:x", revokeObjectURL() {} },
    XMLHttpRequest: StubXHR, document: dom.document, window: dom.window, console, setImmediate,
    Promise,
  };
  vm.createContext(ctx);
  vm.runInContext(src + "\n;this.ChatAttach = ChatAttach;", ctx, { timeout: 2000 });
  ctx.ChatAttach.__node = dom.node;
  return ctx.ChatAttach;
}
const CA = loadChatAttach();
if (!CA) process.exit(1);

/* ---- the cases ---- */
const cases = [];          // [fn, args (strings of bytes as latin1 / utf8), want]
const utf8 = s => Buffer.from(s, "utf8");
const add = (fn, args, want, label) => cases.push({ fn, args: args.map(a => Buffer.isBuffer(a) ? a : utf8(String(a))), want: utf8(String(want)), label });

/* sizes */
let seed = 12345;
const rnd = n => { seed = (seed * 1103515245 + 12345) % 2147483648; return seed % n; };
const sizes = [0, 1, 512, 1023, 1024, 1075, 1126, 1280, 1536, 10239, 10240, 10752, 524287, 1048063,
  1048575, 1048576, 1101005, 1153433, 12345678, 1073741823, 1073741824, 1610612736, 5368709120];
for (let i = 0; i < 300; i++) sizes.push(rnd(2000) * (1 << rnd(20)) + rnd(1024));
for (const n of sizes) add("size", [n], CA.fmtSize(n), "size " + n);

/* names: every extension the JS knows, and the odd shapes */
const names = ["Makefile", ".gitignore", "a.tar.gz", "dir.x/file", "dir.x\\file", "UPPER.PNG",
  "x.", "weird.Md", "c:\\dir.d\\x.JSON", "noext", "a.b.c.svg", "clip.MP4", "7z.7z", "archive.tgz"];
for (const e of new Set([...CA.TEXT_EXT, ...CA.BINARY_EXT, ...Object.keys(CA.MIME_BY_EXT)])) names.push("file." + e);
for (const n of names) {
  add("ext", [n], CA.extOf(n), "ext " + n);
  add("mime", [n], CA.mimeOf(n, ""), "mime " + n);
  const m = CA.mimeOf(n, "");
  add("kind", [n, m], CA.kindOf(n, m), "kind " + n);
  add("label", [n, m], CA.typeLabel(n, m), "label " + n);
  add("kind", [n, ""], CA.kindOf(n, ""), "kind (no type) " + n);
  const e = CA.extOf(n);
  add("says", [n], (CA.TEXT_EXT.has(e) ? "T" : "F") + (CA.BINARY_EXT.has(e) ? "T" : "F"), "says " + n);
}
for (const [n, m] of [["x.bin", "image/png"], ["a", "application/x-tar"], ["a", "text/plain"],
                      ["a", "application/vnd.rar"], ["a", "application/x-7z-compressed"],
                      ["a", "audio/ogg"], ["a.dat", "video/webm"], ["a", "application/gzip"]]) {
  add("kind", [n, m], CA.kindOf(n, m), "kind " + n + " " + m);
  add("label", [n, m], CA.typeLabel(n, m), "label " + n + " " + m);
}

/* the sniff */
const heads = [
  utf8("plain ascii\nlines\r\n"), utf8("caf\u00e9 \u2014 \ud83d\ude00"), Buffer.alloc(0),
  Buffer.from([0x63, 0x61, 0x66, 0xc3]), Buffer.from([0xe2, 0x82]), Buffer.from([0xf0, 0x9f, 0x98]),
  Buffer.from([0xc0, 0x80]), Buffer.from([0xc1, 0xbf]), Buffer.from([0xe0, 0x80, 0x80]),
  Buffer.from([0xed, 0xa0, 0x80]), Buffer.from([0xf4, 0x90, 0x80, 0x80]), Buffer.from([0xf5, 0x80]),
  Buffer.from([0xff]), Buffer.from([0x80]), Buffer.from([0x41, 0x00, 0x42]),
  Buffer.from([0x1b, 0x5b, 0x33, 0x31, 0x6d, 0x41]), Buffer.from([0x0c, 0x09, 0x41, 0x42]),
  Buffer.from([1, 2, 3, 65, 66, 67, 68, 69, 70, 71]),
  Buffer.concat([Buffer.from([1]), Buffer.alloc(9, 65)]), Buffer.concat([Buffer.from([1]), Buffer.alloc(10, 65)]),
  Buffer.from([0xef, 0xbb, 0xbf, 0x41]), Buffer.from([0xe2, 0x82, 0xac, 0xe2, 0x82]),
  Buffer.from([0xc2, 0x41]), Buffer.from([0xe1, 0x80, 0x41]),
];
for (let i = 0; i < 200; i++) {
  const b = Buffer.alloc(1 + rnd(12));
  for (let k = 0; k < b.length; k++) b[k] = rnd(4) === 0 ? 0x80 + rnd(128) : 0x20 + rnd(96);
  heads.push(b);
}
for (const h of heads) {
  add("binary", [h], CA.looksBinary(new Uint8Array(h)) ? "T" : "F", "looksBinary " + h.toString("hex"));
}
/* classify() for a file with no type, as a native picker gives one */
async function sniffCases() {
  for (const h of heads)
    for (const n of ["a.txt", "a.png", "Makefile", "a.svg", "a.bin", "a.json"])
      add("istext", [n, h], (await CA.classify(new File([h], n))) === "text" ? "T" : "F",
          "classify " + n + " " + h.toString("hex"));
}

/* blocks */
const contents = ["", "one", "a\n```js\nx\n```\nb", "````\n```\n``", "ends with a newline\n",
  "crlf\r\nlines\r\n", "Attached file: inner.txt\n```\nnot a block\n```", "`", "``x``", "caf\u00e9"];
for (let i = 0; i < 60; i++) {
  let s = "";
  for (let k = rnd(8); k > 0; k--) s += ["`", "``", "```", "````", "\n", "x", " ", "Attached file: y\n"][rnd(8)];
  contents.push(s);
}
for (const c of contents) {
  add("fence", [c], CA.fenceFor ? CA.fenceFor(c) : "", "fence " + JSON.stringify(c));
  add("inline", ["notes.txt", c], CA.inlineBlock("notes.txt", c), "inline " + JSON.stringify(c));
  add("lines", [c], CA.lineCount(c), "lines " + JSON.stringify(c));
}
for (const [p, m, n] of [["uploads/c/clip.mp4", "video/mp4", 12345678], ["uploads/c/a.png", "image/png", 6350],
                         ["uploads/x/b.bin", "application/octet-stream", 0]])
  add("path", [p, m, n], CA.pathBlock(p, m, n), "path " + p);

/* parse and summary */
const msgs = [
  "just words", "", "Attached file: notes.txt\n```\nhi\n```\n\ntyped",
  "Attached file: uploads/c/clip.mp4 (video/mp4, 12.3 MB) -- saved in the workspace at that path\n\nlook",
  "Attached file: uploads/c/clip.mp4 (video/mp4, 12.3 MB) -- saved in the workspace at that path.",
  "Attached file: uploads/c/clip.mp4 (video/mp4, 12.3 MB) -- saved in the workspace at that path",
  "Attached file: notes.txt\n```\nunclosed", "Attached file: \n```\nx\n```", "Attached file: a\nno fence",
  "Attached file: a b (c, d) -- saved in the workspace at that path\n", "Attached file: a (b,c) -- saved in the workspace at that path",
  "Attached file: a (b, c, d) -- saved in the workspace at that path", "Attached file: a (b , c) -- saved in the workspace at that path",
  "Attached file: a ((b), c) -- saved in the workspace at that path", "Attached file: a\t(b, c) -- saved in the workspace at that path",
  "Attached file: a (, c) -- saved in the workspace at that path", "Attached file: a (b, ) -- saved in the workspace at that path",
  "Attached file: x.txt\n```\na\n````\nb\n```\nafter", "Attached file: x.txt\n```\n```", "Attached file: x.txt\n```\n```\n\n\n\nthree newlines",
  "prose first\nAttached file: x.txt\n```\na\n```", "Attached file: x.txt\r\n```\r\na\r\n```",
];
for (let i = 0; i < 80; i++) {
  const blocks = [];
  for (let k = rnd(4); k > 0; k--) {
    if (rnd(2)) blocks.push(CA.inlineBlock(["a.txt", "b c.md", "Makefile"][rnd(3)], contents[rnd(contents.length)]));
    else blocks.push(CA.pathBlock("uploads/c/f" + rnd(100) + ".png", "image/png", rnd(1 << 24)));
  }
  const typed = ["", "typed", "two\nlines", "  padded  ", "Attached file: tail"][rnd(5)];
  msgs.push(blocks.length ? (typed ? blocks.join("\n\n") + "\n\n" + typed : blocks.join("\n\n")) : typed);
}
const encParse = t => {
  const p = CA.parse(t);
  return p.atts.map(a => a.type === "text" ? "T|" + a.name + "|" + a.content + "\x01"
                                           : "F|" + a.path + "|" + a.name + "|" + a.mime + "|" + a.size + "\x01").join("") +
         "\x02" + p.text;
};
for (const m of msgs) {
  add("parse", [m], encParse(m), "parse " + JSON.stringify(m.slice(0, 80)));
  add("summary", [m], CA.summary(m), "summary " + JSON.stringify(m.slice(0, 80)));
}

/* ---- files on disk: the tray's decision against AttachPrepare ---- */
async function trayCompose(file) {
  const node = CA.__node;
  const tray = CA.createTray({ chips: node(), input: null, drop: null, picker: node(), session: () => "chat", token: () => "" });
  await tray.addFiles([file]);
  if (!(await tray.ready())) return "REFUSED";
  return tray.compose("");
}
async function fileCases(dir) {
  const files = [
    ["notes.md", utf8("\ufeff# Notes\ncaf\u00e9\n")], ["Makefile", utf8("all:\n\techo hi\n")],
    ["shot.png", Buffer.from([0x89, 0x50, 0x4e, 0x47, 13, 10, 0x1a, 10, 0, 0])], ["odd.txt", utf8("text\0nul")],
    ["huge.log", Buffer.alloc(CA.INLINE_MAX + 10, 0x78)], ["blob.bin", Buffer.from([1, 2, 3, 4, 5, 6, 7, 8])],
    ["empty.txt", Buffer.alloc(0)], ["data.json", utf8('{"a": "```"}')], ["picture.svg", utf8("<svg/>")],
    ["latin1.txt", Buffer.from([0x63, 0x61, 0x66, 0xe9])],
    ["mixed.txt", Buffer.from([0x61, 0xe2, 0x82, 0x41, 0xc3, 0xa9, 0xf0, 0x9f, 0x0a, 0xed, 0xa0, 0x80, 0x42, 0xf4, 0x90, 0x43, 0xe2, 0x82])], ["big.json", Buffer.alloc(CA.INLINE_MAX * 4 + 1, 0x20)],
    ["crlf.csv", utf8("a,b\r\n1,2\r\n")], ["page.html", utf8("<p>```x```</p>")],
    ["wide.txt", utf8("\u00e9".repeat(CA.INLINE_MAX - 1))], ["wider.txt", utf8("\ud83d\ude00".repeat(CA.INLINE_MAX / 2 + 1))],
  ];
  for (const [name, bytes] of files) {
    const p = path.join(dir, name);
    fs.writeFileSync(p, bytes);
    const want = await trayCompose(new File([bytes], name));
    add("prepare", [p], want, "prepare " + name);
  }
}

(async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "client-attach-parity-"));
  try {
    await sniffCases();
    await fileCases(dir);
    const hex = b => b.toString("hex");
    const lines = cases.map(c => [c.fn, ...c.args.map(hex)].join("\t"));
    const casesFile = path.join(dir, "cases.txt");
    fs.writeFileSync(casesFile, lines.join("\n") + "\n");
    const out = execFileSync(bin, ["--parity", casesFile], { maxBuffer: 256 * 1024 * 1024 }).toString().split("\n");
    cases.forEach((c, i) => {
      const got = Buffer.from(out[i] || "", "hex");
      if (!got.equals(c.want)) {
        const show = b => JSON.stringify(b.toString("utf8").slice(0, 160));
        fail(c.label + "\n    pascal: " + show(got) + "\n    js:     " + show(c.want));
      }
    });
    console.log("client_attach_parity: " + cases.length + " cases, " + failures + " difference(s)");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
  process.exit(failures ? 1 : 0);
})().catch(e => { console.log("FAIL: " + (e && e.stack || e)); process.exit(1); });
