#!/usr/bin/env python3
"""Parse haiku.txt and write site/haiku.json (newest first).

Also generates, for every haiku, a shareable permalink page at
site/h/<slug>/index.html with its own Open Graph / Twitter tags and a
1200x630 preview image (og.png), and injects the latest haiku's OG meta
into index.html. Permalink pages + images are build artifacts (never
committed); in CI an Actions cache restores prior og.png files so only
new haikus are rendered each deploy.
"""
import html
import json
import os
import re
import sys
from datetime import datetime

PROJECT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HAIKU_FILE = os.path.join(PROJECT_DIR, "haiku.txt")
MODEL_LOG_FILE = os.path.join(PROJECT_DIR, "model.log")
SITE_DIR = os.path.join(PROJECT_DIR, "site")
OUTPUT_FILE = os.path.join(SITE_DIR, "haiku.json")
MODELS_FILE = os.path.join(SITE_DIR, "models.json")
FEED_FILE = os.path.join(SITE_DIR, "feed.xml")
SITEMAP_FILE = os.path.join(SITE_DIR, "sitemap.xml")
INDEX_FILE = os.path.join(SITE_DIR, "index.html")
SHARE_DIR = os.path.join(SITE_DIR, "h")

# Canonical origin for absolute OG urls (project Pages live under a base path).
SITE_URL = os.environ.get("SITE_URL", "https://theanhgen.github.io/daily-kickstart-claude").rstrip("/")

# Engine inks and the 9-step mood scale (cyanometer), light theme: mirror
# --claude/--codex/--agy and --s1..--s9 in site/style.css.
INK = {"claude": (196, 80, 42), "codex": (28, 122, 104), "agy": (52, 70, 184)}
SWATCH = [(36, 64, 111), (51, 89, 143), (82, 121, 174), (138, 167, 203), (220, 214, 200),
          (232, 201, 154), (223, 170, 102), (208, 132, 63), (182, 92, 38)]
PAPER, INK_TEXT, MUTED = (243, 239, 230), (28, 26, 23), (111, 104, 93)
MOOD_SPAN = 0.6   # matches MOOD_SPAN in main.js

TIMESTAMP_RE = re.compile(r"^(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2}) UTC(?:\s+\[(\w+)\])?")


def parse_haikus():
    with open(HAIKU_FILE) as f:
        lines = f.read().splitlines()
    out, i = [], 0
    while i < len(lines):
        m = TIMESTAMP_RE.match(lines[i].strip())
        if not m:
            i += 1
            continue
        date, time, source = m.group(1), m.group(2), m.group(3)
        # Pre-2026-04-07 haikus predate engine tagging (claude only); attribute
        # them so analysis, badges, and permalinks cover the full archive.
        if source is None and date <= "2026-04-07":
            source = "claude"
        body, j = [], i + 1
        while j < len(lines) and len(body) < 3:
            l = lines[j].strip()
            # Next entry's header: a short (malformed) entry must not swallow
            # it — leave it for the outer loop and drop the short entry alone.
            if TIMESTAMP_RE.match(l):
                break
            if l:
                body.append(l)
            j += 1
        if len(body) == 3:
            out.append({"date": date, "timestamp": f"{date} {time} UTC",
                        "source": source, "lines": body})
        i = j
    out.reverse()
    return out


MODEL_LOG_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) UTC engine=(\S+) model=(\S+)(?: effort=(\S+))?$")


# An engine that does not report the model it used logs a placeholder, not a
# reading. "default" is the historic spelling, "unknown" the current one.
UNREPORTED_MODELS = {"default", "unknown"}

# Effort joined model.log on 2026-09-18, so older lines carry none; "unknown" is
# not a reading either. Both carry the last known effort forward, the same way
# placeholder models do. ("default" IS a reading: no effort was requested.)
UNREPORTED_EFFORTS = {None, "unknown"}


