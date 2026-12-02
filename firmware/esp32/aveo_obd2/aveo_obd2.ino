// =============================================================================
//  Aveo OBD2 Telemetry - ESP32 firmware
//  Car     : 2010 Chevrolet Aveo (ISO 14230-4 KWP2000 / K-Line, ELM327 protocol 5)
//  Adapter : ELM327 v1.5 (Bluetooth Classic SPP)
//  Board   : ESP32 Dev Module, Partition Scheme "Huge APP (3MB No OTA/1MB SPIFFS)"
//
//  Data paths:
//    1) Local : ESP32 Wi-Fi AP  -> http://192.168.4.1/data   (Flutter app, live)
//    2) Cloud : ESP32 Wi-Fi STA -> Firebase Realtime Database (history + last reading)
//
//  Setup: copy secrets.example.h to secrets.h and fill it in.
// =============================================================================

#include <Arduino.h>
#include <ctype.h>
#include <WiFi.h>
#include <WiFiClientSecure.h>
#include <WebServer.h>
#include <BluetoothSerial.h>
#include <Preferences.h>
#include "secrets.h"

#if !defined(CONFIG_BT_ENABLED) || !defined(CONFIG_BLUEDROID_ENABLED)
#error Bluetooth is not enabled! Select "ESP32 Dev Module".
#endif

// Experiment: release BLE controller memory (only Bluetooth Classic is used).
// Frees heap and may avoid the BT teardown cycle. Default off = original behaviour.
#define RELEASE_BLE_MEM 0
#if RELEASE_BLE_MEM
#include <esp_bt.h>
#endif

// ---------------- Types ----------------
enum PidResult { PID_OK, PID_NODATA, PID_FAIL };
enum NetResult { NET_OK, NET_NO_WIFI, NET_DNS, NET_TLS, NET_IO, NET_HTTP, NET_BODY };

struct PidDef { const char* cmd; const char* tag; uint8_t nBytes; };

static const int INVALID = -9999;

struct Telemetry {
  bool  connected = false;   // = ecu (ECU answering with fresh data)
  bool  bt = false;          // Bluetooth link to the ELM327 is up right now
  bool  ecu = false;         // ECU answered with FRESH data
  int   rpm = INVALID, speed = INVALID, coolant = INVALID;
  int   map_kpa = INVALID, load_pct = INVALID, throttle_pct = INVALID, iat_c = INVALID;
  float batt_v = -1.0f;
};

// ---------------- Configuration ----------------
// Values come from secrets.h
static const char* FB_HOST_STR = FB_HOST;
#define FB_LIVE_PATH    FB_DB_ROOT "/live.json"
#define FB_HISTORY_PATH FB_DB_ROOT "/history.json"

static uint8_t     ELM_MAC[6]  = ELM_MAC_BYTES;
static const char* ELM_PIN_STR = ELM_PIN;

// Aveo 2010 KWP2000 fast init
static const char PREFERRED_PROTO = '5';

static const uint32_t PROBE_TIMEOUT_MS = 10000;
static const uint32_t AUTO_TIMEOUT_MS  = 22000;

static const uint32_t MIN_FREE_FOR_TLS  = 45000;
static const uint32_t MIN_BLOCK_FOR_TLS = 30000;
static const bool     FORCE_BT_TEARDOWN = false;

static const uint32_t WINDOW_NORMAL_MS   = 2500;
static const uint32_t WINDOW_TEARDOWN_MS = 12000;
static const uint8_t  HISTORY_EVERY_N    = 10;
static const int      MAX_PID_FAILS      = 15;
static const uint32_t ECU_STALE_MS       = 25000;
static const uint32_t CONNECTED_GRACE_MS = 30000;

// ---------------- PID table ----------------
// The trailing "1" tells the ELM327 to return after 1 response (faster on K-Line).
static const PidDef PIDS[] = {
  {"010C1", "410C", 2},   // 0 RPM
  {"010D1", "410D", 1},   // 1 Speed
  {"01051", "4105", 1},   // 2 Coolant
  {"010B1", "410B", 1},   // 3 MAP
  {"01041", "4104", 1},   // 4 Engine load
  {"01111", "4111", 1},   // 5 Throttle
  {"010F1", "410F", 1},   // 6 Intake air temp
};
static const int NPID = sizeof(PIDS) / sizeof(PIDS[0]);

