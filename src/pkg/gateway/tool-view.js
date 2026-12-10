/* Tool call details, drawn for reading: a tool card's arguments, result
   and error. They used to be dumped as they came, and what comes is a
   mixed bag: an MCP result is JSON whose text is more JSON
   ({"content":[{"type":"text","text":"{\"games\":[…"}]}, one line of
   backslashes); a script or a file's content is one JSON string, its
   lines run together with \n; a list is one line a screen wide.

   tvSection draws one part: JSON as a tree (objects and arrays fold,
   open two levels deep), with JSON inside a string unwrapped in place and
   an MCP result's envelope down to what it holds; a string with lines in
   it as a block with real line breaks, labelled with its language when
   its object names one (execute_code's lang); URLs as links, in a value
   and inside text alike. In a result -- what a tool returned, not what
   the model wrote -- an image's URL shows its picture too: a URL whose
   path ends in an image's extension, or one under a key that names a
   picture (cover, thumbnail, imageUrl, images[0].url ...; a probe like
   that which does not load takes itself away). A data:image is drawn
   wherever it is: it fetches nothing. Pictures are lazy (a folded card
   loads nothing), at most TV_MAX_PICS a part, and each opens full size.
   Text that is not JSON stays text, ANSI colours taken out, its URLs
   links. "Raw" shows the text exactly as it came, and Copy copies that.

   Written into the web UI and the web desktop by scripts/gen-tool-view.py;
   each page styles the tv-* classes with its own look. Everything drawn
   is escaped here: nothing a tool returns becomes markup. */

const TV_MAX_TREE = 200000;   /* characters: past this, the text as it came */
const TV_MAX_STR = 4000;      /* a string cut in the view past this; Raw has it all */
const TV_MAX_ITEMS = 100;     /* an object's or array's members shown; the rest counted */
const TV_OPEN_DEPTH = 2;      /* folds open this deep */
const TV_MAX_PICS = 24;       /* pictures drawn in one part; past this, links only */
const TV_MAX_DEPTH = 40;      /* levels drawn; deeper, a note (Raw has it) */

function tvEsc(s) {
  return String(s).replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", "\"": "&quot;", "'": "&#39;" }[c]));
}

/* The value when the text is one JSON object or array; undefined else. */
function tvParse(text) {
  const t = String(text == null ? "" : text).trim();
  if (!t || (t[0] !== "{" && t[0] !== "[")) return undefined;
  try { return JSON.parse(t); } catch { return undefined; }
}

const TV_MCP_TYPES = ["text", "image", "audio", "resource", "resource_link"];
/* An MCP tool result: {content: [{type: "text", …}, …]} and only the keys
   the protocol puts beside it. */
function tvIsMcpResult(v) {
  return !!v && typeof v === "object" && !Array.isArray(v) && Array.isArray(v.content) && v.content.length > 0 &&
    v.content.every(c => c && typeof c === "object" && TV_MCP_TYPES.indexOf(c.type) >= 0) &&
    Object.keys(v).every(k => ["content", "isError", "structuredContent", "_meta"].indexOf(k) >= 0);
}

/* A picture an MCP result holds, as a data: URI. A class, not a key: no
   object JSON.parse makes is one, so text the model wrote (args are
   parsed too) cannot pass itself off as a picture -- {"__tvImg": "https://
   attacker/?q=..."} is an object with a link in it, nothing more. */
class TvImg { constructor(src) { this.src = src; } }

/* The value with what is packed into it taken out: a string that is a
   JSON object or array becomes that value, and an MCP result becomes what
   it holds -- its text (unwrapped in turn), an image as a picture, a link
   as its URI -- keeping isError and structuredContent when they are set. */