def parse_model_changes(path=MODEL_LOG_FILE):
    """Model-change events from model.log, so the sentiment chart can mark
    where an engine's model or reasoning effort swapped. An engine's first
    sighting is its baseline, not a change; comment lines are skipped.
    Placeholder entries are neither a change nor a baseline — they carry the
    last real id forward, so renaming the placeholder never fabricates a swap.
    Effort follows the same rule, so the first line that carries one is not a
    change from the lines before it that had none."""
    if not os.path.isfile(path):
        return []
    last, last_effort, changes = {}, {}, []
    with open(path) as f:
        for line in f:
            m = MODEL_LOG_RE.match(line.strip())
            if not m:
                continue
            ts, engine, model, effort = m.groups()
            if model in UNREPORTED_MODELS:
                continue
            prev, prev_effort = last.get(engine), last_effort.get(engine)
            known = effort not in UNREPORTED_EFFORTS
            effort_moved = known and prev_effort is not None and prev_effort != effort
            if prev is not None and (prev != model or effort_moved):
                change = {"engine": engine, "ts": f"{ts} UTC", "from": prev, "to": model}
                if prev_effort is not None:
                    change["from_effort"] = prev_effort
                if known:
                    change["to_effort"] = effort
                changes.append(change)
            last[engine] = model
            if known:
                last_effort[engine] = effort
    return changes


def slug(h):
    """Stable, URL-safe id: YYYYMMDD-HHMMSS-engine. Mirrored in main.js."""
    stamp = h["timestamp"][:19].replace("-", "").replace(":", "").replace(" ", "-")
    return f"{stamp}-{h['source'] or 'claude'}"


def pretty_date(date_str):
    return datetime.strptime(date_str, "%Y-%m-%d").strftime("%B %-d, %Y")


# ── Mood: the word list lives in site/main.js; read it from there so the card
# and the permalink page can never disagree with the site. ──

def _mood_lexicon(path=os.path.join(SITE_DIR, "main.js")):
    with open(path) as f:
        src = f.read()

    def words(name):
        m = re.search(r"const " + name + r" = new Set\((.*?)\.split\(\" \"\)\)", src, re.S)
        if not m:
            raise SystemExit(f"ERROR: {name} not found in {path}")
        return set("".join(re.findall(r'"([^"]*)"', m.group(1))).split())

    k = re.search(r"const MOOD_K = (\d+)", src)
    return words("MOOD_WARM"), words("MOOD_COOL"), words("MOOD_NEG"), int(k.group(1)) if k else 2


_LEXICON = None


def mood_score(lines):
    """Port of moodRaw(h).score in main.js: shrunk net warm-minus-cool lean."""
    global _LEXICON
    if _LEXICON is None:
        _LEXICON = _mood_lexicon()
    warm, cool, neg, k = _LEXICON
    net = scored = 0
    for line in lines:
        neg_left = 0
        for w in re.findall(r"[a-z']+", line.lower()):
            if w in neg:
                neg_left = 3
                continue
            s = 1 if w in warm else -1 if w in cool else 0
            if s:
                net += -s if neg_left > 0 else s
                scored += 1
            if neg_left > 0:
                neg_left -= 1
    return net / (scored + k) if scored else 0.0


def swatch_of(score):
    """1 (cool) .. 9 (warm); mirrors swatchOf in main.js (JS rounds .5 up)."""
    s = max(-MOOD_SPAN, min(MOOD_SPAN, score))
    return int((s + MOOD_SPAN) / (2 * MOOD_SPAN) * 8 + 0.5) + 1


def swatch_word(n):
    return "cool" if n <= 3 else "warm" if n >= 7 else "even"


# The day's dots, as on the home page (dotCluster in main.js).
DOT_POS = [(100, 4), (78, 34), (56, 30), (94, 74), (40, 68), (70, 114), (30, 124),
           (88, 144), (50, 154), (20, 34), (10, 94), (66, 64)]


def dot_points(day, mark=None):
    """day: that date's haikus, newest first. Returns (points, hub)."""
    pts = [{"x": DOT_POS[i % len(DOT_POS)][0], "y": DOT_POS[i % len(DOT_POS)][1],
            "e": h["source"] or "claude", "me": h is mark}
           for i, h in enumerate(reversed(day))]
    if not pts:
        return [], None
    cx = sum(p["x"] for p in pts) / len(pts)
    cy = sum(p["y"] for p in pts) / len(pts)
    hub = min(pts, key=lambda p: (p["x"] - cx) ** 2 + (p["y"] - cy) ** 2)
    return pts, hub


