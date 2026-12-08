// Unit tests for site/main.js pure helpers (node --test tests/test_main.js).
const test = require("node:test");
const assert = require("node:assert/strict");
const { esc, slugOf, syllables, lineSyllables, is575, shortModel, modelLabel, moodTrend, swatchOf, swatchWord, dotCluster, heroLines, computeStats } = require("../site/main.js");

test("esc neutralizes HTML in haiku content", () => {
  assert.equal(esc("<img src=x onerror=alert(1)>"), "&lt;img src=x onerror=alert(1)&gt;");
  assert.equal(esc(`a & b's "quote"`), "a &amp; b&#39;s &quot;quote&quot;");
});

// Same fixtures as SlugTest in tests/test_build_site.py — the two slug
// implementations must agree or permalinks 404.
test("slugOf matches build-site.py slug()", () => {
  assert.equal(slugOf({ timestamp: "2026-06-28 08:31:51 UTC", source: "codex" }), "20260628-083151-codex");
  assert.equal(slugOf({ timestamp: "2026-03-01 06:00:01 UTC", source: null }), "20260301-060001-claude");
});

// Pins the heuristic's behavior on words where it matches real English.
test("syllable estimates", () => {
  const expected = {
    moon: 1, light: 1, sky: 1, frog: 1,
    silence: 2, ripples: 2, morning: 2, golden: 2, whisper: 2,
    table: 2, carry: 2,
    // vowel+'le': the trailing 'e' is silent, unlike consonant+'le' above
    smile: 1, mile: 1, whole: 1, pale: 1,
  };
  for (const [word, n] of Object.entries(expected)) {
    assert.equal(syllables(word), n, `syllables(${word})`);
  }
});

test("the README's example haiku scores 5-7-5", () => {
  const h = {
    lines: ["Still pond reflects sky", "A frog leaps into silence", "Ripples carry light"],
  };
  assert.deepEqual(h.lines.map(lineSyllables), [5, 7, 5]);
  assert.equal(is575(h), true);
});

test("is575 rejects off-meter and short entries", () => {
  assert.equal(is575({ lines: ["one two", "three four", "five six"] }), false);
  assert.equal(is575({ lines: ["Still pond reflects sky", "A frog leaps into silence"] }), false);
});

test("shortModel strips engine prefix and date suffix", () => {
  assert.equal(shortModel("claude", "claude-haiku-4-5-20251001"), "haiku-4-5");
  assert.equal(shortModel("codex", "gpt-5.4"), "gpt-5.4");
  assert.equal(shortModel("agy", "unknown"), "unknown");
});

// A fork younger than ~60 days has no prior 30-day window; the footer used to
// read "Mood warming +0.00 over the last 30 days ↗" off that missing window.
test("modelLabel adds the effort only when model.log recorded one", () => {
  assert.equal(modelLabel("codex", "gpt-5.6-sol", "low"), "gpt-5.6-sol · low");
  assert.equal(modelLabel("claude", "claude-haiku-4-5-20251001", undefined), "haiku-4-5");
});

// The Sentiment toggle feeds moodTrend a second scorer (the model's one-off scores).
// A haiku that scorer has no value for must drop out of the day's mean — counting it
// as 0 would drag every day after the scoring snapshot toward neutral.
test("moodTrend skips haikus the scorer has no value for", () => {
  const h = (ts, lines = ["a", "b", "c"]) =>
    ({ date: ts.slice(0, 10), timestamp: ts, source: "claude", lines });
  const haikus = [h("2026-09-01 06:00:00 UTC"), h("2026-09-01 12:00:00 UTC"), h("2026-09-02 06:00:00 UTC")];
  const scores = { "2026-09-01 06:00:00 UTC": 0.6, "2026-09-01 12:00:00 UTC": 0.2 };
  const t = moodTrend(haikus, 5, x => scores[x.timestamp] ?? null);
  assert.equal(t.get("claude").length, 1);
  assert.equal(t.get("claude")[0].n, 2);
  assert.ok(Math.abs(t.get("claude")[0].mean - 0.4) < 1e-9);
  assert.deepEqual(t.get("codex"), []);
});

test("moodTrend defaults to the word-list scorer", () => {
  const haikus = [{ date: "2026-09-01", timestamp: "2026-09-01 06:00:00 UTC", source: "codex",
    lines: ["warm golden sun", "bright joy", "gentle light"] }];
  assert.ok(moodTrend(haikus, 3).get("codex")[0].mean > 0);
});

test("swatchOf maps the word-list score onto the 9-step cyanometer", () => {
  assert.equal(swatchOf(0), 5);
  assert.equal(swatchOf(-0.6), 1);
  assert.equal(swatchOf(0.6), 9);
  assert.equal(swatchOf(-1), 1);            // clamps past the span
  assert.equal(swatchOf(1), 9);
  assert.equal(swatchOf(0.15), 6);
  assert.deepEqual([1, 3, 4, 6, 7, 9].map(swatchWord), ["cool", "cool", "even", "even", "warm", "warm"]);
});

test("hero lines give mood as a swatch step, never a signed decimal", () => {
  const hs = [];
  for (let i = 0; i < 40; i++) {
    hs.push({ source: "claude", lines: ["warm sun bright gold", "soft light", "spring bloom"], timestamp: "2026-06-01 06:00:00 UTC", date: "2026-06-01" });
    hs.push({ source: "codex", lines: ["cold snow dark night", "frost silence", "winter mist"], timestamp: "2026-06-01 06:00:01 UTC", date: "2026-06-01" });
  }
  const lines = heroLines(computeStats(hs));
  const moodLines = lines.filter(l => /mood/i.test(l));
  assert.ok(moodLines.length >= 2);
  for (const l of moodLines) {
    assert.match(l, /of 9/);
    assert.doesNotMatch(l, /[+−-]\d\.\d/);
  }
});

test("dotCluster joins every dot to the middle one in its own ink", () => {
  const day = ["claude", "codex", "agy", "claude"].map((source, i) => ({ source, lines: ["a", "b", "c"], timestamp: `2026-06-01 0${i}:00:00 UTC` }));
  const { svg, height } = dotCluster(day, day[1]);
  assert.equal((svg.match(/<circle [^>]*r="5.5"/g) || []).length, 4);
  assert.equal((svg.match(/<line /g) || []).length, 3);
  assert.match(svg, /<line [^>]*stroke="var\(--codex\)"|<circle [^>]*r="9"[^>]*stroke="var\(--codex\)"/);
  assert.equal((svg.match(/r="9"/g) || []).length, 1);   // the marked haiku
  assert.ok(height > 0);
  assert.deepEqual(dotCluster([]), { svg: "", height: 0 });
});
