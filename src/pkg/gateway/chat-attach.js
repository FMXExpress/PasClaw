/* ChatAttach -- file attachments for the chat composers.

   ONE copy of this logic serves both pages: scripts/gen-chat-attach.py
   writes this file into webui.html and desktop.html between the
   BEGIN/END GENERATED CHAT ATTACH markers, and `make lint-chat-attach`
   fails when either copy differs from this file. Edit here, then re-run
   the script. Each page styles the class names below with its own tokens.

   Chat content is plain text end to end, so an attachment becomes part of
   the user's message, in one of two shapes:

     - A text file (by type or extension, and a NUL / UTF-8 sniff of its
       first 8 KB) up to 256 KB is inlined for the model as a fenced block:
           Attached file: notes.txt
           ```
           <contents>
           ```
     - Anything else -- an image, a video, a PDF, an archive, a text file
       too big to inline -- is never read as text. It is uploaded into the
       workspace (POST /v1/uploads) and the message names the path, so the
       agent can use its file and shell tools on it:
           Attached file: uploads/<chat>/clip.mp4 (video/mp4, 12.3 MB) -- saved in the workspace at that path

   The transcript never shows a file's body: parse() reads those blocks
   back out of a stored user turn and renderCards() draws them as compact
   cards (icon, name, size; View for a text file's contents), so a reloaded
   conversation looks like the live one. */