def dots_svg(day, mark=None):
    pts, hub = dot_points(day, mark)
    if not pts:
        return ""
    out = ['<svg width="120" height="170" viewBox="0 0 120 170">']
    for p in pts:
        if p is not hub:
            out.append(f'<line x1="{p["x"]}" y1="{p["y"]}" x2="{hub["x"]}" y2="{hub["y"]}" '
                       f'stroke="var(--{p["e"]})" stroke-width=".8"/>')
    for p in pts:
        out.append(f'<circle cx="{p["x"]}" cy="{p["y"]}" r="5.5" fill="var(--{p["e"]})"/>')
        if p["me"]:
            out.append(f'<circle cx="{p["x"]}" cy="{p["y"]}" r="9" fill="none" '
                       f'stroke="var(--{p["e"]})" stroke-width=".8"/>')
    out.append("</svg>")
    return "".join(out)


def scale_html(on):
    cells = "".join(
        f'<span class="sw{" on" if i == on else ""}"><i style="background:var(--s{i})"></i><b>{i}</b></span>'
        for i in range(1, 10))
    return f'<div class="scale" role="img" aria-label="mood {on} of 9">{cells}</div>'


# Per-engine originality headline, mirroring the same-named line in main.js's
# heroLines: the share/most-unique engine vs the most-repetitive one. Only
# engines with enough haikus are ranked. Returns None if fewer than two qualify.
ENGINES = ("claude", "codex", "agy")
MIN_ENGINE_HAIKUS = 25   # matches main.js


def _norm_haiku(h):
    return " / ".join(l.lower().strip() for l in h["lines"])


def compute_insight(haikus):
    ranked = []
    for src in ENGINES:
        es = [h for h in haikus if h["source"] == src]
        if len(es) < MIN_ENGINE_HAIKUS:
            continue
        pct = round(100 * len(set(_norm_haiku(h) for h in es)) / len(es))
        ranked.append((src, pct))
    if len(ranked) < 2:
        return None
    ranked.sort(key=lambda o: o[1], reverse=True)
    (most, most_pct), (least, least_pct) = ranked[0], ranked[-1]
    return (f"{most} almost never repeats itself — {most_pct}% of its haikus "
            f"are unique; {least} returns to its favorites ({least_pct}%).")


# ── Preview image (Pillow optional: skip cleanly when unavailable) ──

def _font_path(candidates):
    for p in candidates:
        if os.path.isfile(p):
            return p
    return None


def load_fonts():
    try:
        from PIL import ImageFont  # noqa: F401
    except Exception:
        return None
    bundled = os.path.join(SITE_DIR, "assets", "fonts")
    fonts = {
        "serif": _font_path([os.path.join(bundled, "NotoSerif-Regular.ttf"),
                             "/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf"]),
        "serif_bold": _font_path([os.path.join(bundled, "NotoSerif-SemiBold.ttf"),
                                  "/usr/share/fonts/truetype/dejavu/DejaVuSerif-Bold.ttf"]),
        "mono": _font_path([os.path.join(bundled, "NotoSansMono-Regular.ttf"),
                            "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"]),
    }
    return fonts if all(fonts.values()) else None


def _spaced(d, xy, text, font, fill, tracking):
    """Draw text with extra letter-spacing (Pillow has none); returns the end x."""
    x, y = xy
    for ch in text:
        d.text((x, y), ch, font=font, fill=fill)
        x += d.textlength(ch, font=font) + tracking
    return x


