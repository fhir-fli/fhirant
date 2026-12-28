import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

android {
    namespace = "dev.fhirfli.fhirant"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "dev.fhirfli.fhirant.app"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            keyAlias = keystoreProperties["keyAlias"] as String?
            keyPassword = keystoreProperties["keyPassword"] as String?
            storeFile = keystoreProperties["storeFile"]?.let { file(it as String) }
            storePassword = keystoreProperties["storePassword"] as String?
        }
    }

    buildTypes {
        release {
            // Never the debug key: a release signed with it installs over
            // nothing real and can be replaced by anyone holding the public
            // debug key (HIPAA risk R6, hipaa-program 02-risk-analysis.md).
            // Without key.properties the release is left unsigned here and
            // the signing tasks below stop the build. The check runs only
            // when a release is packaged, so configuring the project (the
            // osv job's dependency lock, tool/android_release_lock.sh) still
            // works without the key.
            if (keystorePropertiesFile.exists()) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
    }
}

val requireReleaseKey = tasks.register("requireReleaseKey") {
    val keyFile = keystorePropertiesFile
    doLast {
        if (!keyFile.exists()) {
            throw GradleException(
                "No release signing key: ${keyFile.path} is missing. A release " +
                    "build is never signed with the debug key (HIPAA risk R6).",
            )
        }
    }
}
// packageRelease writes the APK and signReleaseBundle signs the app bundle;
// either would ship a release.
tasks.matching { it.name == "packageRelease" || it.name == "signReleaseBundle" }
    .configureEach { dependsOn(requireReleaseKey) }

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    // BiometricPrompt, for the screen-lock prompt the store lock asks for
    // (StoreVault.kt), as scarab uses it.
    implementation("androidx.biometric:biometric:1.1.0")
}
