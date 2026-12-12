# Linkup
LinkUp — Offline Festival Companion (BLE, Android &amp; iOS, Airplane Mode)

## Build and run

**Android:** Install JDK 17, Gradle 8.9, and Android SDK Platform 35. Set
`ANDROID_HOME` to the SDK path, then run `gradle -p android :app:assembleDebug`.
Open `android/` in Android Studio to launch the app on a device or emulator.

**iOS:** On macOS with Xcode and XcodeGen, run `cd ios && xcodegen generate`.
Open `LinkUp.xcodeproj`, select an iOS simulator, and run the LinkUp scheme.
For a command-line simulator build, run
`xcodebuild -project LinkUp.xcodeproj -scheme LinkUp -sdk iphonesimulator CODE_SIGNING_ALLOWED=NO build`.
