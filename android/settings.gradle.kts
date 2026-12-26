pluginManagement { repositories { google(); mavenCentral(); gradlePluginPortal() } }
dependencyResolutionManagement {
    repositoriesMode = RepositoriesMode.FAIL_ON_PROJECT_REPOS
    repositories { google(); mavenCentral() }
}
rootProject.name = "Tandem"
include(":core")
if (file("app/build.gradle.kts").exists()) include(":app")
if (providers.gradleProperty("vpnTest").isPresent) include(":vpntest")
