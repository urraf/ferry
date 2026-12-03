import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

/*
 * Play upload signing. Never committed: values come from environment variables first, then from
 * ~/.ferry-signing/signing.properties (chmod 600, outside the repo). The password is normally
 * only in the macOS Keychain; android/release-play.sh exports it for one build.
 *
 *   FERRY_UPLOAD_STORE_FILE      / storeFile       (default ~/.ferry-signing/ferry-upload.jks)
 *   FERRY_UPLOAD_KEY_ALIAS       / keyAlias        (default "upload")
 *   FERRY_UPLOAD_STORE_PASSWORD  / storePassword   (prefer the env var; avoid writing it to the file)
 *   FERRY_UPLOAD_KEY_PASSWORD    / keyPassword     (defaults to the store password, PKCS12)
 */
val signingHome = File(System.getProperty("user.home"), ".ferry-signing")
val signingProps = Properties().apply {
    val f = File(signingHome, "signing.properties")
    if (f.isFile) f.inputStream().use { load(it) }
}
fun signingValue(env: String, key: String): String? =
    System.getenv(env)?.takeIf { it.isNotBlank() } ?: signingProps.getProperty(key)?.takeIf { it.isNotBlank() }

val uploadStoreFile = File(signingValue("FERRY_UPLOAD_STORE_FILE", "storeFile") ?: File(signingHome, "ferry-upload.jks").path)
val uploadStorePassword = signingValue("FERRY_UPLOAD_STORE_PASSWORD", "storePassword")
val uploadKeyPassword = signingValue("FERRY_UPLOAD_KEY_PASSWORD", "keyPassword") ?: uploadStorePassword
val uploadKeyAlias = signingValue("FERRY_UPLOAD_KEY_ALIAS", "keyAlias") ?: "upload"
val hasUploadKey = uploadStoreFile.isFile && uploadStorePassword != null

android {
    namespace = "app.ferry.android"
    compileSdk = 36

    defaultConfig {
        applicationId = "app.ferry.android"
        minSdk = 29
        targetSdk = 36
        versionCode = 3
        versionName = "1.1"
    }

    signingConfigs {
        if (hasUploadKey) {
            create("upload") {
                storeFile = uploadStoreFile
                storePassword = uploadStorePassword
                keyAlias = uploadKeyAlias
                keyPassword = uploadKeyPassword
            }
        }
    }

    flavorDimensions += "dist"
    productFlavors {
        // GitHub / website sideload build: unchanged behaviour, debug-key signed so existing installs update.
        create("full") {
            dimension = "dist"
            buildConfigField("boolean", "PLAY_BUILD", "false")
            signingConfig = signingConfigs.getByName("debug")
        }
        // Google Play build: no USE_FULL_SCREEN_INTENT / QUERY_ALL_PACKAGES / REQUEST_IGNORE_BATTERY_OPTIMIZATIONS
        // (see src/play/AndroidManifest.xml), signed with the upload key; Play App Signing re-signs it.
        create("play") {
            dimension = "dist"
            buildConfigField("boolean", "PLAY_BUILD", "true")
            if (hasUploadKey) signingConfig = signingConfigs.getByName("upload")
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"))
            // Signing comes from the flavor: full = debug key (directly installable), play = upload key.
        }
    }

    // Play delivers one standalone APK (no density/language splits), so "Share Ferry" can send the
    // installed base.apk to a friend and it installs on its own. The app is ~3 MB; splits would save little.
    bundle {
        language { enableSplit = false }
        density { enableSplit = false }
        abi { enableSplit = false }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    buildFeatures {
        compose = true
        buildConfig = true
    }
    packaging {
        resources.excludes += "/META-INF/{AL2.0,LGPL2.1}"
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

dependencies {
    val composeBom = platform("androidx.compose:compose-bom:2025.10.00")
    implementation(composeBom)
    implementation("androidx.core:core-ktx:1.17.0")
    implementation("androidx.activity:activity-compose:1.11.0")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.9.4")
    implementation("androidx.lifecycle:lifecycle-process:2.9.4")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
    debugImplementation("androidx.compose.ui:ui-tooling")
    testImplementation("junit:junit:4.13.2")
}

// Fail loudly instead of producing an unsigned Play bundle when the upload key isn't available.
tasks.matching { it.name == "signPlayReleaseBundle" || it.name == "packagePlayRelease" }.configureEach {
    doFirst {
        if (!hasUploadKey) throw GradleException(
            "Play upload key not configured. Run android/release-play.sh, or set FERRY_UPLOAD_STORE_PASSWORD " +
                "(and optionally FERRY_UPLOAD_STORE_FILE / FERRY_UPLOAD_KEY_ALIAS) or ~/.ferry-signing/signing.properties."
        )
    }
}
