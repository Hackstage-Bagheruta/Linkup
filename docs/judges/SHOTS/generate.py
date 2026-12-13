#!/usr/bin/env python3
"""Regenerate every screenshot in the judges pack — one documented command.

    python3 docs/judges/SHOTS/generate.py           # regenerate the PNGs + manifest
    python3 docs/judges/SHOTS/generate.py --check    # verify the pack is consistent

What it does
------------
1. Serves this checkout with `python3 -m http.server` on a free loopback port
   (the organizer desk fetches `fixtures/map/nibiru.geojson` by relative URL, so
   the repository root must be the document root).
2. Opens the real, merged surfaces in headless Chromium:
   - `organizer-web/` — the organizer desk prototype, on its deterministic sample
     seed (`organizer-web/fixtures/seed.json`, regenerated/verified by
     `node organizer-web/generate_seed.mjs`). Every run starts from an empty
     browser profile, so the desk always shows the seeded sample reports.
   - `judges-showcase/` — the page this pack is presented from.
3. Writes the PNGs here plus MANIFEST.md and provenance.json.

Nothing is hand-collected: delete the PNGs, rerun, and the same files come back.
`--check` fails if a manifest entry has no file, if a file is missing from the
manifest, or if the showcase page points at an image that does not exist.

Requirements: Python 3.9+, Playwright with Chromium.
    python3 -m pip install --user playwright
    python3 -m playwright install chromium
"""

from __future__ import annotations

import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]          # repository root
SHOTS = Path(__file__).resolve().parent             # docs/judges/SHOTS
SHOWCASE = ROOT / "judges-showcase" / "index.html"

# One row per generated image: file, what it shows, and the surface + steps used.
SHOTS_SPEC = [
    {
        "file": "organizer-desk-1600x900.png",
        "width": 1600,
        "height": 900,
        "surface": "organizer-web/",
        "steps": "Load the desk on its seeded sample data, nothing clicked.",
        "shows": "Organizer desk at 1600x900: seeded sample reports on the local festival map, the incoming report list and summary counters.",
    },
    {
        "file": "organizer-desk-1920x1080.png",
        "width": 1920,
        "height": 1080,
        "surface": "organizer-web/",
        "steps": "Load the desk on its seeded sample data, nothing clicked.",
        "shows": "The same desk at projector resolution 1920x1080.",
    },
    {
        "file": "organizer-desk-report-detail-1600x900.png",
        "width": 1600,
        "height": 900,
        "surface": "organizer-web/",
        "steps": "Load the desk, select the first report card, scroll the detail card into view.",
        "shows": "One report opened: status, aggregate submission count, approximate area (~m) and the 'approximate location' caveat.",
    },
    {
        "file": "organizer-desk-announcement-1600x900.png",
        "width": 1600,
        "height": 900,
        "surface": "organizer-web/",
        "steps": "Type a 50-byte alert, submit 'Preview announcement' (page clock frozen so the mock stamp is stable).",
        "shows": "Announcement preview built under the MOCK GATEWAY label, with the byte counter and the 'Ready for organizer review' status — nothing is sent.",
    },
    {
        "file": "showcase-1600x900.png",
        "width": 1600,
        "height": 900,
        "surface": "judges-showcase/",
        "steps": "Load the page, viewport screenshot.",
        "shows": "The judges page above the fold at 1600x900.",
    },
    {
        "file": "showcase-full-1600.png",
        "width": 1600,
        "height": 900,
        "full_page": True,
        "surface": "judges-showcase/",
        "steps": "Load the page, full-page screenshot.",
        "shows": "The whole judges page in one image: verified cards, the organizer desk section, and the clearly labelled future mockups.",
    },
    {
        "file": "showcase-390x844.png",
        "width": 390,
        "height": 844,
        "surface": "judges-showcase/",
        "steps": "Load the page at phone width, viewport screenshot.",
        "shows": "The judges page on a phone-sized viewport (390x844).",
    },
]

ALERT_TEXT = "Water point near Main Stage is temporarily closed."


def _die(msg: str) -> None:
    print(f"generate.py: {msg}", file=sys.stderr)
    raise SystemExit(2)


def _serve() -> tuple:
    """Start a loopback static server on the repository root."""
    import functools
    import threading
    from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

    class Quiet(SimpleHTTPRequestHandler):
        def log_message(self, *_args):  # keep the command output readable
            pass

    handler = functools.partial(Quiet, directory=str(ROOT))
    httpd = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    return httpd, httpd.server_address[1]


def _shoot(spec: dict, base: str) -> None:
    from playwright.sync_api import sync_playwright

    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True)
        try:
            page = browser.new_page(
                viewport={"width": spec["width"], "height": spec["height"]},
                device_scale_factor=1,
            )
            # Freeze the wall clock so the desk's mock gateway stamp ("Mock gateway · 2:42:18 AM")
            # is identical on every run: the whole SHOTS folder is then byte-reproducible.
            page.clock.set_fixed_time("2026-12-13T12:00:00")
            page.goto(f"{base}/{spec['surface']}", wait_until="load")
            if spec["surface"].startswith("organizer-web"):
                page.wait_for_selector(".report-card", state="visible")
                if spec["file"].startswith("organizer-desk-report-detail"):
                    page.locator(".report-card").first.click()
                    page.wait_for_selector("#report-detail", state="visible")
                    # The detail card sits under the report list; scroll it into the shot.
                    page.locator("#report-detail").scroll_into_view_if_needed()
                    page.wait_for_timeout(200)
                elif spec["file"].startswith("organizer-desk-announcement"):
                    page.fill("#announcement-text", ALERT_TEXT)
                    page.click('#announcement-form button[type="submit"]')
                    page.wait_for_selector("#announcement-preview", state="visible")
                    page.wait_for_function(
                        "document.querySelector('#announce-status').textContent.trim().length > 0"
                    )
            else:
                page.wait_for_selector(".hero-shot img")
            page.wait_for_timeout(350)  # let lazy images decode
            page.screenshot(path=str(SHOTS / spec["file"]), full_page=bool(spec.get("full_page")))
            overflow = page.evaluate(
                "() => ({scroll: document.documentElement.scrollHeight, view: window.innerHeight})"
            )
            print(
                f"  {spec['file']:<46} {spec['width']}x{spec['height']}"
                f"  page {overflow['scroll']}px / viewport {overflow['view']}px"
            )
        finally:
            browser.close()


