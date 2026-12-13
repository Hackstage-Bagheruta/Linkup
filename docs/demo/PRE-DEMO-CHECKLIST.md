# PRE-DEMO CHECKLIST — print this page, fill it in with a pen

Companion to [`DEMO-SCRIPT.md`](DEMO-SCRIPT.md) (task `c278ae1e`). One page, one column per phone,
everything a pen can settle. **Nothing secret goes on this page**: no seeds, no passwords. The desk
password stays with the operator.

```
BUILD  git rev-parse HEAD ................................................ [ ________________ ]
       (= every phone's install, and the CI artifact's SHA)

ANDROID  CI artifact `linkup-debug-apk` for that SHA
       sha256sum app-debug.apk ........................................... [ ________________ ]
       matches the CI job summary? ....................................... [ YES / NO ]
       adb install -r app-debug.apk -> "Success" ......................... [ YES / NO ]

ORGANIZER KEY (Release phones trust nobody until this is imported)
       fingerprint imported on C  (first 8 hex of pk) .................... [ ________________ ]
       same key unlocked on A ("organizer mode" seed, from the vault) .... [ YES / NO ]
       C's organizer list shows the label + that fingerprint? ........... [ YES / NO ]

DESK (optional — no beat needs it)  https://linkup.zuik.us.to/ ........... [ UP / DOWN ]
       desk user .... [ ________________ ]   password: WITH THE OPERATOR, not here
       T-9 rehearsal announcement sent and cleared? ...................... [ YES / NO ]
```

## Phones

| | A "Alex" | B "Sam" | C "Mia" | U1 | U2 | D + E spare |
|---|---|---|---|---|---|---|
| Model / OS | | | | | | |
| Build | Release | debug APK | Release | Debug | Debug | Release |
| SHA on the phone | | | | | | |
| Launch arg `-linkup.uwbRangeTokenExchange.v1 YES` | n/a | n/a | n/a | [ ] | [ ] | n/a |
| Airplane ON, then Bluetooth ON | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Wi-Fi / hotspot / AirDrop OFF | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Bluetooth permission | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Precise Location permission | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Notifications permission | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Camera permission (QR) | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Only ONE LinkUp build installed | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Auto-Lock Never, brightness 90 %, DND on | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Battery ≥ 60 % (charged) | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Clock correct (protocol refuses ±300 s) | [ ] | [ ] | [ ] | [ ] | [ ] | [ ] |
| Paired with | C | **nobody** | A | U2 | U1 | each other |

## Stage kit

```
[ ] projector by CABLE (never AirPlay / Chromecast — Wi-Fi is off)
[ ] overhead camera aimed at U1's screen, focused ......................... [ YES / NO ]
[ ] CARD-NUMBERS.pdf open on the laptop, one keypress away ............... [ YES / NO ]
[ ] CLIP-1-pairing-and-message.mp4 plays end to end ...................... [ YES / NO ]
[ ] CLIP-2-announcement.mp4 plays end to end ............................. [ YES / NO ]
[ ] CLIP-3-uwb-arrow.mp4 plays end to end ................................ [ YES / NO ]
[ ] PHOTO-ARROW.jpg opens ................................................ [ YES / NO ]
[ ] D + E: one message AND one announcement already in history, awake .... [ YES / NO ]
[ ] tape marks on the floor at 1.7 m and 3.0 m from U2 (the arrow window) . [ YES / NO ]
[ ] stopwatch app open on a spare phone .................................. [ YES / NO ]
```

## STOP conditions — if any box below is unticked, we change the run, not the story

```
[ ] every phone is the same build from the SHA written above
[ ] C is paired with A, and B is paired with nobody (B is the stranger)
[ ] the organizer fingerprint on C matches the key unlocked on A
[ ] U1 and U2 both show a live raw distance in Find, 5 s before we start
[ ] no beat in the main run depends on the venue Wi-Fi
```

## Go / no-go

```
presenter 1 (A, U1) ...... [ ______________ ]    time ______
presenter 2 (C, U2) ...... [ ______________ ]    time ______
walker (B) ............... [ ______________ ]    time ______
operator (desk, secrets) . [ ______________ ]    time ______
```

Three timed rehearsals, no fallbacks, ≤ 4:20 each — see `DEMO-SCRIPT.md` §8. If a rehearsal only works
with a fallback, the fallback becomes the beat and the script gets edited before we go on.
