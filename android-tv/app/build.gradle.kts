plugins {
    id("com.android.application")
    kotlin("android")
    kotlin("plugin.compose")
    kotlin("plugin.serialization")
}

val releaseKeystorePath = System.getenv("QUICKSCREEN_KEYSTORE")?.takeIf { it.isNotBlank() }

android {
    namespace = "com.quickscreen.tv"
    compileSdk = 35
    ndkVersion = "27.2.12479018"

    defaultConfig {
        applicationId = "com.quickscreen.tv"
        minSdk = 26
        targetSdk = 35
        versionCode = 100
        versionName = "1.0.0"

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
