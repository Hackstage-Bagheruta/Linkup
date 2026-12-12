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

    testOptions {
        unitTests.isReturnDefaultValues = true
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

    testImplementation("junit:junit:4.13.2")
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

val syncSatelliteMap by tasks.registering(Copy::class) {
    from(rootProject.file("../fixtures/map/satellite/nibiru_sentinel2.jpg"))
    from(rootProject.file("../fixtures/map/satellite/nibiru_sentinel2.json"))
    into(layout.buildDirectory.dir("generated/mapAssets/map/satellite"))
}

tasks.named("preBuild") {
    dependsOn(syncFestivalMapAsset)
    dependsOn(syncHeatZones)
    dependsOn(syncSatelliteMap)
}
