#!/usr/bin/env bash
# One-time setup (macOS/Linux). Run inside app/flutter: bash setup_android.sh
set -e
flutter create --org com.example --project-name aveo_obd2_scanner --platforms=android .
M=android/app/src/main/AndroidManifest.xml
grep -q usesCleartextTraffic "$M" || sed -i.bak 's/<application/<application android:usesCleartextTraffic="true"/' "$M"
grep -q android.permission.INTERNET "$M" || sed -i.bak 's#<application#<uses-permission android:name="android.permission.INTERNET"/>\n    <application#' "$M"
rm -f "$M.bak" test/widget_test.dart
flutter pub get
echo "Done. Connect your phone and run: flutter run"