const ChatAttach = (() => {
  "use strict";
  const INLINE_MAX = 256 * 1024;            // characters of text inlined into a message
  const UPLOAD_MAX = 64 * 1024 * 1024;      // the gateway's cap for POST /v1/uploads
  const SNIFF_BYTES = 8192;
  const PASTE_TO_FILE_CHARS = 1500;         // a longer text paste becomes an attachment
  const HEAD = "Attached file: ";
  const SAVED = " -- saved in the workspace at that path";
  const PATH_RE = /^(\S+) \(([^(),\n]+), ([^(),\n]+)\) -- saved in the workspace at that path\.?$/;

  const TEXT_EXT = new Set(("txt text md markdown mdx rst adoc org log out csv tsv json jsonl ndjson geojson " +
    "xml xsd xsl yaml yml toml ini cfg conf config env properties editorconfig gitignore gitattributes " +
    "dockerignore npmrc htm html xhtml css scss sass less styl js mjs cjs jsx ts tsx mts cts vue svelte astro " +
    "py pyi pyw rb php pl pm t lua r jl go rs c h cc cpp cxx hpp hh hxx ipp cs fs fsx vb java kt kts scala " +
    "groovy gradle swift m mm dart zig nim ex exs erl hrl hs elm clj cljs edn lisp el scm ml mli " +
    "pas pp p dpr dpk dproj inc lpr lpi lpk dfm fmx lfm sh bash zsh fish ksh csh ps1 psm1 psd1 bat cmd " +
    "awk sed sql prisma graphql gql proto thrift tf tfvars hcl nix cmake mk mak make dockerfile " +
    "diff patch tex bib sty cls srt vtt sub ass svg lock sum mod cabal opam spec rc manifest plist " +
    "asm s nasm v sv vhd vhdl tcl bzl bazel star cue jsonnet ipynb http rest").split(" "));
  const BINARY_EXT = new Set(("png jpg jpeg gif webp bmp tif tiff ico icns heic heif avif psd raw cr2 nef " +
    "mp4 m4v mov avi mkv webm wmv flv mpg mpeg 3gp ogv mp3 wav flac aac m4a ogg oga opus wma aiff mid midi " +
    "pdf doc docx xls xlsx ppt pptx odt ods odp rtf epub pages numbers key " +
    "zip gz tgz bz2 xz 7z rar tar zst lz lzma cab iso dmg img apk ipa jar war deb rpm msi " +
    "exe dll so dylib a o obj lib bin dat db sqlite sqlite3 mdb wasm class pyc pyo " +
    "ttf otf woff woff2 eot glb gltf fbx blend stl 3ds dwg dxf").split(" "));
  const MIME_BY_EXT = {
    png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg", gif: "image/gif", webp: "image/webp",
    bmp: "image/bmp", svg: "image/svg+xml", ico: "image/x-icon", avif: "image/avif", heic: "image/heic",
    tif: "image/tiff", tiff: "image/tiff",
    mp4: "video/mp4", m4v: "video/mp4", mov: "video/quicktime", webm: "video/webm", mkv: "video/x-matroska",
    avi: "video/x-msvideo", mpg: "video/mpeg", mpeg: "video/mpeg", ogv: "video/ogg",
    mp3: "audio/mpeg", wav: "audio/wav", flac: "audio/flac", aac: "audio/aac", m4a: "audio/mp4",
    ogg: "audio/ogg", oga: "audio/ogg", opus: "audio/opus",
    pdf: "application/pdf", zip: "application/zip", gz: "application/gzip", tgz: "application/gzip",
    "7z": "application/x-7z-compressed", rar: "application/vnd.rar", tar: "application/x-tar",
    json: "application/json", csv: "text/csv", md: "text/markdown", txt: "text/plain",
    html: "text/html", htm: "text/html", xml: "application/xml",
  };

  const extOf = name => { const m = /\.([^./\\]+)$/.exec(String(name || "")); return m ? m[1].toLowerCase() : ""; };
  const baseName = p => String(p || "").split(/[\\/]/).pop();

  function fmtSize(n) {
    n = Number(n) || 0;
    if (n < 1024) return n + " B";
    if (n < 1024 * 1024) return (n / 1024).toFixed(n < 10 * 1024 ? 1 : 0) + " KB";
    if (n < 1024 * 1024 * 1024) return (n / 1048576).toFixed(1) + " MB";
    return (n / 1073741824).toFixed(1) + " GB";
  }
  /* The type named in the message. Only a plain type/subtype: anything
     else (parameters, a stray comma) would not read back out of it. */
  function mimeOf(name, type) {
    const t = String(type || "").toLowerCase();
    if (/^[a-z0-9.+-]+\/[a-z0-9.+-]+$/.test(t)) return t;
    return MIME_BY_EXT[extOf(name)] || "application/octet-stream";
  }

  /* What a file is, for its icon and colour: image, video, audio, pdf,
     archive, code, data, text or file. */
  function kindOf(name, mime) {
    const e = extOf(name), t = String(mime || "").toLowerCase();
    if (t.startsWith("image/") || /^(png|jpe?g|gif|webp|bmp|svg|ico|avif|heic|tiff?)$/.test(e)) return "image";
    if (t.startsWith("video/") || /^(mp4|m4v|mov|avi|mkv|webm|wmv|flv|mpe?g|3gp|ogv)$/.test(e)) return "video";
    if (t.startsWith("audio/") || /^(mp3|wav|flac|aac|m4a|ogg|oga|opus|wma|aiff|midi?)$/.test(e)) return "audio";
    if (t === "application/pdf" || e === "pdf") return "pdf";
    if (/zip|compressed|x-tar|gzip|x-7z|rar/.test(t) || /^(zip|gz|tgz|bz2|xz|7z|rar|tar|zst|jar|apk|deb|rpm|iso|dmg)$/.test(e)) return "archive";
    if (/^(json|jsonl|ndjson|csv|tsv|xml|yaml|yml|toml|ini|sql|db|sqlite)$/.test(e)) return "data";
    if (TEXT_EXT.has(e) && !/^(txt|text|md|markdown|rst|log|out|adoc|org|srt|vtt)$/.test(e)) return "code";
    if (TEXT_EXT.has(e) || t.startsWith("text/")) return "text";
    return "file";
  }
  /* A short type word for a chip or card: "MP4 video", "PNG image", "PDF". */
  function typeLabel(name, mime) {
    const k = kindOf(name, mime), e = extOf(name).toUpperCase();
    const word = { image: "image", video: "video", audio: "audio", archive: "archive",
                   code: "source", data: "data", text: "text", pdf: "", file: "file" }[k];
    if (k === "pdf") return "PDF";
    return e ? (e + " " + word) : word;
  }

  /* ---- icons: 16px line drawings in currentColor ---- */
  const DOC = '<path d="M4 2.5h5l3 3v8H4z"/><path d="M9 2.5v3h3"/>';
  const ICONS = {
    file: DOC,
    text: DOC + '<path d="M6 8.5h4M6 10.75h4"/>',
    code: DOC + '<path d="M6.75 8.25 5.5 9.75l1.25 1.5M9.25 8.25l1.25 1.5-1.25 1.5"/>',
    data: DOC + '<path d="M5.75 8h4.5v4h-4.5zM5.75 10h4.5M8 8v4"/>',
    pdf: DOC + '<path d="M6 9h4M6 11h2.5"/>',
    archive: DOC + '<path d="M7 2.5v1M7 4.5v1M7 6.5v1"/><path d="M6.25 8.5h1.5v2h-1.5z"/>',
    image: '<path d="M2.5 3.5h11v9h-11z"/><path d="m2.5 10.5 3-3 3 3 2-2 3 3"/><circle cx="10.25" cy="6.25" r="1"/>',
    video: '<path d="M2 4.5h8.5v7H2z"/><path d="M10.5 7 14 5v6l-3.5-2"/>',
    audio: '<path d="M6 11.5V4l6.5-1.5V10"/><circle cx="4.5" cy="11.5" r="1.5"/><circle cx="11" cy="10" r="1.5"/>',
    clip: '<path d="M13 7.5 8.1 12.4a3 3 0 0 1-4.25-4.25L8.9 3.1a2 2 0 0 1 2.85 2.85L6.8 10.9a1 1 0 0 1-1.4-1.4L9.9 5"/>',
  };
  function iconSvg(kind) {
    return '<svg class="att-svg" viewBox="0 0 16 16" width="16" height="16" aria-hidden="true" fill="none" ' +
           'stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round">' +
           (ICONS[kind] || ICONS.file) + "</svg>";
  }
  function mk(tag, cls, text) {
    const n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text != null) n.textContent = text;
    return n;
  }

  /* ---- is it text? ---- */
  function looksBinary(bytes) {
    if (!bytes.length) return false;
    let ctl = 0;
    for (let i = 0; i < bytes.length; i++) {
      const b = bytes[i];
      if (b === 0) return true;
      if (b < 32 && b !== 9 && b !== 10 && b !== 13 && b !== 12 && b !== 27) ctl++;
    }
    if (ctl / bytes.length > 0.1) return true;
    try { new TextDecoder("utf-8", { fatal: true }).decode(bytes, { stream: true }); }
    catch { return true; }
    return false;
  }
  async function sniffText(file) {
    const head = new Uint8Array(await file.slice(0, SNIFF_BYTES).arrayBuffer());
    return !looksBinary(head);
  }
  /* "text" (inline it), "binary" (upload it) -- from the type and the
     extension, with the first bytes as the judge whenever the file claims
     to be text or says nothing. A .txt full of NULs is binary; a Makefile
     with no extension is text. */
  async function classify(file) {
    const e = extOf(file.name), t = String(file.type || "").toLowerCase();
    const saysText = TEXT_EXT.has(e) || t.startsWith("text/") ||
      /^application\/(json|xml|javascript|x-javascript|ecmascript|x-sh|x-shellscript|x-yaml|yaml|toml|sql|x-sql|graphql|x-httpd-php|x-perl|x-python|x-ruby|ld\+json|xhtml\+xml|x-tex)$/.test(t) ||
      /\+(json|xml)$/.test(t);
    const saysBinary = BINARY_EXT.has(e) ||
      (!saysText && /^(image|video|audio|font|model)\//.test(t)) ||
      (!saysText && /^application\/(pdf|zip|gzip|x-7z|vnd\.|msword|octet-stream|x-tar|x-rar|wasm|x-msdownload|java-archive)/.test(t));
    if (saysBinary && !saysText) return "binary";
    try { return (await sniffText(file)) ? "text" : "binary"; }
    catch { return "binary"; }
  }

  /* ---- the message text ---- */
  function fenceFor(content) {
    let longest = 0;
    const runs = String(content).match(/`+/g);
    if (runs) for (const r of runs) longest = Math.max(longest, r.length);
    return "`".repeat(Math.max(3, longest + 1));
  }
  function inlineBlock(name, content) {
    const fence = fenceFor(content);
    return HEAD + name + "\n" + fence + "\n" + content + "\n" + fence;
  }
  function pathBlock(path, mime, size) {
    return HEAD + path + " (" + mime + ", " + fmtSize(size) + ")" + SAVED;
  }

  /* The attachment blocks at the start of a user turn, and the text the
     person typed after them. Accepts the older shape too (always a bare
     ``` fence), so stored conversations render the same way. */
  function parse(text) {
    const s = String(text == null ? "" : text);
    const atts = [];
    let i = 0;
    while (s.startsWith(HEAD, i)) {
      const nl = s.indexOf("\n", i);
      const lineEnd = nl < 0 ? s.length : nl;
      const head = s.slice(i + HEAD.length, lineEnd);
      const pm = PATH_RE.exec(head);
      let next;
      if (pm) {
        atts.push({ type: "file", path: pm[1], name: baseName(pm[1]), mime: pm[2], size: pm[3] });
        next = lineEnd;
      } else {
        if (nl < 0 || !head.trim()) break;
        const fl = s.indexOf("\n", nl + 1);
        if (fl < 0) break;
        const fence = s.slice(nl + 1, fl);
        if (!/^`{3,}$/.test(fence)) break;
        let close = -1;
        for (let k = s.indexOf("\n" + fence, fl); k >= 0; k = s.indexOf("\n" + fence, k + 1)) {
          const after = k + 1 + fence.length;
          if (after === s.length || s[after] === "\n") { close = k; break; }
        }
        if (close < 0) break;
        atts.push({ type: "text", name: head, content: close > fl ? s.slice(fl + 1, close) : "" });
        next = close + 1 + fence.length;
      }
      i = next;
      if (s[i] === "\n") i++;
      if (s[i] === "\n") i++;
    }
    return { atts, text: s.slice(i) };
  }
  /* One line for places that show a message without its cards (a steering
     note, the input history): the typed text, and how many files. */
  function summary(text) {
    const p = parse(text);
    if (!p.atts.length) return String(text == null ? "" : text);
    const n = p.atts.length;
    const files = n === 1 ? p.atts[0].name : n + " files";
    return (p.text.trim() ? p.text.trim() + "  " : "") + "[attached: " + files + "]";
  }

  /* ---- the transcript's cards ---- */
  const thumbCache = new Map();             // workspace path -> object URL
  function lineCount(s) { return s ? String(s).split("\n").length : 0; }
  /* opts: token() (the bearer token, for an uploaded image's preview and
     Download), actClass (extra classes for the card buttons). */
  function renderCards(atts, opts) {
    opts = opts || {};
    const act = label => {
      const btn = mk("button", "att-act" + (opts.actClass ? " " + opts.actClass : ""), label);
      btn.type = "button";
      return btn;
    };
    const box = mk("div", "att-cards");
    for (const a of atts) {
      const card = mk("div", "att-card " + (a.type === "text" ? "is-text" : "is-file"));
      const kind = a.type === "text" ? (kindOf(a.name, "") === "file" ? "text" : kindOf(a.name, "")) : kindOf(a.name, a.mime);
      card.dataset.kind = kind;
      const ico = mk("span", "att-ico"); ico.innerHTML = iconSvg(kind);
      const meta = mk("span", "att-meta");
      const nm = mk("span", "att-name", a.name); nm.title = a.type === "file" ? a.path : a.name;
      meta.appendChild(nm);
      const sub = a.type === "text"
        ? lineCount(a.content) + (lineCount(a.content) === 1 ? " line" : " lines") + " · " +
          fmtSize(new Blob([a.content]).size)
        : typeLabel(a.name, a.mime) + " · " + a.size + " · in the workspace";
      meta.appendChild(mk("span", "att-sub", sub));
      card.appendChild(ico); card.appendChild(meta);
      if (a.type === "text") {
        const view = mk("pre", "att-view", a.content);
        view.hidden = true;
        const btn = act("View");
        btn.setAttribute("aria-expanded", "false");
        btn.addEventListener("click", e => {
          e.stopPropagation();
          view.hidden = !view.hidden;
          btn.textContent = view.hidden ? "View" : "Hide";
          btn.setAttribute("aria-expanded", String(!view.hidden));
        });
        card.appendChild(btn);
        card.appendChild(view);
      } else {
        if (kind === "image" && opts.token) {
          /* A small preview of an uploaded image, fetched with the token
             like every other /v1 read. Never a player for video or audio. */
          const show = url => { const img = mk("img", "att-thumb"); img.alt = ""; img.src = url; ico.replaceWith(img); };
          if (thumbCache.has(a.path)) show(thumbCache.get(a.path));
          else fetchFile(a.path, opts.token).then(b => {
            /* The download route says octet-stream; the card knows the type. */
            if (!b || !b.size) return;
            const url = URL.createObjectURL(new Blob([b], { type: a.mime }));
            thumbCache.set(a.path, url); show(url);
          }).catch(() => {});
        }
        if (opts.token) {
          const dl = act("Download");
          dl.title = "Download " + a.path;
          dl.addEventListener("click", async e => {
            e.stopPropagation();
            try {
              const b = await fetchFile(a.path, opts.token);
              if (!b) throw new Error("not found");
              const link = document.createElement("a");
              link.href = URL.createObjectURL(b); link.download = a.name;
              document.body.appendChild(link); link.click(); link.remove();
              setTimeout(() => URL.revokeObjectURL(link.href), 5000);
            } catch (err) { dl.textContent = "Not available"; dl.disabled = true; }
          });
          card.appendChild(dl);
        }
      }
      box.appendChild(card);
    }
    return box;
  }
  async function fetchFile(path, token) {
    const t = typeof token === "function" ? token() : token;
    const r = await fetch("/v1/fs/download?path=" + encodeURIComponent(path),
                          { headers: t ? { authorization: "Bearer " + t } : {} });
    return r.ok ? await r.blob() : null;
  }
  /* A user turn's body: its attachments as cards, then what was typed.
     Plain text when there are none. True when cards were drawn. */
  function fillUserBody(el, text, opts) {
    const p = parse(text);
    if (!p.atts.length) { el.textContent = text == null ? "" : String(text); return false; }
    el.textContent = "";
    el.classList.add("has-att");
    el.appendChild(renderCards(p.atts, opts));
    const rest = p.text.replace(/^\s+|\s+$/g, "");
    if (rest) el.appendChild(mk("div", "att-text", rest));
    return true;
  }

  /* ---- the composer's tray ----
     opts: chips (element the chips go in), input (the textarea: paste),
     drop (element files can be dropped on), highlight (element marked
     .att-drop while a drag is over; defaults to drop), button (opens the
     file picker), picker (an <input type=file> to use; one is made when
     absent), session() (the chat the uploads belong to), token() (the
     bearer token, or ""), onChange(). */
  function createTray(opts) {
    const items = [];
    let pickN = 0, waiting = false;
    const chips = opts.chips;
    let picker = opts.picker;
    if (!picker) {
      picker = document.createElement("input");
      picker.type = "file"; picker.multiple = true; picker.hidden = true;
      (opts.chips.parentNode || document.body).appendChild(picker);
    }
    picker.classList.add("att-picker");
    picker.addEventListener("change", () => { addFiles(picker.files); picker.value = ""; });
    if (opts.button) opts.button.addEventListener("click", () => picker.click());

    const changed = () => { render(); if (opts.onChange) opts.onChange(); };
    function remove(it) {
      const k = items.indexOf(it);
      if (k < 0) return;
      items.splice(k, 1);
      if (it.xhr && it.state === "uploading") { try { it.xhr.abort(); } catch {} }
      if (it.thumb) URL.revokeObjectURL(it.thumb);
      changed();
    }
    function subOf(it) {
      switch (it.state) {
        case "reading": return "Reading…";
        case "uploading": return "Uploading " + Math.round((it.progress || 0) * 100) + "%";
        case "error": return it.error || "Failed";
        case "text": return lineCount(it.content) + (lineCount(it.content) === 1 ? " line" : " lines") +
                            " · " + fmtSize(it.size);
        default: return fmtSize(it.size) + " · " + typeLabel(it.name, it.mime);
      }
    }
    function render() {
      chips.textContent = "";
      for (const it of items) {
        const chip = mk("div", "att-chip is-" + it.state);
        chip.dataset.kind = it.kind;
        chip.title = it.name + " — " + fmtSize(it.size) +
                     (it.path ? "\nSaved as " + it.path : "") + (it.error ? "\n" + it.error : "");
        if (it.thumb) { const img = mk("img", "att-thumb"); img.alt = ""; img.src = it.thumb; chip.appendChild(img); }
        else { const ico = mk("span", "att-ico"); ico.innerHTML = iconSvg(it.kind); chip.appendChild(ico); }
        const meta = mk("span", "att-meta"), sub = mk("span", "att-sub", subOf(it));
        meta.appendChild(mk("span", "att-name", it.name));
        meta.appendChild(sub);
        chip.appendChild(meta);
        it.subEl = sub; it.fillEl = null;
        const x = mk("button", "att-x", "×");
        x.type = "button"; x.title = "Remove"; x.setAttribute("aria-label", "Remove " + it.name);
        x.addEventListener("click", e => { e.preventDefault(); e.stopPropagation(); remove(it); });
        chip.appendChild(x);
        if (it.state === "uploading") {
          const bar = mk("span", "att-bar"), fill = mk("span");
          fill.style.width = Math.round((it.progress || 0) * 100) + "%";
          bar.appendChild(fill); chip.appendChild(bar);
          it.fillEl = fill;
        }
        chips.appendChild(chip);
      }
    }
    function upload(it) {
      it.state = "uploading"; it.progress = 0;
      const session = (opts.session && opts.session()) || "chat";
      const xhr = new XMLHttpRequest();
      it.xhr = xhr;
      it.done = new Promise(resolve => {
        const failed = msg => { it.state = "error"; it.error = msg; changed(); resolve(); };
        xhr.upload.onprogress = e => {
          if (!e.lengthComputable || it.state !== "uploading") return;
          it.progress = e.loaded / e.total;
          /* Just the bar and the percentage: a full redraw per progress
             event would rebuild every chip, thumbnails included. */
          if (it.subEl) it.subEl.textContent = subOf(it);
          if (it.fillEl) it.fillEl.style.width = Math.round(it.progress * 100) + "%";
        };
        xhr.onload = () => {
          let j = null;
          try { j = JSON.parse(xhr.responseText); } catch {}
          if (xhr.status === 200 && j && j.path) { it.state = "ready"; it.path = j.path; }
          else {
            it.state = "error";
            it.error = (j && (j.message || j.error)) ? String(j.message || j.error) :
                       "Upload failed (HTTP " + xhr.status + ")";
          }
          changed(); resolve();
        };
        xhr.onerror = () => failed("Upload failed: the gateway did not answer");
        xhr.onabort = () => resolve();
        try {
          xhr.open("POST", "/v1/uploads?session=" + encodeURIComponent(session) +
                           "&name=" + encodeURIComponent(it.name));
          xhr.setRequestHeader("Content-Type", "application/octet-stream");
          const t = opts.token && opts.token();
          if (t) xhr.setRequestHeader("Authorization", "Bearer " + t);
          xhr.send(it.file);
        } catch (e) { failed("Upload failed: " + ((e && e.message) || e)); }
      });
      changed();
    }
    async function addFile(file) {
      const it = { name: file.name || ("file-" + (++pickN)), size: file.size, file,
                   mime: mimeOf(file.name, file.type), state: "reading" };
      it.kind = kindOf(it.name, it.mime);
      if (/^image\//.test(it.mime)) { try { it.thumb = URL.createObjectURL(file); } catch {} }
      items.push(it); changed();
      it.done = (async () => {
        let how = await classify(file);
        if (items.indexOf(it) < 0) return;
        if (how === "text" && file.size <= INLINE_MAX * 4) {
          let content = "";
          try { content = await file.text(); } catch { how = "binary"; }
          if (how === "text" && content.indexOf("\u0000") < 0 && content.length <= INLINE_MAX) {
            it.content = content; it.state = "text";
            if (it.kind === "file") it.kind = "text";
            changed(); return;
          }
        }
        /* Binary, or text too big to inline: it goes to the workspace. */
        if (file.size > UPLOAD_MAX) {
          it.state = "error";
          it.error = "Too large (" + fmtSize(file.size) + ") -- the limit is " + fmtSize(UPLOAD_MAX);
          changed(); return;
        }
        if (how === "text" && it.mime === "application/octet-stream") it.mime = "text/plain";
        upload(it);
        await it.done;
      })();
      return it.done;
    }
    function addFiles(list) {
      return Promise.all(Array.from(list || []).map(addFile));
    }
    function addText(name, content) {
      if (content == null) return;
      content = String(content);
      if (content.length > INLINE_MAX) content = content.slice(0, INLINE_MAX) + "\n…(truncated)";
      const it = { name: name || ("pasted-" + (++pickN) + ".txt"), content, state: "text",
                   size: new Blob([content]).size, mime: "text/plain" };
      it.kind = kindOf(it.name, "") === "file" ? "text" : kindOf(it.name, "");
      items.push(it); changed();
    }

    /* Paste: files (a screenshot, a copied file) attach; a long text
       paste becomes a text attachment rather than a wall in the box. */
    if (opts.input) opts.input.addEventListener("paste", e => {
      const cd = e.clipboardData; if (!cd) return;
      if (cd.files && cd.files.length) { e.preventDefault(); addFiles(cd.files); return; }
      const txt = cd.getData("text");
      if (txt && txt.length > PASTE_TO_FILE_CHARS) {
        e.preventDefault();
        addText("pasted-" + (++pickN) + ".txt", txt);
      }
    });
    /* Drag and drop. The counter keeps the highlight steady while the
       pointer crosses child elements. */
    const hasFiles = e => !!(e.dataTransfer && Array.from(e.dataTransfer.types || []).includes("Files"));
    const hl = opts.highlight || opts.drop;
    let depth = 0;
    if (opts.drop) {
      opts.drop.addEventListener("dragenter", e => { if (!hasFiles(e)) return; e.preventDefault(); depth++; hl.classList.add("att-drop"); });
      opts.drop.addEventListener("dragover", e => { if (!hasFiles(e)) return; e.preventDefault(); e.dataTransfer.dropEffect = "copy"; });
      opts.drop.addEventListener("dragleave", e => { if (!hasFiles(e)) return; if (--depth <= 0) { depth = 0; hl.classList.remove("att-drop"); } });
      opts.drop.addEventListener("drop", e => {
        depth = 0; hl.classList.remove("att-drop");
        if (!hasFiles(e)) return;
        e.preventDefault();
        addFiles(e.dataTransfer.files);
      });
    }
    guardPage();

    return {
      get items() { return items.slice(); },
      isEmpty: () => items.length === 0,
      busy: () => items.some(it => it.state === "reading" || it.state === "uploading"),
      addFiles, addText,
      /* Wait for reads and uploads to finish. True when every item is ready
         to send; false when one failed (it stays, marked, for the person
         to remove or retry) or another send is already waiting. */
      async ready() {
        if (waiting) return false;
        waiting = true;
        try {
          while (items.some(it => it.state === "reading" || it.state === "uploading"))
            await Promise.allSettled(items.map(it => it.done).filter(Boolean));
        } finally { waiting = false; }
        const bad = items.filter(it => it.state === "error");
        if (bad.length) {
          for (const c of chips.querySelectorAll(".att-chip.is-error")) {
            c.classList.remove("att-flash"); void c.offsetWidth; c.classList.add("att-flash");
          }
          return false;
        }
        return true;
      },
      /* The outgoing message: the attachment blocks, then what was typed. */
      compose(typed) {
        const blocks = items.filter(it => it.state === "text" || it.state === "ready").map(it =>
          it.state === "text" ? inlineBlock(it.name, it.content) : pathBlock(it.path, it.mime, it.size));
        if (!blocks.length) return typed;
        return typed ? blocks.join("\n\n") + "\n\n" + typed : blocks.join("\n\n");
      },
      clear() {
        for (const it of items) if (it.thumb) URL.revokeObjectURL(it.thumb);
        items.length = 0; changed();
      },
      /* Put a sent turn's attachments back (editing a message): inline
         files come back as text, uploaded ones by their path. */
      restore(atts) {
        for (const a of atts || []) {
          if (a.type === "text") addText(a.name, a.content);
          else items.push({ name: a.name, path: a.path, mime: a.mime, state: "ready",
                            size: parseSize(a.size), kind: kindOf(a.name, a.mime) });
        }
        changed();
      },
    };
  }
  function parseSize(s) {
    const m = /^([\d.]+)\s*(B|KB|MB|GB)$/.exec(String(s || ""));
    if (!m) return 0;
    return Math.round(parseFloat(m[1]) * { B: 1, KB: 1024, MB: 1048576, GB: 1073741824 }[m[2]]);
  }
  /* A file dropped anywhere else on the page must not replace the page
     with the file (the browser's default), taking the chat with it. */
  let guarded = false;
  function guardPage() {
    if (guarded) return;
    guarded = true;
    const files = e => !!(e.dataTransfer && Array.from(e.dataTransfer.types || []).includes("Files"));
    window.addEventListener("dragover", e => { if (files(e)) e.preventDefault(); });
    window.addEventListener("drop", e => { if (files(e)) e.preventDefault(); });
  }

  return { createTray, parse, summary, renderCards, fillUserBody, iconSvg, fmtSize, kindOf,
           inlineBlock, pathBlock, INLINE_MAX, UPLOAD_MAX };
})();
