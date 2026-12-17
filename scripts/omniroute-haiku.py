#!/usr/bin/env python3
"""Ask every free model on local OmniRoute for a haiku and store the answers in SQLite.

A bench, not a fourth engine: nothing here touches haiku.txt, model.log or the site.
Runs on the Mac that hosts OmniRoute, not on the Pi, from that Mac's user crontab, at
the Pi's four times (05:59, 11:00, 16:01, 21:02), one line each:

    59 5 * * * PATH=/opt/homebrew/bin:/usr/bin:/bin /opt/homebrew/bin/python3 \
        <repo>/scripts/omniroute-haiku.py >> ~/Library/Logs/omniroute-haiku.log 2>&1

Cron calls python3 directly, with no shell wrapper and a log outside ~/Desktop, because
macOS privacy protection blocks /bin/bash (and launchd jobs) from reading this repo
under ~/Desktop ("Operation not permitted") while Homebrew's python3 is allowed. A run
that falls while the Mac sleeps is skipped, not made up. Failures go to the log, never
to ntfy.

The free roster comes from the multireview runner's `roster` subcommand, which owns the
cost table that decides what counts as free. Reading it from there keeps one copy of
that table, so a provider demoted to paid there stops being called here as well.

Every attempt is stored, failures included, so the database also records which free
models were available at each run. A model whose last three attempts all errored is
skipped, and retried once a day, so the roster's dead weight does not set the run time.

`publish` (daily at 21:30 from the LaunchAgent com.theanhgen.omniroute-haiku-publish, not
cron: cron has no keychain, so neither git nor gh can authenticate there; launchd runs
python3 directly, which may read ~/Desktop) exports the last 14 days to free-models.json,
force-pushes it as the only file on the `bench-data` branch, then starts the Pages deploy
on main (`gh workflow run`), which copies the file in for site/experimental.html. A push
to bench-data can't deploy by itself: the github-pages environment only accepts main. It
commits from a bare repo under ~/Library/Caches, so this working copy, its index and its
branches are never touched. `export PATH` writes the same
JSON locally, for previewing the page.

Stdlib only. Env: OMNIROUTE_BASE_URL, MULTIREVIEW_RUNNER, NODE_BIN, OMNIROUTE_HAIKU_DB,
OMNIROUTE_HAIKU_REMOTE, OMNIROUTE_HAIKU_PUBLISH_REPO.
"""
import fcntl
import json
import os
import re
import sqlite3
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from collections import defaultdict, deque
from datetime import datetime, timedelta, timezone

PROJECT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROMPT_FILE = os.path.join(PROJECT_DIR, "scripts", "session_prompt.txt")
DB_PATH = os.environ.get("OMNIROUTE_HAIKU_DB", os.path.join(PROJECT_DIR, "omniroute-haiku.db"))
LOCK_PATH = DB_PATH + ".lock"
BASE_URL = os.environ.get("OMNIROUTE_BASE_URL", "http://localhost:20128/v1").rstrip("/")
def _default_runner() -> str:
    """Resolve multireview-runner.mjs across Elaeis (~/code) and Lansium (~/Desktop/bitbybit)."""
    candidates = (
        "~/.claude/plugins/marketplaces/local-agents/plugins/local-agents/scripts/multireview-runner.mjs",
        "~/code/00-agent-plugins/marketplaces/local-agents/plugins/local-agents/scripts/multireview-runner.mjs",
        "~/Desktop/bitbybit/00-agent-plugins/marketplaces/local-agents/plugins/local-agents/scripts/multireview-runner.mjs",
    )
    for rel in candidates:
        path = os.path.expanduser(rel)
        if os.path.exists(path):
            return path
    return os.path.expanduser(candidates[0])


RUNNER = os.environ.get("MULTIREVIEW_RUNNER") or _default_runner()
NODE_BIN = os.environ.get("NODE_BIN", "node")