// ---------------- Globals ----------------
BluetoothSerial SerialBT;
static WebServer server(80);
static Preferences prefs;
static Telemetry tel;

static bool     btUp = false;
static bool     elmConfigured = false;
static bool     ecuReady = false;
static bool     warmResume = false;
static bool     haveGood = false;
static uint32_t lastGoodMs = 0;
static uint32_t lastLinkMs = 0;
static int      pidFails = 0;
static int      emptyPasses = 0;
static uint32_t passCount = 0;
static char     cachedProto = PREFERRED_PROTO;
static uint8_t  btFails = 0;
static uint8_t  elmInitFails = 0;
static uint32_t btRetryAt = 0;
static uint32_t ecuRetryAt = 0;
static uint8_t  ecuRounds = 0;
static bool     initPaused = false;
static bool     initPausedFull = false;
static uint8_t  initResumeIdx = 0;
static uint32_t uploadCount = 0;
static uint8_t  netFails = 0;
static uint32_t lastUploadMs = 0;
static uint8_t  nodataCnt[NPID];
static uint32_t skipUntil[NPID];
static uint32_t pidMask = 0;
static bool     pidMaskValid = false;

static void servicePump();
static bool uploadDue();
static void elmQuickConfig();

// ---------------- Helpers ----------------
static void heapInfo(const char* tag) {
  Serial.printf("[HEAP] %-12s free=%u maxBlock=%u minEver=%u\n", tag,
                (unsigned)ESP.getFreeHeap(), (unsigned)ESP.getMaxAllocHeap(),
                (unsigned)ESP.getMinFreeHeap());
}

static int hexVal(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  return -1;
}

static int hex2(const char* p) {
  if (!p || !p[0] || !p[1]) return -1;
  int h = hexVal(p[0]), l = hexVal(p[1]);
  return (h < 0 || l < 0) ? -1 : ((h << 4) | l);
}

static bool heapEnoughForTls() {
  return ESP.getFreeHeap() >= MIN_FREE_FOR_TLS && ESP.getMaxAllocHeap() >= MIN_BLOCK_FOR_TLS;
}

static bool linkUp() { return btUp && SerialBT.connected(); }
static bool willTeardown() { return FORCE_BT_TEARDOWN || (btUp && !heapEnoughForTls()); }

// ---------------- Wi-Fi ----------------
// Station part only. The access point is started once in setup() so reconnect
// attempts never restart the AP and kick the phone off.
static void wifiBegin() {
  WiFi.setAutoReconnect(true);
  WiFi.setSleep(true);
  WiFi.begin(WIFI_SSID, WIFI_PASS);
}

static void maintainWiFi() {
  static uint32_t lastTry = 0;
  if (WiFi.status() == WL_CONNECTED) return;
  if (millis() - lastTry < 15000) return;
  lastTry = millis();
  Serial.println("[NET] WiFi down -> reconnecting");
  WiFi.disconnect(false);
  wifiBegin();
}

// ---------------- Bluetooth link ----------------
static void btShutdown() {
  if (!btUp) return;
  if (SerialBT.connected()) {
    SerialBT.disconnect();
    uint32_t t = millis();
    while (SerialBT.connected() && millis() - t < 2000) delay(15);
  }
  delay(250);
  SerialBT.end();
  btUp = false;
  delay(150);
}

static void btStopLink(bool keepWarm) {
  btShutdown();
  if (keepWarm) {
    warmResume = elmConfigured;
  } else {
    warmResume = false;
    elmConfigured = false;
    ecuReady = false;
  }
  btRetryAt = millis() + 300;
}

static void drainFor(uint32_t ms) {
  uint32_t t = millis();
  while (millis() - t < ms) {
    while (SerialBT.available()) SerialBT.read();
    delay(4);
  }
}

