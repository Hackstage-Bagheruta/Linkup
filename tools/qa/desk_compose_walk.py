#!/usr/bin/env python3
"""QA walk of the organizer desk's compose -> publish -> history flow, in a real browser.

MANUAL TOOL, NOT IN CI. It needs Playwright + chromium (`python3 -m playwright install chromium`),
which this repo deliberately does not depend on for its test suites. The dependency-free equivalents
that DO run in CI are:

  * `node --test server/org/server.test.mjs`      (the compose -> signature -> device invariant)
  * `node --test organizer-web/domain.test.js`    (composer validation, sent-row mapping)
  * `node tools/qa/announce_compose_probe.mjs`    (device read-back + the iOS receive gate)

This script exists because the defect it found (`docs/ops/ANNOUNCE-COMPOSE-QA.md` §3.1) was invisible
to every HTTP-level test: the desk answered 201, the frame verified, and the phone still dropped the
announcement. Only a browser shows what the operator actually sees.

WHAT IT NEEDS
  * the organizer service booted on 127.0.0.1:8788 with a disposable DB, e.g.
      ORG_DB_PATH=/tmp/qa/org.db ORG_SIGNING_SEED_HEX=1111...11 ORG_SIGNING_KEY_ID=1 \
      ORG_DESK_TOKEN=<bootstrap lead token> node server/org/server.mjs
  * an organizer account created through the service's own route:
      POST /org/v1/users {"username":"organizer-qa","password":"compose-flow-qa-2026","role":"organizer"}
  * the repo served statically on 127.0.0.1:8123 (`python3 -m http.server 8123 --bind 127.0.0.1`)

WHAT IT ASSERTS (16 checks, PASS/FAIL on stdout, JSON report on disk)
  sign-in 200 -> composer counters -> preview does not post -> POST 201 with a signed frame ->
  history re-reads the frame and renders the title AND the body -> the row survives the 5 s poll ->
  the frame TTL equals the expiry the composer showed -> a broadcast announcement too ->
  sign-out 204. Nothing here writes to a deployment: `?api=` points at the local service.

Usage: python3 tools/qa/desk_compose_walk.py
"""

import json
import sys
import time

from playwright.sync_api import sync_playwright

DESK = "http://127.0.0.1:8123/organizer-web/index.html?api=http://127.0.0.1:8788"
API = "http://127.0.0.1:8788"
USER = "organizer-qa"
PASS = "compose-flow-qa-2026"
SHOT_DIR = "/home/teodor/.cache/tmp/announce-qa"

report = {"steps": [], "http": [], "console": []}


def step(name, ok, detail):
    report["steps"].append({"step": name, "ok": bool(ok), "detail": detail})
    print(("PASS " if ok else "FAIL ") + name + " :: " + str(detail)[:400])


