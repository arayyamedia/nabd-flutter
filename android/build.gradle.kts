group = "com.arayya.nabd"
version = "1.0.0"

buildscript {
    // the OLDEST versions this plugin supports: the script is compiled against these, and a host app's newer AGP/Kotlin
    // runs it (a newer classpath here would break apps on AGP 8)
    val kotlinVersion = "2.2.20"
    repositories {
        google()
        mavenCentral()
    }

    dependencies {
        classpath("com.android.tools.build:gradle:8.11.1")
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:$kotlinVersion")
    }
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

plugins {
    id("com.android.library")
}

// Kotlin works on every host app: AGP 9+ compiles Kotlin itself (built-in Kotlin), and Flutter applies the Kotlin
// plugin when an AGP 9 app turns built-in Kotlin off; apps on AGP 8 or older (older Flutter) get it applied here.
if (com.android.Version.ANDROID_GRADLE_PLUGIN_VERSION.substringBefore('.').toInt() < 9) {
    apply(plugin = "org.jetbrains.kotlin.android")
}

android {
    namespace = "com.arayya.nabd"

    compileSdk = 36

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main") {
            java.srcDirs("src/main/kotlin")
        }
    }

    defaultConfig {
        minSdk = 24
    }
}

tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinCompile>().configureEach {
    compilerOptions.jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
}

dependencies {
    // FCM only (the pipe); no Analytics, no other Firebase
    implementation("com.google.firebase:firebase-messaging:24.1.2")
    implementation("androidx.core:core:1.9.0")
}