def render_card(h, path, fonts, day=None):
    """1200x630 share card in the site's look: the poem on paper, a mono caption
    with the write time, the engine in its ink, the 9-step mood scale, and the
    day's dots facing the poem with this haiku's dot ringed."""
    from PIL import Image, ImageDraw, ImageFont
    W, Hh, S = 1200, 630, 2          # drawn at 2x, then downsampled for clean edges
    src = h["source"] or "claude"
    img = Image.new("RGB", (W * S, Hh * S), PAPER)
    d = ImageDraw.Draw(img)
    F = lambda key, px: ImageFont.truetype(fonts[key], px * S)

    left = 112 * S
    cap = F("mono", 15)
    _spaced(d, (left, 84 * S), f"daily haiku \u00b7 written {h['timestamp'][11:16]} utc", cap, MUTED, 3 * S)
    d.text((left, 146 * S), pretty_date(h["date"]), font=F("serif_bold", 38), fill=INK_TEXT)
    _spaced(d, (left, 206 * S), src, F("serif", 25), INK[src], 8 * S)

    size = 46
    while size > 30:
        f = F("serif", size)
        if max(d.textlength(l, font=f) for l in h["lines"]) <= 720 * S:
            break
        size -= 2
    f = F("serif", size)
    y = 268 * S
    for line in h["lines"][:3]:
        d.text((left, y), line, font=f, fill=INK_TEXT)
        y += int(size * 1.5 * S)

    # Mood scale.
    on = swatch_of(mood_score(h["lines"]))
    sx, sy, sw, gap = left, 518 * S, 24 * S, 4 * S
    num = F("mono", 11)
    for i in range(1, 10):
        x0 = sx + (i - 1) * (sw + gap)
        d.rectangle([x0, sy, x0 + sw, sy + sw], fill=SWATCH[i - 1])
        if i == on:
            o = 3 * S
            d.rectangle([x0 - o, sy - o, x0 + sw + o, sy + sw + o], outline=INK_TEXT, width=int(1.5 * S))
        t = str(i)
        d.text((x0 + (sw - d.textlength(t, font=num)) / 2, sy + sw + 5 * S), t, font=num,
               fill=INK_TEXT if i == on else MUTED)
    _spaced(d, (sx + 9 * (sw + gap) + 18 * S, sy + 4 * S), f"mood {on} of 9 \u00b7 {swatch_word(on)}", cap, MUTED, 3 * S)

    # The day's dots, scaled into the right-hand space.
    pts, hub = dot_points(day or [h], mark=h if day else None)
    if not day:
        pts[0]["me"] = True
    k, ox, oy = 1.9 * S, 850 * S, 150 * S
    P = lambda p: (ox + p["x"] * k, oy + p["y"] * k)
    for p in pts:
        if p is not hub:
            d.line([P(p), P(hub)], fill=INK[p["e"]], width=int(1.5 * S))
    for p in pts:
        x, y_ = P(p)
        r = 5.5 * k
        d.ellipse([x - r, y_ - r, x + r, y_ + r], fill=INK[p["e"]])
        if p["me"]:
            r = 9 * k
            d.ellipse([x - r, y_ - r, x + r, y_ + r], outline=INK[p["e"]], width=int(1.5 * S))

    img.resize((W, Hh), Image.LANCZOS).save(path, "PNG")


# ── Permalink page ──

PAGE = """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>{title}</title>
<meta name="description" content="{desc}">
<link rel="icon" href="{site}/favicon.svg" type="image/svg+xml">
<link rel="icon" href="{site}/favicon.ico" sizes="any">
<link rel="apple-touch-icon" href="{site}/apple-touch-icon.png">
<link rel="canonical" href="{url}">
<meta property="og:type" content="article">
<meta property="og:site_name" content="Daily Haiku">
<meta property="og:title" content="{title}">
<meta property="og:description" content="{desc}">
<meta property="og:url" content="{url}">
<meta property="og:image" content="{img}">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{title}">
<meta name="twitter:description" content="{desc}">
<meta name="twitter:image" content="{img}">
<script type="application/ld+json">{jsonld}</script>
<link rel="preconnect" href="https://fonts.googleapis.com">
<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>
<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Noto+Serif:ital,wght@0,400;0,600;1,400&amp;display=swap">
<link rel="stylesheet" href="{site}/style.css">
</head>
<body>
<main class="home permalink-page">
<div class="facing" style="--fh:{dots_h}px"><div class="dots" aria-hidden="true">{dots}</div></div>
<section class="poem">
<span class="cap time">written {time} utc &middot; {day_n} haiku that day</span>
<h1>{date}</h1>
<div class="cycle"><div class="one">
<a class="byline ink-{src}" href="{site}/archive.html#day-{day}" title="This day in the archive">{src}</a>
<div class="verse">{lines}</div>
<div class="mood">{scale}<span class="cap">mood {mood} of 9 &middot; {mood_word}</span></div>
</div></div>
</section>
<nav class="nav"><a class="textlink" href="{site}/">Today's haiku</a><a class="textlink" href="{site}/archive.html">Archive</a></nav>
</main>
</body>
</html>
"""


def haiku_jsonld(h, url, img):
    """schema.org data for one haiku page, so search engines can read it as a
    poem with a date and a maker rather than a page of three short lines."""
    src = h["source"] or "claude"
    data = {
        "@context": "https://schema.org",
        "@type": "CreativeWork",
        "genre": "haiku",
        "name": h["lines"][0],
        "text": "\n".join(h["lines"]),
        "inLanguage": "en",
        "datePublished": rfc3339(h["timestamp"]),
        "url": url,
        "image": img,
        "creator": {"@type": "SoftwareApplication", "name": src},
        "isPartOf": {"@type": "WebSite", "name": "Daily Haiku", "url": f"{SITE_URL}/"},
    }
    # "</" inside a <script> would end it early; JSON allows "<\/" for it.
    return json.dumps(data, ensure_ascii=False).replace("</", "<\\/")