static void btEnsure() {
  if (linkUp()) { btFails = 0; return; }
  if (millis() < btRetryAt) return;

  if (!warmResume) {
    elmConfigured = false;
    ecuReady = false;
  }

  if (btUp && btFails >= 3) {
    Serial.println("[BT] restarting BT stack");
    btShutdown();
  }
  if (!btUp) {
#if defined(ESP_ARDUINO_VERSION_MAJOR) && ESP_ARDUINO_VERSION_MAJOR >= 3
    SerialBT.setPin(ELM_PIN_STR, (uint8_t)strlen(ELM_PIN_STR));
#else
    SerialBT.setPin(ELM_PIN_STR);
#endif
    if (!SerialBT.begin("ESP32_OBD2", true)) {
      Serial.println("[BT] begin() failed");
      if (btFails < 250) btFails++;
      btRetryAt = millis() + 3000;
      return;
    }
    btUp = true;
  }

  Serial.println("[BT] connecting to ELM327...");
  if (SerialBT.connect(ELM_MAC)) {
    Serial.println(warmResume ? "[BT] connected (warm resume)" : "[BT] connected");
    btFails = 0;
    delay(350);
    drainFor(150);
    if (warmResume) elmQuickConfig();
    lastUploadMs = millis();
  } else {
    if (btFails < 250) btFails++;
    uint32_t d = 3000UL * btFails;
    if (d > 30000) d = 30000;
    if (btFails >= 2) {
      btShutdown();
      warmResume = false;
      elmConfigured = false;
      ecuReady = false;
      d = 20000;
    }
    btRetryAt = millis() + d;
    Serial.printf("[BT] connect failed (%u), retry in %us\n", btFails, (unsigned)(d / 1000));
  }
}

// ---------------- ELM327 low level ----------------
static void drainQuiet(uint32_t quietMs, uint32_t capMs) {
  uint32_t t = millis(), last = millis();
  while (millis() - t < capMs) {
    if (SerialBT.available()) {
      while (SerialBT.available()) SerialBT.read();
      last = millis();
    } else if (millis() - last >= quietMs) {
      break;
    }
    delay(2);
  }
}

static void waitIdle(uint32_t ms) {
  uint32_t t = millis();
  while (millis() - t < ms) {
    while (SerialBT.available()) {
      if ((char)SerialBT.read() == '>') { drainFor(80); return; }
    }
    if (!SerialBT.connected()) return;
    delay(4);
  }
}

// Removes an echoed command from the start of the reply (some clones echo even with ATE0).
static void stripEcho(char* buf, const char* cmd) {
  char c2[24];
  size_t k = 0;
  for (const char* p = cmd; *p && k < sizeof(c2) - 1; p++) if (*p > ' ') c2[k++] = *p;
  c2[k] = 0;
  size_t n = 0;
  while (c2[n] && buf[n] && toupper((unsigned char)buf[n]) == toupper((unsigned char)c2[n])) n++;
  if (k > 0 && c2[n] == 0) memmove(buf, buf + k, strlen(buf + k) + 1);
}

static bool elmSend(const char* cmd, char* buf, size_t n, uint32_t timeoutMs) {
  size_t i = 0;
  buf[0] = 0;
  drainQuiet(15, 150);
  SerialBT.print(cmd);
  SerialBT.print('\r');
  uint32_t t = millis();
  while (millis() - t < timeoutMs) {
    while (SerialBT.available()) {
      char c = (char)SerialBT.read();
      if (c == '>') {
        if (i == 0) continue;
        buf[i] = 0;
        stripEcho(buf, cmd);
        return true;
      }
      if (c > ' ' && i < n - 1) buf[i++] = c;
    }
    if (!SerialBT.connected()) break;
    server.handleClient();                       // keep local /data alive during slow ELM waits
    if (timeoutMs >= 3000) servicePump();
    delay(1);
  }
  buf[i] = 0;
  stripEcho(buf, cmd);
  return false;
}

// ATST78 = wait ~480 ms (0x78 x 4 ms) for the ECU reply on the K-Line
static const char* const ELM_CFG[] = {"ATE0", "ATL0", "ATS0", "ATH0", "ATST78"};
static const size_t ELM_CFG_N = sizeof(ELM_CFG) / sizeof(ELM_CFG[0]);

static void elmQuickConfig() {
  char buf[64];
  for (size_t i = 0; i < ELM_CFG_N; i++) {
    if (!elmSend(ELM_CFG[i], buf, sizeof(buf), 1400)) drainFor(120);
  }
  char cmd[8];
  snprintf(cmd, sizeof(cmd), "ATSP%c", cachedProto);
  elmSend(cmd, buf, sizeof(buf), 1800);
}

