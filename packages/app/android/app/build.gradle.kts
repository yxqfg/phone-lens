plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.lensmate.lens_mate"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.lensmate.lens_mate"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        // Pinned explicitly (was flutter.targetSdkVersion) so a Flutter
        // upgrade cannot silently flip large-screen behavior. 36 triggers the
        // Android 16 change that ignores orientation locks on sw>=600dp
        // screens; mitigated by the manifest property
        // PROPERTY_COMPAT_ALLOW_RESTRICTED_RESIZABILITY (letterboxing) plus
        // the Flutter responsive layout (lib/ui/breakpoints.dart).
        // Do NOT downgrade to 35.
        targetSdk = 36
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
            // Ship ARM64 ONLY (user decision, v1.0.3): phones since ~2018 are
            // arm64; dropping armeabi-v7a removes the second copy of the
            // Flutter engine + ML Kit native libs (~15 MB off the APK).
            // 32-bit-only devices can no longer install. Debug builds keep
            // all ABIs so emulator debugging still works.
            ndk {
                abiFilters.clear()
                abiFilters.add("arm64-v8a")
            }
            // ML Kit registrars are reflectively instantiated; keep rules in
            // proguard-rules.pro stop R8 from stripping them in release builds.
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