# Same instruction the three CLI engines get (scripts/generate.sh), so answers compare.
SYSTEM_PROMPT = "Output only the haiku, nothing else. No preamble, no explanation, just three lines."
# Reasoning models spend this budget thinking before the first visible character; the
# multireview runner found 1024 is the floor for a one-word reply, so a haiku gets more.
MAX_TOKENS = 4096
CALL_TIMEOUT_S = 120
# Callers are capped per provider (roster `cap`) and overall. The runner measured 24
# concurrent calls through OmniRoute as clean.
GLOBAL_CONCURRENCY = 24
MAX_RETRIES = 2
# Mistral's free tier allows 2 requests a minute, so its retry waits out the window.
RETRY_WAIT_S = {"mistral": 31}
DEFAULT_RETRY_WAIT_S = 5
RETRYABLE = re.compile(r"\b(429|503)\b|rate.?limit|too many requests|admission", re.I)
# Measured 2026-09-18: 74 of the 82 failures in run 7 came from models that had never
# once answered. Those are still called every run, but as a probe: one attempt on a short
# timeout with no retry budget, so a roster full of dead ids cannot stretch the run (run
# 12 called everything the slow way and took 38 minutes against a normal 4-6). A model is
# presumed dead after DEAD_AFTER straight errors. A malformed reply does not count toward
# it (the model answered, just not in three lines), and neither does a rate limit: 429
# means alive and throttled, and 38 models were sitting in the pool on one.
DEAD_AFTER = 3
DEAD_LOOKBACK = 12            # attempts read per model before rate limits are dropped
PROBE_TIMEOUT_S = 20
# A probed model that has answered at least once gets the full CALL_TIMEOUT_S. On 20s a
# model that is merely slow times out on every probe and stays demoted for good: on
# 2026-12-10, 397 of the 2,696 answers from such models took longer than 20s (#53). Ids
# that never answered keep the short probe, so they still cannot stretch the run. A model
# that has hung since it last answered (a failed call that took over twice the probe
# timeout) in the last LONG_PROBE_EVERY_H hours also gets the short one: a model that hangs costs at most one long probe a day (four
# runs a day), and a slow one that comes back is found within a day.
LONG_PROBE_EVERY_H = 20
RATE_LIMITED = re.compile(r"\b429\b|rate.?limit|too many requests|quota", re.I)
# OmniRoute serves effort variants as separate ids (gemini-3.7-flash-high); nothing is
# requested on top, so the id is the whole record. Checked before a ":free" tag.
EFFORT_SUFFIX = re.compile(r"-(xhigh|high|medium|low|minimal|none)(?::[\w.-]+)?$")
# 2026-09-24 11:00 lost a whole run to one roster timeout: OmniRoute stalled for ~3
# minutes after a reboot and recovered on its own. One retry after a pause rides that out.
ROSTER_ATTEMPTS = 2
ROSTER_RETRY_WAIT_S = 120

PUBLISH_BRANCH = "bench-data"
PUBLISH_FILE = "free-models.json"
# Every answered haiku ever, one JSON object per line, beside the page data: the public
# backup of what the bench wrote. Errors, raw replies and request ids stay on the Mac.
PUBLISH_ARCHIVE = "free-haikus.jsonl"
PUBLISH_REPO = os.environ.get("OMNIROUTE_HAIKU_PUBLISH_REPO", os.path.expanduser(
    "~/Library/Caches/daily-kickstart-bench.git"))
EXPORT_WINDOW_DAYS = 14

# Word cloud on experimental.html. Same tokenizer and stop words as the archive's
# stats in site/main.js (tokens(), STOP), so "a word" means one thing on both pages.
CLOUD_STOP = set(("the a an and or but of to in on at by for with from into as is are was "
                  "be it its his her their our your my this that these those then than so no "
                  "not all each").split())
CLOUD_WORD = re.compile(r"[a-z']+")
CLOUD_SIZE = 80          # words shown
CLOUD_MIN_USES = 3       # below this a word is noise, not part of anyone's world
# A family "owns" a word when it writes at least OWN_SHARE of the word's uses AND
# uses it OWN_LIFT times more than its share of all words predicts. The lift is what
# stops the biggest family from owning every common word just by writing the most (a
# family writing over 2/3 of all words could own nothing; gemini writes about 1/4).
# The share was 0.4 until 2026-09-19; at 0.4 only 4 families owned any of the top 80
# words (gemini 18, llama 8, mistral 6, liquid 2), at 0.25 seven do.
OWN_SHARE = 0.25
OWN_LIFT = 1.5
# Each haiku counts 1/sqrt(its family's haikus in the window), so a family with many
# models can't fill the cloud with its words: gemini wrote 117 of 458 haikus (26% of
# the words) and owned 20 of 80; weighted it carries 12% and owns 5. The square root,
# not a full 1/n, because at 1/n a family with 2 haikus outweighs one with 100 and
# its two poems' quirks take over (agnes, 2 haikus, owned 9 words).
FAMILY_DAMPING = 0.5

