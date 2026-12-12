plugins {
    id("com.android.application") version "8.7.3"
    id("org.jetbrains.kotlin.android") version "2.0.21"
}
android {
    namespace = "org.linkup.app"
    compileSdk = 35
    defaultConfig {
        applicationId = "org.linkup.app"
        minSdk = 26
        targetSdk = 35
    }
}
