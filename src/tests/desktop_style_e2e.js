#!/usr/bin/env node
/* The desktop's PasClaw style, against the real gateway, in headless
   Chromium: the web UI's look on /desktop, dark and light, as the default.

     - a fresh profile gets the PasClaw style, first in Display Properties
       and selected there, and nothing is saved until a style is picked;
     - a saved pick wins: the current key, an old-key pick, and a pick made
       in Display Properties, which survives a reload; the old key's
       "Synthwave" -- what every desktop saved by itself before -- does not
       count as a pick;
     - the desktop background, a window, its title bar, a button, a field
       and the taskbar carry the web UI's own token colours, read from
       the web UI page in the same browser, in both themes; its font,
       radius and flat (unbevelled) chrome too; a retro style keeps its
       bevels;
     - light or dark follows the web UI's rule and key: the OS setting
       (the context's colorScheme), live when it changes, unless
       pasclaw.theme.v1 says "lite" or "dark";
     - the two pages share the choice: the web UI's theme button switches
       an open desktop, and Display Properties' Appearance switches an
       open web UI and can go back to following the system;
     - the Appearance row shows for the PasClaw style only;
     - project icons are the FMX desktop's drawings: ICONS has the 22 names
       desktop/uDesktopGlyphs.pas lists, and a project's desktop icon, its
       Projects row and its suite chip show the drawing the Pascal rules
       pick (a hint, then a word in the name or title, then app/folder),
       named in a data-glyph attribute.

   Needs node with Playwright and a Chromium; skips without them.
   DESKTOP_STYLE_SHOTS=<dir> also writes screenshots there (the desktop
   and the web UI, dark and light, at 2x).
   usage: node desktop_style_e2e.js <pasclaw-binary> */
const http = require("http");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

let chromium;
try { ({ chromium } = require("playwright")); }
catch { console.log("  skip: desktop_style_e2e needs Playwright (require('playwright') failed)"); process.exit(0); }

const binary = process.argv[2] && path.resolve(process.argv[2]);
if (!binary || !fs.existsSync(binary)) { console.log("  skip: needs the pasclaw binary"); process.exit(0); }
const shots = process.env.DESKTOP_STYLE_SHOTS || "";

let failures = 0, gwLog = "";
const fail = msg => { console.log("FAIL: " + msg); failures++; };
const ok = msg => console.log("  ok: " + msg);
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(fn, what, ms = 15000) {
  const t0 = Date.now();
  while (Date.now() - t0 < ms) { try { if (await fn()) return true; } catch {} await sleep(50); }
  throw new Error("timed out waiting for " + what);
}
function check(cond, good, bad) { if (cond) ok(good); else fail(bad); return !!cond; }
function freePort() {
  return new Promise(r => { const s = http.createServer().listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => r(p)); }); });
}

/* The web UI's tokens the desktop must carry, as computed colours. */
const TOKENS = ["--bg", "--surface", "--surface-2", "--surface-3", "--border", "--border-strong",
                "--field", "--field-border", "--text", "--text-2", "--text-3", "--accent"];
function readTokens(names) {
  const d = document.createElement("div");
  document.body.appendChild(d);
  const out = {};
  for (const n of names) { d.style.color = "var(" + n + ")"; out[n] = getComputedStyle(d).color; }
  d.remove();
  return out;
}

/* What the desktop actually draws: computed styles of its surfaces, with
   Display Properties open (a window, active, with a field and buttons). */