SCHEMA = """
CREATE TABLE IF NOT EXISTS runs (
    id INTEGER PRIMARY KEY,
    started_utc TEXT NOT NULL,
    finished_utc TEXT,
    roster_size INTEGER,          -- free models listed, probed ones included
    ok INTEGER,
    failed INTEGER,
    error TEXT,
    skipped INTEGER,              -- historical: listed but not called at all (always 0 now)
    probed INTEGER                -- called as a probe: errored DEAD_AFTER times running
);
CREATE TABLE IF NOT EXISTS attempts (
    id INTEGER PRIMARY KEY,
    run_id INTEGER NOT NULL REFERENCES runs(id),
    created_utc TEXT NOT NULL,
    model TEXT NOT NULL,          -- id requested from OmniRoute, e.g. cline/z-ai/glm-5.2:free
    provider TEXT NOT NULL,       -- OmniRoute connection the id belongs to, e.g. cline
    served_provider TEXT,         -- x-omniroute-provider: the connection that answered
    served_model TEXT,            -- x-omniroute-model, else the response body's model
    lineage TEXT,                 -- model family per the runner, e.g. gemini, qwen
    effort TEXT,                  -- reasoning effort named by the id, else "default"
    status TEXT NOT NULL,         -- ok | malformed | error
    haiku TEXT,                   -- three lines; only when status = ok
    raw TEXT,                     -- the reply as received, when status = malformed
    error TEXT,
    finish_reason TEXT,
    latency_ms INTEGER,
    tokens_in INTEGER,
    tokens_out INTEGER,
    attempts INTEGER NOT NULL,
    request_id TEXT               -- x-omniroute-request-id, to find the call in OmniRoute's logs
);
CREATE INDEX IF NOT EXISTS attempts_run ON attempts(run_id);
CREATE INDEX IF NOT EXISTS attempts_model ON attempts(model);
"""


def utc_now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S")


def log(msg):
    print(f"[{utc_now()} UTC] {msg}", flush=True)


def effort_of(model_id):
    """"high" for agy/gemini-3.7-flash-high; "default" when the id names none."""
    m = EFFORT_SUFFIX.search(model_id)
    return m.group(1) if m else "default"


def load_roster():
    """Free text models, Claude included: lineage independence matters for review, not here.
    --min-ctx 1 drops the image, speech and rerank ids that report no context window."""
    for attempt in range(1, ROSTER_ATTEMPTS + 1):
        try:
            out = subprocess.run(
                [NODE_BIN, RUNNER, "roster", "--same-lineage", "--min-ctx", "1"],
                capture_output=True, text=True, timeout=120, check=False)
            if out.returncode != 0:
                raise RuntimeError(f"roster failed ({out.returncode}): {out.stderr.strip()[:300]}")
            return json.loads(out.stdout)["models"]
        except Exception as exc:
            if attempt == ROSTER_ATTEMPTS:
                raise
            log(f"WARNING: {exc}; retrying the roster in {ROSTER_RETRY_WAIT_S}s")
            time.sleep(ROSTER_RETRY_WAIT_S)


THINK_BLOCK = re.compile(r"<think>.*?</think>", re.S | re.I)
FENCE_LINE = re.compile(r"^\s*```")


def clean_haiku(text):
    """Return (haiku, None) for exactly three non-empty lines, else (None, reason).

    Only strips wrappers that are never part of a poem: reasoning blocks and code fences.
    Anything else, a title or a sign-off, fails the three-line check, the same rule
    generate.sh applies to the CLI engines.
    """
    text = THINK_BLOCK.sub("", text or "")
    lines = [ln.strip() for ln in text.splitlines()
             if ln.strip() and not FENCE_LINE.match(ln)]
    if not lines:
        return None, "empty content"
    if len(lines) != 3:
        return None, f"{len(lines)} lines (expected 3)"
    return "\n".join(lines), None


