# One-time setup (Windows PowerShell). Run inside app/flutter:
#   powershell -ExecutionPolicy Bypass -File .\setup_android.ps1
# Requires Flutter 3.32+ on PATH. Generates the android/ folder and enables
# plain-HTTP access to the ESP32.

flutter create --org com.example --project-name aveo_obd2_scanner --platforms=android .

$m = "android\app\src\main\AndroidManifest.xml"
$t = Get-Content $m -Raw
if ($t -notmatch 'usesCleartextTraffic') {
  $t = $t -replace '<application', '<application android:usesCleartextTraffic="true"'
}
if ($t -notmatch 'android.permission.INTERNET') {
  $t = $t -replace '<application', "<uses-permission android:name=`"android.permission.INTERNET`"/>`n    <application"
}
Set-Content $m $t

# flutter create may add a default test that references a different app; remove it.
if (Test-Path "test\widget_test.dart") { Remove-Item "test\widget_test.dart" }

flutter pub get
Write-Host "Done. Connect your phone and run: flutter run"