static bool elmInit() {
  char buf[128];
  drainFor(400);

  bool alive = false;
  for (int k = 0; k < 3 && !alive; k++) {
    if (!linkUp()) return false;
    bool ok = elmSend("ATZ", buf, sizeof(buf), 3000);
    if (ok && buf[0]) {
      alive = true;
    } else {
      Serial.printf("[ELM] ATZ no answer (got '%s') try %d\n", buf, k + 1);
      if (elmSend("ATI", buf, sizeof(buf), 1500) && buf[0]) alive = true;
      else drainFor(400);
    }
  }
  if (!alive) { Serial.println("[ELM] adapter not answering"); return false; }
  Serial.printf("[ELM] adapter: %s\n", buf);

  drainFor(800);

  for (size_t i = 0; i < ELM_CFG_N; i++) {
    if (!linkUp()) return false;
    bool ok = elmSend(ELM_CFG[i], buf, sizeof(buf), 2000);
    if (!ok) {
      drainFor(200);
      ok = elmSend(ELM_CFG[i], buf, sizeof(buf), 2000);
    }
    Serial.printf("[ELM] %s -> '%s'%s\n", ELM_CFG[i], buf, ok ? "" : " (continuing)");
  }
  drainFor(150);
  elmConfigured = true;
  return true;
}

static bool ecuProbe(char proto, uint32_t timeoutMs) {
  char cmd[8], buf[128];
  snprintf(cmd, sizeof(cmd), "ATSP%c", proto);
  drainFor(80);
  bool ok = elmSend(cmd, buf, sizeof(buf), 2500);
  if (!ok) {
    waitIdle(4000);
    ok = elmSend(cmd, buf, sizeof(buf), 2500);
  }
  Serial.printf("[ECU] %s -> '%s'\n", cmd, buf);
  if (!ok && !linkUp()) return false;

  bool done = elmSend("0100", buf, sizeof(buf), timeoutMs);
  const char* q = strstr(buf, "4100");
  if (q) {
    pidMaskValid = false;
    if (strlen(q + 4) >= 8) {
      uint32_t m = 0;
      bool okm = true;
      for (int k = 0; k < 8; k++) {
        int v = hexVal(q[4 + k]);
        if (v < 0) { okm = false; break; }
        m = (m << 4) | (uint32_t)v;
      }
      if (okm) { pidMask = m; pidMaskValid = true; }
    }
    char pb[16];
    if (elmSend("ATDPN", pb, sizeof(pb), 1500)) {
      size_t L = strlen(pb);
      if (L > 0) {
        char c = pb[L - 1];
        if (c >= '1' && c <= '9' && c != cachedProto) {
          cachedProto = c;
          prefs.putChar("proto", cachedProto);
        }
      }
    }
    Serial.printf("[ECU] OK via ATSP%c (protocol %c) reply '%s'\n", proto, cachedProto, buf);
    delay(250);
    return true;
  }

  // If the bus init succeeded (BUSINIT:OK) but 0100 came back late/empty, try RPM directly.
  if (strstr(buf, "BUSINIT:OK")) {
    delay(300);
    done = elmSend("010C1", buf, sizeof(buf), timeoutMs);
    if (strstr(buf, "410C")) {
      cachedProto = proto;
      prefs.putChar("proto", cachedProto);
      Serial.printf("[ECU] OK (via 010C1) on proto %c reply '%s'\n", proto, buf);
      delay(200);
      return true;
    }
  }

  Serial.printf("[ECU] proto %c failed ('%s')\n", proto, buf);
  if (!done) waitIdle(4000);
  drainFor(200);
  return false;
}

static void addProto(char* list, int& n, char p) {
  for (int i = 0; i < n; i++) if (list[i] == p) return;
  list[n++] = p;
  list[n] = 0;
}

