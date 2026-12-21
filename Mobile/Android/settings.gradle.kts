pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}

rootProject.name = "phone-use-android"

// `remote` is the Mac protocol (TLS-PSK transport, pairing, messages) as a plain JVM library,
// like PhoneUseRemote for the iPhone app; `app` is the Compose front end that uses it.
include(":remote", ":app")
