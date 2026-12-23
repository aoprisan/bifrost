"use strict";
// The shared garden's page. People's own words arrive as {"untrusted": "..."} and only
// ever become text nodes, never HTML.

const $ = (id) => document.getElementById(id);
const words = (v) => (v == null ? "" : typeof v === "object" ? v.untrusted : v);
const nameOf = (p) => (p && p.name ? words(p.name) : "someone who left");
const TOKEN = "garden.token";
let token = localStorage.getItem(TOKEN);
let me = null;
let editing = null; // the label of the bed whose planting is being edited

function el(tag, props, ...children) {
  const node = Object.assign(document.createElement(tag), props || {});
  node.append(...children.filter((c) => c != null));
  return node;
}

let statusTimer;
function say(text) {
  $("status").textContent = text;
  $("status").hidden = false;
  clearTimeout(statusTimer);
  statusTimer = setTimeout(() => ($("status").hidden = true), 5000);
}

// One call. A change carries an Idempotency-Key, so sending it again after a lost answer
// (a phone at the edge of the allotment) never does it twice.
async function call(method, path, body, type) {
  const headers = {};
  if (token) headers.Authorization = "Bearer " + token;
  if (body !== undefined) headers["Content-Type"] = type || "application/json";
  if (method !== "GET") headers["Idempotency-Key"] = [...crypto.getRandomValues(new Uint8Array(16))].map((b) => b.toString(16).padStart(2, "0")).join("");
  const init = { method, headers, body: body === undefined ? undefined : type ? body : JSON.stringify(body) };
  for (let tries = 1; ; tries++) {
    let res;
    try {
      res = await fetch(path, init);
    } catch {
      if (tries < 4) {
        await new Promise((r) => setTimeout(r, 500 * tries));
        continue;
      }
      throw new Error("The garden can't be reached. Check your connection and try again.");
    }
    if (res.status === 503 && tries < 4) {
      await new Promise((r) => setTimeout(r, 500 * tries));
      continue;
    }
    const data = await res.json().catch(() => null);
    if (res.ok) return data;
    if (res.status === 401 && token) signedOut();
    const said = (data && (data.detail || data.title)) || "That didn't work.";
    throw new Error(said[0].toUpperCase() + said.slice(1));
  }
}

// Run `work` with its button off, and say what went wrong.
async function run(button, work) {
  if (button) button.disabled = true;
  try {
    await work();
  } catch (e) {
    say(e.message);
  } finally {
    if (button) button.disabled = false;
  }
}

const button = (text, work, cls) => {
  const b = el("button", { type: "button", textContent: text, className: cls || "" });
  b.onclick = () => run(b, work);
  return b;
};

function ago(ms) {
  const h = Math.floor((Date.now() - ms) / 3600000);
  if (h < 1) return "just now";
  if (h < 24) return h + (h === 1 ? " hour ago" : " hours ago");
  const d = Math.floor(h / 24);
  return d + (d === 1 ? " day ago" : " days ago");
}

function planting(bed) {
  if (!bed.planting) return null;
  return el("table", { ariaLabel: "What grows in " + bed.id }, el("tbody", null,
    ...bed.planting.rows.map((r) => el("tr", null, ...r.map((p) => el("td", { textContent: p }))))));
}

function plantingEditor(bed) {
  const rows = bed.planting ? bed.planting.rows : [["", "", ""], ["", "", ""], ["", "", ""], ["", "", ""]];
  const inputs = rows.map((r, y) => r.map((p, x) => el("input", { value: p, maxLength: 20, ariaLabel: `Row ${y + 1}, square ${x + 1}` })));
  return el("div", null,
    el("table", null, el("tbody", null, ...inputs.map((r) => el("tr", null, ...r.map((i) => el("td", null, i)))))),
    el("div", { className: "actions" },
      button("Save planting", async () => {
        await call("PUT", `/api/beds/${bed.id}/planting`, { rows: inputs.map((r) => r.map((i) => i.value.trim())) });
        editing = null;
        await loadBeds();
      }, "main"),
      button("Cancel", async () => {
        editing = null;
        await loadBeds();
      }, "quiet")));
}