static int ecuInit(bool full) {
  char list[16];
  int n = 0;
  list[0] = 0;
  addProto(list, n, cachedProto);
  addProto(list, n, PREFERRED_PROTO);
  addProto(list, n, '4');
  addProto(list, n, '3');
  addProto(list, n, '0');
  if (full) {
    const char* rest = "678912";
    for (const char* r = rest; *r; r++) addProto(list, n, *r);
  }

  int start = initPaused ? initResumeIdx : 0;
  if (start >= n) start = 0;
  initPaused = false;
  Serial.printf("[ECU] init round, order: %s (from %d)\n", list, start);

  for (int i = start; i < n; i++) {
    if (!linkUp()) return 0;
    if (i > start && uploadDue() && willTeardown()) {
      initPaused = true;
      initPausedFull = full;
      initResumeIdx = (uint8_t)i;
      return 2;
    }
    uint32_t to = (list[i] == '0') ? AUTO_TIMEOUT_MS : PROBE_TIMEOUT_MS;
    if (ecuProbe(list[i], to)) {
      ecuReady = true;
      pidFails = 0;
      emptyPasses = 0;
      memset(nodataCnt, 0, sizeof(nodataCnt));
      memset(skipUntil, 0, sizeof(skipUntil));
      return 1;
    }
  }
  return 0;
}

// ---------------- PID query / decode ----------------
static PidResult queryPid(const PidDef& p, int* a, int* b, uint32_t timeoutMs) {
  char buf[96];
  if (!elmSend(p.cmd, buf, sizeof(buf), timeoutMs)) {
    return PID_FAIL;
  }
  const char* q = strstr(buf, p.tag);
  if (q) {
    q += 4;
    if (strlen(q) < (size_t)(2 * p.nBytes)) return PID_FAIL;
    *a = hex2(q);
    if (*a < 0) return PID_FAIL;
    if (p.nBytes == 2) {
      *b = hex2(q + 2);
      if (*b < 0) return PID_FAIL;
    }
    return PID_OK;
  }
  if (strstr(buf, "NODATA")) return PID_NODATA;
  drainFor(80);
  return PID_FAIL;
}

static bool pidSupported(int i) {
  if (!pidMaskValid) return true;
  char hexCode[3] = { PIDS[i].cmd[2], PIDS[i].cmd[3], 0 };
  int code = hex2(hexCode);
  if (code < 1 || code > 0x20) return true;
  return ((pidMask >> (32 - code)) & 1u) != 0;
}

static void storePid(int i, int a, int b) {
  switch (i) {
    case 0: tel.rpm = ((a << 8) | b) / 4; break;
    case 1: tel.speed = a; break;
    case 2: tel.coolant = a - 40; break;
    case 3: tel.map_kpa = a; break;
    case 4: tel.load_pct = (a * 100) / 255; break;
    case 5: tel.throttle_pct = (a * 100) / 255; break;
    case 6: tel.iat_c = a - 40; break;
  }
}

static void invalidatePid(int i) {
  switch (i) {
    case 0: tel.rpm = INVALID; break;
    case 1: tel.speed = INVALID; break;
    case 2: tel.coolant = INVALID; break;
    case 3: tel.map_kpa = INVALID; break;
    case 4: tel.load_pct = INVALID; break;
    case 5: tel.throttle_pct = INVALID; break;
    case 6: tel.iat_c = INVALID; break;
  }
}

static void clearPidValues() {
  for (int i = 0; i < NPID; i++) invalidatePid(i);
}

static void ecuLost(const char* why) {
  Serial.printf("[ECU] lost: %s\n", why);
  ecuReady = false;
  ecuRetryAt = millis() + 1500;
}

static float parseVolt(const char* s) {
  while (*s && !(*s >= '0' && *s <= '9')) s++;
  return (float)atof(s);
}

static void querySinglePid(int i, int& good, int& fail, int& tried, uint32_t timeoutMs) {
  if (!linkUp() || !pidSupported(i)) return;
  if (skipUntil[i] && millis() < skipUntil[i]) return;

  tried++;
  int a = 0, b = 0;
  PidResult r = queryPid(PIDS[i], &a, &b, timeoutMs);
  if (r == PID_OK) {
    storePid(i, a, b);
    nodataCnt[i] = 0;
    good++;
    pidFails = 0;
    haveGood = true;
    lastGoodMs = millis();
  } else if (r == PID_NODATA) {
    if (++nodataCnt[i] >= 5) {
      nodataCnt[i] = 0;
      skipUntil[i] = millis() + 60000;
      invalidatePid(i);
    }
  } else {
    fail++;
    if (++pidFails >= MAX_PID_FAILS) ecuLost("too many PID failures");
  }
}