def write_permalink(h, fonts, day=None):
    """day: every haiku written on h's date, newest first (for the dots)."""
    day = day or [h]
    s = slug(h)
    src = h["source"] or "claude"
    out_dir = os.path.join(SHARE_DIR, s)
    os.makedirs(out_dir, exist_ok=True)
    url = f"{SITE_URL}/h/{s}/"
    img = f"{url}og.png"
    desc = html.escape(" / ".join(h["lines"]), quote=True)
    title = f"“{h['lines'][0]}” — a haiku by {src}, {pretty_date(h['date'])}"
    lines_html = "".join(f"<p>{html.escape(l, quote=True)}</p>" for l in h["lines"])
    page = PAGE.format(
        title=html.escape(title, quote=True),
        jsonld=haiku_jsonld(h, url, img),
        desc=desc, url=url, img=img, site=SITE_URL,
        date=html.escape(pretty_date(h["date"]), quote=True),
        lines=lines_html, src=src, day=h["date"], time=h["timestamp"][11:16], day_n=len(day),
        dots=dots_svg(day, mark=h), dots_h=max(dot_points(day)[0], key=lambda p: p["y"])["y"] + 52,
        scale=scale_html(swatch_of(mood_score(h["lines"]))),
        mood=swatch_of(mood_score(h["lines"])), mood_word=swatch_word(swatch_of(mood_score(h["lines"]))),
    )
    with open(os.path.join(out_dir, "index.html"), "w") as f:
        f.write(page)

    png = os.path.join(out_dir, "og.png")
    if fonts and not os.path.exists(png):   # cache: skip already-rendered images
        render_card(h, png, fonts, day)
    return os.path.exists(png)


# ── Atom feed ──

FEED_SIZE = 50


def rfc3339(ts):
    """'YYYY-MM-DD HH:MM:SS UTC' -> 'YYYY-MM-DDTHH:MM:SSZ'."""
    return ts[:19].replace(" ", "T", 1) + "Z"


def build_feed(haikus):
    entries = []
    for h in haikus[:FEED_SIZE]:
        url = html.escape(f"{SITE_URL}/h/{slug(h)}/", quote=True)
        src = html.escape(h["source"] or "claude", quote=True)
        # type="html" content carries escaped HTML: escape each line for the
        # HTML layer, then escape the whole snippet again for the XML layer.
        inner = "<br>".join(html.escape(l, quote=True) for l in h["lines"])
        entries.append(
            f"<entry>"
            f"<title>{html.escape(h['lines'][0], quote=True)}</title>"
            f'<link href="{url}"/>'
            f"<id>{url}</id>"
            f"<updated>{rfc3339(h['timestamp'])}</updated>"
            f"<author><name>{src}</name></author>"
            f'<content type="html">{html.escape(inner, quote=True)}</content>'
            f"</entry>")
    updated = rfc3339(haikus[0]["timestamp"]) if haikus else "1970-01-01T00:00:00Z"
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<feed xmlns="http://www.w3.org/2005/Atom">\n'
        "<title>Daily Haiku</title>\n"
        "<subtitle>Three robots, four haikus a day</subtitle>\n"
        f'<link href="{SITE_URL}/"/>\n'
        f'<link rel="self" href="{SITE_URL}/feed.xml"/>\n'
        f"<id>{SITE_URL}/</id>\n"
        f"<updated>{updated}</updated>\n"
        + "\n".join(entries) + "\n</feed>\n")


# ── Sitemap ──

SITEMAP_PAGES = ("", "archive.html", "experimental.html")


def build_sitemap(haikus):
    """Every page a search engine should know about: the three top pages plus
    one permalink per haiku. Submit {SITE_URL}/sitemap.xml in Search Console
    and Bing Webmaster Tools: a robots.txt under the project path is never read."""
    latest = haikus[0]["date"] if haikus else None
    urls = []
    for p in SITEMAP_PAGES:
        lastmod = f"<lastmod>{latest}</lastmod>" if latest else ""
        urls.append(f"<url><loc>{html.escape(f'{SITE_URL}/{p}')}</loc>{lastmod}</url>")
    for h in haikus:
        urls.append(f"<url><loc>{html.escape(f'{SITE_URL}/h/{slug(h)}/')}</loc>"
                    f"<lastmod>{h['date']}</lastmod></url>")
    return ('<?xml version="1.0" encoding="UTF-8"?>\n'
            '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
            + "\n".join(urls) + "\n</urlset>\n")


