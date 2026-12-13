#!/usr/bin/env python3
"""Check the judge-facing page keeps its honesty labels, offline-ness and layout.

`docs/judges/SHOTS/generate.py --check` proves the screenshots, the manifest and the page's
image references agree. It says nothing about the things a judge actually reads: that every
claim carries a label, that the crowd heatmap is marked as a placeholder with a readable
legend and a map credit, that nothing is fetched from the network, and that the page does not
overflow sideways on a phone. This script asserts exactly those, at three sizes.

    python3 tools/showcase/check_judges_page.py                    # check this checkout
    python3 tools/showcase/check_judges_page.py --shots OUTDIR      # also write screenshots

Every surface is loaded from a throwaway `http.server` on loopback, the way a presenter opens
it, and every request the browser makes is recorded: a single request that leaves loopback
fails the run, because the pack has to work with the network off.

Exit code is 0 only when every check passes.

Requirements: Python 3.9+, Playwright with Chromium.
    python3 -m pip install --user playwright
    python3 -m playwright install chromium
"""

from __future__ import annotations

import socket
import sys
import threading
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

# Label families the pack promises a non-technical judge (docs/judges/STATUS.md, "Labels").
LABEL_FAMILIES = {
    "VERIFIED": ("VERIFIED",),
    "IMPLEMENTED": ("IMPLEMENTED",),
    "LOCAL PROTOTYPE": ("LOCAL PROTOTYPE",),
    "PLACEHOLDER / FUTURE IDEA": ("PLACEHOLDER", "FUTURE IDEA"),
}

# (name, path, required). A page that is not in the checkout is reported, not failed, so the
# script still works on a branch that ships only one of the two surfaces.
SURFACES = [
    ("judges-showcase", "judges-showcase/index.html", True),
    ("web-demo", "web-demo/index.html", False),
]

# phone, laptop, projector
VIEWPORTS = [("phone", 390, 844), ("laptop", 1600, 900), ("projector", 1920, 1080)]


class QuietHandler(SimpleHTTPRequestHandler):
    def log_message(self, *args):  # the run's own PASS/FAIL lines are the output
        pass


class Checks:
    def __init__(self) -> None:
        self.passed = 0
        self.failures: list[str] = []

    def __call__(self, name: str, ok: bool, detail: str = "") -> None:
        if ok:
            self.passed += 1
            print(f"PASS  {name}")
        else:
            self.failures.append(f"{name}: {detail}")
            print(f"FAIL  {name}   [{detail}]")


def serve(directory: Path) -> tuple[ThreadingHTTPServer, str]:
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    httpd = ThreadingHTTPServer(("127.0.0.1", port), partial(QuietHandler, directory=str(directory)))
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    return httpd, f"http://127.0.0.1:{port}"


def check_surface(page, check: Checks, tag: str, base: str, path: str) -> None:
    console: list[str] = []
    failed: list[str] = []
    external: list[str] = []
    page.on("console", lambda m: console.append(m.text) if m.type == "error" else None)
    page.on("pageerror", lambda e: console.append(f"pageerror: {e}"))
    page.on("requestfailed", lambda r: failed.append(r.url))
    page.on(
        "request",
        lambda r: external.append(r.url)
        if not r.url.startswith((base, "data:", "blob:", "file:"))
        else None,
    )

    page.goto(f"{base}/{path}", wait_until="load")
    page.wait_for_timeout(400)

    check(f"{tag}: no console or page errors", not console, "; ".join(console[:3]))
    check(f"{tag}: no failed resource requests", not failed, "; ".join(failed[:3]))
    check(f"{tag}: nothing fetched from outside loopback", not external, "; ".join(external[:3]))

    box = page.evaluate("() => ({sw: document.documentElement.scrollWidth, iw: window.innerWidth})")
    check(f"{tag}: no sideways overflow", box["sw"] <= box["iw"] + 1,
          f"scrollWidth={box['sw']} innerWidth={box['iw']}")

    # scroll the page so loading="lazy" images below the fold actually fetch
    page.evaluate("window.scrollTo(0, document.body.scrollHeight)")
    page.wait_for_timeout(600)
    page.evaluate("window.scrollTo(0, 0)")
    page.wait_for_timeout(200)
    images = page.evaluate(
        "() => Array.from(document.images).map(i => ({src: i.currentSrc || i.src,"
        " ok: i.complete && i.naturalWidth > 0}))")
    broken = [i["src"][-48:] for i in images if not i["ok"]]
    check(f"{tag}: all {len(images)} images decoded", bool(images) and not broken,
          "; ".join(broken[:3]) or "no images at all")

    text = page.inner_text("body")
    upper = text.upper()
    for family, needles in LABEL_FAMILIES.items():
        check(f"{tag}: label family {family!r} on the page",
              any(n in upper for n in needles), f"none of {needles}")

    check(f"{tag}: mock content marked NOT LIVE", "NOT LIVE" in upper, "no 'NOT LIVE' marker")

    swatches = page.eval_on_selector_all(".legend .swatch", "els => els.length")
    check(f"{tag}: density legend has four steps", swatches >= 4, f"{swatches} swatches")
    legend = " ".join(page.eval_on_selector_all(".legend span", "els => els.map(e => e.innerText)"))
    check(f"{tag}: legend wording readable",
          all(word in legend for word in ("Low", "Moderate", "High", "Packed")), legend)

    attribution = " ".join(
        page.eval_on_selector_all(".attribution", "els => els.map(e => e.innerText)"))
    check(f"{tag}: map credited", "OpenStreetMap" in attribution and "ODbL" in attribution,
          attribution or "no .attribution element")

    check(f"{tag}: heatmap drawn in the page",
          page.eval_on_selector_all("svg", "els => els.length") > 0, "no inline svg")
    check(f"{tag}: no official festival poster branding",
          "NIBIRU" not in page.content().upper(), "page still carries NIBIRU branding")


def main() -> int:
    shots = None
    args = sys.argv[1:]
    if "--shots" in args:
        index = args.index("--shots")
        shots = Path(args[index + 1]).resolve()
        del args[index:index + 2]
    root = Path(args[0]).resolve() if args else ROOT

    try:
        from playwright.sync_api import sync_playwright
    except ImportError:
        print("playwright is not installed: python3 -m pip install --user playwright")
        return 2

    check = Checks()
    httpd, base = serve(root)
    try:
        with sync_playwright() as pw:
            browser = pw.chromium.launch()
            for name, path, required in SURFACES:
                if not (root / path).exists():
                    print(f"SKIP  {name}: {path} is not in this checkout")
                    check(f"{name}: surface present", not required, f"{path} is missing")
                    continue
                for viewport, width, height in VIEWPORTS:
                    context = browser.new_context(viewport={"width": width, "height": height})
                    page = context.new_page()
                    check_surface(page, check, f"{name} @ {viewport} {width}x{height}", base, path)
                    if shots:
                        shots.mkdir(parents=True, exist_ok=True)
                        page.screenshot(path=str(shots / f"{name}-{viewport}-{width}x{height}.png"))
                    context.close()
            browser.close()
    finally:
        httpd.shutdown()

    total = check.passed + len(check.failures)
    print(f"\n{check.passed}/{total} checks passed")
    if check.failures:
        print("FAILURES:")
        for failure in check.failures:
            print(f" - {failure}")
        return 1
    print("ALL CHECKS PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
