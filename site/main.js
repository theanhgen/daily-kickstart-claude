async function loadHaikus() {
  const res = await fetch("haiku.json");
  if (!res.ok) throw new Error("haiku.json not found");
  return res.json();
}

// Model-change events from model.log (via models.json) — optional: the chart
// renders without markers when the file is missing or unreadable.
async function loadModels() {
  try {
    const res = await fetch("models.json");
    if (!res.ok) return [];
    return await res.json();
  } catch {
    return [];
  }
}


function tsMs(ts) {
  return new Date(ts.replace(" ", "T").replace(" UTC", "Z")).getTime();
}

// Engines in display order; haikus from one cron cycle are shown together.
const ENGINE_ORDER = { claude: 0, codex: 1, agy: 2 };
const CYCLE_WINDOW_MS = 10 * 60 * 1000;   // a cycle's engines all land within minutes

function orderByEngine(hs) {
  return [...hs].sort((a, b) => (ENGINE_ORDER[a.source] ?? 9) - (ENGINE_ORDER[b.source] ?? 9));
}

// Group consecutive haikus from the same cron cycle: distinct engines, close
// in time. Handles 2 (claude+codex) or 3 (claude+codex+agy) per cycle.
function groupCycle(haikus) {
  const out = [];
  let i = 0;
  while (i < haikus.length) {
    const sources = new Set(haikus[i].source ? [haikus[i].source] : []);
    let j = i + 1;
    while (haikus[i].source && j < haikus.length && haikus[j].source
        && !sources.has(haikus[j].source)
        && Math.abs(tsMs(haikus[j].timestamp) - tsMs(haikus[j - 1].timestamp)) <= CYCLE_WINDOW_MS) {
      sources.add(haikus[j].source);
      j++;
    }
    if (j - i > 1) { out.push({ type: "cycle", haikus: orderByEngine(haikus.slice(i, j)) }); i = j; }
    else { out.push({ type: "single", haiku: haikus[i] }); i++; }
  }
  return out;
}

// Haiku text is model output — treat it as untrusted before it hits innerHTML.
function esc(s) {
  return s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;").replace(/'/g, "&#39;");
}

function haikuLines(h) {
  return h.lines.map(l => `<p>${esc(l)}</p>`).join("");
}

// Stable permalink id: YYYYMMDD-HHMMSS-engine — mirrors slug() in
// scripts/build-site.py, which renders the /h/<slug>/ pages this links to.
function slugOf(h) {
  const stamp = h.timestamp.slice(0, 19).replace(/-/g, "").replace(/:/g, "").replace(" ", "-");
  return `${stamp}-${h.source || "claude"}`;
}

// ── Live archive analysis — recomputed from the data on every load ──

const STOP = new Set(("the a an and or but of to in on at by for with from into as is are was " +
  "be it its his her their our your my this that these those then than so no not all each").split(" "));

