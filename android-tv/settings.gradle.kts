import java.io.File
import java.util.Properties

pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
    plugins {
        kotlin("jvm") version "2.1.0"
        kotlin("android") version "2.1.0"
        kotlin("plugin.serialization") version "2.1.0"
        kotlin("plugin.compose") version "2.1.0"
        id("com.android.application") version "8.7.3"
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}

rootProject.name = "quickscreen-android-tv"

include(":tv-core")
include(":tv-web")

fun hasAndroidSdk(): Boolean {
    val envHome = System.getenv("ANDROID_HOME") ?: System.getenv("ANDROID_SDK_ROOT")
    if (!envHome.isNullOrBlank() && File(envHome).isDirectory) {
        return true
    }
    val localPropsFile = File(rootDir, "local.properties")
    if (localPropsFile.isFile) {
        val props = Properties()
        localPropsFile.inputStream().use { props.load(it) }
        val sdkDir = props.getProperty("sdk.dir")
        if (!sdkDir.isNullOrBlank() && File(sdkDir).isDirectory) {
            return true
        }
    }
    return false
}

if (hasAndroidSdk()) {
    include(":app")
}