function tvUnwrap(v, depth) {
  depth = depth || 0;
  if (depth > 8 || v instanceof TvImg) return v;
  if (typeof v === "string") {
    const p = tvParse(v);
    return p === undefined ? v : tvUnwrap(p, depth + 1);
  }
  if (Array.isArray(v)) return v.map(x => tvUnwrap(x, depth + 1));
  if (!v || typeof v !== "object") return v;
  if (tvIsMcpResult(v)) {
    const parts = v.content.map(c => {
      if (c.type === "text") return tvUnwrap(String(c.text == null ? "" : c.text), depth + 1);
      if (c.type === "image" && typeof c.data === "string")
        return new TvImg("data:" + (/^image\/[a-z0-9.+-]+$/i.test(c.mimeType || "") ? c.mimeType : "image/png") + ";base64," + c.data);
      if (c.type === "resource_link" && typeof c.uri === "string") return c.uri;
      return tvUnwrap(c, depth + 1);
    });
    const held = parts.length === 1 ? parts[0] : parts;
    if (!v.isError && v.structuredContent === undefined) return held;
    const o = {};
    if (v.isError) o.isError = true;
    o.content = held;
    if (v.structuredContent !== undefined) o.structuredContent = tvUnwrap(v.structuredContent, depth + 1);
    return o;
  }
  const o = {};
  for (const k of Object.keys(v)) o[k] = tvUnwrap(v[k], depth + 1);
  return o;
}