function tokens(h) {
  const out = [];
  for (const line of h.lines) {
    for (const w of line.toLowerCase().match(/[a-z']+/g) || []) {
      if (w.length > 2 && !STOP.has(w)) out.push(w);
    }
  }
  return out;
}

function countWords(haikus) {
  const c = new Map();
  for (const h of haikus) for (const w of tokens(h)) c.set(w, (c.get(w) || 0) + 1);
  return c;
}

function topN(map, n) {
  return [...map.entries()].sort((a, b) => b[1] - a[1]).slice(0, n);
}

// Words that lean toward engine A vs B, by normalized frequency gap.
function distinctive(a, na, b, nb, n) {
  const scored = [];
  for (const w of new Set([...a.keys(), ...b.keys()])) {
    const av = a.get(w) || 0, bv = b.get(w) || 0;
    if (av + bv >= 5) scored.push([w, av / na - bv / nb]);
  }
  scored.sort((x, y) => y[1] - x[1]);
  return { a: scored.slice(0, n).map(x => x[0]), b: scored.slice(-n).reverse().map(x => x[0]) };
}

const ENGINES = ["claude", "codex", "agy"];
const MIN_ENGINE_HAIKUS = 25;   // an engine joins per-engine rankings once it clears this

// A haiku's identity for repetition detection — lowercased, trimmed lines.
function normHaiku(h) {
  return h.lines.map(l => l.toLowerCase().trim()).join(" / ");
}

// Mood = a curated warm↔cool lean over the corpus's actual imagery. It's a
// lexical heuristic, not true sentiment — neutral/technical words (code, keys)
// are unscored. A haiku's raw lean is net(warm−cool) words, then shrunk toward
// neutral by MOOD_K so a haiku resting on a single word can't slam to ±1 (thin
// evidence → near-zero). A short negation window flips polarity after no/not.
const MOOD_WARM = new Set(("light dawn spring bloom blooms sun warms warm gold golden bright " +
  "green coffee wake wakes awakens waking soft softly steam breathes hums opens flows flow " +
  "fresh glow blossom cherry hope joy clear gentle alive sunlight daylight").split(" "));
const MOOD_COOL = new Set(("silent silence frost snow cold winter empty bare void dark shadow " +
  "fade fades falls fall descend descends drift drifts mist night lost alone gray grey still " +
  "sleeps sleep fading hollow ash dusk frozen freeze chill barren").split(" "));
const MOOD_NEG = new Set("not no never without nor none cannot".split(" "));
const MOOD_K = 2;   // shrinkage strength: thin evidence pulls toward neutral

// Returns { score:-1..+1, scored, net }. score is the shrunk lean; scored is
// how many lexicon words backed it (the per-haiku confidence).
function moodRaw(h) {
  let net = 0, scored = 0;
  for (const l of h.lines) {
    let negLeft = 0;   // negation reach, in tokens; does not cross lines
    for (const w of l.toLowerCase().match(/[a-z']+/g) || []) {
      if (MOOD_NEG.has(w)) { negLeft = 3; continue; }
      const s = MOOD_WARM.has(w) ? 1 : MOOD_COOL.has(w) ? -1 : 0;
      if (s) { net += negLeft > 0 ? -s : s; scored++; }
      if (negLeft > 0) negLeft--;
    }
  }
  return { score: scored ? net / (scored + MOOD_K) : 0, scored, net };
}

function moodOf(h) { return moodRaw(h).score; }

// ── 5-7-5 adherence — do the robots actually argue about syllables? ──
// Rough English syllable estimate: vowel groups ([aeiouy]+), minus a silent
// trailing 'e' (kept only for consonant+'le' as in "table" — in vowel+'le'
// words like "smile" the 'e' is silent), floor 1. A heuristic, so the stat
// is labelled as estimated.
function syllables(word) {
  const w = word.toLowerCase().replace(/[^a-z]/g, "");
  if (!w) return 0;
  let n = (w.match(/[aeiouy]+/g) || []).length;
  if (w.length > 2 && w.endsWith("e") && !"aeiouy".includes(w[w.length - 2]) && !/[^aeiouy]le$/.test(w)) n--;
  return Math.max(1, n);
}

function lineSyllables(line) {
  return (line.match(/[a-zA-Z']+/g) || []).reduce((s, w) => s + syllables(w), 0);
}

const HAIKU_METER = [5, 7, 5];

function is575(h) {
  return h.lines.length === 3 && h.lines.every((l, i) => lineSyllables(l) === HAIKU_METER[i]);
}

// Aggregate with a 95% CI (mean ± 1.96·sd/√n). Label only when the interval
// clears a small deadband around zero; otherwise the lean isn't significant.
function moodAgg(arr) {
  if (!arr.length) return null;
  const xs = arr.map(moodOf);
  const n = xs.length;
  const mean = xs.reduce((s, x) => s + x, 0) / n;
  const sd = n > 1 ? Math.sqrt(xs.reduce((s, x) => s + (x - mean) ** 2, 0) / (n - 1)) : 0;
  const ci = n > 1 ? 1.96 * sd / Math.sqrt(n) : 0;
  const r2 = v => Math.round(v * 100) / 100;
  const label = mean - ci > 0.03 ? "warm" : mean + ci < -0.03 ? "cool" : "even";
  return { n, score: r2(mean), ci: r2(ci), lo: r2(mean - ci), hi: r2(mean + ci), label };
}

function computeStats(haikus) {
  const total = haikus.length;
  const all = countWords(haikus);
  const claude = haikus.filter(h => h.source === "claude");
  const codex = haikus.filter(h => h.source === "codex");
  const dist = claude.length && codex.length
    ? distinctive(countWords(claude), claude.length, countWords(codex), codex.length, 4)
    : null;

  const openings = new Map();
  for (const h of haikus) {
    const w = (h.lines[0].toLowerCase().match(/[a-z']+/) || [""])[0];
    if (w) openings.set(w, (openings.get(w) || 0) + 1);
  }
  const topOpen = topN(openings, 3);
  const openPct = Math.round(100 * topOpen.reduce((s, x) => s + x[1], 0) / total);

  // Per-engine originality = share of an engine's haikus that are unique.
  const originality = ENGINES.map(src => {
    const es = haikus.filter(h => h.source === src);
    const distinct = new Set(es.map(normHaiku)).size;
    return { src, n: es.length, pct: es.length ? Math.round(100 * distinct / es.length) : 0 };
  }).filter(o => o.n > 0);

  // The single most-written haiku across the whole archive.
  const counts = new Map();
  for (const h of haikus) { const k = normHaiku(h); counts.set(k, (counts.get(k) || 0) + 1); }
  let mostWritten = null;
  for (const h of haikus) {
    const c = counts.get(normHaiku(h));
    if (!mostWritten || c > mostWritten.count) mostWritten = { count: c, firstLine: h.lines[0] };
  }

  return {
    total,
    uniqueWords: all.size,
    topWord: topN(all, 1)[0],
    attributed: haikus.filter(h => h.source).length,
    dist,
    topOpen: topOpen.map(x => x[0]),
    openPct,
    missing: ["spring", "summer", "autumn", "winter"].filter(s => !all.get(s)),
    originality,
    ranked: originality.filter(o => o.n >= MIN_ENGINE_HAIKUS).sort((a, b) => b.pct - a.pct),
    mostWritten,
    // Per-engine share of haikus landing exactly 5-7-5 (estimated syllables).
    syllable: ENGINES.map(src => {
      const es = haikus.filter(h => h.source === src);
      return { src, n: es.length,
               pct: es.length ? Math.round(100 * es.filter(is575).length / es.length) : 0 };
    }).filter(o => o.n >= MIN_ENGINE_HAIKUS).sort((a, b) => b.pct - a.pct),
    moodAll: moodAgg(haikus),
    mood: ENGINES.map(src => ({ src, ...moodAgg(haikus.filter(h => h.source === src)) }))
      .filter(m => m.n >= MIN_ENGINE_HAIKUS).sort((a, b) => b.score - a.score),
  };
}

// Candidate headline lines — only those currently true for the data.
function heroLines(s) {
  const out = [];
  if (s.missing.length)
    out.push(`In ${s.total} haikus, not one has ever mentioned ${s.missing[0]}.`);
  if (s.openPct >= 40 && s.topOpen.length === 3)
    out.push(`${s.openPct}% of haikus open with “${s.topOpen[0]},” “${s.topOpen[1]},” or “${s.topOpen[2]}.”`);
  if (s.dist)
    out.push(`claude reaches for ${s.dist.a.slice(0, 2).join(" and ")}; codex for ${s.dist.b.slice(0, 2).join(" and ")}.`);
  if (s.topWord)
    out.push(`Their most-loved image — ${s.topWord[0]}, written ${s.topWord[1]} times.`);
  if (s.ranked.length >= 2) {
    const most = s.ranked[0], least = s.ranked[s.ranked.length - 1];
    out.push(`${most.src} almost never repeats itself — ${most.pct}% of its haikus are unique; ${least.src} returns to its favorites (${least.pct}%).`);
  }
  if (s.mostWritten && s.mostWritten.count >= 3)
    out.push(`One haiku has been written ${s.mostWritten.count} times: “${s.mostWritten.firstLine}…”`);
  if (s.syllable.length >= 2) {
    const strict = s.syllable[0], loose = s.syllable[s.syllable.length - 1];
    out.push(`${strict.src} keeps the 5-7-5 rule ${strict.pct}% of the time; ${loose.src} bends it to ${loose.pct}%.`);
  }
  if (s.moodAll)
    out.push(`Across ${s.total.toLocaleString("en")} haikus the mood lands ${s.moodAll.label}, at ${swatchOf(s.moodAll.score)} of 9.`);
  if (s.mood.length >= 2) {
    const warm = s.mood[0], cool = s.mood[s.mood.length - 1];
    if (warm.label === "warm" && cool.label === "cool")
      out.push(`Their moods split: ${cool.src} writes cool, at ${swatchOf(cool.score)} of 9; ${warm.src} warm, at ${swatchOf(warm.score)} of 9.`);
  }
  return out;
}

const DAY_MS = 86400000;

// Bucket a haiku by its calendar date (UTC midnight of h.date), NOT its exact
// timestamp. Engines in one cycle land seconds apart and the day is anchored to
// the newest haiku, so timestamp bucketing pushes same-day haikus written
// earlier in the day into the previous 24h window — e.g. only the last-running
// engine (agy) would show on the final day. h.date is the UTC date already.
const dateMs = h => Date.parse(h.date + "T00:00:00Z");

// Daily mean mood per engine over the last `days`, anchored to the newest
// haiku so the axis tracks the data even if the page is opened later. Returns
// src -> [{ day, mean, n }] for the days that engine actually wrote on.
function moodTrend(haikus, days, moodFn = moodOf) {
  const out = new Map(ENGINES.map(src => [src, []]));
  if (!haikus.length) return out;
  const anchor = haikus.reduce((m, h) => Math.max(m, dateMs(h)), 0);
  const start = anchor - (days - 1) * DAY_MS;
  for (const src of ENGINES) {
    const byDay = new Map();
    for (const h of haikus) {
      if (h.source !== src) continue;
      const t = dateMs(h);
      if (t < start) continue;
      // null = no score from this source (the model scored the archive once, so
      // haikus written since have none): skipped, never counted as neutral.
      const v = moodFn(h);
      if (v == null) continue;
      const day = Math.round((t - start) / DAY_MS);
      if (!byDay.has(day)) byDay.set(day, []);
      byDay.get(day).push(v);
    }
    out.set(src, [...byDay.entries()].sort((a, b) => a[0] - b[0]).map(
      ([day, xs]) => ({ day, mean: xs.reduce((s, x) => s + x, 0) / xs.length, n: xs.length })));
  }
  return out;
}

// Model ids get long (claude-haiku-4-5-20251001); show the memorable middle.
function shortModel(engine, id) {
  return id.replace(new RegExp(`^${engine}-`), "").replace(/-20\d{6}$/, "");
}

// A model-change label with its reasoning effort when model.log recorded one:
// "gpt-5.6-sol · low". An effort-only change reads "gpt-5.6-sol · low → gpt-5.6-sol · medium".
function modelLabel(engine, id, effort) {
  return shortModel(engine, id) + (effort ? ` · ${effort}` : "");
}


// ── Mood as a cyanometer: nine numbered swatches, 1 cool … 9 warm ──
// The word-list score runs −1…+1 but almost all of it sits inside ±0.6, so the
// scale spans ±0.6 and clamps past it. 5 is even.
const MOOD_SPAN = 0.6;
function swatchOf(score) {
  const s = Math.max(-MOOD_SPAN, Math.min(MOOD_SPAN, score));
  return Math.round((s + MOOD_SPAN) / (2 * MOOD_SPAN) * 8) + 1;
}
function swatchWord(n) { return n <= 3 ? "cool" : n >= 7 ? "warm" : "even"; }
function scaleHTML(on, cls = "") {
  let o = '<div class="scale' + (cls ? " " + cls : "") + '" role="img" aria-label="' + (on ? "mood " + on + " of 9" : "mood scale, 1 cool to 9 warm") + '">';
  for (let i = 1; i <= 9; i++)
    o += '<span class="sw' + (i === on ? " on" : "") + '"><i style="background:var(--s' + i + ')"></i><b>' + i + "</b></span>";
  return o + "</div>";
}
const mean = xs => xs.reduce((s, x) => s + x, 0) / xs.length;

const MONTH_NAMES = ["January", "February", "March", "April", "May", "June", "July",
  "August", "September", "October", "November", "December"];
const utcTime = h => h.timestamp.slice(11, 16);

// ── Home: today's poem (or the latest cycle's), with the day's dots facing it ──
// Dot positions for up to 12 haikus in a day; each dot joins the one nearest
// the middle by a thin line in its own ink.
const DOT_POS = [[100, 4], [78, 34], [56, 30], [94, 74], [40, 68], [70, 114], [30, 124],
  [88, 144], [50, 154], [20, 34], [10, 94], [66, 64]];
function dotCluster(dayHaikus, mark = null) {
  const pts = dayHaikus.slice().reverse().map((h, i) =>
    ({ x: DOT_POS[i % DOT_POS.length][0], y: DOT_POS[i % DOT_POS.length][1], e: h.source || "claude", me: h === mark }));
  if (!pts.length) return { svg: "", height: 0 };
  const cx = mean(pts.map(p => p.x)), cy = mean(pts.map(p => p.y));
  const hub = pts.reduce((b, p) => Math.hypot(p.x - cx, p.y - cy) < Math.hypot(b.x - cx, b.y - cy) ? p : b, pts[0]);
  let s = '<svg width="120" height="170" viewBox="0 0 120 170">';
  for (const p of pts) if (p !== hub)
    s += '<line x1="' + p.x + '" y1="' + p.y + '" x2="' + hub.x + '" y2="' + hub.y + '" stroke="var(--' + p.e + ')" stroke-width=".8"/>';
  for (const p of pts) {
    s += '<circle cx="' + p.x + '" cy="' + p.y + '" r="5.5" fill="var(--' + p.e + ')"/>';
    if (p.me) s += '<circle cx="' + p.x + '" cy="' + p.y + '" r="9" fill="none" stroke="var(--' + p.e + ')" stroke-width=".8"/>';
  }
  return { svg: s + "</svg>", height: Math.max(...pts.map(p => p.y)) + 52 };
}

function poemBlock(h) {
  const sw = swatchOf(moodOf(h));
  return '<div class="one"><a class="byline ink-' + (h.source || "claude") + '" href="h/' + slugOf(h) + '/" title="This haiku on its own page">'
    + (h.source || "claude") + '</a><div class="verse">' + haikuLines(h) + '</div><div class="mood">' + scaleHTML(sw)
    + '<span class="cap">mood ' + sw + " of 9 &middot; " + swatchWord(sw) + "</span></div></div>";
}

function renderMain(haikus) {
  const container = document.getElementById("main-content");
  const first = groupCycle(haikus.slice(0, 3))[0];
  const set = first.type === "cycle" ? first.haikus : [first.haiku];
  const h = set[0];
  const day = haikus.filter(x => x.date === h.date);
  const [, m, d] = h.date.split("-").map(Number);
  const home = document.getElementById("home");
  if (home && set.length > 1) home.classList.add(set.length === 2 ? "two" : "three");
  const engines = set.length === 3 ? "one cycle, three engines &middot; " : set.length === 2 ? "one cycle, two engines &middot; " : "";
  container.innerHTML =
    '<span class="cap time">written ' + utcTime(set[set.length - 1]) + " utc &middot; " + engines + day.length + " haiku that day</span>"
    + "<h1>" + MONTH_NAMES[m - 1] + " " + d + '</h1><div class="cycle">' + set.map(poemBlock).join("") + "</div>"
    + '<p class="insight" id="main-insight"></p>';
  const dots = document.getElementById("home-dots");
  if (dots) {
    const c = dotCluster(day);
    dots.innerHTML = c.svg;
    dots.parentElement.style.setProperty("--fh", c.height + "px");
  }
}

// ── Archive ──

function engineWords(haikus, src, n = 4) {
  const words = h => h.lines.join(" ").toLowerCase().match(/[a-z']{4,}/g) || [];
  const all = new Map(), mine = new Map();
  let k = 0;
  for (const h of haikus) {
    const ws = words(h);
    for (const w of ws) all.set(w, (all.get(w) || 0) + 1);
    if (h.source === src) { k++; for (const w of ws) mine.set(w, (mine.get(w) || 0) + 1); }
  }
  if (!k) return [];
  const share = k / haikus.length;
  return [...mine].filter(([, c]) => c >= 12).map(([w, c]) => [w, c / all.get(w) / share])
    .sort((a, b) => b[1] - a[1]).slice(0, n).map(x => x[0]);
}

function renderArchiveHead(haikus, s) {
  const first = haikus[haikus.length - 1].date;
  const n = haikus.length.toLocaleString("en");
  const count = document.getElementById("haiku-count");
  if (count) count.textContent = "archive · " + n + " haiku since " + first;
  const since = new Date(first + "T00:00:00Z").toLocaleDateString("en-GB", { month: "long", year: "numeric", timeZone: "UTC" });
  const intro = document.getElementById("archive-intro");
  if (intro) intro.innerHTML = "Three engines, <i>claude</i>, <i>codex</i> and <i>agy</i>, each write a haiku four times a day "
    + "on a small computer on a shelf. Since " + since + " they have written " + n + ". Below: how each of them writes, "
    + "how their mood drifts, every day as a square, and the full log.";
  const table = document.getElementById("archive-stats");
  if (!table) return;
  const orig = Object.fromEntries(s.originality.map(o => [o.src, o.pct]));
  const syl = Object.fromEntries(ENGINES.map(src => {
    const es = haikus.filter(h => h.source === src);
    return [src, es.length ? Math.round(100 * es.filter(is575).length / es.length) : 0];
  }));
  let t = '<thead><tr><th>Engine</th><th class="n">Haiku</th><th>Mood</th><th></th><th class="n">Never repeated</th><th class="n">Keeps 5-7-5</th><th>Its own words</th></tr></thead><tbody>';
  for (const src of ENGINES) {
    const es = haikus.filter(h => h.source === src);
    if (!es.length) continue;
    const sw = swatchOf(mean(es.map(moodOf)));
    t += '<tr><td class="eng ink-' + src + '">' + src + '</td><td class="n">' + es.length.toLocaleString("en") + "</td><td>"
      + scaleHTML(sw, "small") + '</td><td class="n">' + sw + " &middot; " + swatchWord(sw) + '</td><td class="n">' + orig[src]
      + '%</td><td class="n">' + syl[src] + "%</td><td><i>" + esc(engineWords(haikus, src).join(", ")) + "</i></td></tr>";
  }
  table.innerHTML = t + "</tbody>";
}

const wrapWidth = () => {
  const w = document.querySelector(".wrap");
  return w ? w.clientWidth - (innerWidth <= 720 ? 44 : 80) : 900;
};

function renderField(haikus) {
  const svg = document.getElementById("archive-field");
  if (!svg) return;
  const fw = Math.min(900, wrapWidth()), P = 7.5, perRow = Math.max(1, Math.floor(fw / P));
  const chron = haikus.slice().reverse();
  let f = "";
  chron.forEach((h, i) => {
    f += '<circle cx="' + ((i % perRow) * P + P / 2).toFixed(1) + '" cy="' + (Math.floor(i / perRow) * P + P / 2).toFixed(1)
      + '" r="2.5" fill="var(--' + (h.source || "claude") + ')"/>';
  });
  svg.setAttribute("width", fw);
  svg.setAttribute("height", Math.ceil(chron.length / perRow) * P + 2);
  svg.innerHTML = f;
  const days = new Set(haikus.map(h => h.date)).size;
  document.getElementById("field-cap").textContent = days + " days · " + haikus.length.toLocaleString("en") + " dots";
}

// Observation sheet: a fine ruled grid straight on the paper, the 9 mood steps
// as the y axis, one dot per engine per day (mean of the trailing 7 days),
// each series named in its ink at its end, model swaps as dashed lines.
function renderTrend(haikus, modelChanges) {
  const el = document.getElementById("archive-trend");
  if (!el || !haikus.length) return;
  const mob = innerWidth <= 720;
  const nd = mob ? 45 : 90;
  const W = Math.min(900, wrapWidth()), H = mob ? 240 : 300, L = mob ? 40 : 64, R = mob ? 62 : 96, T = 14, B = 30;
  const trend = moodTrend(haikus, nd + 6);   // 6 extra days feed the first window
  const anchor = haikus.reduce((m, h) => Math.max(m, dateMs(h)), 0);
  const startMs = anchor - (nd - 1) * DAY_MS;
  const x = i => L + i * (W - L - R) / (nd - 1);
  const y = v => T + (1 - (Math.max(-MOOD_SPAN, Math.min(MOOD_SPAN, v)) + MOOD_SPAN) / (2 * MOOD_SPAN)) * (H - T - B);
  let c = "";
  for (let i = 0; i < nd; i += 3)
    c += '<line x1="' + x(i).toFixed(1) + '" x2="' + x(i).toFixed(1) + '" y1="' + T + '" y2="' + (H - B) + '" stroke="var(--rule)" stroke-width=".5"/>';
  for (let k = -6; k <= 6; k++) {
    const yy = y(k / 10).toFixed(1);
    c += '<line x1="' + L + '" x2="' + (W - R) + '" y1="' + yy + '" y2="' + yy + '" stroke="var(--rule)" stroke-width="' + (k === 0 ? 1.4 : k % 3 ? 0.5 : 1) + '"/>';
  }
  const band = (H - T - B) / 8;
  for (let n = 1; n <= 9; n++) {
    const yy = y(-MOOD_SPAN + (n - 1) * 2 * MOOD_SPAN / 8);
    c += '<rect x="' + (L - 14) + '" y="' + (yy - band / 2).toFixed(1) + '" width="7" height="' + band.toFixed(1) + '" fill="var(--s' + n + ')"/>';
    if (!mob || n % 2) c += '<text x="' + (L - 18) + '" y="' + (yy + 3).toFixed(1) + '" text-anchor="end" font-size="8.5" fill="var(--muted)">' + n + "</text>";
  }
  for (let i = 0; i < nd; i++) {
    const dt = new Date(startMs + i * DAY_MS);
    if (dt.getUTCDate() === 1)
      c += '<text x="' + x(i).toFixed(1) + '" y="' + (H - B + 16) + '" font-size="9" fill="var(--muted)" text-anchor="middle">'
        + MONTH_NAMES[dt.getUTCMonth()].slice(0, 3).toLowerCase() + " 1</text>";
  }
  for (const ch of modelChanges || []) {
    if (!ENGINES.includes(ch.engine)) continue;
    const i = Math.floor((tsMs(ch.ts) - startMs) / DAY_MS);
    if (i < 0 || i >= nd) continue;
    c += '<line x1="' + x(i).toFixed(1) + '" x2="' + x(i).toFixed(1) + '" y1="' + T + '" y2="' + (H - B) + '" stroke="var(--' + ch.engine
      + ')" stroke-width=".8" stroke-dasharray="3 3"><title>' + esc(ch.engine + ": " + modelLabel(ch.engine, ch.from, ch.from_effort)
      + " → " + modelLabel(ch.engine, ch.to, ch.to_effort)) + "</title></line>";
  }
  // Each series is named in its ink right after its last dot, inside the grid.
  // Of a few spots around that dot, take the one that covers the fewest dots
  // of the other series and no label already placed.
  const series = {}, labs = [];
  for (const src of ENGINES) {
    const daily = trend.get(src);   // day 0 = startMs - 6 days
    const pts = [];
    for (let i = 0; i < nd; i++) {
      const win = daily.filter(p => p.day >= i && p.day <= i + 6);
      if (!win.length) continue;
      const n = win.reduce((s, p) => s + p.n, 0);
      pts.push([x(i), y(win.reduce((s, p) => s + p.mean * p.n, 0) / n), win.reduce((s, p) => s + p.mean * p.n, 0) / n]);
    }
    series[src] = pts;
    for (const [px, py] of pts)
      c += '<circle cx="' + px.toFixed(1) + '" cy="' + py.toFixed(1) + '" r="' + (mob ? 1.6 : 1.9) + '" fill="var(--' + src + ')"/>';
  }
  const lw = mob ? 58 : 64, lh = 12;
  const placed = [];
  for (const src of ENGINES) {
    const pts = series[src];
    if (!pts.length) continue;
    const [px, py, v] = pts[pts.length - 1];
    const spots = [[px + 6, py - lh / 2], [px + 6, py - lh - 4], [px + 6, py + 4], [px - lw - 6, py - lh - 4], [px - lw - 6, py + 4]];
    let best = null;
    for (const [bx, by0] of spots) {
      const bx2 = Math.min(Math.max(bx, L + 2), W - R + 40 - lw);
      const by = Math.min(Math.max(by0, T), H - B - lh);
      let cost = 0;
      for (const o of ENGINES) if (o !== src)
        for (const [qx, qy] of series[o]) if (qx > bx2 - 3 && qx < bx2 + lw + 3 && qy > by - 3 && qy < by + lh + 3) cost++;
      for (const p of placed) if (bx2 < p.x + p.w && bx2 + lw > p.x && by < p.y + lh + 2 && by + lh + 2 > p.y) cost += 100;
      if (!best || cost < best.cost) best = { x: bx2, y: by, w: lw, cost };
    }
    placed.push(best);
    labs.push({ src, x: best.x, y: best.y + lh - 2, v });
  }
  for (const l of labs) {
    const n = swatchOf(l.v), dx = mob ? 36 : 40;
    c += '<text x="' + l.x.toFixed(1) + '" y="' + l.y.toFixed(1) + '" font-size="' + (mob ? 10 : 11) + '" fill="var(--' + l.src
      + ')" font-family="Noto Serif, Georgia, serif" font-style="italic">' + l.src + "</text>"
      + '<rect x="' + (l.x + dx).toFixed(1) + '" y="' + (l.y - 8).toFixed(1) + '" width="9" height="9" fill="var(--s' + n + ')"/>'
      + '<text x="' + (l.x + dx + 12).toFixed(1) + '" y="' + l.y.toFixed(1) + '" font-size="9" fill="var(--muted)">' + n + "</text>";
  }
  el.innerHTML = '<svg width="' + W + '" height="' + H + '" style="display:block;max-width:100%" role="img" aria-label="Mood per engine, last '
    + nd + ' days">' + c + "</svg>";
  document.getElementById("trend-cap").textContent = "last " + nd + " days · 7-day mean";
  const sc = document.getElementById("trend-scale");
  if (sc) sc.innerHTML = scaleHTML(0);
}

function rippleSVG(monthHaikus) {
  let s = '<svg width="58" height="40" viewBox="0 0 58 40" aria-hidden="true">';
  [8, 16, 24, 32, 40].forEach((r, k) =>
    s += '<path d="M0 ' + (40 - r) + " A" + r + " " + r + " 0 0 1 " + r + ' 40" fill="none" stroke="var(--s' + (1 + k * 2) + ')" stroke-width="1.6"/>');
  ENGINES.forEach((src, k) => {
    const a = monthHaikus.filter(h => h.source === src);
    if (!a.length) return;
    const ring = Math.round((swatchOf(mean(a.map(moodOf))) - 1) / 2);   // 0..4, cool inside
    const r = 8 + ring * 8, ang = (25 + k * 22) * Math.PI / 180, rad = 1.4 + Math.sqrt(a.length) / 2.4;
    s += '<circle cx="' + (r * Math.sin(ang)).toFixed(1) + '" cy="' + (40 - r * Math.cos(ang)).toFixed(1) + '" r="' + rad.toFixed(1) + '" fill="var(--' + src + ')"/>';
  });
  return s + "</svg>";
}

function renderMonths(haikus, byDay) {
  const el = document.getElementById("archive-months");
  if (!el) return;
  const keys = [...new Set(haikus.map(h => h.date.slice(0, 7)))].sort();
  let out = "";
  for (const key of keys) {
    const [yy, mm] = key.split("-").map(Number);
    const n = new Date(Date.UTC(yy, mm, 0)).getUTCDate();
    const off = (new Date(Date.UTC(yy, mm - 1, 1)).getUTCDay() + 6) % 7;   // weeks start Monday
    const mh = haikus.filter(h => h.date.startsWith(key));
    let g = "";
    for (let i = 0; i < off; i++) g += '<i class="x"></i>';
    for (let d = 1; d <= n; d++) {
      const k = key + "-" + String(d).padStart(2, "0");
      const hs = byDay.get(k);
      g += hs ? '<a href="#day-' + k + '" style="background:var(--s' + swatchOf(mean(hs.map(moodOf))) + ')" title="' + k + ", "
          + hs.length + " haiku, mood " + swatchOf(mean(hs.map(moodOf))) + ' of 9" aria-label="' + k + '"></a>'
        : '<i title="' + k + '"></i>';
    }
    out += '<div class="mon"><header><h3><a href="#mo-' + key + '">' + MONTH_NAMES[mm - 1] + '</a><small class="cap">' + yy + " &middot; " + mh.length
      + "</small></h3>" + rippleSVG(mh) + '</header><div class="grid7">' + g + "</div></div>";
  }
  for (let i = 0; i < (4 - keys.length % 4) % 4; i++) out += '<div class="mon"></div>';
  el.innerHTML = out;
  const days = new Set(haikus.map(h => h.date)).size;
  document.getElementById("days-cap").textContent = keys.length + " months · " + days + " days";
}

function renderLog(haikus) {
  const el = document.getElementById("archive-content");
  if (!el) return;
  const seenDay = new Set();
  let month = "", out = "";
  for (const h of haikus) {
    const key = h.date.slice(0, 7);
    if (key !== month) {
      month = key;
      const [yy, mm] = key.split("-").map(Number);
      out += '<h3 class="mh" id="mo-' + key + '">' + MONTH_NAMES[mm - 1] + " " + yy + "</h3>";
    }
    const id = seenDay.has(h.date) ? "" : (seenDay.add(h.date), ' id="day-' + h.date + '"');
    const src = h.source || "claude";
    out += '<div class="row"' + id + '><span class="mk bg-' + src + '"></span><span>' + h.date + "</span><span>" + utcTime(h)
      + '</span><span class="ink-' + src + '">' + src + "</span><span>mood " + swatchOf(moodOf(h)) + '</span><a class="h" href="h/'
      + slugOf(h) + '/">' + esc(h.lines.join("  /  ")) + "</a></div>";
  }
  el.innerHTML = out;
  document.getElementById("log-cap").textContent = "all " + haikus.length.toLocaleString("en") + ", newest first";
}

function renderArchive(haikus, modelChanges) {
  if (!haikus.length) return;
  const s = computeStats(haikus);
  const byDay = new Map();
  for (const h of haikus) (byDay.get(h.date) || byDay.set(h.date, []).get(h.date)).push(h);
  renderArchiveHead(haikus, s);
  renderField(haikus);
  renderTrend(haikus, modelChanges);
  renderMonths(haikus, byDay);
  renderLog(haikus);
  // A day linked from elsewhere (#day-…) only exists once the log is drawn.
  if (location.hash) document.getElementById(location.hash.slice(1))?.scrollIntoView();
  let w = innerWidth, t;
  addEventListener("resize", () => {
    clearTimeout(t);
    t = setTimeout(() => {
      if (innerWidth === w) return;
      w = innerWidth;
      renderField(haikus);
      renderTrend(haikus, modelChanges);
    }, 150);
  });
}

function renderInsight(haikus) {
  const main = document.getElementById("main-insight");
  if (!main || !haikus.length) return;
  const lines = heroLines(computeStats(haikus));
  const now = new Date();
  const doy = Math.floor((now - new Date(now.getFullYear(), 0, 0)) / 86400000);
  main.textContent = lines[doy % lines.length];   // rotates daily over live insights
}

// Bootstrap only in a browser; under node the pure helpers are require()d by
// tests via the export hook below.
if (typeof window !== "undefined") (async () => {
  try {
    const [haikus, models] = await Promise.all([loadHaikus(), loadModels()]);
    if (document.getElementById("main-content")) { renderMain(haikus); renderInsight(haikus); }
    if (document.getElementById("archive-content")) renderArchive(haikus, models);
  } catch {
    const el = document.getElementById("main-content") || document.getElementById("archive-content");
    if (el) el.innerHTML = "<p>—</p>";
  }
})();

if (typeof module !== "undefined" && module.exports) {
  module.exports = { esc, slugOf, syllables, lineSyllables, is575, moodRaw, moodAgg, tokens, shortModel, modelLabel, moodTrend,
    swatchOf, swatchWord, scaleHTML, groupCycle, dotCluster, engineWords, heroLines, computeStats };
}
