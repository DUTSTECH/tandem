plugins { id("org.jetbrains.kotlin.jvm") }

java { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
kotlin { compilerOptions { jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17 } }

// Test code that plays both the phone and an attacker. Not part of the app.
val harness by sourceSets.creating {
    compileClasspath += sourceSets.main.get().output
    runtimeClasspath += sourceSets.main.get().output
}
configurations[harness.implementationConfigurationName].extendsFrom(configurations.implementation.get())

dependencies { implementation("org.bouncycastle:bcprov-jdk18on:1.87") }

tasks.register<JavaExec>("harness") {
    classpath = harness.runtimeClasspath
    mainClass = "HarnessKt"
    args((project.findProperty("suite") ?: "all").toString(), rootDir.resolve("../mac/.build/debug/tandem-peer").path)
}
