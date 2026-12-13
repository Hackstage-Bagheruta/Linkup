import java.time.Instant
import java.time.temporal.ChronoUnit

plugins {
    id("com.android.application") version "8.7.3"
    id("org.jetbrains.kotlin.android") version "2.0.21"
}

android {
    namespace = "org.linkup.app"
    compileSdk = 35

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    defaultConfig {
        applicationId = "org.linkup.app"
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "1.0"
    }

    buildFeatures {
        buildConfig = true
    }

    // UPLINK-ANDROID: ONE declaration of the cloud backend origin, applied to every variant
    // (debug + release) from `defaultConfig`, so the two can never drift. Kotlin reads it only via
    // `UplinkConfig` (org.linkup.app.uplink.UplinkConfig), which means no other host literal exists
    // in the app sources. Override per machine/CI with `UPLINK_BASE_URL=` in gradle.properties or
    // `-PUPLINK_BASE_URL=https://host[:port]`.
    val uplinkBaseUrl = (project.findProperty("UPLINK_BASE_URL") as String?)
        ?.trim()
        ?.takeIf { it.isNotEmpty() }
        ?: "https://linkup.zuik.us.to"
    require(uplinkBaseUrl.startsWith("https://", ignoreCase = true)) {
        "UPLINK_BASE_URL must be an https:// origin (got '$uplinkBaseUrl'): the LinkUp backend is never " +
            "reached over plaintext HTTP."
    }
    defaultConfig.buildConfigField("String", "UPLINK_BASE_URL", "\"$uplinkBaseUrl\"")

    // FIELD-BUILD (deliverable: "how do I confirm the version in-app"). `versionCode 1` / `versionName
    // "1.0"` are identical in every build this project has ever produced, so the handset cannot tell one
    // APK from another and neither can the person holding it. These two fields stamp the artifact with the
    // commit it was built from and when, and Settings renders them. Both are best-effort: a build tree with
    // no git (a tarball, a shallow CI checkout) gets "unknown" instead of a failure.
    val buildGitSha: String = (project.findProperty("BUILD_GIT_SHA") as String?)
        ?.trim()?.takeIf { it.isNotEmpty() }
        ?: runCatching {
            val proc = ProcessBuilder("git", "rev-parse", "HEAD")
                .directory(rootDir)
                .redirectErrorStream(true)
                .start()
            val out = proc.inputStream.bufferedReader().readText().trim()
            if (proc.waitFor() == 0 && out.length >= 7) out.take(12) else "unknown"
        }.getOrDefault("unknown")
    // `java.time.Instant` via an explicit import at the top of this file: a bare `java.…` reference here
    // resolves against Gradle's `java` extension, not the JDK package.
    val buildStampUtc: String = Instant.now().truncatedTo(ChronoUnit.SECONDS).toString()
    defaultConfig.buildConfigField("String", "BUILD_GIT_SHA", "\"$buildGitSha\"")
    defaultConfig.buildConfigField("String", "BUILD_STAMP_UTC", "\"$buildStampUtc\"")

    testOptions {
        unitTests.isReturnDefaultValues = true
        // PARITY 7ba130d0: the widget test inflates both RemoteViews layouts through the real
        // RemoteViews.apply() path, which needs the merged resources in the unit-test runtime.
        unitTests.isIncludeAndroidResources = true
        unitTests.all { test ->
            // CI-1 (692f5662): opt-in mirror/offline controls for Robolectric's runtime
            // MavenDependencyResolver so HTTP 429 from repo1.maven.org does not fail tests.
            val gcsMirror = "https://maven-central.storage-download.googleapis.com/maven2"
            val mirrorUrl = (
                (project.findProperty("LINKUP_MAVEN_MIRROR_URL") as String?)
                    ?: System.getenv("LINKUP_MAVEN_MIRROR_URL")
                )?.trim()?.takeIf { it.isNotEmpty() }
                ?: if (
                    (
                        (project.findProperty("LINKUP_USE_GCS_MAVEN_MIRROR") as String?)
                            ?: System.getenv("LINKUP_USE_GCS_MAVEN_MIRROR")
                        ).equals("true", ignoreCase = true)
                ) {
                    gcsMirror
                } else {
                    null
                }
            if (mirrorUrl != null) {
                test.systemProperty("robolectric.dependency.repo.url", mirrorUrl)
                test.systemProperty("robolectric.dependency.repo.id", "linkup-maven-mirror")
            }
            val depDir = (
                (project.findProperty("LINKUP_ROBOLECTRIC_DEPENDENCY_DIR") as String?)
                    ?: System.getenv("LINKUP_ROBOLECTRIC_DEPENDENCY_DIR")
                )?.trim()?.takeIf { it.isNotEmpty() }
            if (depDir != null) {
                test.systemProperty("robolectric.offline", "true")
                test.systemProperty("robolectric.dependency.dir", depDir)
            }
            // DEVICE-API live rehearsal (`DeviceApiLiveRoundTripTest`): opt-in only. Nothing is set for a
            // normal run, so the suite stays hermetic and offline; passing
            // `-PLINKUP_DEVICEAPI_LIVE=https://host` (or the env var of the same name) is what makes the
            // one real round trip against a running `server/org` execute.
            val deviceApiLive = (
                (project.findProperty("LINKUP_DEVICEAPI_LIVE") as String?)
                    ?: System.getenv("LINKUP_DEVICEAPI_LIVE")
                )?.trim()?.takeIf { it.isNotEmpty() }
            if (deviceApiLive != null) {
                test.systemProperty("linkup.deviceapi.live", deviceApiLive)
            }
        }
    }

    sourceSets {
        getByName("main") {
            assets.srcDir(layout.buildDirectory.dir("generated/mapAssets"))
        }
    }

    packaging {
        resources {
            excludes += setOf(
                "META-INF/versions/9/OSGI-INF/MANIFEST.MF",
                "META-INF/LICENSE*",
                "META-INF/NOTICE*"
            )
        }
    }
}

dependencies {
    implementation("org.bouncycastle:bcprov-jdk18on:1.79")
    implementation("com.google.zxing:core:3.5.3")
    implementation("org.maplibre.gl:android-sdk:12.3.1")
    implementation("androidx.core.uwb:uwb:1.0.0-alpha10")

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.7.3")
    testImplementation("org.json:json:20240303")
    testImplementation("org.robolectric:robolectric:4.14.1")
}

val syncFestivalMapAsset by tasks.registering(Copy::class) {
    val repoNibiruFile = rootProject.file("../fixtures/map/nibiru.geojson")
    val repoHaloFile = rootProject.file("../fixtures/map/halo.geojson")
    val repoVenuesFile = rootProject.file("../fixtures/map/venues.json")
    val sampleMapFile = file("src/main/map_sample/nibiru_sample.geojson")

    from(if (repoNibiruFile.exists()) repoNibiruFile else sampleMapFile) {
        rename { "nibiru.geojson" }
    }
    if (repoHaloFile.exists()) {
        from(repoHaloFile)
    }
    if (repoVenuesFile.exists()) {
        from(repoVenuesFile)
    }
    into(layout.buildDirectory.dir("generated/mapAssets/map"))
}

val syncHeatZones by tasks.registering(Copy::class) {
    from(rootProject.file("../fixtures/map/heat_zones.json"))
    into(layout.buildDirectory.dir("generated/mapAssets/map"))
}

tasks.named("preBuild") {
    dependsOn(syncFestivalMapAsset)
    dependsOn(syncHeatZones)
}
