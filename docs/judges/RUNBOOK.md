# Judge-day runbook

Two ways to present LinkUp, both without internet:

* **A — the phones** (the real product): 6 minutes, two or three handsets, Airplane Mode.
* **B — the laptop** (the organisers' side + the story): 3 minutes, no phone needed, survives a
  dead Bluetooth stack.

The detailed, timed 3-minute stage script with stage layout and team roles already exists in
[`docs/DEMO.md`](../DEMO.md) — use it verbatim for act A. This file is the pack-level order of
business and the failure plan.

## 0. Ten minutes before

| Thing | Check |
|---|---|
| Phones | **Release** build installed (Debug shows developer strings), Airplane Mode **on**, Bluetooth **on**, one LinkUp build per phone (a second install advertises too and breaks pairing). |
| Laptop | This checkout on disk; `python3 -m http.server 4173` running from the repository root. |
| Tabs | <http://127.0.0.1:4173/judges-showcase/> and <http://127.0.0.1:4173/organizer-web/> |
| Backup | Pre-paired pair (two phones with one message already exchanged) charged and awake. |
| Honesty | Everyone presenting has read [`STATUS.md`](STATUS.md). Do not promise a backend. |

## 1. Order of the demo

### Act 1 — what we built (2 min, laptop, page open)

1. **Hero**: “Find your friends. Even off the grid.” — the radar capture is a real iPhone 15 Pro Max
   screen, taken at `main @ 13f652f` (the caption on the page says so).
2. **What you can try today**: pair by QR, offline messaging, radar, offline map + meeting point,
   attendee problem reports. Each card names its source file; the commands are in
   [`PACK.md`](PACK.md).
3. **Organiser desk**: “merged prototype, no backend”. Show it live (§2) rather than talking about it.
4. **Future ideas**: say the words *“this is a drawing, not a feature”* before scrolling into the
   violet section. Never leave the heatmap on screen while a judge is taking notes.

### Act 2 — the phones (6 min, per `docs/DEMO.md` §3)

1. **Pair** with the QR flow (two scans on current `main`), then
2. **Message through a stranger**: A → B → C, show “Via 1 phone” on C.
3. **Radar**: walk one phone closer; the words change (*nearby* → *very close*). Do **not** read
   out a distance in metres.
4. **Organiser announcement**: send a signed alert from the organiser phone; it appears on C.
5. **Meeting point**: pick a place on the offline map, send it, open it on C.
6. **Reports** (if asked): report an issue on the attendee phone, show the confirmation screen.
   Say plainly: *the organiser side of this has no service behind it yet.*

### Act 3 — the desk (3 min, laptop)

```sh
# from the repository root, once
python3 -m http.server 4173
# open http://127.0.0.1:4173/organizer-web/
```

1. “This is a **local prototype**.” Point at the header chips: `LOCAL PROTOTYPE`, `LOCAL DEMO`.
2. Seeded sample reports on the map and in the list; open one report — status, aggregate submission
   count, approximate area (~m), and the caveat that locations are approximate.
3. Type an alert, press **Preview announcement**: the preview appears under `MOCK GATEWAY` with a
   byte counter and *Ready for organizer review*. Nothing is sent — say that out loud.
4. Refresh / ↻ resets to the same seed, so the demo is repeatable.

## 2. The second phone

* **What the audience should watch** is always the *receiving* phone: the message bubble with its hop
  trace, the radar words, the announcement badge (`Ed25519 verified`), the map preview.
* Put the receiver on the projector **by cable** (USB-C/Lightning → HDMI) or an overhead camera.
  AirPlay/Chromecast need Wi-Fi, which is off.
* The middle phone in the relay walk (phone B) shows nothing interesting on purpose — it is a
  stranger's phone carrying an encrypted frame. Narrate that instead of touching it.

## 3. When Bluetooth misbehaves

In this order, narrating what you are doing (judges respect a debugged demo more than a frozen one):

1. Both phones: LinkUp in the **foreground**, screen unlocked, Bluetooth on, Airplane Mode on.
2. Remove the other phone from any Bluetooth audio/pairing list; a paired headset steals the radio.
3. Force-quit LinkUp and reopen it on both phones (the BLE advertiser restarts).
4. Toggle Bluetooth off/on on the phone that is not advertising; wait 10 s.
5. Walk 5–10 m apart and back together; RSSI needs movement to change.
6. Check there is only **one** LinkUp build installed per phone (an Xcode test host also advertises).
7. Switch platforms: pair two iPhones live (the cross-platform QR test is still on hold — see
   `docs/DEMO.md` §1).

## 4. Fallback path

| Failure | Do this |
|---|---|
| Pairing will not complete | Bring out the **pre-paired backup pair** (one message already exchanged) and demo messaging/radar on it. |
| No message arrives at all | Show the same flow from the **pre-recorded** session the team keeps, then the desk (act 3) and the page (act 1). |
| Projector/cable dies | Two presenters, two phones, narrate the screens; keep the page on the laptop. |
| Everything Bluetooth is dead | Run **act 1 + act 3** only: the page, the tests in `PACK.md`, and the desk. It is a complete, honest story without a single radio packet. |

Never invent a delivery that did not happen. If a message is stuck on *Sending*, say so — the app is
store-and-forward, and “it will arrive when someone walks past” is the correct, honest description.

## 5. Anything not merged

If a judge has seen a feature on this page but cannot find it in the demo phone, the answer is in
[`STATUS.md`](STATUS.md): either it lives on an unmerged branch (the organiser backend and web desk
work is on `feat/org-backend`, `feat/org-web-desk`, `feat/org-seed`, `docs/organizer-platform-spec`),
or it is a labelled design mock on the page. Point at the branch, never at the phone.

The uplink service is a third case: `server/heatmap/server.mjs` **is** merged and passes its 20 tests,
and `deploy/uplink/RUNBOOK.md` describes how it would be hosted — but nothing is deployed
(`/health`, `/crowd`, `/heatmap`, `/loc/…` all return 404 on the public host). Say “written and
tested, not deployed”, never “live”.

## 6. After the demo

* Reset the desk (↻) so the next run starts from the seed.
* If you took new phone screenshots: they belong in `docs/ui-ref/`, not in this pack — the pack's
  images must stay reproducible with `python3 docs/judges/SHOTS/generate.py`.
