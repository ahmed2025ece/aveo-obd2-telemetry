#pragma once
// Copy this file to "secrets.h" (same folder) and fill in your values.
// secrets.h is listed in .gitignore and must never be committed.

// Home/router Wi-Fi used ONLY for uploading to Firebase (ESP32 acts as a station).
#define WIFI_SSID   "YOUR_WIFI_SSID"
#define WIFI_PASS   "YOUR_WIFI_PASSWORD"

// Local access point the phone joins to read live data from http://192.168.4.1/data
#define AP_SSID     "Aveo_OBD2_Scanner"
#define AP_PASS     "change-me-8chars-min"   // WPA2 needs >= 8 characters

// Firebase Realtime Database (host only, no https://, no trailing slash)
#define FB_HOST     "YOUR-PROJECT-default-rtdb.REGION.firebasedatabase.app"
#define FB_DB_ROOT  "/cars/chevrolet_aveo_2010"
// Optional: legacy database secret / token appended as ?auth=... Leave "" if rules are open (not recommended).
#define FB_AUTH     ""

// ELM327 Bluetooth adapter
#define ELM_PIN        "1234"                         // most clones: 1234 or 0000
#define ELM_MAC_BYTES  {0x00,0x00,0x00,0x00,0x00,0x00} // find it in your phone's BT settings or a BT scanner app
