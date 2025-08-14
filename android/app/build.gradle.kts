plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.example.tracking_app"
    compileSdk = flutter.compileSdkVersion

    // ✅ ფიქსი: აიძულე NDK 27.0.12077973 (flutter.ndkVersion-ის ნაცვლად)
    ndkVersion = "27.0.12077973"

    defaultConfig {
        applicationId = "com.example.tracking_app"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // ✅ Java 17 (მოაშორებს obsolete Java 8 warning-ს)
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }

    buildTypes {
        release {
            // Debug key დროებით, რომ `flutter run --release` იმუშაოს
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

flutter {
    source = "../.."
}
