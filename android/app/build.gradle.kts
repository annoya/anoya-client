plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "org.anoya.vpn"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = rootProject.file("ndk-version").readText().trim()

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "io.anoya.app"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildFeatures { aidl = true }

    signingConfigs {
        val keystore = System.getenv("ANDROID_KEYSTORE_PATH").orEmpty()
        if (keystore.isNotEmpty()) {
            create("release") {
                val storePass = System.getenv("ANDROID_KEYSTORE_PASSWORD")
                storeFile = file(keystore)
                storePassword = storePass
                keyAlias = System.getenv("ANDROID_KEY_ALIAS")
                keyPassword = System.getenv("ANDROID_KEY_PASSWORD")?.ifEmpty { null } ?: storePass
            }
        }
    }

    buildTypes {
        release {
            // Without a keystore in the environment, local release builds stay debug-signed.
            signingConfig = signingConfigs.findByName("release") ?: signingConfigs.getByName("debug")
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

val sdkDir = androidComponents.sdkComponents.sdkDirectory
val prepareGo by tasks.registering(Exec::class) {
    workingDir(rootProject.projectDir.parentFile)
    environment("ANDROID_HOME", sdkDir.get().asFile.absolutePath)
    environment("JAVA_HOME", System.getProperty("java.home"))
    val python = if (System.getProperty("os.name").startsWith("Windows")) "python" else "python3"
    commandLine(python, "scripts/ensure-native.py", "android")
}

tasks.named("preBuild") { dependsOn(prepareGo) }

dependencies {
    implementation(files("libs/mihomocore.aar").builtBy(prepareGo))
}
