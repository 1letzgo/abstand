pluginManagement {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories { google(); mavenCentral() }
}
rootProject.name = "abstand"
include(":app")
// Wear-OS-App (eigene APK) und ihr gemeinsames Protokoll mit der Handy-App.
include(":wear", ":watchlink")
