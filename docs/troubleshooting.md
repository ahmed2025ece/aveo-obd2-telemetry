# Troubleshooting

Based on the firmware's logging and observed Firebase snapshots. Add your own Serial Monitor excerpts under each section.

## Bluetooth / ELM327 clone
| Symptom (Serial) | Cause / fix |
|---|---|
| `[BT] connect failed (n), retry in …` | ELM327 out of range, not powered (car off), already paired to a phone, or wrong MAC/PIN. Disconnect the phone from it. |
| `[ELM] ATZ no answer` | Clone slow after connect. The firmware retries 3× and falls back to `ATI`. |
| `[ELM] init failed 3x -> dropping BT link` | Adapter hung; the link is dropped and retried with back-off. |
| Random disconnects | Typical for v1.5 clones: weak power/BT. Move the adapter, avoid phone connected at same time. |
| `ATZ` banner shows `v1.5` but PIDs misbehave | Many "v1.5" clones are partial; keep `ATSP5` and expect occasional `NODATA`/`BUFFER BUSY`. |

## ECU / K-Line (protocol 5)
- Ignition must be ON. Protocol 5 uses a 5-baud init that can take several seconds; the firmware allows 10 s (`PROBE_TIMEOUT_MS`). If the bus init succeeds (`BUSINIT:OK`) but `0100` is late, it retries with `010C1` directly.
- `[ECU] proto 5 failed` then retries: wait for the exponential back-off (4 s … 30 s). Every 3rd round scans all protocols.
- `NODATA` for a PID 5× in a row → PID skipped for 60 s (unsupported or ECU busy).
- `[ECU] lost: too many PID failures / no data from ECU` → re-initialisation starts automatically.
- Detected protocol is stored in flash (`prefs`, key `proto`) and tried first on the next boot.

## Heap / teardown
- When `free_heap` < 45 000 (visible in Firebase / the `[HEAP] boot` line) the firmware stops BT for each upload. Expected.
- Data gaps of ~12 s while BT reconnects are normal in this mode; after reconnect the ELM is re-configured quickly (`warm resume`).
- `[HEAP] low after teardown -> restarting` = safety reboot.
- Ideas: set `RELEASE_BLE_MEM 1`, remove unused libraries, keep Serial logging small.

## Firebase
| Serial | Meaning |
|---|---|
| `[UP] failed: NO_WIFI` | Router not reachable (check SSID/password; 2.4 GHz only). |
| `DNS` / `TLS` | No internet or not enough heap for TLS. |
| `[NET] HTTP 401/403` | Rules deny the write, or `FB_AUTH` wrong. |
| `HTTP 404` | Wrong `FB_HOST`. |

## Flutter app
| Symptom | Fix |
|---|---|
| Always "Disconnected" | Join `Aveo_OBD2_Scanner`; open `http://192.168.4.1/data` in a browser to verify. |
| Android switches to mobile data | Disable *Switch to mobile data* / Intelligent Wi-Fi, accept "stay connected" prompt. |
| Cleartext traffic error | Set `android:usesCleartextTraffic="true"` in `AndroidManifest.xml`. |
| "ESP32 reachable – waiting for ECU" | ESP is up, but BT/ECU not ready yet; check Serial. |
| `/data` occasionally slow | The ESP32 is busy with a TLS upload; the app tolerates 1 missed poll. |
