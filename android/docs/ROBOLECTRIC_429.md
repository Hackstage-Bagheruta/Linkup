# Robolectric & Maven Central HTTP 429 Resilience (`CI-1` / `692f5662`)

## Failing symptom
On shared CI/dev hosts that share an outbound IP, `repo1.maven.org` can return `HTTP 429 Too Many Requests` when:
1. Gradle resolves plugins or dependencies from `mavenCentral()`, or
2. Robolectric `4.14.1` downloads `org.robolectric:android-all-instrumented` jars at unit-test runtime via its own `MavenDependencyResolver`.

When this happens, pure JVM tests pass while Robolectric tests (`BluetoothStateReceiverTest`, `Audit4LocationPermissionAndGpsTest`, `MeetMapClickBinderTest`, `UplinkOptInTest`) fail with an HTTP 429 download error.

## Fix (opt-in, default CI egress unchanged)

### Option A — Opt-in Maven mirror for Gradle + Robolectric (one flag)
Pass `-PLINKUP_USE_GCS_MAVEN_MIRROR=true` (or export `LINKUP_USE_GCS_MAVEN_MIRROR=true`) to route both Gradle (`android/settings.gradle.kts`) and Robolectric's runtime resolver (`android/app/build.gradle.kts`) through Google's official Maven Central mirror (`https://maven-central.storage-download.googleapis.com/maven2`), keeping `mavenCentral()` as fallback:

```bash
./android/gradlew -p android :app:testDebugUnitTest -PLINKUP_USE_GCS_MAVEN_MIRROR=true
```

To use a custom internal mirror instead, pass `-PLINKUP_MAVEN_MIRROR_URL=https://mirror.example/maven2` (or set `LINKUP_MAVEN_MIRROR_URL`). When neither flag is set, default Maven Central egress is unchanged.

### Option B — One-command pre-seeding into `~/.m2/repository`
Pre-seed all four `android-all-instrumented` jars (`5.0.2_r3-robolectric-r0-i7`, `11-robolectric-6757853-i7`, `14-robolectric-10818077-i7`, `15-robolectric-12650502-i7`) from Google's Maven Central mirror (with `repo1.maven.org` fallback and SHA-512 verification):

```bash
./android/scripts/seed-robolectric-jars.sh
./android/gradlew -p android :app:testDebugUnitTest --offline
```

For fully offline Robolectric runs from a flat jar directory, pass `-PLINKUP_ROBOLECTRIC_DEPENDENCY_DIR=/path/to/jars` (sets both `robolectric.offline=true` and `robolectric.dependency.dir`).

## How to verify
```bash
# 1. Clear cached Robolectric SDK jars
rm -rf ~/.m2/repository/org/robolectric/android-all-instrumented

# 2. Verify either scripted pre-seeding OR opt-in GCS mirror fetch:
./android/scripts/seed-robolectric-jars.sh
./android/gradlew -p android :app:testDebugUnitTest -PLINKUP_USE_GCS_MAVEN_MIRROR=true
```
