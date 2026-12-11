import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing (publication hardening, 2026-11-18). Signing material
// NEVER lives in git: android/keystore.properties and
// android/owntone-release.keystore are gitignored and backed up in the
// private escrow repo (see tools/keystore/README.md). When absent (CI,
// fresh clones, `flutter run --release` on a dev box) the release type
// falls back to debug signing so those flows keep working — release.sh
// makes an APK that is NOT signed by the release key a fatal publish
// condition, so the fallback can never poison a published artifact.
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("keystore.properties")
val hasKeystore = keystorePropertiesFile.exists()
if (hasKeystore) {
    keystorePropertiesFile.inputStream().use { keystoreProperties.load(it) }
}

android {
    namespace = "dev.educoder.owntone_remote"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = JavaVersion.VERSION_17.toString()
    }

    defaultConfig {
        applicationId = "dev.educoder.owntone_remote"
        // D11: targetSdk 36, minSdk 26. No Google Play Services.
        minSdk = 26
        targetSdk = 36
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            if (hasKeystore) {
                storeFile = rootProject.file(keystoreProperties["storeFile"] as String)
                storePassword = keystoreProperties["storePassword"] as String
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
            }
        }
    }

    buildTypes {
        release {
            signingConfig =
                if (hasKeystore) {
                    signingConfigs.getByName("release")
                } else {
                    signingConfigs.getByName("debug")
                }
        }
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Issue #108 (honest-card): AudioServiceBridge.java — in audio_service's
    // own package, like the field it reaches — calls stopForeground on
    // audio_service's package-private AudioService.instance. javac must
    // complete AudioService's superclass chain (androidx.media.
    // MediaBrowserServiceCompat) to resolve that call, and audio_service
    // declares androidx.media as `implementation`, which Gradle hides from
    // consumers' compile classpath. compileOnly = compile-time visibility
    // only; the class is already in the runtime APK via audio_service.
    // Version pinned to match audio_service 0.18.19's declaration; if an
    // audio_service upgrade moves it, this line breaks the build loudly
    // rather than the bridge silently failing at runtime.
    compileOnly("androidx.media:media:1.7.0")
}
