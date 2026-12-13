pluginManagement {
    val gcsMavenMirrorUrl = "https://maven-central.storage-download.googleapis.com/maven2"
    val mirrorUrl: String? = (
        providers.gradleProperty("LINKUP_MAVEN_MIRROR_URL").orNull
            ?: providers.environmentVariable("LINKUP_MAVEN_MIRROR_URL").orNull
        )?.trim()?.takeIf { it.isNotEmpty() }
        ?: if (
            (
                providers.gradleProperty("LINKUP_USE_GCS_MAVEN_MIRROR").orNull
                    ?: providers.environmentVariable("LINKUP_USE_GCS_MAVEN_MIRROR").orNull
                ).equals("true", ignoreCase = true)
        ) {
            gcsMavenMirrorUrl
        } else {
            null
        }
    repositories {
        google()
        mirrorUrl?.let { mirror ->
            maven {
                name = "LinkUpMavenMirror"
                url = uri(mirror)
            }
        }
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    val gcsMavenMirrorUrl = "https://maven-central.storage-download.googleapis.com/maven2"
    val mirrorUrl: String? = (
        providers.gradleProperty("LINKUP_MAVEN_MIRROR_URL").orNull
            ?: providers.environmentVariable("LINKUP_MAVEN_MIRROR_URL").orNull
        )?.trim()?.takeIf { it.isNotEmpty() }
        ?: if (
            (
                providers.gradleProperty("LINKUP_USE_GCS_MAVEN_MIRROR").orNull
                    ?: providers.environmentVariable("LINKUP_USE_GCS_MAVEN_MIRROR").orNull
                ).equals("true", ignoreCase = true)
        ) {
            gcsMavenMirrorUrl
        } else {
            null
        }
    repositories {
        google()
        mirrorUrl?.let { mirror ->
            maven {
                name = "LinkUpMavenMirror"
                url = uri(mirror)
            }
        }
        mavenCentral()
    }
}
rootProject.name = "LinkUp"
include(":app")
