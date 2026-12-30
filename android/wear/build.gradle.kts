import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.serialization")
}

fun gitCommitCount(): Int = runCatching {
    providers.exec { commandLine("git", "rev-list", "--count", "HEAD") }.standardOutput.asText.get().trim().toInt()
}.getOrDefault(1)

/** Gleiche Versionsquelle wie `:app` und iOS. */
fun iosMarketingVersion(): String = runCatching {
    val pbx = rootProject.file("../abstand.xcodeproj/project.pbxproj").readText()
    Regex("MARKETING_VERSION = ([^;]+);").find(pbx)!!.groupValues[1].trim()
}.getOrDefault("0.0")

// Wear-OS-App. Sie spricht nur mit einer Handy-App gleicher Kennung und gleicher Signatur, daher
// dieselbe `applicationId` und dieselben Schlüssel wie in `:app`.
android {
    namespace = "de.letzgo.abstand.wear"
    compileSdk = 36
    defaultConfig {
        applicationId = "de.letzgo.abstand"
        minSdk = 30
        targetSdk = 35
        // Google Play verlangt für die Uhr eigene Nummern: Handy-Nummer + 1.000.000.
        versionCode = 1_000_000 + ((project.findProperty("abstandVersionCode") as String?)?.toIntOrNull() ?: gitCommitCount())
        versionName = iosMarketingVersion()
    }
    flavorDimensions += "distribution"
    productFlavors {
        create("sideload") { dimension = "distribution" }
        create("play") { dimension = "distribution" }
    }
    val signingFile = file("${System.getProperty("user.home")}/Library/Application Support/abstand-signing/keystore.properties")
    signingConfigs {
        if (signingFile.exists()) create("upload") {
            val props = Properties().apply { signingFile.inputStream().use { load(it) } }
            storeFile = file(props.getProperty("storeFile"))
            storePassword = props.getProperty("storePassword")
            keyAlias = props.getProperty("keyAlias")
            keyPassword = props.getProperty("keyPassword")
        }
    }
    productFlavors.getByName("sideload").signingConfig = signingConfigs.getByName("debug")
    signingConfigs.findByName("upload")?.let { productFlavors.getByName("play").signingConfig = it }
    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    buildFeatures { compose = true }
    testOptions { unitTests.isReturnDefaultValues = true }
}

dependencies {
    implementation(project(":watchlink"))
    implementation(platform("androidx.compose:compose-bom:2024.12.01"))
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.activity:activity-compose:1.9.3")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.material:material-icons-extended")
    val wearCompose = "1.4.1"
    implementation("androidx.wear.compose:compose-material:$wearCompose")
    implementation("androidx.wear.compose:compose-foundation:$wearCompose")
    implementation("androidx.wear.compose:compose-navigation:$wearCompose")
    implementation("com.google.android.gms:play-services-wearable:19.0.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-play-services:1.9.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-guava:1.9.0")
    val media3 = "1.5.1"
    implementation("androidx.media3:media3-exoplayer:$media3")
    implementation("androidx.media3:media3-session:$media3")
    // Nur für den Hinweis „Kopfhörer verbinden“ (WearUnsuitableOutputPlaybackSuppressionResolverListener).
    implementation("androidx.media3:media3-ui:$media3")
    testImplementation("junit:junit:4.13.2")
}