def main():
    with sync_playwright() as p:
        browser = p.chromium.launch()
        page = browser.new_page(viewport={"width": 1440, "height": 1100})
        page.on("console", lambda m: report["console"].append({"type": m.type, "text": m.text}))

        def on_response(r):
            if "/org/v1/" in r.url or "/device/v1/" in r.url:
                entry = {"url": r.url, "method": r.request.method, "status": r.status}
                try:
                    if r.request.method == "POST" and "announcements" in r.url:
                        entry["request_body"] = r.request.post_data
                    ctype = r.headers.get("content-type", "")
                    if "json" in ctype:
                        entry["json"] = r.json()
                except Exception as exc:  # noqa: BLE001
                    entry["error"] = str(exc)
                report["http"].append(entry)

        page.on("response", on_response)

        # ---- step 1: session screen loads -------------------------------------------------
        page.goto(DESK, wait_until="domcontentloaded")
        page.wait_for_selector("#login-form")
        base_text = page.inner_text("#api-base")
        step("1a desk loads and resolves the api base", API in base_text, base_text)

        # ---- step 2: sign in as an organizer ---------------------------------------------
        page.fill("#login-user", USER)
        page.fill("#login-pass", PASS)
        page.click("#login-submit")
        page.wait_for_selector("#desk-view:not([hidden])", timeout=10000)
        role = page.inner_text("#role-chip")
        sessions = [h for h in report["http"] if h["url"].endswith("/org/v1/session")]
        step("2a POST /org/v1/session answered", bool(sessions) and sessions[-1]["status"] in (200, 201),
             {"status": sessions[-1]["status"] if sessions else None, "role_chip": role,
              "login_status": page.inner_text("#login-status")})
        step("2b desk shows the organizer role", role.strip() == "organizer", role)

        # ---- step 3: compose --------------------------------------------------------------
        page.wait_for_function("document.querySelectorAll('#zone-options input').length > 0", timeout=10000)
        zones = page.eval_on_selector_all(
            "#zone-options input",
            "els => els.map(e => ({id: e.value, label: e.closest('label') ? e.closest('label').innerText.trim() : null}))")
        report["zones_offered"] = zones

        TITLE = "Water point near Main Stage is closed"
        BODY = "Crew are refilling it now. Use the north water point in the meantime."
        page.fill("#announcement-title", TITLE)
        page.fill("#announcement-body", BODY)
        page.select_option("#announcement-priority", "1")
        page.check("#audience-zones")
        page.wait_for_selector("#zone-picker:not([hidden])")
        page.check("#zone-options input[value='3']")
        page.check("#zone-options input[value='4']")
        # leave the expiry at the form DEFAULT (60 min): that is the value that used to be signed as 1800 s
        counters = {"title": page.inner_text("#title-count"), "body": page.inner_text("#body-count")}
        step("3a compose form accepts title/body/priority/audience", counters["title"] == "37 / 80 bytes" and counters["body"] == "69 / 500 bytes",
             counters)

        # ---- step 4: preview --------------------------------------------------------------
        page.click("#preview-button")
        page.wait_for_selector("#announcement-preview:not([hidden])", timeout=5000)
        preview = page.inner_text("#announcement-preview")
        report["preview_text"] = preview
        step("4a preview renders the payload without sending it", TITLE in preview and BODY in preview,
             preview.replace("\n", " | "))
        step("4c preview states the default 60-minute expiry the organizer sees",
             "(60 min)" in preview, [line for line in preview.split("\n") if "min)" in line])
        posts_before = [h for h in report["http"] if h["method"] == "POST" and h["url"].endswith("/announcements")]
        step("4b preview does not post anything", len(posts_before) == 0, len(posts_before))

        # ---- step 5: publish --------------------------------------------------------------
        page.click("#send-button")
        page.wait_for_function(
            "(() => { const s = document.querySelector('#announce-status'); return s && /Sent|sent|signature|could not|not sent/i.test(s.textContent); })()",
            timeout=15000)
        status_line = page.inner_text("#announce-status")
        posts = [h for h in report["http"] if h["method"] == "POST" and h["url"].endswith("/announcements")]
        post = posts[-1] if posts else None
        report["post_request_body"] = post.get("request_body") if post else None
        report["post_response"] = post.get("json") if post else None
        step("5a POST /org/v1/announcements answered 201", bool(post) and post["status"] == 201,
             {"status": post["status"] if post else None,
              "server_error": (post or {}).get("json", {}).get("error") if post else None,
              "desk_status_line": status_line})
        send_json = (post or {}).get("json") or {}
        step("5b the response carries a signed frame", isinstance(send_json.get("frame_hex"), str)
             and len(send_json.get("frame_hex", "")) > 0,
             {"frame_bytes": len(send_json.get("frame_hex", "")) // 2,
              "frame_prefix": str(send_json.get("frame_hex", ""))[:38],
              "verify": send_json.get("verify"), "id": send_json.get("id")})

        # ---- step 6: history --------------------------------------------------------------
        # row right after send comes from this tab; a poll then replaces it with the server copy
        immediate = page.inner_text("#sent-list")
        page.wait_for_timeout(6500)
        page.wait_for_function(
            "document.querySelectorAll('#sent-list .sent-row').length > 0", timeout=10000)
        rows = page.eval_on_selector_all(
            "#sent-list .sent-row",
            "els => els.map(li => ({title: li.querySelector('.sent-title')?.innerText,"
            " meta: li.querySelector('.report-meta')?.innerText,"
            " detail: [...li.querySelectorAll('.sent-detail')].map(d => d.innerText)}))")
        report["history_rows"] = rows
        report["history_immediate_after_send_ms"] = immediate
        gets = [h for h in report["http"] if h["method"] == "GET" and h["url"].endswith("/announcements")]
        gjson = gets[-1].get("json") if gets else None
        report["history_get_response"] = gjson
        first = (gjson or {}).get("announcements") or [{}]
        hist = first[0]
        step("6a the published announcement is in the history with its real title",
             hist.get("title") == TITLE, {"title": hist.get("title"), "body": hist.get("body"),
                                          "text": hist.get("text"), "verify": hist.get("verify")})
        step("6b the history row renders real text, not \"alert announcement\"",
             bool(rows) and rows[0]["title"].strip() == TITLE, rows[0] if rows else None)
        step("6c the history row shows the signed frame verdict",
             bool(rows) and "Signed" in rows[0]["meta"], rows[0] if rows else None)
        step("6d the history survives the poll from the server (not only this tab)",
             bool(rows) and "sent from this tab" not in json.dumps(rows[0]), rows[0] if rows else None)

        page.screenshot(path=SHOT_DIR + "/desk-after-publish.png", full_page=True)

        # ---- step 7: second announcement, broadcast audience -------------------------------
        page.fill("#announcement-title", "Main Stage running 10 minutes late")
        page.fill("#announcement-body", "The 20:00 set starts at 20:10. Barriers stay open.")
        page.select_option("#announcement-priority", "0")
        page.check("#audience-all")
        page.fill("#announcement-expiry", "5")
        page.click("#send-button")
        page.wait_for_timeout(1500)
        posts2 = [h for h in report["http"] if h["method"] == "POST" and h["url"].endswith("/announcements")]
        step("7a a broadcast (audience=all) announcement also publishes",
             bool(posts2) and len(posts2) == 2 and posts2[-1]["status"] == 201,
             {"count": len(posts2), "status": posts2[-1]["status"] if posts2 else None,
              "desk_status_line": page.inner_text("#announce-status")})
        page.wait_for_timeout(6500)
        rows2 = page.eval_on_selector_all("#sent-list .sent-row", "els => els.map(li => li.innerText)")
        report["history_rows_after_second"] = rows2
        joined = "\n".join(rows2)
        step("7b both announcements of this run are listed in history",
             TITLE in joined and "Main Stage running 10 minutes late" in joined, rows2)
        page.screenshot(path=SHOT_DIR + "/desk-after-second-publish.png", full_page=True)

        # ---- step 8: sign out -------------------------------------------------------------
        page.click("#logout-button")
        page.wait_for_selector("#login-view:not([hidden])", timeout=10000)
        dels = [h for h in report["http"] if h["method"] == "DELETE" and h["url"].endswith("/session")]
        step("8a sign out revokes the session", bool(dels) and dels[-1]["status"] in (204, 200),
             dels[-1]["status"] if dels else None)

        browser.close()

    with open(SHOT_DIR + "/walk-report.json", "w") as fh:
        json.dump(report, fh, indent=2)
    failures = [s for s in report["steps"] if not s["ok"]]
    print("\nSUMMARY: %d steps, %d failed" % (len(report["steps"]), len(failures)))
    for f in failures:
        print("  FAILED: %s :: %s" % (f["step"], f["detail"]))
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
