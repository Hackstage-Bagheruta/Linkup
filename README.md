# LinkUp

## Organizer web prototype

Run the local organizer dashboard with `python3 -m http.server 4173` from the repository root, then open <http://localhost:4173/organizer-web/>. See [organizer-web/README.md](organizer-web/README.md) for prototype scope and tests.

Offline Festival Companion — Android & iOS BLE 1–2 hop store-and-forward messaging, friend radar, passive crowd sensing, and signed organizer broadcasts in strict Airplane Mode (Bluetooth ON).

## Feature Status

| Area | Path | Status | Notes |
| --- | --- | --- | --- |
| BLE-SPEC v1.3.1 Wire Contract | [`docs/SPEC.md`](docs/SPEC.md) | Merged | Frozen GATT UUIDs, chunking, 1–2 hop relay, Hop Trace, Ed25519 BCAST, QR |
| Canonical Fixtures & Seed | [`fixtures/`](fixtures/FORMAT.md) | Merged | Shared `ble-v1.json` (8 deliver/relay + 19 `§10` negative vectors) & `widget-seed.json` |
| Signal Math & Parity Vectors | [`core/signal/`](core/signal/README.md) | Merged | Kalman (`Q=0.125, R=4.0`), CompassGate (`22.5°/3°`), HLL (`p=11`, 2 KB), `parity_vectors.json` |
| Android App | [`android/`](android/) | Merged | BLE transport + 1–2 hop relay, Kotlin signal port, passive HLL, radar/QR/widget UI |
| iOS App | [`ios/`](ios/) | Merged | CoreBluetooth + 1–2 hop relay, Swift signal parity, passive HLL, offline QR scanner, WidgetKit |
| Test Matrix & Demo Script | [`docs/TEST_MATRIX.md`](docs/TEST_MATRIX.md), [`docs/DEMO.md`](docs/DEMO.md) | Merged | Gate 1 green; Gate 2 live 3-phone Airplane-Mode verification in progress |
| Gate 2 Log Analyzer | [`tools/`](tools/README.md) | Merged | `tools/gate2_check.py` grades LOG-v1 JSONL phone exports against Gate 2 rows |

## Build and Test (CI-Equivalent Commands)

### Spec, Fixtures, Signal Math & Gate 2 Tools
Requires Python 3 and Node.js 22+:

```bash
python3 docs/spec_examples.py
python3 fixtures/generate.py --check
python3 fixtures/test_vectors.py
python3 tools/test_gate2_check.py
node --test core/signal/signal.test.mjs
```

### Android
Requires JDK 17 and Android SDK Platform 35 (`ANDROID_HOME` set). Uses the committed Gradle 8.9 wrapper:

```bash
./android/gradlew -p android :app:testDebugUnitTest :app:assembleDebug
```

On Windows PowerShell:

```powershell
.\android\gradlew.bat -p android :app:testDebugUnitTest :app:assembleDebug
```

Debug APK output: `android/app/build/outputs/apk/debug/app-debug.apk` (also published per CI run as artifact `linkup-debug-apk`).

### iOS
Requires macOS with Xcode and XcodeGen (`brew install xcodegen`):

```bash
cd ios
xcodegen generate
xcodebuild -project LinkUp.xcodeproj -scheme LinkUp -sdk iphonesimulator CODE_SIGNING_ALLOWED=NO build
xcodebuild -project LinkUp.xcodeproj -scheme LinkUp -destination "platform=iOS Simulator,name=iPhone 16" CODE_SIGNING_ALLOWED=NO test
```
