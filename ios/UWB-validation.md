# iOS Nearby Interaction validation

Task edb9c2c7 adds a foreground Apple peer ranging adapter. The default is disabled.
iOS 17 or later is required for the remote capability check. iOS 16 stays on Bluetooth.
Radar keeps its current Bluetooth proximity. The existing BLE frame vocabulary has no
ranging offer, consent, or NI discovery-token exchange. The adapter requires an
injected authenticated exchange for the selected paired identity and native mode.
An exchange must correlate fresh tokens and consent, reject stale tokens and wrong
identities or modes, and bound or cancel a pending handshake. Review its design
before exposing the Radar action. Treat the native data as local-device relative,
and keep using Bluetooth when distance is unavailable or older than two seconds.

## Physical checks before enabling

Record exact iOS patch/build, model/SKU, region, pairing roles, and whether the
runtime capability reports distance and direction. The versions below are test
targets, not claims about tested phones.

| Test | Device and OS targets | Checks |
| --- | --- | --- |
| Native peer baseline and mixed generation | iPhone 12 on iOS 18.7 and iPhone 15 on iOS 26.2 | Both roles, first-use consent, denial, recovery via Settings, distance and direction availability, no network |
| Current Apple peer pair | iPhone 15 and iPhone 16 running the same available iOS 26.x patch | Open line of sight, pocket and obstruction, peer leaves range, closing Radar or app, staleness and Bluetooth fallback |
| Non-UWB peer | iPhone 16e on iOS 26.2 and iPhone 15 on iOS 26.2 | No ranging prompt or precision display for this pair, Bluetooth remains available |
| Cross-platform candidate, separate research gate | iPhone 15 on iOS 26.2 and UWB-capable Pixel 9 Pro on Android 16/API 36 | Only after security review, validate documented sample first in supported roles. Native Apple peer tokens are separate from the accessory-compatible experiment. Keep LinkUp cross-platform UWB disabled. |

Test permission denial and stale or invalid tokens on offline paired devices.
Verify that switching friends never carries the old estimate forward. Retry
only after a deliberate action with fresh consent and tokens. Do not retain a
precise arrow when direction is missing or convert a distance to map coordinates.

## Two-phone measurement rig (task 89220f17)

`docs/ops/IOS-UWB-SPIKE.md` describes a debug-only rig that runs both roles of this table on hardware
today: out-of-band discovery tokens (QR or a typed code — no `RANGE` frame), one live `NISession`,
distance in metres, and an arrow only when the OS reported a direction. It records the archived token
size and the `direction != nil` rate that the rows above need.
