plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.yingbox.player"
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
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.yingbox.player"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    packaging {
        // 只保留 arm64：x86_64 仅模拟器用，v7a 连 ijkplayer 的 so 都没有。
        // 注意 flutter gradle 插件会按 target-platform 重新注入 ABI，
        // 所以这里在打包层通配符剔除，任何构建方式都生效。
        jniLibs {
            excludes += setOf(
                "lib/armeabi-v7a/**",
                "lib/x86_64/**",
                "lib/x86/**",
                // Flutter debug 引擎自带的 Vulkan 校验层，纯调试用途，剔除省 14.5MB
                "lib/arm64-v8a/libVkLayer_khronos_validation.so",
            )
        }
    }

    signingConfigs {
        // 与原生版同一把签名钥匙（app/yingbox.jks，*.jks 已被 .gitignore 排除），
        // 保证 Flutter 包与蒲公英发布的原生包同包名同签名，可互相覆盖升级
        create("release") {
            storeFile = file("yingbox.jks")
            storePassword = "yingbox1124"
            keyAlias = "yingbox"
            keyPassword = "yingbox1124"
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("release")
        }
    }
}

flutter {
    source = "../.."
}
