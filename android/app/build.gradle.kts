plugins {
    id("com.android.application")
}

android {
    namespace = "dev.extend.tablet"
    compileSdk = 36

    defaultConfig {
        applicationId = "dev.extend.tablet"
        minSdk = 26
        targetSdk = 36
        // The Mac app reinstalls the tablet app when its bundled copy has a higher versionCode.
        versionCode = 2
        versionName = "0.1.1"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }
}

dependencies {
    testImplementation("junit:junit:4.13.2")
}