static void pollPass() {
  char buf[48];
  passCount++;

  if (elmSend("ATRV", buf, sizeof(buf), 1400)) {
    float v = parseVolt(buf);
    if (v > 5.0f && v < 20.0f) tel.batt_v = v;
  }
  if (!ecuReady) return;

  int good = 0, fail = 0, tried = 0;

  // 1. RPM, speed and coolant on every pass
  querySinglePid(0, good, fail, tried, 2600);
  if (!ecuReady) return;
  querySinglePid(1, good, fail, tried, 2600);
  if (!ecuReady) return;
  querySinglePid(2, good, fail, tried, 2600);
  if (!ecuReady) return;

  // 2. The other sensors in rotation: two per pass (MAP, load, throttle, IAT)
  int extraIdx[4] = {3, 4, 5, 6};
  for (int s = 0; s < 2; s++) {
    int idx = extraIdx[(passCount * 2 + s) % 4];
    querySinglePid(idx, good, fail, tried, 2600);
    if (!ecuReady) return;
  }

  if (good > 0) {
    emptyPasses = 0;
  } else if (fail == 0 && tried > 0) {
    if (++emptyPasses >= 6) { emptyPasses = 0; ecuLost("no data from ECU"); }
  }
}

// ---------------- Telemetry state / JSON ----------------
static void refreshFlags() {
  uint32_t now = millis();
  bool fresh = haveGood && (now - lastGoodMs) < ECU_STALE_MS;
  if (!fresh) clearPidValues();
  tel.bt = linkUp();
  tel.ecu = ecuReady && fresh;
  bool adapterAlive = lastLinkMs != 0 && (now - lastLinkMs) < CONNECTED_GRACE_MS;
  tel.connected = tel.ecu;
  if (!adapterAlive) tel.batt_v = -1.0f;    // stale adapter voltage is not reported
}

static void fmtInt(char* o, size_t n, int v) {
  if (v == INVALID) snprintf(o, n, "null"); else snprintf(o, n, "%d", v);
}

// Firebase payload (keys: connected, bt, ecu, rpm, speed, coolant_c, map_kpa,
// load_pct, throttle_pct, iat_c, batt_v, proto, uptime_ms, free_heap, ts)
static int buildJson(char* out, size_t n) {
  char rpm[12], spd[12], clt[12], map[12], load[12], thr[12], iat[12], bat[12];
  fmtInt(rpm, sizeof(rpm), tel.rpm);
  fmtInt(spd, sizeof(spd), tel.speed);
  fmtInt(clt, sizeof(clt), tel.coolant);
  fmtInt(map, sizeof(map), tel.map_kpa);
  fmtInt(load, sizeof(load), tel.load_pct);
  fmtInt(thr, sizeof(thr), tel.throttle_pct);
  fmtInt(iat, sizeof(iat), tel.iat_c);
  if (tel.batt_v < 0) snprintf(bat, sizeof(bat), "null");
  else snprintf(bat, sizeof(bat), "%.2f", tel.batt_v);

  return snprintf(out, n,
    "{\"connected\":%s,\"bt\":%s,\"ecu\":%s,"
    "\"rpm\":%s,\"speed\":%s,\"coolant_c\":%s,\"map_kpa\":%s,\"load_pct\":%s,"
    "\"throttle_pct\":%s,\"iat_c\":%s,\"batt_v\":%s,"
    "\"proto\":\"%c\",\"uptime_ms\":%lu,\"free_heap\":%lu,\"ts\":{\".sv\":\"timestamp\"}}",
    tel.connected ? "true" : "false", tel.bt ? "true" : "false", tel.ecu ? "true" : "false",
    rpm, spd, clt, map, load, thr, iat, bat,
    cachedProto, (unsigned long)millis(), (unsigned long)ESP.getFreeHeap());
}

