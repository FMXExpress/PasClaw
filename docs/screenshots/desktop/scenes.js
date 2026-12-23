/* The story the screenshots tell, in order, and where each picture is taken.

   A household plans a week in Lisbon: PasClaw builds a budget tracker, a
   game for the kids and a focus timer on request, and a two-agent team
   builds a packing list on its own board. Every request is typed into the
   desktop's own chat; every answer is playbook.json through the gateway's
   real tools. capture.js runs this once: `shoot` takes the pictures on the
   way, `serve` only tells the story and leaves the workspace up. */
const path = require("path");
const fs = require("fs");
const C = require("./capture.js");
const { sleep, until, http, place, closeAll, say, openDesktop } = C;

const PORT_MODEL = parseInt(new URL(C.BASE).port, 10) + 1;
const release = name => fetch("http://127.0.0.1:" + PORT_MODEL + "/release?name=" + encodeURIComponent(name));

const ASK = {
  budget: "Build a budget tracker for our week in Lisbon: flights, stay, food, transport and fun, " +
          "a chart of where the money goes, and what is left of 2,400 euros.",
  days: "Add a bar for each day so I can see which days ran hot.",
  receipts: "Here are the receipts from the last two days. Are they all in?",
  stars: "A little game for the kids: catch falling stars in a basket with the arrow keys. " +
         "Score, three lives, and gold stars worth five.",
  timer: "A focus timer: 25 minutes on, 5 off, with a ring that empties and four dots for the rounds.",
  team: "Packing list: a checklist for each traveller, with a shared section for documents and chargers",
};

let taking = true;
const shot = (page, name, dir) => taking ? C.shot(page, name, dir) : Promise.resolve();

/* Select a project in the Projects dock, as a click on its row does. */
async function pick(page, title) {
  await page.evaluate(() => { document.querySelector("#dock").classList.remove("hidden"); });
  const back = page.locator("#dock button", { hasText: /Projects$/ });
  if (await back.count()) { await back.first().click(); await sleep(200); }
  await page.locator("#treebody .node", { hasText: title }).first().click();
  await sleep(400);
}
const reloadBoard = page => page.evaluate(() => loadProjects());
const appWin = slug => `.win:has(iframe.app[src*="/${slug}/"])`;

/* The dock's grip, dragged: the project's chat gets room to be read. */
async function widenDock(page, width) {
  const g = await page.locator("#dockgrip").boundingBox();
  await page.mouse.move(g.x + g.width / 2, 300);
  await page.mouse.down();
  await page.mouse.move(width, 300, { steps: 6 });
  await page.mouse.up();
  await sleep(200);
}
/* The window of the app a turn has just built. It opens by itself when the
   turn ends, with the conversation in its left pane. */
async function appOpened(page, slug) {
  await page.waitForSelector(appWin(slug) + " .appside .composer", { timeout: 60000 });
  await reloadBoard(page);
  await sleep(800);
}

async function newProject(title) {
  return (await http("POST", "/v1/projects", { title })).name;
}

/* Give an agent turns until a task reaches a status. The team wakes itself
   on the board's events too; this only makes sure it happens now. */
async function reach(agent, project, id, status) {
  for (let i = 0; i < 12; i++) {
    for (let k = 0; k < 50; k++) {
      if (await statusOf(project, id) === status) { await sleep(1500); return; }
      await sleep(100);
    }
    await http("POST", "/v1/agents/" + agent + "/run").catch(() => {});
  }
  throw new Error(id + " never became " + status);
}
const tasks = async project => (await http("GET", "/v1/projects/" + project + "/tasks")).tasks || [];
const statusOf = async (project, id) => ((await tasks(project)).find(t => t.id === id) || {}).status;