# ── Main ──

def set_meta(page, attr, key, value):
    return re.sub(r'(<meta ' + attr + r'="' + re.escape(key) + r'" content=")[^"]*(")',
                  lambda m: m.group(1) + value + m.group(2), page)


def main(inject_og=True):
    haikus = parse_haikus()

    with open(OUTPUT_FILE, "w") as f:
        json.dump(haikus, f, separators=(",", ":"))
    print(f"Built {len(haikus)} haikus -> {OUTPUT_FILE}")

    changes = parse_model_changes()
    with open(MODELS_FILE, "w") as f:
        json.dump(changes, f, separators=(",", ":"))
    print(f"Built {len(changes)} model changes -> {MODELS_FILE}")

    with open(FEED_FILE, "w") as f:
        f.write(build_feed(haikus))
    print(f"Built Atom feed ({min(len(haikus), FEED_SIZE)} entries) -> {FEED_FILE}")

    with open(SITEMAP_FILE, "w") as f:
        f.write(build_sitemap(haikus))
    print(f"Built sitemap ({len(haikus) + len(SITEMAP_PAGES)} urls) -> {SITEMAP_FILE}")

    # An empty archive is legitimate — a fresh fork or a clone before the first
    # run has no haikus yet — and the JSON/feed written above are already valid
    # when empty (build_feed guards haikus[0] the same way), so stop cleanly
    # instead of crashing on haikus[0] below. But a haiku.txt that HAS content
    # and still parses to nothing is a broken parse, not an empty archive: fail
    # loudly there, so a parser regression cannot quietly publish a blank site
    # over a real one. (A truncated 0-byte haiku.txt is indistinguishable from
    # a fresh fork and still exits 0 — it is git-tracked, so that is remote.)
    if not haikus:
        print("No haikus parsed — skipping permalinks and OG injection")
        with open(HAIKU_FILE) as f:
            if f.read().strip():
                raise SystemExit(f"ERROR: {HAIKU_FILE} has content but parsed to 0 haikus")
        return

    fonts = load_fonts()
    if not fonts:
        print("WARNING: Pillow/serif font unavailable — skipping preview images (pages still emitted)")

    by_day = {}
    for h in haikus:
        by_day.setdefault(h["date"], []).append(h)
    rendered = 0
    for h in haikus:
        if write_permalink(h, fonts, by_day[h["date"]]):
            rendered += 1
    print(f"Wrote {len(haikus)} permalink pages -> {SHARE_DIR} ({rendered} with images)")

    # index.html is tracked, so injecting into it dirties the checkout. The CI
    # test job (and anything that runs the suite in a worktree) passes --no-og;
    # only the deploy build needs the injected meta.
    if not inject_og:
        print("Skipped OG injection (--no-og)")
        return

    # Inject the latest day's OG meta into index.html. The card image stays the
    # latest haiku; the share DESCRIPTION is the stats insight (falling back to the
    # haiku text early on, before any engine has enough haikus to rank). image:alt
    # still describes the card, so it keeps the haiku text.
    latest = haikus[0]
    haiku_text = html.escape(" / ".join(latest["lines"]), quote=True)
    og_desc = html.escape(compute_insight(haikus) or " / ".join(latest["lines"]), quote=True)
    og_img = f"{SITE_URL}/h/{slug(latest)}/og.png"

    with open(INDEX_FILE) as f:
        page = f.read()
    page = set_meta(page, "property", "og:description", og_desc)
    page = set_meta(page, "name", "twitter:description", og_desc)
    page = set_meta(page, "property", "og:image", og_img)
    page = set_meta(page, "name", "twitter:image", og_img)
    page = set_meta(page, "property", "og:image:alt", haiku_text)
    with open(INDEX_FILE, "w") as f:
        f.write(page)
    print(f"Injected OG: desc={og_desc[:60]}... image={og_img}")


if __name__ == "__main__":
    main(inject_og="--no-og" not in sys.argv[1:])
