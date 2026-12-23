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

// Resolve abbreviated Gradle selectors before allocating. Tests and lint may compile
// their dependencies, but only an explicitly requested product build consumes a version.
var buildVersion = versionFile.readText().trim()
gradle.taskGraph.whenReady {
    if (gradle.startParameter.isDryRun) return@whenReady
    val requested = gradle.startParameter.taskNames
    val productTasks = allTasks.filter { task ->
        task.project == project && !task.name.contains("test", ignoreCase = true) &&
            listOf("assemble", "bundle", "package", "install", "compile", "build").any {
                task.name.startsWith(it, ignoreCase = true)
            }
    }
    val building = requested.any { path ->
        val target = path.removePrefix(":").substringBeforeLast(':', "")
        val selector = path.substringAfterLast(':')
        if (target.isNotEmpty() && target != "app") return@any false
        val words = selector.split(Regex("(?=[A-Z])")).filter { it.isNotEmpty() }
        productTasks.any { task ->
            val parts = task.name.split(Regex("(?=[A-Z])")).filter { it.isNotEmpty() }
            task.name.equals(selector, true) || task.name.startsWith(selector, true) ||
                (words.size == parts.size && words.zip(parts).all { (w, p) -> p.startsWith(w, true) })
        }
    }
    if (!building) return@whenReady
    check(bumpVersionScript.canExecute()) { "Missing or non-executable: $bumpVersionScript" }
    val process = ProcessBuilder(bumpVersionScript.absolutePath)
        .directory(repoRootDir)
        .redirectError(ProcessBuilder.Redirect.INHERIT)
        .start()
    val output = process.inputStream.bufferedReader().readText().trim()
    val exitCode = process.waitFor()
    if (exitCode != 0) {
        throw GradleException("bump-version.sh failed (exit $exitCode): $output")
    }
    logger.lifecycle("Auto-bumped QuickScreen version to $output")
    buildVersion = output
}

fun versionCodeFor(resolvedVersionName: String): Int {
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
    return major * 100_000 + minor * 100 + patch
}

val releaseKeystorePath = System.getenv("QUICKSCREEN_KEYSTORE")?.takeIf { it.isNotBlank() }

android {
    namespace = "com.quickscreen.tv"
    // Keep the original photos identical across both receivers.
    sourceSets.getByName("main").assets.srcDir(File(repoRootDir, "licenses"))
    sourceSets.getByName("main").assets.srcDir(File(repoRootDir, "macos/Sources/QuickScreenSystem/StandbyAssets"))
    compileSdk = 35
    ndkVersion = "27.2.12479018"

    defaultConfig {
        applicationId = "com.quickscreen.tv"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        minSdk = 24
        targetSdk = 35
        versionCode = versionCodeFor(buildVersion)
        versionName = buildVersion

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

androidComponents.onVariants { variant ->
    val suffix = if (variant.buildType == "debug") "-debug" else ""
    variant.outputs.forEach { output ->
        output.versionName.set(providers.provider { buildVersion + suffix })
        output.versionCode.set(providers.provider { versionCodeFor(buildVersion) })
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


    implementation(platform("androidx.compose:compose-bom:2024.12.01"))
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")

    // Media3 ExoPlayer for AirPlay HLS / DASH / MP4 Direct Casting
    val media3Version = "1.5.1"
    implementation("androidx.media3:media3-exoplayer:$media3Version")
    implementation("androidx.media3:media3-exoplayer-hls:$media3Version")
    implementation("androidx.media3:media3-exoplayer-dash:$media3Version")
    implementation("androidx.media3:media3-ui:$media3Version")
    implementation("androidx.media3:media3-effect:$media3Version")
    implementation("org.jmdns:jmdns:3.6.5")

    // QR Code Generation & Image Loading (PNG/WebP/SVG)
    implementation("com.google.zxing:core:3.5.3")
    implementation("io.coil-kt:coil-compose:2.7.0")
    implementation("io.coil-kt:coil-svg:2.7.0")

    testImplementation("junit:junit:4.13.2")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("junit:junit:4.13.2")
}

// Runtime coordinates used to regenerate the offline notices in a release checkout.
tasks.register("releaseLicenseInventory") {
    doLast {
        val output = layout.buildDirectory.file("release-dependencies.txt").get().asFile
        output.parentFile.mkdirs()
        val artifacts = configurations.getByName("releaseRuntimeClasspath")
            .resolvedConfiguration.resolvedArtifacts
        output.writeText(artifacts.mapNotNull {
            val id = it.id.componentIdentifier as? org.gradle.api.artifacts.component.ModuleComponentIdentifier
            id?.let { dep -> "${dep.group}:${dep.module}:${dep.version}" }
        }.distinct().sorted().joinToString("\n", postfix = "\n"))
    }
}