async function story({ browser, take }) {
  taking = take;
  /* ---- what was there before today ---- */
  await http("POST", "/v1/suite");
  const old = await newProject("Winter Cabin Weekend");
  await http("POST", "/v1/projects/" + old + "/archive", { archived: true });
  const budget = await newProject("Trip Budget");
  const timer = await newProject("Focus Timer");
  const stars = await newProject("Star Catcher");
  await http("PATCH", "/v1/projects/" + stars, { icon: "game" });
  await http("PATCH", "/v1/projects/" + timer, { icon: "clock" });
  await http("PUT", "/v1/desktop/state", { v: 1, windows: [] });

  const page = await openDesktop(browser);

  /* ---- Trip Budget: asked for in the project's chat, then amended ---- */
  await widenDock(page, 400);
  await pick(page, "Trip Budget");
  await say(page, "#dock", ASK.budget, { noWait: true });
  await appOpened(page, budget);
  await say(page, appWin(budget) + " .appside", ASK.days);

  /* ---- Focus Timer ---- */
  await pick(page, "Focus Timer");
  await say(page, "#dock", ASK.timer, { noWait: true });
  await appOpened(page, timer);

  /* ---- Star Catcher: the picture of the agent at work ---- */
  await closeAll(page);
  await page.evaluate(p => openApp(p), budget);
  await page.waitForSelector(appWin(budget));
  await place(page, "app:" + budget, 400, 40, 600, 650);
  await pick(page, "Star Catcher");
  await say(page, "#dock", ASK.stars, { noWait: true });
  await until(() => page.locator("#dock .chat").getByText("Thinking").count(), "the agent to be at work");
  await sleep(1200);
  await shot(page, "web-desktop-building", C.FULL);
  await release("star-build");
  await appOpened(page, stars);
  await sleep(1000);

  /* ---- a team builds the packing list on its own board ---- */
  const up = await http("POST", "/v1/teams/up", { template: "duo", goal: ASK.team });
  const pack = up.project;
  await until(async () => (await tasks(pack)).length === 4, "the lead's plan", 60000);
  await reach("dev", pack, "T0001", "review");
  await reach("foreman", pack, "T0001", "done");
  await reach("dev", pack, "T0002", "review");
  await reach("dev", pack, "T0003", "active");
  await sleep(1500);

  /* ---- receipts, attached in the app window's own chat pane ---- */
  await closeAll(page);
  await page.locator("#dockhide").click();
  await page.evaluate(p => openApp(p, { chat: true }), budget);
  await page.waitForSelector(appWin(budget) + " .appside .composer");
  await place(page, "app:" + budget, 330, 30, 1060, 760);
  await page.evaluate(k => { WINS.get(k).node.querySelector(".appside").style.width = "440px"; }, "app:" + budget);
  await attach(page, appWin(budget) + " .appside", path.join(C.HOME, "workspace", "trips", "lisbon", "receipts.csv"));
  await say(page, appWin(budget) + " .appside", ASK.receipts);
  await attach(page, appWin(budget) + " .appside", path.join(C.HOME, "workspace", "trips", "lisbon", "itinerary.md"));
  await sleep(500);
  await shot(page, "web-desktop-attach", C.FULL);
  await page.locator(appWin(budget) + " .appside .att-tray button").first().click().catch(() => {});

  await gallery(browser, page);
  return page;
}

/* Put a file in a chat's tray through its paperclip. */
async function attach(page, root, file) {
  const [chooser] = await Promise.all([
    page.waitForEvent("filechooser"),
    page.locator(root + " .composer .att-btn").first().click(),
  ]);
  await chooser.setFiles(file);
  await sleep(500);
}

/* The hero: the Trip Budget conversation in the dock, its app beside it,
   the timer and the game running. Stage coordinates (the dock is not in
   them). */
async function hero(page) {
  await closeAll(page);
  await page.evaluate(() => { document.querySelector("#dock").classList.remove("hidden");
                              document.querySelector("#stage").classList.remove("wide"); });
  await reloadBoard(page);
  await pick(page, "Trip Budget");
  for (const slug of ["focus-timer", "star-catcher", "trip-budget"]) {
    await page.evaluate(p => openApp(p), slug);
    await page.waitForSelector(appWin(slug));
  }
  await place(page, "app:focus-timer", 668, 16, 300, 430);
  await place(page, "app:star-catcher", 632, 462, 400, 380);
  await place(page, "app:trip-budget", 192, 28, 456, 640);
  await sleep(1800);
}

/* The pictures that need no new turn: taken from the workspace as the
   story left it, so `reshoot` can retake them against a `serve`. */