def parse_body(text):
    """(content, body_model, finish_reason, usage) from a JSON or SSE reply.
    Content stays empty for a reply that only carries reasoning: that is not a haiku."""
    if text.lstrip().startswith("data:"):
        content, model, finish, usage = "", None, None, {}
        for line in text.splitlines():
            line = line.strip()
            if not line.startswith("data:") or line == "data: [DONE]":
                continue
            try:
                chunk = json.loads(line[5:].strip())
            except ValueError:
                continue
            model = chunk.get("model") or model
            usage = chunk.get("usage") or usage
            for choice in chunk.get("choices") or []:
                content += (choice.get("delta") or {}).get("content") or ""
                finish = choice.get("finish_reason") or finish
        return content, model, finish, usage
    data = json.loads(text)
    if data.get("error") and not data.get("choices"):
        err = data["error"]
        raise ValueError(str(err.get("message", err) if isinstance(err, dict) else err)[:300])
    choices = data.get("choices") or []
    if not choices:
        raise ValueError(f"no choices: {text[:200]}")
    msg = choices[0].get("message") or {}
    return (msg.get("content") or "", data.get("model"),
            choices[0].get("finish_reason"), data.get("usage") or {})


def call_model(entry, system, user, timeout=CALL_TIMEOUT_S):
    quirks = entry.get("quirks") or {}
    body = {
        "model": entry["id"],
        "stream": False,  # OmniRoute streams SSE unless told not to
        "max_tokens": max(MAX_TOKENS, quirks.get("minMaxTokens") or 0),
        "messages": [{"role": "system", "content": system},
                     {"role": "user", "content": user}],
        **(quirks.get("body") or {}),
    }
    req = urllib.request.Request(
        f"{BASE_URL}/chat/completions", data=json.dumps(body).encode(),
        headers={"content-type": "application/json"}, method="POST")
    row = {"model": entry["id"], "provider": entry["provider"], "lineage": entry.get("lineage"),
           "effort": effort_of(entry["id"])}
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            headers, text = resp.headers, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as exc:
        with exc:
            detail = exc.read().decode("utf-8", "replace")[:300]
        row.update(status="error", error=f"HTTP {exc.code}: {detail}",
                   request_id=exc.headers.get("x-omniroute-request-id"))
        return row | {"latency_ms": int((time.monotonic() - t0) * 1000)}
    except Exception as exc:  # timeouts, refused connections, resets
        row.update(status="error", error=f"{type(exc).__name__}: {exc}"[:300])
        return row | {"latency_ms": int((time.monotonic() - t0) * 1000)}
    row["latency_ms"] = int((time.monotonic() - t0) * 1000)
    row["served_provider"] = headers.get("x-omniroute-provider")
    row["request_id"] = headers.get("x-omniroute-request-id")
    try:
        content, body_model, finish, usage = parse_body(text)
    except ValueError as exc:
        row.update(status="error", error=str(exc)[:300])
        return row
    row.update(served_model=headers.get("x-omniroute-model") or body_model,
               finish_reason=finish, tokens_in=usage.get("prompt_tokens"),
               tokens_out=usage.get("completion_tokens"))
    haiku, reason = clean_haiku(content)
    if haiku:
        row.update(status="ok", haiku=haiku)
    elif reason == "empty content":
        row.update(status="error", error=f"empty content (finish_reason={finish})")
    else:
        row.update(status="malformed", error=reason, raw=content[:4000])
    return row


def call_with_retry(entry, system, user, probe=False):
    if probe:   # presumed dead: one call, no waiting on a retry it will fail anyway
        timeout = entry.get("probe_timeout", PROBE_TIMEOUT_S)
        return call_model(entry, system, user, timeout=timeout) | {"attempts": 1}
    wait = RETRY_WAIT_S.get(entry["provider"], DEFAULT_RETRY_WAIT_S)
    for attempt in range(1, MAX_RETRIES + 2):
        row = call_model(entry, system, user)
        row["attempts"] = attempt
        if row["status"] != "error" or not RETRYABLE.search(row.get("error") or ""):
            return row
        if attempt <= MAX_RETRIES:
            time.sleep(wait * attempt)
    return row


COLUMNS = ("run_id", "created_utc", "model", "provider", "served_provider", "served_model",
           "lineage", "effort", "status", "haiku", "raw", "error", "finish_reason", "latency_ms",
           "tokens_in", "tokens_out", "attempts", "request_id")


