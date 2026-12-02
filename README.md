# Aveo OBD2 Telemetry

Remote vehicle telemetry for a **2010 Chevrolet Aveo** (K-Line / ISO 14230-4 KWP2000, ELM327 protocol 5).
An ESP32 reads sensors from an ELM327 Bluetooth adapter, serves them live to a Flutter app over its own Wi-Fi
access point, and uploads them to Firebase Realtime Database for history and remote checking.

🎥 **Live test on the real car**

https://github.com/user-attachments/assets/8966ae8b-87e1-4166-928e-75dcc3d233ad


| ELM327 v1.5 (Bluetooth) | ESP32 NodeMCU (ESP-32S) |
|---|---|
| <img src="docs/images/elm327.png" width="260"> | <img src="docs/images/esp32.png" width="260"> |

## Features
- Live dashboard: RPM, speed, coolant temperature, battery voltage (Flutter, Android)
- Cloud logging to Firebase: every reading, plus a **last known reading** that survives the ESP32 going offline
- Link status: whether the ESP32 is Bluetooth-connected to the adapter and whether the ECU is answering
- Remote check: see when the car was last online from anywhere with internet
- Resilient firmware: automatic protocol detection (cached in flash), BT reconnect back-off, heap-aware TLS upload
- Demo mode (simulated data) in the app, for testing the UI without the car

## Architecture

```
 2010 Aveo ECU ──K-Line (KWP2000, proto 5)── ELM327 v1.5
                                                 │ Bluetooth Classic SPP
                                                 ▼
                                   ESP32-D0WD-V3 (single FreeRTOS task)
                                     ├─ Wi-Fi AP  "Aveo_OBD2_Scanner" ──HTTP GET /data──► Flutter app (live)
                                     └─ Wi-Fi STA (router) ──HTTPS/TLS REST──► Firebase Realtime DB
                                                                              ├─ /cars/chevrolet_aveo_2010/live.json    (PUT, last reading)
                                                                              └─ /cars/chevrolet_aveo_2010/history.json (POST, every 10th upload)
```

- **The Flutter app reads only from the ESP32** (`http://192.168.4.1/data`). Firebase is write-only from the device's point of view
  (history / last reading / remote inspection in the Firebase console).
- The phone must be joined to the ESP32's AP while using the live dashboard.
- Details: [docs/architecture.md](docs/architecture.md)

## Repository layout

```
firmware/esp32/aveo_obd2/   ESP32 sketch + secrets.example.h
app/flutter/                Flutter app (see app/flutter/README.md)
docs/                       architecture, troubleshooting, security, Firebase setup
assets/demo/                (reserved for screenshots / thumbnails)
```

## Hardware
- ESP32 dev board (ESP32-D0WD-V3)
- ELM327 v1.5 Bluetooth adapter (clone), plugged into the car's OBD-II port
- 2010 Chevrolet Aveo (or any K-Line/KWP2000 car, protocol 5)
- Android phone (tested target: 412×915 dp screen)

> The ELM327 Mini can read data on its own with any OBD app. Here it is used purely as a Bluetooth bridge,
> because the cheap Mini version exposes no UART to wire to the ESP32.

## Firmware setup (Arduino IDE)
1. Install **ESP32 board package** (Espressif) and select:
   - Board: **ESP32 Dev Module**
   - Partition Scheme: **Huge APP (3MB No OTA/1MB SPIFFS)**
2. Copy `firmware/esp32/aveo_obd2/secrets.example.h` → `secrets.h` and fill in Wi-Fi, AP password, Firebase host, ELM327 MAC/PIN.
3. Open `aveo_obd2.ino`, upload, open Serial Monitor at **115200**.
4. Test from a phone browser joined to the AP: `http://192.168.4.1/data`.

Finding the ELM327 MAC: pair it with a phone first (PIN `1234` or `0000`) and read the address from Bluetooth device details
or a BT scanner app.

## Firebase setup
1. Create a project → **Realtime Database** → create database (location of your choice).
2. Copy the host (e.g. `xxxx-default-rtdb.europe-west1.firebasedatabase.app`) into `FB_HOST`.
3. **Secure it** before real use – see [docs/firebase-rules.md](docs/firebase-rules.md). Test-mode (open) rules let anyone write.

## Flutter app setup
Requires Flutter **3.32+**. The repo ships the source; generate the Android folder once with the included script:

```powershell
cd app\flutter
powershell -ExecutionPolicy Bypass -File .\setup_android.ps1   # (macOS/Linux: bash setup_android.sh)
flutter run
```
The script also enables plain-HTTP access to the ESP32 (`INTERNET` permission + `usesCleartextTraffic`).
Details: [app/flutter/README.md](app/flutter/README.md).

## Telemetry reference

| Field | OBD PID / command | Decoding | Unit |
|---|---|---|---|
| `rpm` | `010C` | ((A×256)+B)/4 | rpm |
| `speed` | `010D` | A | km/h |
| `coolant_c` | `0105` | A − 40 | °C |
| `map_kpa` | `010B` | A | kPa |
| `load_pct` | `0104` | A×100/255 | % |
| `throttle_pct` | `0111` | A×100/255 | % |
| `iat_c` | `010F` | A − 40 | °C |
| `batt_v` | `ATRV` (adapter voltage) | parsed float | V |

Meta fields: `connected` (= `ecu`: ECU answering), `bt` (Bluetooth up now), `ecu` (fresh ECU data, < 25 s old), `proto`
(active OBD protocol), `uptime_ms`, `free_heap`, `ts` (Firebase server timestamp).
Unavailable values are written as JSON `null`.

**Two JSON shapes** (same data, different consumers):

| | Firebase (`live.json`) | Local `/data` (app) |
|---|---|---|
| coolant | `coolant_c` | `coolant` |
| battery | `batt_v` | `battery` |
| `connected` | ECU answering | ECU answering |

## Troubleshooting (short)
- **ECU not connecting:** key must be ON; protocol 5 uses a slow 5-baud init (up to ~10 s per attempt).
- **Heap/teardown cycles:** if free heap < 45 000 B the firmware stops Bluetooth to upload via TLS, then reconnects.
- **App shows "Disconnected":** phone left the AP (Android "switch to mobile data").
- Full guide: [docs/troubleshooting.md](docs/troubleshooting.md)

## Known limitations
- Firebase TLS uses `setInsecure()` (no certificate validation) to save heap.
- `history` grows without bound; prune it (see docs).
- The ELM327 clone can drop the Bluetooth link; the firmware recovers automatically.
- Not for safety-critical use; do not interact with the app while driving.

## 🇪🇬 ملخص بالعربي
مشروع قراءة حساسات العربية (شيفروليه أفيو 2010) عن بعد: ELM327 بلوتوث ← ESP32 ← (1) تطبيق فلاتر يقرأ لايف من الESP على واي فاي خاص بيه،
(2) رفع القراءات على Firebase لتخزين التاريخ وآخر قراءة ومعرفة حالة اتصال الESP. التطبيق بيقرأ من الESP مش من Firebase.

## License
MIT – see [LICENSE](LICENSE).
