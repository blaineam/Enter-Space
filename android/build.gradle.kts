// Kotlin is built into AGP 9; this pins the Kotlin Gradle plugin it uses to 2.4.21.
buildscript {
    dependencies {
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:2.4.21")
    }
}

plugins {
    id("com.android.application") version "9.5.3" apply false
}