async function loadBeds() {
  const { beds } = await call("GET", "/api/beds");
  // Someone typing in a planting keeps it when another member changes something.
  if (editing && $("beds").querySelector("li.editing")) return;
  const dry = beds.filter((b) => b.dry).length;
  $("dry-count").textContent = dry ? `(${dry} dry)` : "";
  beds.sort((a, b) => b.dry - a.dry || a.id.localeCompare(b.id, undefined, { numeric: true }));
  $("beds").replaceChildren(...beds.map((bed) => {
    const mine = bed.holder && bed.holder.id === me.id;
    const act = (text, path, cls) => button(text, async () => {
      await call("POST", `/api/beds/${bed.id}/${path}`);
      await loadBeds();
    }, cls);
    const water = bed.watered_at ? `Watered ${ago(bed.watered_at)} by ${nameOf(bed.watered_by)}` : "Not watered yet";
    return el("li", { className: (bed.dry ? "dry " : "") + (editing === bed.id ? "editing" : "") },
      el("h3", null, "Bed " + bed.id, bed.dry ? el("span", { className: "badge", textContent: "needs water" }) : null),
      el("p", { className: "meta", textContent: bed.holder ? (mine ? "Yours" : nameOf(bed.holder)) : "Free" }),
      el("p", { className: "meta", textContent: `${water}. Every ${bed.water_every_days === 1 ? "day" : bed.water_every_days + " days"}.` }),
      editing === bed.id ? plantingEditor(bed) : planting(bed),
      editing === bed.id ? null : el("div", { className: "actions" },
        bed.holder ? act("I watered it", "water", bed.dry ? "main" : "") : act("Take this bed", "claim", "main"),
        mine || me.organiser ? button("Planting", async () => {
          editing = bed.id;
          $("beds").replaceChildren();
          await loadBeds();
        }) : null,
        bed.holder && (mine || me.organiser) ? act("Give up", "release", "quiet") : null));
  }));
  if (!beds.length) $("beds").append(el("li", { textContent: "No beds yet. An organiser can add them." }));
}

async function loadSeeds() {
  const { seeds } = await call("GET", "/api/seeds");
  $("seeds").replaceChildren(...seeds.map((s) => el("li", null,
    el("h3", null, words(s.name), el("span", { className: "meta", textContent: `${s.packets} left` })),
    el("p", { className: "meta", textContent: (s.sow ? `Sow ${words(s.sow)}. ` : "") + `From ${nameOf(s.given_by)}.` }),
    el("div", { className: "actions" }, button("Take a packet", async () => {
      await call("POST", `/api/seeds/${s.id}/take`, { packets: 1 });
      await loadSeeds();
    })))));
  if (!seeds.length) $("seeds").append(el("li", { textContent: "The shelf is empty." }));
}

async function loadNotices() {
  const { notices } = await call("GET", "/api/notices");
  $("notices").replaceChildren(...notices.map((n) => el("li", null,
    el("p", { className: "text", textContent: words(n.text) }),
    el("p", { className: "meta", textContent: `${nameOf(n.by)}, ${ago(n.at)}` }),
    n.by.id === me.id || me.organiser ? el("div", { className: "actions" }, button("Take down", async () => {
      await call("DELETE", "/api/notices/" + n.id);
      await loadNotices();
    }, "quiet")) : null)));
  if (!notices.length) $("notices").append(el("li", { textContent: "Nothing on the board." }));
}

async function loadMembers() {
  const { members } = await call("GET", "/api/members");
  me = members.find((m) => m.id === me.id) || me;
  document.body.querySelectorAll(".organiser").forEach((n) => (n.hidden = !me.organiser));
  $("who").textContent = words(me.name) + (me.organiser ? ", organiser" : "");
  if (!$("me-form").contains(document.activeElement)) {
    $("me-form").elements.name.value = words(me.name);
    $("me-form").elements.contact.value = words(me.contact);
  }
  $("members").replaceChildren(...members.map((m) => el("li", null,
    el("h3", null, words(m.name), m.organiser ? el("span", { className: "meta", textContent: "organiser" }) : null),
    m.contact ? el("p", { className: "meta", textContent: words(m.contact) }) : null,
    me.organiser && m.id !== me.id ? el("div", { className: "actions" },
      button("New sign-in code", async () => {
        if (!confirm(`${words(m.name)} will be signed out everywhere until they use the new code. Go on?`)) return;
        showInvite(await call("POST", "/api/invites", { member_id: m.id }));
      }, "quiet"),
      button("Remove", async () => {
        if (!confirm(`Remove ${words(m.name)} from the garden? Their beds become free.`)) return;
        await call("DELETE", "/api/members/" + m.id);
        await loadMembers();
      }, "quiet")) : null)));
}

