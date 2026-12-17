import java.io.File

plugins {
    id("com.android.application")
    kotlin("android")
    kotlin("plugin.compose")
    kotlin("plugin.serialization")
}

val repoRootDir = rootProject.projectDir.parentFile
val versionFile = File(repoRootDir, "VERSION")
val bumpVersionScript = File(repoRootDir, "scripts/bump-version.sh")

val isPackagingBuild = gradle.startParameter.taskNames.any { taskName ->
    val simpleName = taskName.substringAfterLast(':')
    val lower = simpleName.lowercase()
    val isTestTask = lower.contains("unittest") || lower.contains("androidtest")
    !isTestTask && (lower.contains("assemble") || lower.contains("bundle") || lower.contains("package"))
}

if (isPackagingBuild &&
    System.getenv("QUICKSCREEN_VERSION_BUMPED") != "1" &&
    System.getenv("QUICKSCREEN_NO_BUMP") != "1" &&
    bumpVersionScript.isFile
) {
    val process = ProcessBuilder(bumpVersionScript.absolutePath)
        .directory(repoRootDir)
        .redirectErrorStream(true)
        .start()
    val output = process.inputStream.bufferedReader().readText().trim()
    val exitCode = process.waitFor()
    if (exitCode != 0) {
        throw GradleException("bump-version.sh failed (exit $exitCode): $output")
    }
    logger.lifecycle("Auto-bumped QuickScreen version to $output")
}

val resolvedVersionName = versionFile
    .takeIf { it.isFile }
    ?.readText()
    ?.trim()
    ?.takeIf { it.isNotEmpty() }
    ?: "1.0.0"

val resolvedVersionCode = run {
    val parts = resolvedVersionName.split(".")
    require(parts.size == 3) {
        "Invalid VERSION '$resolvedVersionName' in ${versionFile.absolutePath}; expected MAJOR.MINOR.PATCH"
    }
    val major = parts[0].toInt()
    val minor = parts[1].toInt()
    val patch = parts[2].toInt()
    require(patch in 0..99) {
        "Invalid patch '$patch' in VERSION '$resolvedVersionName'; max PATCH is 99"
    }
    major * 100_000 + minor * 100 + patch
}

val releaseKeystorePath = System.getenv("QUICKSCREEN_KEYSTORE")?.takeIf { it.isNotBlank() }

android {
    namespace = "com.quickscreen.tv"
    compileSdk = 35
    ndkVersion = "27.2.12479018"

    defaultConfig {
        applicationId = "com.quickscreen.tv"
        minSdk = 24
        targetSdk = 35
        versionCode = resolvedVersionCode
        versionName = resolvedVersionName

        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a")
        }

        externalNativeBuild {
            cmake {
                arguments += listOf("-DANDROID_STL=c++_shared")
                cppFlags += listOf("-std=c++17", "-fexceptions")
            }
        }
    }

    signingConfigs {
        if (releaseKeystorePath != null) {
            create("release") {
                storeFile = file(releaseKeystorePath)
                storePassword = System.getenv("QUICKSCREEN_KEYSTORE_PASSWORD") ?: ""
                keyAlias = System.getenv("QUICKSCREEN_KEY_ALIAS") ?: "quickscreen"
                keyPassword = System.getenv("QUICKSCREEN_KEY_PASSWORD") ?: storePassword
            }
        }
    }

    buildTypes {
        debug {
            applicationIdSuffix = null
            versionNameSuffix = "-debug"
        }
        release {
            isMinifyEnabled = false
            // Never silently fall back to the Android Debug certificate for release builds (S5).
            signingConfig = signingConfigs.findByName("release")
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        isCoreLibraryDesugaringEnabled = true
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    buildFeatures {
        compose = true
        buildConfig = true
        prefab = true
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = "3.22.1"
        }
    }

    packaging {
        resources {
            excludes += setOf(
                "META-INF/INDEX.LIST",
                "META-INF/io.netty.versions.properties",
            )
        }
    }

    testOptions {
        unitTests.isReturnDefaultValues = true
    }
}

tasks.configureEach {
    if (name == "assembleRelease" || name == "bundleRelease" || name == "packageRelease") {
        doFirst {
            if (releaseKeystorePath == null) {
                throw GradleException(
                    "Refusing to build unsigned/debug-signed release APK: set QUICKSCREEN_KEYSTORE, " +
                        "QUICKSCREEN_KEYSTORE_PASSWORD, QUICKSCREEN_KEY_ALIAS, and QUICKSCREEN_KEY_PASSWORD, " +
                        "or run :app:assembleDebug for local/emulator testing.",
                )
            }
            if (!file(releaseKeystorePath).isFile) {
                throw GradleException("QUICKSCREEN_KEYSTORE file does not exist: $releaseKeystorePath")
            }
        }
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs_nio:2.1.4")

    implementation(project(":tv-core"))
    implementation(project(":tv-web"))

    // OpenSSL 1.1.1 Prefab native package required by vendored UxPlay AirPlay/RAOP core
    implementation("com.android.ndk.thirdparty:openssl:1.1.1q-beta-1")

    implementation(platform("androidx.compose:compose-bom:2024.12.01"))
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")

    // Media3 ExoPlayer for AirPlay HLS / MP4 Direct Casting
    val media3Version = "1.5.1"
    implementation("androidx.media3:media3-exoplayer:$media3Version")
    implementation("androidx.media3:media3-exoplayer-hls:$media3Version")
    implementation("androidx.media3:media3-ui:$media3Version")

    // QR Code Generation & Image Loading (PNG/WebP/SVG)
    implementation("com.google.zxing:core:3.5.3")
    implementation("io.coil-kt:coil-compose:2.7.0")
    implementation("io.coil-kt:coil-svg:2.7.0")

    testImplementation("junit:junit:4.13.2")
}
