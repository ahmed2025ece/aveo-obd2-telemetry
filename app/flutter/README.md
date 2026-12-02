# Flutter app

Single-file Android dashboard (`lib/main.dart`). It polls the ESP32 at `http://192.168.4.1/data` every 500 ms
(address editable in the app, ⚙ icon). Demo mode simulates data without the car.

## Requirements
- Flutter **3.32+** (Dart 3.8+) – uses `DialogThemeData` and `Switch.activeThumbColor`
- Android phone, joined to the `Aveo_OBD2_Scanner` Wi-Fi network
- Package: `http` only

## Build & run
This repo contains the source (`lib/`, `pubspec.yaml`). The Android platform folder is generated once:

**Windows**
```powershell
cd app\flutter
powershell -ExecutionPolicy Bypass -File .\setup_android.ps1
flutter run
```
**macOS / Linux**
```bash
cd app/flutter
bash setup_android.sh
flutter run
```
The script runs `flutter create` for Android, then adds to `android/app/src/main/AndroidManifest.xml`:
```xml
<uses-permission android:name="android.permission.INTERNET"/>
<application ... android:usesCleartextTraffic="true">
```
(the ESP32 serves plain HTTP, which Android 9+ blocks by default).

Release APK: `flutter build apk --release`.

## Expected `/data` JSON
```json
{"connected":true,"bt":true,"rpm":920,"speed":45,"coolant":89,"battery":13.9,
 "map_kpa":26,"load_pct":10,"throttle_pct":0,"iat_c":47,"proto":"5"}
```
- `connected` = ECU answering. Missing sensors are `null` and shown as `--`.
- Extra keys are ignored. The parser also accepts the Firebase names `coolant_c` / `batt_v`.

## Link states
| Badge | Condition |
|---|---|
| Connected to ECU | `/data` OK and `connected: true` |
| ESP32 reachable – waiting for ECU | `/data` OK and `connected: false` |
| Disconnected | 2 consecutive failed polls (1.5 s timeout) |
| Demo mode | simulated data |

Not displayed yet (already in `/data`): MAP, engine load, throttle, intake air temperature.
