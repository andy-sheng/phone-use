plugins {
    alias(libs.plugins.android.application) apply false
    alias(libs.plugins.kotlin.android) apply false
    alias(libs.plugins.kotlin.jvm) apply false
    alias(libs.plugins.kotlin.compose) apply false
}

// Outputs go under the repository's .build/, beside the Swift and Python builds.
allprojects {
    layout.buildDirectory.set(rootDir.parentFile.parentFile.resolve(".build/android-client/" + if (this == rootProject) "root" else name))
}