function tvIsUrl(s) { return /^https?:\/\/[^\s"'<>]+$/i.test(s); }
function tvIsImageUrl(s) {
  try { return /\.(png|jpe?g|gif|webp|avif|svg|bmp)$/i.test(new URL(s).pathname); } catch { return false; }
}
/* A picture packed into the text: nothing to fetch. (Its size is bounded
   by TV_MAX_TREE, as everything drawn is.) */
function tvIsDataImage(s) { return /^data:image\/(png|jpeg|jpg|gif|webp|avif|bmp);base64,[A-Za-z0-9+\/]+=*$/i.test(s); }

/* A key that names a picture: cover, thumbnails, imageUrl, og:image,
   sprite_sheet -- by its words, camelCase or snake_case. */
const TV_PIC_WORDS = /^(cover|covers|image|images|img|imgs|thumb|thumbs|thumbnail|thumbnails|icon|icons|avatar|avatars|picture|pictures|pic|pics|photo|photos|poster|posters|logo|logos|banner|banners|sprite|sprites|art|artwork|artworks|screenshot|screenshots)$/;
function tvKeyNamesPicture(key) {
  return typeof key === "string" && key.replace(/([a-z0-9])([A-Z])/g, "$1_$2").toLowerCase()
    .split(/[^a-z0-9]+/).some(w => TV_PIC_WORDS.test(w));
}
/* Whether the URL under this key (or array item of this key, or url of
   an object under this key) is a picture's. */
function tvHintsPicture(key, opt) {
  if (typeof key !== "string") return tvKeyNamesPicture(opt.pkey);
  return tvKeyNamesPicture(key) || (/^(url|uri|src|href|link)$/i.test(key) && tvKeyNamesPicture(opt.pkey));
}

/* A picture, opening full size; "" past the part's TV_MAX_PICS. */
function tvPic(src, opt) {
  /* fetched pictures are a result's only, whoever asks (a data: one
     fetches nothing) */
  if (!/^data:/i.test(src) && !opt.result) return "";
  if (opt.pics.n >= TV_MAX_PICS) return "";
  opt.pics.n++;
  const img = '<img class="tv-img" src="' + tvEsc(src) + '" alt="" loading="lazy" referrerpolicy="no-referrer">';
  /* a data: picture is not a link: browsers will not open one in a tab */
  return /^data:/i.test(src) ? '<span class="tv-pic">' + img + "</span>"
    : '<a class="tv-pic" href="' + tvEsc(src) + '" target="_blank" rel="noopener noreferrer">' + img + "</a>";
}
function tvPicStrip(urls, opt) {
  const h = (urls || []).map(u => tvPic(u, opt)).join("");
  return h ? '<div class="tv-pics">' + h + "</div>" : "";
}

/* A URL's end, as the chat's autolinks find it (GFM, quotes added):
   trailing punctuation, and a ) it did not open, are the text's. */
function tvTrimUrl(u) {
  for (;;) {
    const last = u.slice(-1);
    if (/[.,;:!?'"*_~]/.test(last)) { u = u.slice(0, -1); continue; }
    if (last === ")" && u.split("(").length < u.split(")").length) { u = u.slice(0, -1); continue; }
    return u;
  }
}
/* Text, escaped, its http(s) URLs links -- the text itself unchanged, so
   a selection or Copy takes the same -- and, given a list, the URLs that
   name an image put in it for pictures. */
function tvLinkText(s, pics) {
  const re = /https?:\/\/[^\s"'<>`]+/g;
  let h = "", at = 0, m;
  while ((m = re.exec(s))) {
    const url = tvTrimUrl(m[0]);
    if (!/^https?:\/\/[^/?#]/i.test(url)) continue;
    h += tvEsc(s.slice(at, m.index)) + '<a class="tv-u" href="' + tvEsc(url) + '" target="_blank" rel="noopener noreferrer">' +
         tvEsc(url) + "</a>";
    at = m.index + url.length;
    if (pics && tvIsImageUrl(url) && pics.indexOf(url) < 0) pics.push(url);
  }
  return h + tvEsc(s.slice(at));
}
function tvCut(s) {
  return s.length > TV_MAX_STR ? s.slice(0, TV_MAX_STR) + "\n… " + (s.length - TV_MAX_STR).toLocaleString() + " more characters (Raw has them all)" : s;
}

/* One member: its key (an object's name, or an array's index), then its
   value -- a leaf on the key's line, a block, or a fold. */
function tvNode(v, key, depth, opt) {
  const k = key === undefined ? "" :
    '<span class="tv-k' + (typeof key === "number" ? " tv-i" : "") + '">' + tvEsc(key) + "</span>";
  const img = v instanceof TvImg && /^data:image\//i.test(v.src) ? v.src :
              typeof v === "string" && tvIsDataImage(v) ? v : "";
  if (img) return '<div class="tv-l">' + k + (tvPic(img, opt) || '<span class="tv-lit">an image (Raw has it)</span>') + "</div>";
  if (typeof v === "string") {
    const pics = opt.result ? [] : null;
    /* a URL is one line however long, and a picture by its key however
       long: a signed CDN address under coverUrl runs past 160, and the
       block's scan of its text only knows extensions */
    if (tvIsUrl(v)) {
      const pic = opt.result && (tvIsImageUrl(v) || tvHintsPicture(key, opt)) ? tvPic(v, opt) : "";
      return '<div class="tv-l">' + k + '<a class="tv-u" href="' + tvEsc(v) + '" target="_blank" rel="noopener noreferrer">' +
             tvEsc(v) + "</a>" + pic + "</div>";
    }
    if (/\n/.test(v) || v.length > 160) {
      const lang = opt.lang && /^(code|script|command|cmd|source|body)$/i.test(String(key)) ? opt.lang : "";
      return '<div class="tv-blk">' + (k || lang ? '<div class="tv-bh">' + k +
             (lang ? '<span class="tv-lang">' + tvEsc(lang) + "</span>" : "") + "</div>" : "") +
             '<pre class="tv-str">' + tvLinkText(tvCut(v), pics) + "</pre>" + tvPicStrip(pics, opt) + "</div>";
    }
    return '<div class="tv-l">' + k + '<span class="tv-s">' + tvLinkText(v, pics) + "</span>" + tvPicStrip(pics, opt) + "</div>";
  }
  if (typeof v === "number") return '<div class="tv-l">' + k + '<span class="tv-num">' + tvEsc(v) + "</span></div>";
  if (v === null || typeof v === "boolean") return '<div class="tv-l">' + k + '<span class="tv-lit">' + v + "</span></div>";
  if (typeof v !== "object") return '<div class="tv-l">' + k + '<span class="tv-s">' + tvEsc(String(v)) + "</span></div>";
  const arr = Array.isArray(v);
  const keys = arr ? null : Object.keys(v);
  const n = arr ? v.length : keys.length;
  if (!n) return '<div class="tv-l">' + k + '<span class="tv-lit">' + (arr ? "[]" : "{}") + "</span></div>";
  /* nesting past TV_MAX_DEPTH is not drawn: each level is a call, and a
     result nested thousands deep would overflow the stack mid-reply */
  if (depth >= TV_MAX_DEPTH)
    return '<div class="tv-l">' + k + '<span class="tv-more">… nested deeper (Raw has it)</span></div>';
  /* a short list of plain values on one line: [1, 2, three] */
  if (arr && n <= 12 && v.every(x => typeof x === "number" || typeof x === "boolean" ||
                                    (typeof x === "string" && x.length <= 40 && !/\n/.test(x) && !/https?:\/\//i.test(x)))) {
    const line = v.map(x => typeof x === "string" ? '<span class="tv-s">' + tvEsc(x) + "</span>"
                                                  : '<span class="tv-num">' + tvEsc(String(x)) + "</span>").join('<span class="tv-p">, </span>');
    if (line.length < 2000) return '<div class="tv-l">' + k + '<span class="tv-p">[</span>' + line + '<span class="tv-p">]</span></div>';
  }
  const sub = Object.assign({}, opt, {   /* (pics is shared: the cap is the part's) */
    lang: !arr && typeof v.lang === "string" ? v.lang : !arr && typeof v.language === "string" ? v.language : opt.lang,
    pkey: typeof key === "string" ? key : opt.pkey });
  return '<details class="tv-d"' + (depth < TV_OPEN_DEPTH ? " open" : "") + "><summary>" + k +
         '<span class="tv-cnt">' + (arr ? n + (n === 1 ? " item" : " items") : n + (n === 1 ? " key" : " keys")) + "</span></summary>" +
         '<div class="tv-kids">' + tvKids(v, depth + 1, sub) + "</div></details>";
}

/* The lang a block of this object is labelled with: not drawn again. */
function tvLabelsBlock(v) {
  return Object.keys(v).some(k => /^(code|script|command|cmd|source|body)$/i.test(k) &&
                                  typeof v[k] === "string" && (/\n/.test(v[k]) || v[k].length > 160));
}

function tvKids(v, depth, opt) {
  const arr = Array.isArray(v);
  let keys = arr ? v.map((_, i) => i) : Object.keys(v);
  if (!arr && tvLabelsBlock(v))
    keys = keys.filter(k => !((k === "lang" || k === "language") && typeof v[k] === "string"));
  let h = keys.slice(0, TV_MAX_ITEMS).map(key => tvNode(v[key], key, depth, opt)).join("");
  if (keys.length > TV_MAX_ITEMS)
    h += '<div class="tv-more">… ' + (keys.length - TV_MAX_ITEMS) + " more (Raw has them all)</div>";
  return h;
}

/* What to draw for a part's text: {html} when it reads better drawn,
   null when it is best as it came (plain text, or too big to draw). */
function tvView(text, kind) {
  /* whatever goes wrong drawing, the part is shown as it came: a reply is
     never left undrawn for one card */
  try { return tvViewOf(text, kind); } catch { return null; }
}
function tvViewOf(text, kind) {
  const raw = String(text == null ? "" : text);
  if (raw.length > TV_MAX_TREE) return null;
  const opt = { result: kind === "result", lang: "", pkey: "", pics: { n: 0 } };
  if (tvIsDataImage(raw.trim())) return { html: '<div class="tv-tree">' + tvNode(raw.trim(), undefined, 0, opt) + "</div>" };
  const v = tvParse(raw);
  if (v === undefined) return null;
  const u = tvUnwrap(v);
  if (typeof u === "string") {
    const pics = opt.result ? [] : null;
    return { html: '<pre class="tv-str">' + tvLinkText(tvCut(u), pics) + "</pre>" + tvPicStrip(pics, opt) };
  }
  if (u && typeof u === "object" && !(u instanceof TvImg)) {
    const keys = Array.isArray(u) ? u : Object.keys(u);
    if (!keys.length) return null;
    if (!Array.isArray(u)) opt.lang = typeof u.lang === "string" ? u.lang : typeof u.language === "string" ? u.language : "";
    return { html: '<div class="tv-tree">' + tvKids(u, 0, opt) + "</div>" };
  }
  return { html: '<div class="tv-tree">' + tvNode(u, undefined, 0, opt) + "</div>" };
}

/* One part of a tool card: its label, Raw (when drawn) and Copy, the view,
   and the text as it came. kind: "args" | "result" | "error". */
function tvSection(label, text, kind) {
  const raw = String(text == null ? "" : text).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
  const view = kind === "error" ? null : tvView(raw, kind);
  /* text as it came: its URLs links (and, in a result, its images' pictures
     after it); the text itself, which Copy takes, unchanged */
  const pics = !view && kind === "result" ? [] : null;
  return '<div class="tv-sec' + (kind === "error" ? " err" : "") + '"><div class="tv-sh"><span class="tc-h">' + tvEsc(label) + "</span>" +
         (view ? '<button type="button" class="tv-btn" data-tv-raw aria-pressed="false" title="Show it exactly as it came">Raw</button>' : "") +
         '<button type="button" class="tv-btn" data-tv-copy title="Copy it as it came">Copy</button></div>' +
         (view ? '<div class="tv-view">' + view.html + '</div><pre class="tv-raw" hidden>' + tvEsc(raw) + "</pre>"
               : '<pre class="tv-raw">' + (raw ? tvLinkText(raw, pics) : "(no output)") + "</pre>" + tvPicStrip(pics, { result: kind === "result", pics: { n: 0 } })) +
         "</div>";
}

/* A part shown as it came (on) or drawn (off). */
function tvSetRaw(sec, on) {
  const raw = sec.querySelector(".tv-raw"), view = sec.querySelector(".tv-view"),
        b = sec.querySelector("[data-tv-raw]");
  if (!raw || !view || !b) return;
  raw.hidden = !on;
  view.hidden = on;
  b.setAttribute("aria-pressed", String(on));
  b.textContent = on ? "Formatted" : "Raw";
}

/* What the reader did inside a bubble's cards -- which parts show Raw,
   which folds are open or shut -- by card and part, so a redraw (the
   bubble's HTML replaced as the turn streams, or the transcript drawn
   again when it ends) puts it back. Only on a part with the same text: a
   redraw of another chat in its place gets nothing. The pages keep which
   cards are open themselves. */
const TV_CARDS = "details.tool-card, details.tcard";
function tvPartKey(card, ci, sec) {
  const h = sec.querySelector(".tc-h");
  return ci + "/" + (h ? h.textContent : "");
}
function tvSaveState(root) {
  const st = new Map();
  root.querySelectorAll(TV_CARDS).forEach((card, ci) => {
    card.querySelectorAll(".tv-sec").forEach(sec => {
      const b = sec.querySelector("[data-tv-raw]");
      const raw = sec.querySelector(".tv-raw");
      st.set(tvPartKey(card, ci, sec), { raw: !!b && b.getAttribute("aria-pressed") === "true",
                                         folds: [...sec.querySelectorAll("details.tv-d")].map(d => d.open),
                                         text: raw ? raw.textContent : "" });
    });
  });
  return st;
}
function tvRestoreState(root, st) {
  if (!st || !st.size) return;
  root.querySelectorAll(TV_CARDS).forEach((card, ci) => {
    card.querySelectorAll(".tv-sec").forEach(sec => {
      const s = st.get(tvPartKey(card, ci, sec)), raw = sec.querySelector(".tv-raw");
      if (!s || !raw || raw.textContent !== s.text) return;
      if (s.raw) tvSetRaw(sec, true);
      /* the same text draws the same folds, in the same order */
      const folds = sec.querySelectorAll("details.tv-d");
      if (folds.length === s.folds.length) folds.forEach((d, i) => { d.open = s.folds[i]; });
    });
  });
}

/* Raw and Copy, wherever a card is drawn (cards are redrawn as a turn
   streams, so the buttons are not wired one by one). */
document.addEventListener("click", e => {
  const b = e.target && e.target.closest && e.target.closest("[data-tv-raw],[data-tv-copy]");
  if (!b) return;
  const sec = b.closest(".tv-sec");
  if (!sec) return;
  const raw = sec.querySelector(".tv-raw");
  if (b.hasAttribute("data-tv-raw")) {
    tvSetRaw(sec, raw.hidden);
    return;
  }
  const done = t => { b.textContent = t; setTimeout(() => { b.textContent = "Copy"; }, 1200); };
  if (navigator.clipboard && navigator.clipboard.writeText)
    navigator.clipboard.writeText(raw.textContent).then(() => done("Copied"), () => done("Copy failed"));
});

/* A picture that does not load -- a probe of a URL whose key only named a
   picture, a host that is down -- is taken away, its link with it. (Error
   events do not bubble: caught on the way down.) */
document.addEventListener("error", e => {
  const t = e.target;
  if (!t || !t.classList || !t.classList.contains("tv-img")) return;
  (t.closest(".tv-pic") || t).style.display = "none";
}, true);