def open_db(path):
    db = sqlite3.connect(path, check_same_thread=False)
    db.executescript(SCHEMA)
    # Columns that arrived after the first runs; CREATE TABLE IF NOT EXISTS adds neither.
    run_columns = {row[1] for row in db.execute("PRAGMA table_info(runs)")}
    if "skipped" not in run_columns:
        db.execute("ALTER TABLE runs ADD COLUMN skipped INTEGER")
    if "probed" not in run_columns:
        db.execute("ALTER TABLE runs ADD COLUMN probed INTEGER")
    if "effort" not in {row[1] for row in db.execute("PRAGMA table_info(attempts)")}:
        db.execute("ALTER TABLE attempts ADD COLUMN effort TEXT")
        # Effort comes from the id alone, so older rows can be filled in exactly.
        for (model,) in db.execute("SELECT DISTINCT model FROM attempts").fetchall():
            db.execute("UPDATE attempts SET effort = ? WHERE model = ?", (effort_of(model), model))
        db.commit()
    return db


def split_probes(db, roster, now=None):
    """(normal, probes): probes are models whose last DEAD_AFTER attempts were all errors,
    counting neither malformed replies nor rate limits — both mean the model is alive.
    Every model is still called; a probe just gets one short call (see run)."""
    normal, probes = [], []
    for entry in roster:
        recent = db.execute(
            "SELECT status, error FROM attempts WHERE model = ? ORDER BY id DESC LIMIT ?",
            (entry["id"], DEAD_LOOKBACK)).fetchall()
        tried = [status for status, error in recent
                 if not (status == "error" and RATE_LIMITED.search(error or ""))]
        dead = len(tried) >= DEAD_AFTER and all(s == "error" for s in tried[:DEAD_AFTER])
        if not dead:
            normal.append(entry)
            continue
        probes.append(entry | {"probe_timeout": probe_timeout(db, entry["id"], now)})
    return normal, probes


def probe_timeout(db, model, now=None):
    """CALL_TIMEOUT_S for a probe that may just be slow, PROBE_TIMEOUT_S otherwise.
    A failure counts as a hang by how long it took, whatever the error said (a timeout,
    a URLError, a gateway 504 at 60s). Twice the probe timeout, so the short probes a
    model already failed (about PROBE_TIMEOUT_S each) are not hangs."""
    last_ok = db.execute("SELECT MAX(id) FROM attempts WHERE model = ? AND status = 'ok'",
                         (model,)).fetchone()[0]
    if last_ok is None:
        return PROBE_TIMEOUT_S
    since = ((now or datetime.now(timezone.utc)) - timedelta(hours=LONG_PROBE_EVERY_H)
             ).strftime("%Y-%m-%d %H:%M:%S")
    hung = db.execute(
        "SELECT 1 FROM attempts WHERE model = ? AND id > ? AND status = 'error' "
        "AND created_utc > ? AND latency_ms >= ? LIMIT 1",
        (model, last_ok, since, PROBE_TIMEOUT_S * 2000)).fetchone()
    return PROBE_TIMEOUT_S if hung else CALL_TIMEOUT_S


