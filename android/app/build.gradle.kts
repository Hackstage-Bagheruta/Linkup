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
    implementation("androidx.core.uwb:uwb:1.0.0-alpha10")

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.7.3")
    testImplementation("org.json:json:20240303")
}

val syncFestivalMapAsset by tasks.registering(Copy::class) {
    val repoMapFile = rootProject.file("../fixtures/map/nibiru.geojson")
    val sampleMapFile = file("src/main/map_sample/nibiru_sample.geojson")
    from(if (repoMapFile.exists()) repoMapFile else sampleMapFile)
    into(layout.buildDirectory.dir("generated/mapAssets/map"))
    rename { "nibiru.geojson" }
}

tasks.named("preBuild") {
    dependsOn(syncFestivalMapAsset)
}
