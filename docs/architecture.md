# Architecture

## Data flow
1. **ECU → ELM327:** K-Line, ISO 14230-4 KWP (5-baud init), ELM327 protocol `5`.
2. **ELM327 → ESP32:** Bluetooth Classic SPP. The ESP32 is the BT *master* (`SerialBT.begin(name, true)`) and connects by MAC.
3. **ESP32 poll loop (one FreeRTOS task, core 1, 14 kB stack):** init adapter (`ATZ`, `ATE0`, `ATL0`, `ATS0`, `ATH0`) → pick protocol
   (`ATSPx` + `0100`, cached protocol first, then `5`, `4`, `3`, `0`, full scan every 3rd failed round) → poll `ATRV`, then RPM/speed/coolant every pass and the other four PIDs two at a time in rotation. PIDs use the ELM `…1` suffix (e.g. `010C1` = return after one response) and `ATST78` sets a ~480 ms ECU timeout.
4. **ESP32 → phone (local):** Wi-Fi access point, `GET /data` returns a small JSON.
5. **ESP32 → Firebase (cloud):** Wi-Fi station → raw HTTPS REST (`PUT live.json`, `POST history.json` every 10th upload).

## Why Wi-Fi AP + STA
The phone talks to the ESP32 directly (no internet needed, low latency); the ESP32 separately uses the router for the cloud.
Because AP and STA share one radio, the AP follows the router's channel. The phone may drop for a moment when the router reconnects.

## Heap / teardown management
Bluetooth + Wi-Fi + TLS together need more RAM than the ESP32 has free. Before each upload:
- if free heap ≥ 45 000 B **and** largest block ≥ 30 000 B → upload with Bluetooth still on (normal window 2.5 s)
- otherwise → stop BT (keeping the ELM "warm"), upload, reconnect (window stretches to 12 s)
- if heap is still < 100 000 B after teardown → `ESP.restart()`

A Firebase snapshot with `free_heap ≈ 39 700` shows the board sits below the TLS threshold with BT up, so teardown is the normal path.
`RELEASE_BLE_MEM` (in the sketch) is an optional experiment to free BLE memory.

## Link status semantics
| Flag | Meaning |
|---|---|
| `bt` | Bluetooth link to the ELM327 is up right now |
| `connected` (Firebase) | same as `ecu` |
| `ecu` | ECU answered with fresh data (< 25 s old) |
| `connected` (`/data`) | = `ecu` |

## App link states
| State | Condition |
|---|---|
| Connected to ECU | `/data` OK and `connected:true` |
| ESP32 reachable, waiting for ECU | `/data` OK and `connected:false` |
| Disconnected | 2 consecutive failed polls (1.5 s timeout each) |
| Demo | simulated data, no network |