def run(roster, db, system, user, probes=()):
    """Fan the roster out, `cap` workers per provider under one global limit, and store
    each attempt as it finishes so an interrupted run keeps what it already has.

    Two phases, never mixed: the models that still answer, then the probes. Measured in
    run 18, where 137 calls went out together: 21 healthy models timed out at the full
    120s (0-2 in every earlier run) and the run took 45 haikus instead of 59. The probes
    do not steal the timeout, they steal the pipeline — OmniRoute stays saturated for the
    whole run and the good calls queue behind ids that were never going to answer."""
    run_id = db.execute(
        "INSERT INTO runs (started_utc, roster_size, skipped, probed) VALUES (?, ?, 0, ?)",
        (utc_now(), len(roster) + len(probes), len(probes))).lastrowid
    db.commit()
    db_lock = threading.Lock()
    counts = {"ok": 0, "failed": 0}
    failures = defaultdict(int)

    def worker(queue, gate, probe):
        while True:
            try:
                entry = queue.popleft()  # deque.popleft is atomic across threads
            except IndexError:
                return
            with gate:
                try:
                    row = call_with_retry(entry, system, user, probe=probe)
                except Exception as exc:  # a bug must not lose the rest of the provider
                    row = {"model": entry["id"], "provider": entry["provider"],
                           "status": "error", "error": f"{type(exc).__name__}: {exc}"[:300],
                           "attempts": 1}
            row.update(run_id=run_id, created_utc=utc_now())
            with db_lock:
                db.execute(f"INSERT INTO attempts ({', '.join(COLUMNS)}) "
                           f"VALUES ({', '.join('?' for _ in COLUMNS)})",
                           [row.get(c) for c in COLUMNS])
                db.commit()
                if row["status"] == "ok":
                    counts["ok"] += 1
                else:
                    counts["failed"] += 1
                    failures[row["provider"]] += 1  # per-model detail is in the db

    def phase(entries, probe):
        queues = defaultdict(deque)
        caps = {}
        for entry in entries:
            queues[entry["provider"]].append(entry)
            caps[entry["provider"]] = max(1, int(entry.get("cap") or 1))
        gate = threading.BoundedSemaphore(GLOBAL_CONCURRENCY)
        threads = [threading.Thread(target=worker, args=(q, gate, probe), daemon=True)
                   for provider, q in queues.items()
                   for _ in range(min(caps[provider], len(q)))]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

    phase(roster, False)
    # Long probes before the short ones, so a slow model that may be back is not queued
    # behind ids that never answered.
    phase([p for p in probes if p.get("probe_timeout", PROBE_TIMEOUT_S) > PROBE_TIMEOUT_S], True)
    phase([p for p in probes if p.get("probe_timeout", PROBE_TIMEOUT_S) <= PROBE_TIMEOUT_S], True)
    db.execute("UPDATE runs SET finished_utc = ?, ok = ?, failed = ? WHERE id = ?",
               (utc_now(), counts["ok"], counts["failed"], run_id))
    db.commit()
    return run_id, counts, dict(sorted(failures.items(), key=lambda kv: -kv[1]))


def export(db, now=None, window_days=EXPORT_WINDOW_DAYS, listed=None):
    """What experimental.html shows: the latest finished run's haikus, and how each model
    fared over the window. Nothing internal leaves: no errors, raw replies or request ids.

    `listed` (ids in today's roster) keeps the table to models that still exist: without
    it, the 330 paid nous-research ids a catalog sync let in for a day stay in the window
    for two weeks."""
    now = now or datetime.now(timezone.utc)
    since = (now - timedelta(days=window_days)).strftime("%Y-%m-%d %H:%M:%S")
    db.row_factory = sqlite3.Row
    try:
        latest = db.execute(
            "SELECT id, started_utc, roster_size, skipped, probed, ok, failed FROM runs "
            "WHERE finished_utc IS NOT NULL AND error IS NULL ORDER BY id DESC LIMIT 1").fetchone()
        haikus = [] if latest is None else [
            {"model": r["model"], "provider": r["provider"], "effort": r["effort"],
             "lineage": r["lineage"], "served_provider": r["served_provider"],
             "served_model": r["served_model"], "timestamp": f"{r['created_utc']} UTC",
             "lines": r["haiku"].split("\n")}
            for r in db.execute("SELECT * FROM attempts WHERE run_id = ? AND status = 'ok' "
                                "ORDER BY provider, model", (latest["id"],))]
        models = [
            {"model": r["model"], "provider": r["provider"], "effort": r["effort"],
             "lineage": r["lineage"], "asked": r["asked"], "ok": r["ok"],
             "last_ok": f"{r['last_ok']} UTC" if r["last_ok"] else None}
            for r in db.execute(
                "SELECT model, provider, effort, lineage, COUNT(*) AS asked, "
                "SUM(status = 'ok') AS ok, "
                "MAX(CASE WHEN status = 'ok' THEN created_utc END) AS last_ok "
                "FROM attempts WHERE created_utc >= ? GROUP BY model "
                "ORDER BY 1.0 * SUM(status = 'ok') / COUNT(*) DESC, ok DESC, model",
                (since,))
            if listed is None or r["model"] in listed]
        runs = db.execute("SELECT COUNT(*) FROM runs WHERE started_utc >= ? AND error IS NULL",
                          (since,)).fetchone()[0]
        window_haikus = [(r["model"], r["lineage"], r["haiku"].split("\n")) for r in db.execute(
            "SELECT model, lineage, haiku FROM attempts WHERE status = 'ok' AND created_utc >= ?",
            (since,))]
    finally:
        db.row_factory = None
    return {
        "generated": now.strftime("%Y-%m-%d %H:%M:%S UTC"),
        "window_days": window_days,
        "runs_in_window": runs,
        "latest_run": None if latest is None else {
            "started": f"{latest['started_utc']} UTC", "listed": latest["roster_size"],
            "skipped": latest["skipped"] or 0, "probed": latest["probed"] or 0,
            "ok": latest["ok"], "failed": latest["failed"]},
        "haikus": haikus,
        "models": models,
        "cloud": {"haikus": len(window_haikus), "words": word_cloud(window_haikus)},
    }


