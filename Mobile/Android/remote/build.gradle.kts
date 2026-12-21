import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    alias(libs.plugins.kotlin.jvm)
}

java {
    sourceCompatibility = JavaVersion.VERSION_17
    targetCompatibility = JavaVersion.VERSION_17
}

kotlin {
    compilerOptions { jvmTarget.set(JvmTarget.JVM_17) }
}

dependencies {
    // Bouncy Castle's TLS: Android's own TLS has no TLS_PSK_WITH_AES_128_GCM_SHA256, which the
    // Mac's Network.framework listener requires.
    implementation(libs.bouncycastle.tls)
    implementation(libs.bouncycastle.prov)
    api(libs.kotlinx.coroutines.core)
    implementation(libs.kotlinx.serialization.json)
    testImplementation(libs.junit)
}

tasks.test {
    // Opt-in interoperability test against a Mac-side harness; see RemoteInteropTest.
    environment("PHONEUSE_REMOTE_INTEROP", System.getenv("PHONEUSE_REMOTE_INTEROP") ?: "")
    testLogging {
        events("failed", "skipped")
        exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
    }
}