function showInvite(invite) {
  const link = `${location.origin}/#join=${invite.code}`;
  $("invitation").replaceChildren("Pass this on. It works once, until " + new Date(invite.expires_at).toLocaleDateString() + ": ", el("code", { textContent: link }));
  $("invitation").hidden = false;
}

const loaders = { beds: loadBeds, seeds: loadSeeds, notices: loadNotices, members: loadMembers };

// The live channel says what changed; the page reads it again. Names stand on everything,
// so a change of members reloads the rest too.
let socket;
let wait = 1000;
function listen() {
  const mine = token;
  socket = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/api/live?token=${mine}`);
  socket.onopen = () => (wait = 1000);
  socket.onmessage = (e) => {
    const m = JSON.parse(e.data);
    if (m.type === "hello" || m.type === "online") $("online").textContent = m.online === 1 ? "1 here now" : m.online + " here now";
    else if (m.type === "members") run(null, loadAll);
    else if (loaders[m.type]) run(null, loaders[m.type]);
  };
  socket.onclose = () => {
    if (token !== mine) return;
    $("online").textContent = "reconnecting";
    setTimeout(() => {
      if (token !== mine) return;
      run(null, loadAll);
      listen();
    }, wait);
    wait = Math.min(wait * 2, 30000);
  };
}

async function loadAll() {
  await loadMembers();
  await Promise.all([loadBeds(), loadSeeds(), loadNotices()]);
}

function signedOut() {
  token = null;
  me = null;
  localStorage.removeItem(TOKEN);
  if (socket) socket.close();
  $("garden").hidden = true;
  $("join").hidden = false;
}

async function start() {
  const code = new URLSearchParams(location.hash.slice(1)).get("join");
  if (code) {
    $("join-form").elements.code.value = code;
    history.replaceState(null, "", "/"); // the code leaves the address bar
  }
  if (!token) {
    $("join").hidden = false;
    return;
  }
  const answer = await call("GET", "/api/me");
  me = answer.member;
  $("garden-name").textContent = document.title = answer.garden;
  $("join").hidden = true;
  $("garden").hidden = false;
  listen();
  await loadAll();
}

function form(id, work) {
  $(id).onsubmit = (e) => {
    e.preventDefault();
    const f = e.target;
    run(f.querySelector("button"), async () => work(f.elements, f));
  };
}

form("join-form", async (f) => {
  const name = f.name.value.trim();
  const joined = await call("POST", "/api/join", name ? { code: f.code.value, name } : { code: f.code.value });
  token = joined.token;
  localStorage.setItem(TOKEN, token);
  await start();
});
form("bed-form", async (f, node) => {
  await call("POST", "/api/beds", { label: f.label.value, water_every_days: Number(f.days.value) });
  node.reset();
  await loadBeds();
});
form("notice-form", async (f, node) => {
  await call("POST", "/api/notices", { text: f.text.value });
  node.reset();
  await loadNotices();
});
form("seed-form", async (f, node) => {
  const sow = f.sow.value.trim();
  await call("POST", "/api/seeds", Object.assign({ name: f.name.value, packets: Number(f.packets.value) }, sow ? { sow } : null));
  node.reset();
  await loadSeeds();
});
form("import-form", async (f, node) => {
  const { added } = await call("POST", "/api/seeds/import", await f.file.files[0].arrayBuffer(), "text/csv");
  node.reset();
  say(`${added} kinds of seed added.`);
  await loadSeeds();
});
form("me-form", async (f) => {
  await call("PATCH", "/api/me", { name: f.name.value, contact: f.contact.value.trim() || null });
  say("Saved.");
  await loadMembers();
});
$("invite").onclick = (e) => run(e.target, async () => showInvite(await call("POST", "/api/invites", {})));
$("invite-organiser").onclick = (e) => run(e.target, async () => showInvite(await call("POST", "/api/invites", { organiser: true })));
$("leave").onclick = (e) => run(e.target, async () => {
  if (!confirm("Leave the garden? Your beds become free, and you need a new invitation to come back.")) return;
  await call("DELETE", "/api/members/" + me.id);
  signedOut();
});

run(null, start);