def cloud_words(lines):
    return [w for line in lines for w in CLOUD_WORD.findall(line.lower())
            if len(w) > 2 and w not in CLOUD_STOP]


def word_cloud(haikus):
    """[(word, uses, weight, owner family or None, [[family, uses], ...], distinct models)]
    for the CLOUD_SIZE heaviest words. `haikus` is (model, family, lines) triples. `uses`
    is the plain count; `weight` (FAMILY_DAMPING) picks and sizes the words and decides
    who owns them; `families` lists raw counts, the owner's first."""
    haikus = [(model, family or "other", lines) for model, family, lines in haikus]
    per_family = {}
    for _, family, _ in haikus:
        per_family[family] = per_family.get(family, 0) + 1
    uses, weight, by_family, raw_by_family, by_model, family_total = {}, {}, {}, {}, {}, {}
    for model, family, lines in haikus:
        wt = per_family[family] ** -FAMILY_DAMPING
        for w in cloud_words(lines):
            uses[w] = uses.get(w, 0) + 1
            weight[w] = weight.get(w, 0) + wt
            by_family.setdefault(w, {}).setdefault(family, 0)
            by_family[w][family] += wt
            raw_by_family.setdefault(w, {}).setdefault(family, 0)
            raw_by_family[w][family] += 1
            by_model.setdefault(w, set()).add(model)
            family_total[family] = family_total.get(family, 0) + wt
    total = sum(family_total.values())
    top = sorted((w for w in uses if uses[w] >= CLOUD_MIN_USES), key=lambda w: (-weight[w], w))
    out = []
    for w in top[:CLOUD_SIZE]:
        fams = sorted(by_family[w].items(), key=lambda kv: (-kv[1], kv[0]))
        owner = None
        for family, n in fams:
            expected = weight[w] * family_total[family] / total
            if n / weight[w] >= OWN_SHARE and n / expected >= OWN_LIFT:
                owner = family
                break
        out.append({"word": w, "uses": uses[w], "weight": round(weight[w], 3), "owner": owner,
                    "families": [[f, raw_by_family[w][f]] for f, _ in fams[:3]],
                    "models": len(by_model[w])})
    return out


def git(args, stdin=None, cwd=None):
    out = subprocess.run(["git", *args], input=stdin, capture_output=True, text=True,
                         timeout=120, check=False, cwd=cwd)
    if out.returncode != 0:
        raise RuntimeError(f"git {args[0]} failed ({out.returncode}): {out.stderr.strip()[:300]}")
    return out.stdout.strip()


def haiku_archive(db):
    """PUBLISH_ARCHIVE's text: every answered haiku, oldest first, without the private
    columns (error, raw, request_id)."""
    rows = db.execute("SELECT created_utc, run_id, model, provider, served_provider, served_model, "
                      "lineage, effort, haiku FROM attempts WHERE status = 'ok' ORDER BY id")
    return "".join(json.dumps({"utc": r[0], "run": r[1], "model": r[2], "provider": r[3],
                               "served_provider": r[4], "served_model": r[5], "lineage": r[6],
                               "effort": r[7], "lines": r[8].split("\n")}) + "\n" for r in rows)