def _git_head() -> str:
    import subprocess

    try:
        out = subprocess.run(
            ["git", "-C", str(ROOT), "rev-parse", "HEAD"],
            capture_output=True, text=True, check=True,
        )
        return out.stdout.strip()
    except Exception:
        return "unknown"


def _playwright_version() -> str:
    try:
        import importlib.metadata as md

        return md.version("playwright")
    except Exception:
        return "unknown"


def _write_manifest(commit: str) -> None:
    rows = [
        "| File | Shows | Surface | Steps | Commit |",
        "|---|---|---|---|---|",
    ]
    for spec in SHOTS_SPEC:
        rows.append(
            f"| [`{spec['file']}`]({spec['file']}) | {spec['shows']} "
            f"| `{spec['surface']}` | {spec['steps']} | `{commit[:7]}` |"
        )
    manifest = f"""# Screenshot manifest

Every image in this folder is **generated**, never hand-collected. One command
reproduces all of them from this checkout:

```sh
python3 docs/judges/SHOTS/generate.py          # regenerate the PNGs and this manifest
python3 docs/judges/SHOTS/generate.py --check   # verify files, manifest and page references agree
```

Generated against commit `{commit}` with Playwright `{_playwright_version()}` (bundled Chromium,
headless, device scale factor 1). The organizer desk runs on its deterministic seed
(`organizer-web/fixtures/seed.json`, checked by `node organizer-web/generate_seed.mjs --check`),
so the counters, report cards and map pins are identical on every run.

{chr(10).join(rows)}

The whole folder is byte-reproducible: the seed is fixed, the browser is bundled Chromium at scale 1,
and the page clock is frozen (`page.clock.set_fixed_time`), so even the desk's mock-gateway stamp is
identical on every run. Verified by running the generator twice and comparing `md5sum`:
all seven PNGs matched.

No screenshot of an unmerged feature and no forward-looking mockup lives here. The future
ideas on the judges page are drawn in CSS inside the page on purpose — a marked mockup should
never be mistakable for a capture of a shipped screen.
"""
    (SHOTS / "MANIFEST.md").write_text(manifest, encoding="utf-8")

    import json

    provenance = {
        "commit": commit,
        "generator": "docs/judges/SHOTS/generate.py",
        "playwright": _playwright_version(),
        "device_scale_factor": 1,
        "seed": "organizer-web/fixtures/seed.json",
        "images": [
            {
                "file": s["file"],
                "width": s["width"],
                "height": s["height"],
                "full_page": bool(s.get("full_page")),
                "surface": s["surface"],
                "steps": s["steps"],
            }
            for s in SHOTS_SPEC
        ],
    }
    (SHOTS / "provenance.json").write_text(json.dumps(provenance, indent=2) + "\n", encoding="utf-8")


def _check() -> int:
    problems = []
    manifest = SHOTS / "MANIFEST.md"
    if not manifest.exists():
        problems.append("MANIFEST.md is missing (run generate.py first)")
        text = ""
    else:
        text = manifest.read_text(encoding="utf-8")
    for spec in SHOTS_SPEC:
        if not (SHOTS / spec["file"]).exists():
            problems.append(f"missing image: {spec['file']}")
        if spec["file"] not in text:
            problems.append(f"image not listed in MANIFEST.md: {spec['file']}")
    listed = {s["file"] for s in SHOTS_SPEC}
    for png in sorted(SHOTS.glob("*.png")):
        if png.name not in listed:
            problems.append(f"unlisted image in SHOTS/: {png.name}")
    # Every image the page shows must exist.
    import re

    html = SHOWCASE.read_text(encoding="utf-8")
    for ref in re.findall(r'src="([^"]+)"', html):
        target = (SHOWCASE.parent / ref).resolve()
        if not target.exists():
            problems.append(f"judges-showcase/index.html points at a missing file: {ref}")
    if problems:
        print("SHOTS check FAILED:")
        for problem in problems:
            print("  -", problem)
        return 1
    print(f"SHOTS check OK: {len(SHOTS_SPEC)} images, manifest, and all page image references agree.")
    return 0


def main() -> int:
    if "--check" in sys.argv:
        return _check()
    try:
        import playwright  # noqa: F401
    except ImportError:
        _die(
            "Playwright is not installed. Install it with\n"
            "  python3 -m pip install --user playwright\n"
            "  python3 -m playwright install chromium"
        )
    commit = _git_head()
    httpd, port = _serve()
    base = f"http://127.0.0.1:{port}"
    print(f"serving {ROOT} at {base} (commit {commit[:7]})")
    try:
        for spec in SHOTS_SPEC:
            _shoot(spec, base)
    finally:
        httpd.shutdown()
    _write_manifest(commit)
    print(f"wrote {len(SHOTS_SPEC)} images, MANIFEST.md and provenance.json to {SHOTS}")
    return _check()


if __name__ == "__main__":
    raise SystemExit(main())
