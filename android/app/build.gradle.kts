import java.util.Properties

plugins { id("com.android.application") }

val signing = Properties().apply { rootProject.file("keystore.properties").takeIf { it.exists() }?.inputStream()?.use(::load) }

// The same version as the Mac app: one more for every commit.
val version = providers.exec { workingDir(rootDir.parentFile); commandLine("./version.sh") }.standardOutput.asText.get().trim().split(" ")

android {
    namespace = "app.tandem"
    compileSdk = 37
    buildToolsVersion = "37.0.0"
    defaultConfig {
        applicationId = "app.tandem"
        minSdk = 34
        targetSdk = 37
        versionCode = version[1].toInt()
        versionName = version[0]
    }
    signingConfigs {
        if (signing.isNotEmpty()) create("release") {
            storeFile = rootProject.file(signing.getProperty("file")); storePassword = signing.getProperty("password")
            keyAlias = "tandem"; keyPassword = signing.getProperty("password")
        }
    }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
            signingConfig = signingConfigs.findByName("release")
        }
        debug { applicationIdSuffix = ".debug" }
    }
    buildFeatures { buildConfig = true }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
    packaging { resources.excludes += listOf("META-INF/**", "org/bouncycastle/**") }
}

dependencies {
    implementation(project(":core"))
    implementation("com.google.zxing:core:3.6.0")
}
