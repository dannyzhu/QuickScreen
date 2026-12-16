plugins {
    id("com.android.application") apply false
    kotlin("jvm") apply false
    kotlin("android") apply false
    kotlin("plugin.compose") apply false
    kotlin("plugin.serialization") apply false
}

allprojects {
    group = "com.quickscreen.tv"
    version = "1.0.0"
}