// ---------------- Local HTTP endpoint (Flutter app) ----------------
// GET http://192.168.4.1/data
// "connected" = ECU answering with fresh data (the app shows "Connected to ECU").
// Missing sensors are null so the app can show "--".
static void handleData() {
  refreshFlags();
  char rpm[12], spd[12], clt[12], map[12], load[12], thr[12], iat[12], bat[12];
  fmtInt(rpm, sizeof(rpm), tel.rpm);
  fmtInt(spd, sizeof(spd), tel.speed);
  fmtInt(clt, sizeof(clt), tel.coolant);
  fmtInt(map, sizeof(map), tel.map_kpa);
  fmtInt(load, sizeof(load), tel.load_pct);
  fmtInt(thr, sizeof(thr), tel.throttle_pct);
  fmtInt(iat, sizeof(iat), tel.iat_c);
  if (tel.batt_v < 0) snprintf(bat, sizeof(bat), "null");
  else snprintf(bat, sizeof(bat), "%.2f", tel.batt_v);

  char out[320];
  snprintf(out, sizeof(out),
    "{\"connected\":%s,\"bt\":%s,\"rpm\":%s,\"speed\":%s,\"coolant\":%s,"
    "\"battery\":%s,\"map_kpa\":%s,\"load_pct\":%s,\"throttle_pct\":%s,\"iat_c\":%s,"
    "\"proto\":\"%c\"}",
    tel.ecu ? "true" : "false", tel.bt ? "true" : "false",
    rpm, spd, clt, bat, map, load, thr, iat, cachedProto);
  server.sendHeader("Cache-Control", "no-store");
  server.send(200, "application/json", out);
}

// ---------------- Firebase (raw HTTPS, minimal heap) ----------------
static const char* netStr(NetResult r) {
  switch (r) {
    case NET_OK: return "OK";
    case NET_NO_WIFI: return "NO_WIFI";
    case NET_DNS: return "DNS";
    case NET_TLS: return "TLS";
    case NET_IO: return "IO";
    case NET_HTTP: return "HTTP";
    default: return "BODY";
  }
}

static NetResult fbRequest(const char* method, const char* basePath, const char* body) {
  if (WiFi.status() != WL_CONNECTED) return NET_NO_WIFI;
  IPAddress ip;
  if (!WiFi.hostByName(FB_HOST_STR, ip)) return NET_DNS;

  char path[256];
  const char* auth = FB_AUTH;
  snprintf(path, sizeof(path), "%s?print=silent%s%s", basePath, auth[0] ? "&auth=" : "", auth);

  WiFiClientSecure client;
  client.setInsecure();   // no certificate validation (saves heap); see docs/firebase-rules.md
  client.setTimeout(8);
  if (!client.connect(FB_HOST_STR, 443)) return NET_TLS;

  size_t len = strlen(body);
  client.printf("%s %s HTTP/1.0\r\nHost: %s\r\nContent-Type: application/json\r\n"
                "Content-Length: %u\r\nConnection: close\r\n\r\n",
                method, path, FB_HOST_STR, (unsigned)len);
  size_t w = client.print(body);
  if (w != len) { client.stop(); return NET_IO; }

  char line[64];
  size_t i = 0;
  uint32_t t = millis();
  while (millis() - t < 6000) {
    if (client.available()) {
      char c = (char)client.read();
      if (c == '\n') break;
      if (c != '\r' && i < sizeof(line) - 1) line[i++] = c;
    } else if (!client.connected()) {
      break;
    } else {
      delay(4);
    }
  }
  line[i] = 0;
  client.stop();

  if (i == 0) return NET_IO;
  int code = 0;
  if (sscanf(line, "HTTP/%*d.%*d %d", &code) != 1) return NET_BODY;
  if (code < 200 || code >= 300) {
    Serial.printf("[NET] HTTP %d\n", code);
    return NET_HTTP;
  }
  return NET_OK;
}

