// A stand-in VPN for vpn_test.py. Never part of Tandem. Built only with -PvpnTest.
plugins { id("com.android.application") }
android {
    namespace = "app.tandem.vpntest"; compileSdk = 37; buildToolsVersion = "37.0.0"
    defaultConfig { applicationId = "app.tandem.vpntest"; minSdk = 34; targetSdk = 37; versionCode = 1; versionName = "1" }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
}
