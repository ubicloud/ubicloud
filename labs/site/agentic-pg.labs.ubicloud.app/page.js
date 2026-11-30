"use strict";

(() => {
  const SUFFIX = "agentic-pg.labs.ubicloud.app";
  const POLL_MS = 5000;
  // Faster while someone is about to connect, so the database shows up the
  // moment it exists.
  const WAITING_POLL_MS = 2000;
  const SAMPLES = 60;

  const $ = (id) => document.getElementById(id);
  const nameInput = $("create-name");

  // A new password on every visit, so nobody has to think of one. Once a
  // database exists, its password is remembered in this browser, so the
  // command and the live view keep working after a reload.
  const ALPHANUMERIC = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
  const STORE = "agentic-pg-passwords";
  const remembered = () => {
    try {
      return JSON.parse(localStorage.getItem(STORE)) || {};
    } catch {
      return {};
    }
  };
  const remember = (name, password) => {
    const all = remembered();
    if (all[name] === password) return;
    delete all[name];
    all[name] = password;
    const names = Object.keys(all);
    names.slice(0, Math.max(0, names.length - 20)).forEach((old) => delete all[old]);
    try {
      localStorage.setItem(STORE, JSON.stringify(all));
    } catch {
      // Without storage the password only lasts as long as the page.
    }
  };

  const random = (alphabet, length) =>
    Array.from(crypto.getRandomValues(new Uint32Array(length)), (n) => alphabet[n % alphabet.length]).join("");

  const el = (tag, attrs = {}, ...children) => {
    const node = document.createElement(tag);
    Object.entries(attrs).forEach(([k, v]) => node.setAttribute(k, v));
    children.flat().forEach((c) => node.append(c instanceof Node ? c : document.createTextNode(String(c))));
    return node;
  };

  const svg = (tag, attrs = {}) => {
    const node = document.createElementNS("http://www.w3.org/2000/svg", tag);
    Object.entries(attrs).forEach(([k, v]) => node.setAttribute(k, v));
    return node;
  };

  const visitPassword = random(ALPHANUMERIC, 20);

  // An address caught misusing the lab is turned away from all of it, and
  // the page says so once, at the top, instead of failing piece by piece.
  let banned = false;
  const checkBanned = async (response) => {
    if (response.status !== 403) return false;
    const body = await response.clone().json().catch(() => ({}));
    if (body.error?.type !== "AccessPaused") return false;
    if (!banned) {
      banned = true;
      $("banned").replaceChildren(el("strong", {}, "Access paused. "), body.error.message);
      $("banned").hidden = false;
      document.querySelectorAll("form input, form textarea, form button").forEach((node) => (node.disabled = true));
    }
    return true;
  };

  const credentials = () => {
    const name = nameInput.value.trim().toLowerCase();
    const saved = remembered()[name];
    const password = saved || visitPassword;
    const valid = name !== "" && nameInput.checkValidity();
    return { name, password, valid };
  };

  // Snippets

  const SNIPPETS = {
    psql: (url) => ["psql \"", url, "\""],
    url: (url) => [url],
    python: (url) => [
      "# pip install \"psycopg[binary]\"\nimport psycopg\n\nwith psycopg.connect(\"", url,
      "\") as conn:\n    print(conn.execute(\"select version()\").fetchone()[0])",
    ],
    node: (url) => [
      "// npm install pg\nimport pg from \"pg\";\n\nconst client = new pg.Client({ connectionString: \"", url,
      "\" });\nawait client.connect();\nconsole.log((await client.query(\"select version()\")).rows[0].version);",
    ],
    http: (url, name, password) => {
      const quoted = (text) => JSON.stringify(text).replaceAll("'", "'\\''");
      return [
        `curl -X POST https://${SUFFIX}/postgres-ember \\\n  -H "Content-Type: application/json" \\\n  -d '{"name": `,
        el("span", { class: "accent" }, quoted(name || "pick-a-name")),
        ', "password": ',
        el("span", { class: "accent" }, quoted(password)),
        "}'",
      ];
    },
    agents: () => [[
      "You can get a PostgreSQL 18 database by connecting to it; nothing has to be created first.",
      "Pick a name nobody else is likely to use (lowercase letters, digits and hyphens) and a random password, and connect:",
      "",
      `  postgres://postgres:PASSWORD@NAME.${SUFFIX}/postgres?sslmode=require`,
      "",
      "For example, for a new database on every run:",
      "",
      `  export DATABASE_URL="postgres://postgres:$(openssl rand -hex 16)@task-$(openssl rand -hex 4).${SUFFIX}/postgres?sslmode=require"`,
      "",
      "The first connection creates the database with that password. It pauses after a minute without connections and wakes on the next one, and it is removed after 10 minutes paused, so keep nothing in it you need.",
      `More: https://${SUFFIX}/llms.txt`,
    ].join("\n")],
  };

  const NOTES = {
    http: "Creates the database without connecting to it. The answer holds its connection string, and a token, shown once, for GET and DELETE on /postgres-ember/<id>.",
    agents: "Paste this into your agent's instructions. The full guide for agents is at /llms.txt.",
  };

  let tab = "psql";

  const renderSnippet = () => {
    const { name, password, valid } = credentials();
    const url = el("span", {},
      "postgres://postgres:",
      el("span", { class: "accent" }, encodeURIComponent(password)),
      "@",
      el("span", { class: "accent" }, name || "pick-a-name"),
      `.${SUFFIX}/postgres?sslmode=require`);
    $("snippet").replaceChildren(...SNIPPETS[tab](url, name, password).map((part) => (typeof part === "string" ? document.createTextNode(part) : part)));
    const needsCredentials = tab !== "agents";
    $("copy").disabled = needsCredentials && !valid;
    $("copy").title = $("copy").disabled ? "Enter a name first" : "";
    $("snippet-note").hidden = !NOTES[tab];
    $("snippet-note").textContent = NOTES[tab] || "";
  };

  const tabs = [...document.querySelectorAll(".tabs [role=tab]")];
  const selectTab = (button) => {
    tab = button.dataset.tab;
    tabs.forEach((b) => {
      b.setAttribute("aria-selected", String(b === button));
      b.tabIndex = b === button ? 0 : -1;
    });
    $("snippet").setAttribute("aria-labelledby", button.id);
    renderSnippet();
  };
  tabs.forEach((button, i) => {
    button.addEventListener("click", () => selectTab(button));
    button.addEventListener("keydown", (event) => {
      const next = { ArrowRight: i + 1, ArrowLeft: i - 1, Home: 0, End: tabs.length - 1 }[event.key];
      if (next === undefined) return;
      event.preventDefault();
      const target = tabs[(next + tabs.length) % tabs.length];
      target.focus();
      selectTab(target);
    });
  });

  $("copy").addEventListener("click", async () => {
    await navigator.clipboard.writeText($("snippet").textContent);
    $("copy").textContent = "Copied";
    setTimeout(() => { $("copy").textContent = "Copy"; }, 1500);
  });

  // Formatting

  const bytes = (n) => {
    const units = ["B", "KiB", "MiB", "GiB", "TiB"];
    let i = 0;
    while (n >= 1024 && i < units.length - 1) {
      n /= 1024;
      i++;
    }
    return `${n.toFixed(i === 0 || n >= 100 ? 0 : 1)} ${units[i]}`;
  };

  const duration = (seconds) => {
    const s = Math.max(0, Math.round(seconds));
    if (s < 90) return `${s}s`;
    if (s < 5400) return `${Math.floor(s / 60)}m ${s % 60}s`;
    if (s < 172800) return `${Math.floor(s / 3600)}h ${Math.floor((s % 3600) / 60)}m`;
    return `${Math.floor(s / 86400)}d ${Math.floor((s % 86400) / 3600)}h`;
  };

  const ago = (iso) => `${duration((Date.now() - new Date(iso)) / 1000)} ago`;

  const rate = (n) => (n >= 100 ? Math.round(n).toLocaleString() : n.toFixed(1));

  // Dashboard

  let samples = [];
  let latest = null;
  // Whether this page saw the name before its database existed, and so may
  // say how long creating it took.
  let sawWaiting = false;
  let createdInMs = null;
  let pollTimer = null;
  let generation = 0;

  const record = (db) => {
    if (db.state !== "running" || !db.stats) return;
    const s = db.stats;
    samples.push({
      t: Date.now() / 1000,
      xacts: Number(s.commits) + Number(s.rollbacks),
      writes: Number(s.rows_inserted) + Number(s.rows_updated) + Number(s.rows_deleted),
      connections: Number(s.connections),
      size: Number(s.database_size_bytes),
    });
    if (samples.length > SAMPLES + 1) samples.shift();
  };

  // Rates between consecutive samples. Each look at the database commits two
  // transactions of its own (measured), which are taken back out.
  const OWN_TRANSACTIONS = 2;
  const series = () => {
    const out = { tps: [], writes: [], connections: [], size: [] };
    samples.forEach((s, i) => {
      out.connections.push(s.connections);
      out.size.push(s.size);
      if (i === 0) return;
      const p = samples[i - 1];
      const dt = Math.max(1, s.t - p.t);
      out.tps.push(Math.max(0, s.xacts - p.xacts - OWN_TRANSACTIONS) / dt);
      out.writes.push(Math.max(0, s.writes - p.writes) / dt);
    });
    return out;
  };

  const sparkline = (values) => {
    const box = svg("svg", { viewBox: "0 0 120 36", preserveAspectRatio: "none", class: "spark", "aria-hidden": "true" });
    if (values.length < 2) {
      box.append(svg("line", { x1: 0, y1: 34, x2: 120, y2: 34, class: "spark-base" }));
      return box;
    }
    const max = Math.max(...values);
    const min = Math.min(...values, 0);
    const span = max - min || 1;
    const points = values.map((v, i) => [(i / (values.length - 1)) * 120, 34 - ((v - min) / span) * 30]);
    const line = points.map(([x, y]) => `${x.toFixed(1)},${y.toFixed(1)}`).join(" ");
    box.append(svg("polygon", { points: `${points[0][0].toFixed(1)},36 ${line} 120,36`, class: "spark-area" }));
    box.append(svg("polyline", { points: line, class: "spark-line" }));
    return box;
  };

  const metric = (label, value, sub, values) =>
    el("div", { class: "metric" },
      el("span", { class: "metric-label" }, label),
      el("span", { class: "metric-value" }, value),
      el("span", { class: "metric-sub" }, sub),
      sparkline(values));

  const meter = (label, remaining, total, tone) => {
    const fraction = total > 0 ? Math.min(1, Math.max(0, remaining / total)) : 0;
    return el("div", { class: `meter ${tone}` },
      el("div", { class: "meter-head" }, el("span", {}, label), el("strong", {}, `in ${duration(remaining)}`)),
      el("div", { class: "meter-track" }, el("div", { class: "meter-fill", style: `width: ${(fraction * 100).toFixed(1)}%` })));
  };

  const meters = (db) => {
    const now = Date.now();
    const list = [];
    if (db.state === "running" && db.pauses_at) {
      list.push(meter("Pauses if idle", (new Date(db.pauses_at) - now) / 1000, db.idle_timeout_seconds, "warm"));
    }
    if (db.deleted_at) {
      const from = db.state === "paused" && db.last_paused_at ? new Date(db.last_paused_at) : new Date(db.created_at);
      const total = (new Date(db.deleted_at) - from) / 1000;
      const label = db.state === "paused" ? "Deleted unless you connect" : "Deleted at the latest";
      list.push(meter(label, (new Date(db.deleted_at) - now) / 1000, total, "cold"));
    }
    return el("div", { class: "meters", id: "meters" }, list);
  };

  let announced = "";
  const announce = (text) => {
    if (text === announced) return;
    announced = text;
    $("announcer").textContent = text;
  };

  // 5: right after the first database comes up is when people are most
  // willing to say how it went. Asked once per browser.
  const ASKED = "agentic-pg-asked-feedback";
  let askingFeedback = false;
  const maybeAskFeedback = () => {
    try {
      if (localStorage.getItem(ASKED)) return;
      localStorage.setItem(ASKED, "1");
    } catch {
      return;
    }
    askingFeedback = true;
  };
  const feedbackPrompt = () =>
    el("div", { class: "ask" },
      el("span", {}, el("strong", {}, "It's up."), " How was that?"),
      (() => {
        const tell = el("button", { type: "button", class: "secondary small" }, "Tell us");
        tell.addEventListener("click", () => {
          askingFeedback = false;
          $("feedback").scrollIntoView({ behavior: "smooth" });
          $("feedback-message").focus({ preventScroll: true });
          if (latest) show(latest);
        });
        return tell;
      })(),
      (() => {
        const close = el("button", { type: "button", class: "dismiss", "aria-label": "Dismiss" }, "×");
        close.addEventListener("click", () => {
          askingFeedback = false;
          if (latest) show(latest);
        });
        return close;
      })());

  const showWaiting = (name) => {
    sawWaiting = true;
    announce(`Waiting for the first connection to ${name}.`);
    $("dashboard").replaceChildren(
      el("div", { class: "waiting" },
        el("span", { class: "pulse" }),
        el("div", {},
          el("strong", {}, "Waiting for your first connection…"),
          el("p", {}, "Run the command above. Your database appears here the moment it exists."))));
  };

  const showEmpty = () => {
    $("dashboard").replaceChildren(el("p", { class: "empty" }, "Pick a name above, and your database shows up here."));
    $("live").hidden = true;
  };

  const show = (db) => {
    // Seen being created from this page: say how long that took.
    if (sawWaiting && createdInMs === null && db.state === "running" && db.last_started_at) {
      createdInMs = Math.max(0, new Date(db.last_started_at) - new Date(db.created_at));
    }
    const head = el("div", { class: "dash-top" },
      el("span", { class: "dash-host" }, db.host),
      el("span", { class: `state ${db.state}` }, db.state),
      createdInMs === null ? "" : el("span", { class: "created-in" }, `Created in ${createdInMs.toLocaleString()} ms`));

    announce(`${db.host} is ${db.state}.`);
    if (db.state === "running") maybeAskFeedback();
    const body = askingFeedback ? [feedbackPrompt(), head, meters(db)] : [head, meters(db)];

    if (db.state === "running" && db.stats) {
      const s = db.stats;
      const sr = series();
      const last = (list) => (list.length ? list[list.length - 1] : null);
      body.push(el("div", { class: "metrics" },
        metric("Transactions / s", sr.tps.length ? rate(last(sr.tps)) : "–", `peak ${sr.tps.length ? rate(Math.max(...sr.tps)) : "–"}`, sr.tps),
        metric("Rows written / s", sr.writes.length ? rate(last(sr.writes)) : "–", `${Number(s.rows_inserted).toLocaleString()} inserted in all`, sr.writes),
        metric("Connections", String(s.connections), `${s.active_connections} running a query`, sr.connections),
        metric("Size", bytes(Number(s.database_size_bytes)), `${s.databases} database${s.databases === 1 ? "" : "s"}`, sr.size)));
      body.push(el("div", { class: "chips" },
        el("span", {}, "Cache hits ", el("strong", {}, s.cache_hit_ratio === null ? "–" : `${(Number(s.cache_hit_ratio) * 100).toFixed(1)}%`)),
        el("span", {}, "WAL written ", el("strong", {}, bytes(Number(s.wal_bytes)))),
        el("span", {}, "Rows updated ", el("strong", {}, Number(s.rows_updated).toLocaleString())),
        el("span", {}, "Rows deleted ", el("strong", {}, Number(s.rows_deleted).toLocaleString())),
        el("span", {}, "Rollbacks ", el("strong", {}, Number(s.rollbacks).toLocaleString())),
        el("span", {}, "Deadlocks ", el("strong", {}, Number(s.deadlocks).toLocaleString()))));
    } else if (db.state === "paused") {
      body.push(el("div", { class: "paused-note" },
        el("strong", {}, "Paused, with your data kept."),
        " Connect again and it is back in a few seconds."));
    } else {
      body.push(el("div", { class: "paused-note" }, el("strong", {}, `${db.state[0].toUpperCase()}${db.state.slice(1)}…`)));
    }

    body.push(el("div", { class: "resources" },
      `PostgreSQL ${db.pg_version} · ${db.memory_mib} MiB memory · ${db.cpu_percent_limit}% of a CPU · ${db.storage_size_gib} GiB storage · created ${ago(db.created_at)}`));

    $("dashboard").replaceChildren(...body);
  };

  // The generation a check is running for, so a check for an old name never
  // holds up the first one for a new name.
  let inFlight = null;

  const poll = async (myGeneration) => {
    const { name, password, valid } = credentials();
    if (banned || !valid || myGeneration !== generation || inFlight === myGeneration) return;
    clearTimeout(pollTimer);
    inFlight = myGeneration;
    try {
      const response = await fetch("/postgres-ember/lookup", {
        method: "POST",
        headers: { "Content-Type": "application/json", Accept: "application/json" },
        body: JSON.stringify({ name, password }),
      });
      if (myGeneration !== generation || await checkBanned(response)) return;
      if (response.ok) {
        remember(name, password);
        latest = await response.json();
        record(latest);
        show(latest);
      } else if (response.status === 404) {
        latest = null;
        showWaiting(name);
      }
      $("live").hidden = false;
    } catch {
      // The next poll tries again.
    } finally {
      if (inFlight === myGeneration) inFlight = null;
    }
    if (myGeneration === generation) {
      const waiting = !latest || latest.state !== "running" && latest.state !== "paused";
      const every = waiting ? WAITING_POLL_MS : POLL_MS;
      pollTimer = setTimeout(() => poll(myGeneration), document.hidden ? every * 6 : every);
    }
  };

  // A new name is a different database: start over, after the typing
  // settles.
  let settle = null;
  const restart = () => {
    renderSnippet();
    clearTimeout(settle);
    clearTimeout(pollTimer);
    generation++;
    samples = [];
    latest = null;
    sawWaiting = false;
    createdInMs = null;
    if (!credentials().valid) {
      showEmpty();
      return;
    }
    const myGeneration = generation;
    settle = setTimeout(() => poll(myGeneration), 500);
  };

  nameInput.addEventListener("input", restart);
  const ADJECTIVES = ["amber", "bold", "brave", "bright", "calm", "clever", "cosmic", "crisp", "daring", "eager", "fancy",
    "gentle", "golden", "happy", "jolly", "keen", "lively", "lucky", "mellow", "merry", "mighty", "nimble", "noble", "proud",
    "quick", "quiet", "rapid", "sharp", "shiny", "silent", "snappy", "solid", "speedy", "steady", "sunny", "swift", "tidy",
    "vivid", "warm", "witty"];
  const NOUNS = ["otter", "falcon", "maple", "comet", "harbor", "badger", "cedar", "dolphin", "ember", "fox", "glacier",
    "heron", "island", "koala", "lynx", "meadow", "nebula", "orchid", "panda", "quartz", "raven", "river", "sparrow",
    "summit", "tiger", "tulip", "walrus", "willow", "yak", "zebra", "beacon", "canyon", "delta", "forest", "galaxy",
    "lagoon", "marble", "pebble", "prairie", "rocket"];
  const pick = (list) => list[crypto.getRandomValues(new Uint32Array(1))[0] % list.length];
  const randomName = () => {
    nameInput.value = `${pick(ADJECTIVES)}-${pick(NOUNS)}-${10 + (crypto.getRandomValues(new Uint32Array(1))[0] % 90)}`;
    restart();
  };
  $("generate").addEventListener("click", randomName);

  // Countdowns move every second, between polls.
  setInterval(() => {
    if (latest && $("meters")) $("meters").replaceWith(meters(latest));
  }, 1000);

  // Feedback

  const feedbackForm = $("feedback-form");
  feedbackForm.addEventListener("submit", async (event) => {
    event.preventDefault();
    const send = feedbackForm.querySelector("button");
    const status = $("feedback-status");
    send.disabled = true;
    status.textContent = "Sending…";
    try {
      const response = await fetch("/postgres-ember/feedback", {
        method: "POST",
        headers: { "Content-Type": "application/json", Accept: "application/json" },
        body: JSON.stringify({
          name: feedbackForm.elements.name.value,
          email: feedbackForm.elements.email.value,
          message: feedbackForm.elements.message.value,
        }),
      });
      if (response.ok) {
        feedbackForm.replaceChildren(el("p", { class: "thanks" }, el("strong", {}, "Thank you."), " We read every message."));
        return;
      }
      if (await checkBanned(response)) {
        status.textContent = "";
        return;
      }
      const body = await response.json().catch(() => ({}));
      status.textContent = body.error?.message || "That did not go through. Please try again.";
    } catch {
      status.textContent = "Could not reach the lab. Please try again.";
    }
    send.disabled = false;
  });

  const SOCIAL_FROM = 5;
  const showSocial = async () => {
    try {
      const response = await fetch("/postgres-ember/stats", { headers: { Accept: "application/json" } });
      if (await checkBanned(response) || !response.ok) return;
      const { running } = await response.json();
      $("social").hidden = running < SOCIAL_FROM;
      $("social-text").textContent = `${running.toLocaleString()} databases running right now`;
    } catch {
      // Not knowing is no reason to show anything.
    }
  };
  showSocial();
  setInterval(showSocial, 60000);

  // A name to start from, so the command is ready to run as it is.
  if (nameInput.value === "") randomName();
  renderSnippet();
})();