def publish(db, remote=None, repo=PUBLISH_REPO, dispatch=True, listed=None):
    """Force-push free-models.json (the page) and free-haikus.jsonl (every haiku) as the
    only files of an orphan commit on bench-data. No history on purpose: each commit
    carries everything, and daily snapshots would grow the public repo forever. The
    refspec is fixed, so this can never move any other branch."""
    data = export(db, listed=listed)
    remote = remote or os.environ.get("OMNIROUTE_HAIKU_REMOTE") or git(
        ["-C", PROJECT_DIR, "remote", "get-url", "origin"])
    if not os.path.isdir(repo):
        git(["init", "--bare", "-q", repo])
    # --git-dir, not -C: Git refuses to discover a bare repo from its cwd when
    # safe.bareRepository is "explicit", and naming it outright is what that setting allows.
    blob = git(["--git-dir", repo, "hash-object", "-w", "--stdin"],
               stdin=json.dumps(data, indent=1))
    archive = git(["--git-dir", repo, "hash-object", "-w", "--stdin"], stdin=haiku_archive(db))
    tree = git(["--git-dir", repo, "mktree"], stdin=f"100644 blob {archive}\t{PUBLISH_ARCHIVE}\n"
                                                    f"100644 blob {blob}\t{PUBLISH_FILE}\n")
    commit = git(["--git-dir", repo, "commit-tree", tree, "-m",
                  f"Free-model bench data, {data['generated']}"])
    git(["--git-dir", repo, "push", "--force", "-q", remote,
         f"{commit}:refs/heads/{PUBLISH_BRANCH}"])
    if dispatch:
        slug = re.sub(r"^(https://github\.com/|git@github\.com:)|\.git$", "", remote)
        out = subprocess.run(["gh", "workflow", "run", "ci.yml", "--ref", "main", "-R", slug],
                             capture_output=True, text=True, timeout=60, check=False)
        if out.returncode != 0:
            raise RuntimeError(f"pushed {commit[:7]}, but could not start the deploy: "
                               f"{out.stderr.strip()[:300]}")
    return commit, data


def listed_now():
    """Ids in today's roster, or None (no filtering) if the runner can't say."""
    try:
        return {m["id"] for m in load_roster()}
    except Exception as exc:
        log(f"WARNING: roster unavailable, exporting every model in the window: {exc}")
        return None


def main_publish(argv):
    db = open_db(DB_PATH)
    if argv and argv[0] == "export":
        if len(argv) != 2:
            log("usage: omniroute-haiku.py export <path>")
            return 2
        data = export(db, listed=listed_now())
        with open(argv[1], "w") as f:
            json.dump(data, f, indent=1)
        log(f"exported {len(data['haikus'])} haikus, {len(data['models'])} models -> {argv[1]}")
        return 0
    try:
        commit, data = publish(db, listed=listed_now())
    except Exception as exc:
        log(f"ERROR: publish failed: {exc}")
        return 1
    log(f"published {len(data['haikus'])} haikus, {len(data['models'])} models "
        f"to {PUBLISH_BRANCH} ({commit[:7]})")
    return 0


def main():
    if sys.argv[1:2] in (["publish"], ["export"]):
        return main_publish(sys.argv[1:])
    with open(LOCK_PATH, "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            log("ERROR: another omniroute-haiku run is in progress")
            return 1
        with open(PROMPT_FILE) as f:
            user = f.read().strip()
        db = open_db(DB_PATH)
        try:
            roster = load_roster()
        except Exception as exc:
            db.execute("INSERT INTO runs (started_utc, finished_utc, roster_size, error) "
                       "VALUES (?, ?, 0, ?)", (utc_now(), utc_now(), str(exc)[:500]))
            db.commit()
            log(f"ERROR: {exc}")
            return 1
        roster, probes = split_probes(db, roster)
        log(f"Asking {len(roster) + len(probes)} free models "
            f"across {len({m['provider'] for m in roster + probes})} providers "
            f"({len(probes)} probed after {DEAD_AFTER} errors running: "
            f"{sum(p['probe_timeout'] > PROBE_TIMEOUT_S for p in probes)} on "
            f"{CALL_TIMEOUT_S}s, the rest on {PROBE_TIMEOUT_S}s)...")
        run_id, counts, failures = run(roster, db, SYSTEM_PROMPT, user, probes)
        log(f"run {run_id}: {counts['ok']} ok, {counts['failed']} failed -> {DB_PATH}")
        if failures:
            log("failed by provider: " + ", ".join(f"{p} {n}" for p, n in failures.items()))
        return 0 if counts["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