function readDesktop() {
  const cs = s => { const n = document.querySelector(s); return n ? getComputedStyle(n) : null; };
  const win = [...document.querySelectorAll(".win")].find(w => /Display Properties/.test(w.querySelector(".titlebar").textContent));
  const w = getComputedStyle(win), bar = getComputedStyle(win.querySelector(".titlebar"));
  const btn = cs("#newproj"), fld = cs("#theme-pick"), body = getComputedStyle(document.body);
  return {
    style: document.documentElement.getAttribute("data-style"),
    lite: document.documentElement.classList.contains("lite"),
    desktop: cs("#desktop").backgroundColor,
    taskbar: cs("#taskbar").backgroundColor,
    win: w.backgroundColor, winBorder: w.borderTopColor, winRadius: w.borderTopLeftRadius,
    winActive: win.classList.contains("active"),
    bar: bar.backgroundColor, barImage: bar.backgroundImage, barText: bar.color,
    btn: btn.backgroundColor, btnBorder: btn.borderTopColor, btnText: btn.color,
    btnRadius: btn.borderTopLeftRadius, btnShadow: btn.boxShadow,
    fld: fld.backgroundColor, fldBorder: fld.borderTopColor,
    text: body.color, font: body.fontFamily,
  };
}

(async () => {
  const gport = await freePort();
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "pasclaw-desktop-style-e2e-"));
  fs.writeFileSync(path.join(home, "config.json"), JSON.stringify({
    providers: [{ name: "fake", kind: "openai", api_base: "http://127.0.0.1:9/v1", api_key: "sk-test", model: "m" }],
    default_provider: "fake", default_model: "m",
    gateway: { port: gport, bind_addr: "127.0.0.1" } }));
  const gw = spawn(binary, ["gateway", "--port", String(gport), "--addr", "127.0.0.1", "--no-mcp"],
                   { cwd: home, env: Object.assign({}, process.env, { PASCLAW_HOME: home }), stdio: ["ignore", "pipe", "pipe"] });
  gw.stdout.on("data", d => gwLog += d); gw.stderr.on("data", d => gwLog += d);
  const base = `http://127.0.0.1:${gport}`;
  await until(async () => (await fetch(base + "/v1/health")).ok, "the gateway");
  /* Something in the dock, for the screenshots. */
  for (const [title, name] of [["Packing List", "packing-list"], ["Mail Sorter", "mail-sorter"]])
    await fetch(base + "/v1/projects", { method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ title, name }) });

  const browser = await chromium.launch();
  /* A fresh profile per case: localStorage is per context. `seed` is
     written before any page script runs. */
  async function open(url, { scheme = "dark", seed = null, scale = 1 } = {}) {
    const ctx = await browser.newContext({ viewport: { width: 1280, height: 800 }, colorScheme: scheme, deviceScaleFactor: scale });
    if (seed) await ctx.addInitScript(s => {
      if (sessionStorage.getItem("seeded")) return;   /* once: a reload keeps what the page did */
      sessionStorage.setItem("seeded", "1");
      for (const [k, v] of Object.entries(s)) localStorage.setItem(k, v);
    }, seed);
    const page = await ctx.newPage();
    page.on("pageerror", e => fail("page error on " + url + ": " + e.message));
    await page.goto(base + url);
    if (url === "/desktop") await desktopReady(page);
    else await until(() => page.evaluate(() => typeof applyTheme === "function"), "the web UI");
    return { ctx, page };
  }
  /* Boot ends by painting the tree, after restoring the saved layout, so
     the two projects in the dock mean nothing will open over a window the
     test opens next. */
  async function desktopReady(page) {
    await until(() => page.evaluate(() => typeof S === "object" && !!S.style &&
      document.querySelectorAll("#treebody .node").length >= 2), "the desktop");
    await sleep(150);
  }
  const styleOf = page => page.evaluate(() => document.documentElement.getAttribute("data-style"));
  const liteOf = page => page.evaluate(() => document.documentElement.classList.contains("lite"));
  const storeOf = (page, k) => page.evaluate(k => localStorage.getItem(k), k);
  const openDisplayProps = page => page.evaluate(() => { openDisplay(); });

  try {
    /* ---- the web UI's own tokens, per theme, from the web UI ---- */
    const want = {};
    for (const scheme of ["dark", "light"]) {
      const { ctx, page } = await open("/", { scheme });
      const lite = await liteOf(page);
      check(lite === (scheme === "light"), `the web UI is ${scheme} on a ${scheme} OS`, `the web UI's lite class on a ${scheme} OS: ${lite}`);
      want[scheme] = await page.evaluate(readTokens, TOKENS);
      want[scheme].font = await page.evaluate(() => getComputedStyle(document.body).fontFamily);
      await ctx.close();
    }
    check(want.dark["--bg"] !== want.light["--bg"] && want.dark["--surface"] !== want.light["--surface"],
      "the two themes differ (" + want.dark["--bg"] + " / " + want.light["--bg"] + ")", "the web UI's themes read the same: " + JSON.stringify(want));

    /* ---- the default: a fresh profile gets PasClaw ---- */
    {
      const { ctx, page } = await open("/desktop");
      check(await styleOf(page) === "PasClaw", "a fresh profile gets the PasClaw style",
        "a fresh profile's style is " + await styleOf(page));
      check(await storeOf(page, "pasclaw.desktop.style.v2") === null && await storeOf(page, "pasclaw.desktop.style") === null,
        "nothing is saved until a style is picked", "boot saved a style: " +
        await storeOf(page, "pasclaw.desktop.style.v2") + " / " + await storeOf(page, "pasclaw.desktop.style"));
      await openDisplayProps(page);
      const rows = await page.evaluate(() => [...document.querySelectorAll(".win .list .row")].map(r => ({ t: r.textContent, sel: r.classList.contains("sel") })));
      check(rows[0] && rows[0].t === "PasClaw" && rows[0].sel, "Display Properties lists PasClaw first, selected",
        "Display Properties' first rows: " + JSON.stringify(rows.slice(0, 3)));
      check(rows.length >= 28 && rows.slice(1).every(r => / Vibes$/.test(r.t)),
        "the " + (rows.length - 1) + " retro styles are still listed after it", "the style list: " + JSON.stringify(rows.map(r => r.t)));
      check(await page.evaluate(() => getComputedStyle(document.querySelector("#theme-row")).display === "flex"),
        "the Appearance row shows for the PasClaw style, laid out as a row",
        "the Appearance row is hidden under PasClaw, or lost its flex layout");
      /* The label and the select side by side with room between them,
         the select taking the rest of the row. */
      check(await page.evaluate(() => {
        const row = document.querySelector("#theme-row").getBoundingClientRect();
        const l = document.querySelector("#theme-row label").getBoundingClientRect();
        const s = document.querySelector("#theme-pick").getBoundingClientRect();
        return s.left - l.right >= 8 && Math.abs(s.right - row.right) <= 1;
      }), "the Appearance label and its select are spaced, the select filling the row",
        "the Appearance label runs into its select");
      await ctx.close();
    }

    /* ---- the look: the web UI's colours on the desktop's surfaces ---- */
    for (const scheme of ["dark", "light"]) {
      const { ctx, page } = await open("/desktop", { scheme });
      await openDisplayProps(page);
      const got = await page.evaluate(readDesktop), t = want[scheme];
      check(got.lite === (scheme === "light"), `a ${scheme} OS gives the ${scheme} theme`, `on a ${scheme} OS the desktop's lite class is ${got.lite}`);
      const pairs = [
        ["the desktop background is the web UI's background", got.desktop, t["--bg"]],
        ["the taskbar is its panel surface", got.taskbar, t["--surface"]],
        ["a window is its panel surface", got.win, t["--surface"]],
        ["with its strong border", got.winBorder, t["--border-strong"]],
        ["the title bar is flat, the panel surface", got.bar, t["--surface"]],
        ["the active title is its text colour", got.barText, t["--text"]],
        ["a button is its button surface", got.btn, t["--surface-2"]],
        ["with its strong border", got.btnBorder, t["--border-strong"]],
        ["and its text", got.btnText, t["--text"]],
        ["a field is its field colour", got.fld, t["--field"]],
        ["with its field border", got.fldBorder, t["--field-border"]],
        ["the text is its text colour", got.text, t["--text"]],
      ];
      for (const [what, g, w] of pairs) check(g === w, `${scheme}: ${what} (${w})`, `${scheme}: ${what}: got ${g}, want ${w}`);
      check(got.winActive && got.barImage === "none", `${scheme}: the active title bar has no gradient`, `${scheme}: title bar image ${got.barImage}`);
      check(got.winRadius === "10px" && got.btnRadius === "6px", `${scheme}: the web UI's radii (window 10px, button 6px)`,
        `${scheme}: radii window ${got.winRadius}, button ${got.btnRadius}`);
      check(got.btnShadow === "none", `${scheme}: buttons are flat, no bevel`, `${scheme}: button shadow ${got.btnShadow}`);
      check(got.font === t.font, `${scheme}: the web UI's font`, `${scheme}: font ${got.font}, want ${t.font}`);
      await ctx.close();
    }

    /* ---- the project icons: the FMX desktop's drawings, picked its way ---- */
    {
      /* The names come from the Pascal unit, not a list kept here: the
         point is that the page carries exactly what FMX draws. */
      const pas = fs.readFileSync(path.join(__dirname, "..", "..", "desktop", "uDesktopGlyphs.pas"), "utf8");
      const m = /\bGlyphs\s*:\s*array\s*\[\s*0\s*\.\.\s*(\d+)\s*\]\s*of\s+string\s*=\s*\(([^)]*)\)/i.exec(pas);
      const names = m ? [...m[2].matchAll(/'([^']+)'/g)].map(x => x[1]) : [];
      check(m && names.length === +m[1] + 1 && names.length === 22,
        "uDesktopGlyphs.pas lists 22 drawings", "read " + names.length + " glyph names from uDesktopGlyphs.pas");

      const send = async (method, p, body) => {
        const r = await fetch(base + p, { method, headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
        if (!r.ok) throw new Error(method + " " + p + ": http " + r.status + " " + await r.text());
      };
      await send("POST", "/v1/projects", { title: "Family Recipes", name: "family-recipes" });
      await send("POST", "/v1/projects", { title: "Kitchen Timer", name: "kitchen-timer" });
      await send("PATCH", "/v1/projects/kitchen-timer", { icon: "clock" });
      await send("POST", "/v1/projects", { title: "Ideas", name: "ideas" });
      await send("PATCH", "/v1/projects/ideas", { icon: "page" });
      await send("POST", "/v1/projects", { title: "Tracker", name: "tracker" });
      const trackerApp = path.join(home, "workspace", "projects", "tracker", "app");
      fs.mkdirSync(trackerApp, { recursive: true });
      fs.writeFileSync(path.join(trackerApp, "app.json"), JSON.stringify({ name: "Tracker", kind: "html", entry: "index.html" }));
      fs.writeFileSync(path.join(trackerApp, "index.html"), "<!doctype html><p>tracker</p>");
      await send("POST", "/v1/suite", {});
      const want = {
        "Packing List": "folder",     /* no hint, no word, no app */
        "Mail Sorter": "mail",        /* a word in the name: mail* */
        "Family Recipes": "cookbook", /* a plain word with an s: recipe */
        "Kitchen Timer": "clock",     /* a specific hint beats the name's kitchen */
        "Ideas": "page",              /* a generic hint, when no word matches */
        "Tracker": "app",             /* nothing else, and an app */
        /* the suite: hints of page, disk and gear lose to the name */
        "Notes": "notes", "To Do": "todo", "Brain": "brain", "Calendar": "calendar",
        "Library": "library", "Cookbook": "cookbook", "Mail": "mail",
      };

      const { ctx, page } = await open("/desktop");
      const ic = await page.evaluate(() => ({
        keys: Object.keys(ICONS),
        bad: Object.entries(ICONS).filter(([, v]) => {
          const d = new DOMParser().parseFromString(v, "image/svg+xml"), s = d.documentElement;
          return d.querySelector("parsererror") || s.nodeName !== "svg" ||
                 s.getAttribute("viewBox") !== "0 0 32 32" || !s.querySelector("path");
        }).map(([k]) => k),
      }));
      check(JSON.stringify(ic.keys) === JSON.stringify(names), "ICONS has the Pascal unit's 22 drawings, in its order",
        "ICONS has " + JSON.stringify(ic.keys) + ", the Pascal unit " + JSON.stringify(names));
      check(!ic.bad.length, "each one is a well-formed 32 x 32 SVG", "malformed icons: " + ic.bad.join(", "));

      /* the JS port's steps, one case each */
      const picks = await page.evaluate(() => [
        [{ icon: " Mail " }, "mail"], [{ icon: "my budget" }, "chart"],
        [{ icon: "disk", name: "chess-club" }, "game"], [{ icon: "gear", name: "x" }, "gear"],
        [{ name: "TODO-list" }, "todo"], [{ name: "robots" }, "robot"], [{ name: "booking" }, "folder"],
        [{ name: "x", has_app: true }, "app"], [{ name: "x", title: "Reading Room" }, "library"],
      ].map(([p, w]) => [JSON.stringify(p), glyphName(p), w]));
      const wrong = picks.filter(([, g, w]) => g !== w);
      check(!wrong.length, "glyphName: hint, a word in the hint, the name, a plural, a prefix, then app or folder",
        "glyphName got: " + wrong.map(([p, g, w]) => p + " -> " + g + " (want " + w + ")").join("; "));

      await until(() => page.evaluate(n => document.querySelectorAll("#icons .dicon").length >= n, Object.keys(want).length),
        "every project's desktop icon");
      await page.evaluate(() => openShell());
      await until(() => page.evaluate(() => document.querySelectorAll(".shellchips .chip").length >= 8), "the suite's chips");
      const seen = await page.evaluate(() => {
        const drawn = g => { const t = document.createElement("div"); t.innerHTML = ICONS[g.dataset.glyph]; return t.innerHTML === g.innerHTML; };
        const out = { icons: {}, tree: {}, chips: [], undrawn: [] };
        for (const n of document.querySelectorAll("#icons .dicon")) {
          const g = n.querySelector(".glyph"), cap = n.querySelector(".cap").textContent;
          out.icons[cap] = g.dataset.glyph;
          if (!drawn(g)) out.undrawn.push("icon " + cap);
        }
        for (const g of document.querySelectorAll("#treebody .node > [data-glyph]")) {
          out.tree[g.nextElementSibling.textContent] = g.dataset.glyph;
          if (!drawn(g)) out.undrawn.push("tree " + g.nextElementSibling.textContent);
        }
        for (const c of document.querySelectorAll(".shellchips .chip")) {
          const g = c.querySelector("[data-glyph]");
          out.chips.push([c.textContent, g ? g.dataset.glyph : ""]);
        }
        return out;
      });
      for (const [title, g] of Object.entries(want)) {
        check(seen.icons[title] === g, `the desktop icon of "${title}" is the ${g} drawing`,
          `the desktop icon of "${title}" is ${seen.icons[title]}, want ${g}`);
        check(seen.tree[title] === g, `and so is its row in Projects`, `the Projects row of "${title}" is ${seen.tree[title]}, want ${g}`);
      }
      check(!seen.undrawn.length, "each node draws the icon its data-glyph names", "nodes drawing something else: " + seen.undrawn.join(", "));
      /* Suite chips come first; the last chip is the page's own Library. */
      const suite = ["Notes", "To Do", "Brain", "Calendar", "Library", "Cookbook", "Mail"];
      const chipOf = t => (seen.chips.find(([l]) => l === t) || [])[1];
      const off = suite.filter(t => chipOf(t) !== want[t]);
      check(!off.length, "the suite's chips get their own drawings (" + suite.map(t => chipOf(t)).join(", ") + ")",
        "suite chips: " + JSON.stringify(seen.chips));
      const last = seen.chips[seen.chips.length - 1] || [];
      check(last[0] === "Library" && last[1] === "brain", "the Library chip keeps the brain", "the last chip: " + JSON.stringify(last));
      await ctx.close();
    }

    /* ---- a saved pick wins ---- */
    for (const [seed, wantStyle, what] of [
      [{ "pasclaw.desktop.style.v2": "Win95" }, "Win95", "a saved pick (Win95) wins over the default"],
      [{ "pasclaw.desktop.style": "MacOS9" }, "MacOS9", "a pick saved under the old key (MacOS9) still wins"],
      [{ "pasclaw.desktop.style": "Synthwave" }, "PasClaw", "the old key's Synthwave -- the old default, saved by itself -- is not a pick"],
      [{ "pasclaw.desktop.style": "Synthwave", "pasclaw.desktop.style.v2": "Synthwave" }, "Synthwave", "a Synthwave picked under the new key is kept"],
      [{ "pasclaw.desktop.style.v2": "NoSuchStyle" }, "PasClaw", "a saved style the page no longer has falls back to PasClaw"],
    ]) {
      const { ctx, page } = await open("/desktop", { seed });
      const s = await styleOf(page);
      check(s === wantStyle, what, what + " -- got " + s);
      await ctx.close();
    }
    {
      /* Picked in Display Properties: applied, saved, kept by a reload;
         a retro style keeps its own chrome. */
      const { ctx, page } = await open("/desktop");
      await openDisplayProps(page);
      await page.click('.win .list .row[data-style-id="Win98"]');
      check(await styleOf(page) === "Win98" && await storeOf(page, "pasclaw.desktop.style.v2") === "Win98",
        "picking Win98 in Display Properties applies and saves it", "after the pick: " + await styleOf(page) + " / saved " + await storeOf(page, "pasclaw.desktop.style.v2"));
      check(await page.evaluate(() => getComputedStyle(document.querySelector("#theme-row")).display === "none"),
        "the Appearance row hides for a retro style", "the Appearance row shows under Win98");
      const retro = await page.evaluate(() => ({ shadow: getComputedStyle(document.querySelector("#newproj")).boxShadow,
        radius: getComputedStyle(document.querySelector(".win")).borderTopLeftRadius }));
      check(/inset/.test(retro.shadow) && retro.radius === "0px", "a retro style keeps its bevels and square windows",
        "Win98 chrome: " + JSON.stringify(retro));
      await page.reload();
      await desktopReady(page);
      check(await styleOf(page) === "Win98", "the pick survives a reload", "after a reload the style is " + await styleOf(page));
      await openDisplayProps(page);
      await page.click('.win .list .row[data-style-id="PasClaw"]');
      check(await styleOf(page) === "PasClaw" && await storeOf(page, "pasclaw.desktop.style.v2") === "PasClaw",
        "picking PasClaw again goes back and saves that", "after picking PasClaw: " + await styleOf(page));
      await ctx.close();
    }

    /* ---- light or dark: the web UI's key over the OS, and live ---- */
    for (const [scheme, theme, wantLite] of [["dark", "lite", true], ["light", "dark", false]]) {
      const { ctx, page } = await open("/desktop", { scheme, seed: { "pasclaw.theme.v1": theme } });
      check(await liteOf(page) === wantLite, `pasclaw.theme.v1=${theme} wins over a ${scheme} OS`,
        `pasclaw.theme.v1=${theme} on a ${scheme} OS: lite is ${await liteOf(page)}`);
      await ctx.close();
    }
    {
      const { ctx, page } = await open("/desktop", { scheme: "dark" });
      await page.emulateMedia({ colorScheme: "light" });
      await until(() => liteOf(page), "the desktop to follow the OS to light", 3000)
        .then(() => ok("with no choice saved, an OS switch to light shows at once"), e => fail(e.message));
      await page.emulateMedia({ colorScheme: "dark" });
      await until(async () => !(await liteOf(page)), "the desktop to follow the OS back to dark", 3000)
        .then(() => ok("and back to dark"), e => fail(e.message));

      /* The web UI's theme button, in another tab, switches the desktop. */
      const web = await ctx.newPage();
      await web.goto(base + "/");
      await until(() => web.evaluate(() => typeof applyTheme === "function"), "the web UI");
      await web.click("#theme-btn");
      check(await storeOf(web, "pasclaw.theme.v1") === "lite", "the web UI's button saves lite", "the web UI saved " + await storeOf(web, "pasclaw.theme.v1"));
      await until(() => liteOf(page), "the desktop to follow the web UI's button", 3000)
        .then(() => ok("the web UI's theme button switches an open desktop to light"), e => fail(e.message));

      /* Display Properties' Appearance switches the open web UI. */
      await page.bringToFront();
      await openDisplayProps(page);
      check(await page.inputValue("#theme-pick") === "lite", "Appearance shows the saved choice (Light)", "Appearance shows " + await page.inputValue("#theme-pick"));
      await page.selectOption("#theme-pick", "dark");
      check(!(await liteOf(page)) && await storeOf(page, "pasclaw.theme.v1") === "dark",
        "Appearance: Dark applies and saves the web UI's key", "after Dark: lite " + await liteOf(page) + ", saved " + await storeOf(page, "pasclaw.theme.v1"));
      await until(async () => !(await liteOf(web)), "the web UI to follow the desktop", 3000)
        .then(() => ok("and the open web UI follows it to dark"), e => fail(e.message));
      await page.emulateMedia({ colorScheme: "light" });
      await web.emulateMedia({ colorScheme: "light" });
      await sleep(200);
      check(!(await liteOf(page)) && !(await liteOf(web)), "a saved Dark holds when the OS goes light",
        "with Dark saved and a light OS: desktop lite " + await liteOf(page) + ", web UI lite " + await liteOf(web));
      await page.selectOption("#theme-pick", "");
      check(await storeOf(page, "pasclaw.theme.v1") === null && await liteOf(page),
        "Match the system clears the key and follows the (light) OS again",
        "after Match the system: saved " + await storeOf(page, "pasclaw.theme.v1") + ", lite " + await liteOf(page));
      await until(() => liteOf(web), "the web UI to follow the OS again", 3000)
        .then(() => ok("and so does the web UI"), e => fail(e.message));
      await ctx.close();
    }

    /* ---- screenshots ---- */
    if (shots) {
      fs.mkdirSync(shots, { recursive: true });
      for (const scheme of ["dark", "light"]) {
        const { ctx, page } = await open("/desktop", { scheme, scale: 2 });
        await page.evaluate(() => {
          openShell();
          const log = document.querySelector(".win .log");
          const add = (cls, who, html) => {
            const m = document.createElement("div"); m.className = "msg " + cls;
            const w = document.createElement("div"); w.className = "who"; w.textContent = who; m.appendChild(w);
            const b = document.createElement("div"); b.className = "body md"; b.innerHTML = html; m.appendChild(b);
            log.appendChild(m);
          };
          add("u", "you", "Make me a packing list app for a weekend trip");
          add("", "PasClaw", "<p>On it: an <code class=\"ic\">html</code> app in <b>packing-list</b>, with a checklist you can tick off.</p>" +
            "<details class=\"tcard\"><summary><span class=\"tc-call\">project(action: \"app\", name: \"packing-list\")</span></summary></details>");
          const r = desktopRect(), at = (w, x, y) => Object.assign(w.node.style, { left: x + "px", top: y + "px" });
          at(openDisplay(), r.width - 300, 90);
          const p = showProgress({ title: "Building", text: "Building packing-list..." });
          p.set(60, "writing index.html");
          at(p.window, r.width - 680, r.height - 420);
        });
        await sleep(400);
        await page.screenshot({ path: path.join(shots, `desktop-${scheme}.png`) });
        const web = await ctx.newPage();
        await web.goto(base + "/");
        await sleep(800);
        await web.screenshot({ path: path.join(shots, `webui-${scheme}.png`) });
        await ctx.close();
      }
      ok("screenshots in " + shots);
    }
  } catch (e) {
    fail(e.message);
  } finally {
    await browser.close();
    gw.kill();
    try { fs.rmSync(home, { recursive: true, force: true }); } catch {}
  }
  if (failures) {
    console.log("--- gateway log (tail) ---\n" + gwLog.split("\n").slice(-30).join("\n"));
    console.log("desktop style e2e: " + failures + " failure(s)");
    process.exit(1);
  }
  console.log("desktop style e2e: all checks passed");
  process.exit(0);
})();