async function gallery(browser, page) {
  if (!taking) return;
  const mine = !page;
  if (mine) { page = await openDesktop(browser); await widenDock(page, 400); }

  await hero(page);
  await shot(page, "web-desktop", C.SHOWCASE);
  await page.locator("#startbtn").click();
  await sleep(300);
  await shot(page, "web-desktop-menu", C.FULL);
  await page.locator("#startbtn").click();
  await page.evaluate(() => setTheme("lite"));
  await sleep(600);
  await shot(page, "web-desktop-light", C.SHOWCASE);
  await page.evaluate(() => setTheme("dark"));
  await page.evaluate(() => applyStyle("Win98"));
  await sleep(800);
  await shot(page, "web-desktop-retro", C.FULL);
  await page.evaluate(() => applyStyle("PasClaw"));

  /* the team's factory, the app it is building, and the board in the dock */
  await closeAll(page);
  await page.evaluate(() => { document.querySelector("#dock").classList.remove("hidden");
                              document.querySelector("#stage").classList.remove("wide"); });
  const back = page.locator("#dock button", { hasText: /Projects$/ });
  if (await back.count()) await back.first().click();
  await reloadBoard(page);
  await page.locator("#treebody .node", { hasText: "Packing list" }).first().locator(".twist").click();
  await sleep(600);
  await page.evaluate(() => openFactory("duo"));
  await page.evaluate(p => openApp(p), "packing-list");
  await page.waitForSelector(appWin("packing-list"));
  await place(page, "app:packing-list", 430, 500, 590, 350);
  const fkey = await page.evaluate(() => [...WINS.keys()].find(k => k.startsWith("factory")));
  await place(page, fkey, 16, 14, 1000, 472);
  await sleep(2000);
  await shot(page, "web-desktop-team", C.SHOWCASE);

  /* a second desktop: files, a note, the library */
  await closeAll(page);
  await page.locator("#dockhide").click();
  const d = await http("GET", "/v1/desktop/desktops");
  if (d.count < 2) await page.locator("#pager button", { hasText: "+" }).click();
  else await page.evaluate(() => switchDesktop(2));
  await sleep(800);
  await page.evaluate(() => openFiles("trips/lisbon"));
  await sleep(600);
  await page.evaluate(() => openFileView("trips/lisbon/itinerary.md", "itinerary.md"));
  await page.evaluate(() => openAgents());
  await sleep(800);
  await place(page, "agents", 330, 450, 520, 380);
  await place(page, "files", 330, 36, 520, 390);
  const vkey = await page.evaluate(() => [...WINS.keys()].find(k => !["files", "agents"].includes(k)));
  await place(page, vkey, 880, 80, 520, 620);
  await shot(page, "web-desktop-files", C.FULL);
  await closeAll(page);
  await page.evaluate(() => switchDesktop(1));
  await sleep(600);

  /* setup, as a first run sees it */
  await closeAll(page);
  await page.evaluate(() => openSetup());
  await sleep(2500);
  /* Skip to the Profile step: the first two are lists of model vendors. */
  const wizard = page.frameLocator('iframe[title="Set up PasClaw"]');
  for (let i = 0; i < 2; i++) { await wizard.getByRole("button", { name: "Skip" }).click(); await sleep(700); }
  await place(page, "setup", 400, 60, 640, 560);
  await shot(page, "web-desktop-setup", C.FULL);
  await closeAll(page);
  if (mine) await page.context().close();

  /* a phone */
  const phone = await openDesktop(browser, { viewport: { width: 390, height: 844 } });
  await phone.evaluate(p => openApp(p), "trip-budget");
  await phone.waitForSelector(appWin("trip-budget"));
  await sleep(1500);
  await shot(phone, "web-desktop-phone", C.FULL);
  await phone.context().close();
}

/* What `serve` leaves saved on the gateway for the FMX Desktop to open with. */
async function restingLayout() {
  await http("PUT", "/v1/desktop/state", { v: 1, windows: [
    { fn: "chat", arg: "trip-budget", x: 150, y: 30, w: 470, h: 660 },
    { fn: "app", arg: "trip-budget", x: 640, y: 30, w: 600, h: 640 },
  ] });
}

module.exports = { story, gallery: (browser) => { taking = true; return gallery(browser, null); }, restingLayout };
