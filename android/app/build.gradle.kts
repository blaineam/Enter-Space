import java.util.Properties

plugins {
    id("com.android.application")
}

// Version and release signing come from the environment (scripts/build-android.sh
// and CI). Keys are never in the repository.
val appVersion: String = System.getenv("ESL_VERSION")?.removePrefix("v")?.takeIf { it.isNotBlank() } ?: "0.0.0-dev"
// 1.2.3 → 1020399, 1.2.3-rc.4 → 1020353 (49 + 4), 1.2.3-beta.4 → 1020304: a candidate always installs under its
// final version, and each release over the one before it. Every code up to 8.0.0 was 80000 or less.
val appVersionCode: Int = Regex("""(\d+)\.(\d+)\.(\d+)(?:-(beta|rc)\.(\d+))?.*""").matchEntire(appVersion)?.destructured
    ?.let { (major, minor, patch, kind, n) ->
        val pre = if (kind.isEmpty()) 99 else n.toInt().also { require(it in 1..49) { "$kind number must be 1..49" } } + if (kind == "rc") 49 else 0
        major.toInt() * 1_000_000 + minor.toInt() * 10_000 + patch.toInt() * 100 + pre
    } ?: 1

val signing: Properties? = rootProject.file("keystore.properties").takeIf { it.isFile }
    ?.let { f -> Properties().apply { f.inputStream().use { load(it) } } }

kotlin {
    compilerOptions { jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17) }
}

android {
    namespace = "io.github.blaineam.enterspacelight"
    compileSdk = 36

    defaultConfig {
        applicationId = "io.github.blaineam.enterspacelight"
        minSdk = 26
        targetSdk = 36
        versionCode = appVersionCode
        versionName = appVersion
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }
    signingConfigs {
        if (signing != null) create("release") {
            storeFile = file(signing.getProperty("storeFile"))
            storePassword = signing.getProperty("storePassword")
            keyAlias = signing.getProperty("keyAlias")
            keyPassword = signing.getProperty("keyPassword")
        }
    }
    buildTypes {
        release {
            // The engine is native code; shrinking the small Kotlin shell
            // would only risk the names gomobile looks up by reflection.
            isMinifyEnabled = false
            signingConfig = signingConfigs.findByName("release")
        }
        // The Google Play build (an app bundle: ./gradlew bundlePlay). It differs from release only
        // by src/play: Play restricts the battery-optimisation exemption, so it isn't requested.
        create("play") {
            initWith(getByName("release"))
            matchingFallbacks += "release"
            signingConfig = signingConfigs.findByName("release")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    packaging { jniLibs { useLegacyPackaging = true } } // compressed in the APK: a smaller download
    lint {
        // All-files access and the special-use service are deliberate (README, Android); Google Play
        // gets them through its permission declarations.
        disable += setOf("ScopedStorage", "ExpiredTargetSdkVersion")
        warningsAsErrors = false
        abortOnError = true
    }
}

dependencies {
    // The Go engine, built by scripts/build-android.sh.
    implementation(files("libs/engine.aar"))
    // Tests only: the app itself has no third-party Java code.
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
}