static void doUpload() {
  static char body[480];
  if (WiFi.status() != WL_CONNECTED) return;

  refreshFlags();
  buildJson(body, sizeof(body));
  bool histDue = (uploadCount % HISTORY_EVERY_N) == 0;

  bool teardown = willTeardown();
  if (teardown) {
    btStopLink(true);
  }

  NetResult r = fbRequest("PUT", FB_LIVE_PATH, body);
  if (r == NET_OK && histDue) {
    fbRequest("POST", FB_HISTORY_PATH, body);
  }

  if (r == NET_OK) {
    netFails = 0;
    uploadCount++;
    Serial.printf("[UP] #%lu ok | bt=%d ecu=%d rpm=%d spd=%d clt=%d batt=%.2f\n",
                  (unsigned long)uploadCount, tel.bt, tel.ecu, tel.rpm, tel.speed,
                  tel.coolant, tel.batt_v);
  } else {
    if (netFails < 250) netFails++;
    Serial.printf("[UP] failed: %s (fails=%u)\n", netStr(r), netFails);
  }

  if (teardown && ESP.getFreeHeap() < 100000) {
    Serial.println("[HEAP] low after teardown -> restarting");
    delay(200);
    ESP.restart();
  }
}

static bool uploadDue() {
  uint32_t win = willTeardown() ? WINDOW_TEARDOWN_MS : WINDOW_NORMAL_MS;
  return millis() - lastUploadMs >= win;
}

static void uploadIfDue() {
  if (uploadDue()) {
    lastUploadMs = millis();
    doUpload();
  }
}

static void servicePump() {
  maintainWiFi();
  if (willTeardown()) return;
  uploadIfDue();
}

// ---------------- Main logic ----------------
static void step() {
  server.handleClient();
  maintainWiFi();
  uploadIfDue();
  btEnsure();

  if (linkUp()) {
    if (!elmConfigured) {
      if (!elmInit()) {
        if (++elmInitFails >= 3) {
          Serial.println("[ELM] init failed 3x -> dropping BT link");
          elmInitFails = 0;
          SerialBT.disconnect();
          btFails = 3;
          btRetryAt = millis() + 2000;
        } else {
          delay(800);
        }
      } else {
        elmInitFails = 0;
        ecuReady = false;
        ecuRetryAt = 0;
      }
    } else {
      lastLinkMs = millis();
      warmResume = false;
      if (!ecuReady && millis() >= ecuRetryAt) {
        bool full = initPaused ? initPausedFull : ((ecuRounds % 3) == 2);
        int r = ecuInit(full);
        if (r == 1) {
          ecuRounds = 0;
        } else if (r == 2) {
          ecuRetryAt = 0;
        } else {
          ecuRounds++;
          uint32_t d = 4000UL * (1UL << (ecuRounds > 3 ? 3 : ecuRounds));
          if (d > 30000) d = 30000;
          ecuRetryAt = millis() + d;
          Serial.printf("[ECU] init failed, retry in %us\n", (unsigned)(d / 1000));
          if (ecuRounds % 3 == 0) elmConfigured = false;
        }
      }
      if (elmConfigured && linkUp()) pollPass();
    }
  }

  uploadIfDue();
  server.handleClient();
  delay(ecuReady ? 10 : 200);
}

static void mainTask(void*) {
  for (;;) step();
}

void setup() {
  Serial.begin(115200);
  delay(300);
  Serial.println("\n[BOOT] Aveo OBD2 ESP32 -> local /data + Firebase");

#if RELEASE_BLE_MEM
  esp_bt_controller_mem_release(ESP_BT_MODE_BLE);   // must run before any BT init
#endif

  prefs.begin("obd", false);
  char p = prefs.getChar("proto", 0);
  if (p >= '1' && p <= '9') cachedProto = p;
  memset(nodataCnt, 0, sizeof(nodataCnt));
  memset(skipUntil, 0, sizeof(skipUntil));

  // Wi-Fi: AP (phone, local) + STA (router, Firebase)
  WiFi.persistent(false);
  WiFi.mode(WIFI_AP_STA);
  WiFi.softAP(AP_SSID, AP_PASS, 1, 0, 2);   // channel 1 (follows STA channel), visible, max 2 clients
  server.on("/data", HTTP_GET, handleData);
  server.begin();
  Serial.printf("[NET] AP '%s' up, http://%s/data\n", AP_SSID, WiFi.softAPIP().toString().c_str());
  wifiBegin();

  heapInfo("boot");
  xTaskCreatePinnedToCore(mainTask, "obd", 14336, nullptr, 1, nullptr, 1);
}

void loop() {
  vTaskDelete(NULL);
}
