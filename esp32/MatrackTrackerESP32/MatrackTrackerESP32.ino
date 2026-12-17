/*
 * MatrackTrackerESP32 — an ESP32-WROOM that impersonates a legacy Matrack "MT" J1939 tracker over BLE,
 * so the UNMODIFIED Matrack ELD app (iOS/Android) connects to it and receives engine/GPS telemetry.
 *
 * This is a standalone port of the simulator's tracker logic:
 *   - packet layout  -> windows/MatrackSim.Core/MTPacket.cs   (Telemetry / Version / Dtc / Frame)
 *   - engine model   -> windows/MatrackSim.Core/EngineState.cs
 *   - command reply  -> windows/MatrackSim.App/TrackerPeripheral.cs (HandleTrackerCommand)
 * If you change the packet format / framing / commands there, change it here too.
 *
 * You control the "truck" by typing commands in the Arduino Serial Monitor (115200 baud, "Newline").
 * Type  help  to see them.
 *
 * TEST ACCOUNT ON THE TEST SERVER ONLY.
 */

#include <Arduino.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include <WiFi.h>
#include <time.h>
#include <sys/time.h>
#include <math.h>
#include "esp_mac.h"

// ============================== SETTINGS YOU MAY EDIT ==============================

// Optional: your Wi-Fi, ONLY used once at boot to get the correct time from the internet.
// Leave both empty ("") to skip Wi-Fi; then use the  time  command in Serial Monitor.
const char* WIFI_SSID = "";
const char* WIFI_PASS = "";

// If there is no Wi-Fi, the clock starts from the moment you compiled the sketch.
// Your PC's clock is local time, so tell us its offset from UTC in minutes (India = +330).
const int COMPILE_PC_UTC_OFFSET_MIN = 330;

// Advertised name. "" = automatic "ELD-MA:XXXX" (XXXX = last 4 hex digits of this board's MAC),
// which is what the iOS app expects. Android finds the tracker by service UUID, so any name works there.
String ADVERTISED_NAME = "";

// Device identity reported in the LV (version) packet. Same defaults as the PC simulator.
const char* VIN       = "DafulaiElectronic";   // special test VIN the app accepts unconditionally
const char* MCU_HW    = "MAMT32";
const char* MCU_FW    = "D1";                  // must be >= D1 so the app sends readvin/readstr
const char* BLE_HW    = "MABLE10";
const char* BLE_FW    = "0A";
const char* CAN_MODE  = "1";
const char* CAN_MASK  = "FFFFFFFF";
const char* DEVICE_MAC = "";                   // empty = app accepts it for any vehicle

#if defined(CONFIG_IDF_TARGET_ESP32)
const int LED_PIN = 2;                         // blue LED on most classic ESP32 dev boards
#else
const int LED_PIN = -1;                        // ESP32-C3 etc.: LED is RGB / on a boot pin, so leave it alone
#endif

// ============================== BLE CONTRACT (do not change) ==============================
#define SERVICE_UUID "7add0001-f286-4c78-adda-520c4ba3500c"
#define TX_UUID      "7add0002-f286-4c78-adda-520c4ba3500c"   // app WRITES commands here
#define RX_UUID      "7add0003-f286-4c78-adda-520c4ba3500c"   // tracker NOTIFIES telemetry here

// ============================== ENGINE STATE ==============================
struct Engine {
  bool   ignitionOn   = false;
  int    rpm          = 0;
  double speedMph     = 0.0;
  double targetMph    = 0.0;
  double odometerMi   = 25000.0;
  double engineHours  = 4352.5;
  double lat          = 37.78687;
  double lon          = -121.977687;
  int    heading      = 103;
  double fuel1        = 30.0;
  double fuel2        = 24.0;
  int    satellites   = 11;
  bool   ecmActive    = true;
} eng;

const int    IDLE_RPM        = 750;
const double RPM_PER_MPH     = 26.0;
const double FUEL_PCT_PER_MI = 0.3;
const double ACCEL_MPH_S     = 4.0;
const double DECEL_MPH_S     = 7.0;
const double PACKET_INTERVAL = 1.0;     // seconds between live packets

// ---- Offline flash recorder (mirror of TrackerPeripheral's recorder + WireBuilder.DeliverableStored) ----
// A real MT tracker keeps logging while no app is connected and hands the backlog over on the next
// readstr. Real tracker: one stored packet every 30 min (SimConfig.StoredRecordIntervalSec = 1800).
// Use the Serial Monitor command  storeint 30  for quick tests.
double         storedIntervalSec  = 1800;
const int      STORED_CAPACITY    = 400;        // RAM "flash" (~45 KB); the PC app holds 5000
const double   APP_DRIVING_CLOSE  = 370;        // SimConfig.AppDrivingCloseSec: records inside this window are withheld
const double   STORED_CADENCE_SEC = 1.0;        // dump pace — never faster than the app tolerates
String         storedPkts[STORED_CAPACITY];
time_t         storedUtc[STORED_CAPACITY];
int            storedCount = 0;
double         sinceLastStored = 0;
time_t         outageStart = 0;                 // 0 = not offline
bool           flashFullWarned = false;
// dump in progress (records stay in flash until the whole dump has gone out — a drop mid-dump keeps them)
bool           dumping = false;
int            dumpIdx = 0, dumpFrom = 0, dumpCount = 0;
double         sinceDump = 0;
const uint32_t WATCHDOG_MS   = 90000;   // stop streaming if the app's $wdg stops for 90 s

String dtcCodes[8];
int    dtcCount = 0;

// ============================== BLE STATE ==============================
BLEServer*         server   = nullptr;
BLECharacteristic* dataChar = nullptr;   // 7add0003 notify
volatile bool connected      = false;
volatile uint16_t connId     = 0;
bool     streaming        = false;
int      lastIgnitionSent = -1;
uint32_t lastWatchdogMs   = 0;
String   lastLivePayload  = "";

// ---- PC MODE (the Windows simulator app drives the board) ----
// Protocol of the Windows app's "ESP32" transport (TrackerPeripheral.StartSerial / Drain / OnSerialLine),
// USB serial 115200 baud, one line per message, '\n'-terminated:
//   PC -> ESP32 : <any line not starting with '#'>   notify it on 7add0003 as-is (1 line = 1 BLE frame)
//                 #txpower <dBm>      set real BLE TX power (-12..+9, 3 dB steps)  -> "#txpower ok <dBm>"
//                 #adv off            stop advertising (out-of-range); a connected phone is NOT dropped
//                 #adv on             advertise again                               -> echoes "#adv on|off"
//                 #drop               drop the phone AND stop advertising (forced disconnect) -> "#drop ok"
//                 #status             -> "#status txpower=<dBm> adv=<on|off> conn=<0|1> name=<name>"
//   ESP32 -> PC : <readdata           the ELD app wrote a command ('<' + text)
//                 #connected          a phone connected (Bluetooth link up)
//                 #subscribed         the app turned notifications on again on a live link
//                 #disconnected       the app unsubscribed OR the link dropped (sent once per session)
//                 other lines         human log text (the app shows them in its log)
// The board switches to PC mode on the first line starting with '#' or '$' (the app sends "#txpower"
// right after opening the port). In PC mode the board's own truck model stops. Press RST to go back to
// standalone mode.
bool     pcMode     = false;
bool     advEnabled = true;     // advertising wanted right now ("#adv off" pauses it)
bool     dropped    = false;    // "#drop" (forced disconnect): stay silent until "#adv on"
bool     appUp      = false;    // we told the PC "#connected"/"#subscribed" and not yet "#disconnected"
int      txDbm      = 9;

// BLE events arrive on the BLE task; we hand them to loop() IN ORDER through a FreeRTOS queue.
enum EvKind : uint8_t { EV_WRITE = 0, EV_CONNECT = 1, EV_DISCONNECT = 2, EV_SUB = 3, EV_UNSUB = 4 };
bool subscribed = false;          // the app has notifications ON for 7add0003 (this is what "connected" means to the PC)
struct CmdMsg { uint8_t kind; uint8_t len; char text[160]; };
QueueHandle_t cmdQueue;

void postEvent(uint8_t kind, const char* data = nullptr, size_t len = 0) {
  CmdMsg m = {};
  m.kind = kind;
  if (len > sizeof(m.text) - 1) len = sizeof(m.text) - 1;
  if (data && len) memcpy(m.text, data, len);
  m.len = (uint8_t)len;
  xQueueSend(cmdQueue, &m, 0);
}

// ============================== TIME ==============================
void utcTokens(char* hhmmss, char* ddmmyy) {
  time_t now = time(nullptr);
  struct tm u;
  gmtime_r(&now, &u);
  sprintf(hhmmss, "%02d%02d%02d", u.tm_hour, u.tm_min, u.tm_sec);
  sprintf(ddmmyy, "%02d%02d%02d", u.tm_mday, u.tm_mon + 1, u.tm_year % 100);
}

void setUtc(int y, int mo, int d, int h, int mi, int s) {
  struct tm t = {};
  t.tm_year = y - 1900; t.tm_mon = mo - 1; t.tm_mday = d;
  t.tm_hour = h; t.tm_min = mi; t.tm_sec = s;
  setenv("TZ", "UTC0", 1); tzset();
  time_t epoch = mktime(&t);
  struct timeval tv = { epoch, 0 };
  settimeofday(&tv, nullptr);
}

void setClockFromCompileTime() {
  const char* months = "JanFebMarAprMayJunJulAugSepOctNovDec";
  char mon[4]; int d, y, h, mi, s;
  sscanf(__DATE__, "%3s %d %d", mon, &d, &y);
  sscanf(__TIME__, "%d:%d:%d", &h, &mi, &s);
  int mo = (strstr(months, mon) - months) / 3 + 1;
  setUtc(y, mo, d, h, mi, s);
  struct timeval tv; gettimeofday(&tv, nullptr);
  tv.tv_sec -= (time_t)COMPILE_PC_UTC_OFFSET_MIN * 60;   // local -> UTC
  settimeofday(&tv, nullptr);
}

void syncClock() {
  setenv("TZ", "UTC0", 1); tzset();
  if (strlen(WIFI_SSID) > 0) {
    Serial.printf("Connecting to Wi-Fi \"%s\" to get the time...\n", WIFI_SSID);
    WiFi.mode(WIFI_STA);
    WiFi.begin(WIFI_SSID, WIFI_PASS);
    uint32_t start = millis();
    while (WiFi.status() != WL_CONNECTED && millis() - start < 15000) { delay(250); Serial.print("."); }
    Serial.println();
    if (WiFi.status() == WL_CONNECTED) {
      configTime(0, 0, "pool.ntp.org", "time.google.com");
      struct tm t;
      if (getLocalTime(&t, 10000)) Serial.println("Time synced from the internet.");
      else Serial.println("Wi-Fi OK but time server did not answer.");
    } else {
      Serial.println("Wi-Fi failed (check name/password).");
    }
    WiFi.disconnect(true);
    WiFi.mode(WIFI_OFF);    // Wi-Fi off: BLE works best alone
  }
  if (time(nullptr) < 1700000000) {   // still not a sane date
    setClockFromCompileTime();
    Serial.println("Clock set from compile time (approximate). Use  time YYYY-MM-DD HH:MM:SS  (UTC) to correct it.");
  }
}

// ============================== PACKETS (mirror MTPacket.cs) ==============================
String telemetry(const char* prefix, int ignOverride = -1) {
  int ign = ignOverride >= 0 ? ignOverride : (eng.ignitionOn ? 1 : 0);
  long speedKmh   = lround(eng.speedMph * 1.60934);
  long rawOdo     = lround(eng.odometerMi / 0.0621371);
  long engHrsX100 = lround(eng.engineHours * 100);
  char hhmmss[8], ddmmyy[8];
  utcTokens(hhmmss, ddmmyy);
  char buf[200];
  snprintf(buf, sizeof(buf), "%s,%d,%d,%ld,%ld,%ld,%.6f,%.6f,3,%d,%s,%s,%d,%.1f,%.1f,%d,%ld",
           prefix, ign, eng.rpm, speedKmh, rawOdo, engHrsX100, eng.lat, eng.lon,
           eng.heading, hhmmss, ddmmyy, eng.ecmActive ? 1 : 0, eng.fuel1, eng.fuel2,
           eng.satellites, speedKmh /* gps speed tracks vehicle speed */);
  return String(buf);
}

String versionPacket() {
  return String("LV,") + VIN + "," + MCU_HW + "," + MCU_FW + "," + BLE_HW + "," + BLE_FW + "," +
         CAN_MODE + "," + CAN_MASK + "," + DEVICE_MAC;
}

int hexVal(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

String encodeObd2(String code) {
  code.toUpperCase();
  if (code.length() != 5) return "0000";
  int s;
  switch (code[0]) { case 'P': s = 0; break; case 'C': s = 1; break; case 'B': s = 2; break; case 'U': s = 3; break; default: return "0000"; }
  int d0 = hexVal(code[1]);
  if (d0 < 0 || d0 > 3) return "0000";
  return String(s * 4 + d0, HEX) + code.substring(2, 5);
}

// J1939 DM1 entry (8 hex): SPN bits 0-7, SPN bits 8-15, (SPN bits 16-18 << 5 | FMI), occurrence count.
String encodeJ1939(long spn, int fmi, int oc) {
  char b[9];
  sprintf(b, "%02X%02X%02X%02X", (int)(spn & 0xFF), (int)((spn >> 8) & 0xFF),
          (int)((((spn >> 16) & 0x7) << 5) | (fmi & 0x1F)), oc & 0x7F);
  return String(b);
}

// J1939 equivalent of the OBD-II test codes (same mapping as windows/MatrackSim.Core/MTPacket.cs)
String obdToJ1939(String code) {
  code.toUpperCase();
  if (code == "P0217") return encodeJ1939(110, 0, 1);    // engine over-temp   -> SPN 110 FMI 0
  if (code == "P0143") return encodeJ1939(3217, 4, 1);   // O2 sensor low      -> SPN 3217 FMI 4
  if (code == "C0035") return encodeJ1939(904, 2, 1);    // wheel speed sensor -> SPN 904 FMI 2
  if (code == "U0101") return encodeJ1939(639, 9, 1);    // lost comm with TCM -> SPN 639 FMI 9
  return encodeJ1939(520192, 31, 1);                     // anything else: proprietary SPN, FMI 31
}

// Real tracker layout (protocol doc + customer dumps):  LD,UTCTime,UTCDate,CANmode,count,MIL,codes
// No faults -> "LD,t,d,1,0,0," (empty list, then $$). CAN mode 1/2 = J1939, 8 hex per code; 3-6 = OBD-II, 4 hex.
String dtcPacket() {
  bool j1939 = String(CAN_MODE) == "1" || String(CAN_MODE) == "2";
  String blob = "";
  for (int i = 0; i < dtcCount; i++) blob += j1939 ? obdToJ1939(dtcCodes[i]) : encodeObd2(dtcCodes[i]);
  blob.toUpperCase();
  char hhmmss[8], ddmmyy[8];
  utcTokens(hhmmss, ddmmyy);
  return String("LD,") + hhmmss + "," + ddmmyy + "," + CAN_MODE + "," + dtcCount + "," + (dtcCount > 0 ? 1 : 0) + "," + blob;
}

// ============================== SENDING ==============================
void notifyBytes(const uint8_t* data, size_t len) {
  if (!connected || dataChar == nullptr) return;
  dataChar->setValue((uint8_t*)data, len);
  dataChar->notify();
  delay(8);   // small gap so the BLE stack never drops a notification
}

// Unframed reply (ACK,DATA / LAST_STORED_PACKET / SAVED PACKET COUNT:0 ...)
void sendRaw(const String& s) {
  Serial.println("  -> " + s);
  notifyBytes((const uint8_t*)s.c_str(), s.length());
}

// Framed packet: "$" + hex(total) + hex(index) + "0" + slice ; whole payload ends with "$$"
void sendFramed(const String& payload) {
  Serial.println("  -> " + payload);
  String body = payload + "$$";
  int len = body.length();
  int size = max(16, (int)ceil(len / 9.0));
  int total = (len + size - 1) / size;
  for (int i = 0; i < total; i++) {
    String frame = "$" + String(total, HEX) + String(i, HEX) + "0" + body.substring(i * size, min(len, (i + 1) * size));
    notifyBytes((const uint8_t*)frame.c_str(), frame.length());
  }
}

// ============================== COMMANDS FROM THE APP (mirror HandleTrackerCommand) ==============================
void startStreaming() {
  streaming = true;
  lastIgnitionSent = -1;
  lastWatchdogMs = millis();
}

void handleAppCommand(String raw) {
  String c = raw; c.trim(); c.toLowerCase();
  Serial.println("<- app: " + raw);
  if (c.startsWith("readdata")) {
    sendRaw("ACK,DATA");
    sendFramed(versionPacket());
    sendFramed(versionPacket());          // >=2 LV so the app learns VIN/firmware
    startStreaming();
  } else if (c.startsWith("readvin")) {
    sendFramed(versionPacket());
  } else if (c.startsWith("readstr")) {
    // Deliver what the app can use: records stamped before outageStart + 370 s are withheld (the app
    // would classify them as already assigned and silently discard them).
    time_t cutoff = outageStart ? outageStart + (time_t)APP_DRIVING_CLOSE : 0;
    int from = 0;
    while (from < storedCount && storedUtc[from] < cutoff) from++;
    if (from > 0) Serial.printf("   (%d earlier stored packets withheld: inside the app's 370 s driving-close window)\n", from);
    if (storedCount - from > 0) {
      dumping = true; dumpFrom = from; dumpIdx = from; dumpCount = storedCount - from; sinceDump = STORED_CADENCE_SEC;
      flashFullWarned = false;
      Serial.printf("▶ app sent readstr → dumping %d stored packets recorded while offline\n", dumpCount);
    } else {
      storedCount = 0;
      sendRaw("LAST_STORED_PACKET");
      sendRaw("SAVED PACKET COUNT:0");
    }
  } else if (c.startsWith("readdtc")) {
    sendFramed(dtcPacket());
  } else if (c.startsWith("clrdtc")) {
    dtcCount = 0;
  } else if (c.startsWith("stopdata")) {
    sendRaw("ACK,STOP");
    streaming = false;
  } else if (c.startsWith("$ack") || c.startsWith("ack")) {
    // flow-control ack: nothing to do (we stream on a fixed 1 s cadence)
  } else if (c.startsWith("$err") || c.startsWith("err")) {
    if (lastLivePayload.length()) sendFramed(lastLivePayload);   // app rejected a frame -> resend
  } else if (c.startsWith("$wdg") || c.startsWith("wdg")) {
    lastWatchdogMs = millis();             // keep-alive, no reply
  }
}

// ============================== BLE CALLBACKS ==============================
class ServerCallbacks : public BLEServerCallbacks {
  // (no Serial prints here: this runs on the BLE task and could garble a bridge line mid-write)
  void onConnect(BLEServer* s) override {     // portable: works with Bluedroid (ESP32) and NimBLE (ESP32-C3)
    connId = s->getConnId();
    connected = true;
    postEvent(EV_CONNECT);
  }
  void onDisconnect(BLEServer* s) override {
    connected = false;
    postEvent(EV_DISCONNECT);
  }
};

class CommandCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* ch) override {
    auto v = ch->getValue();               // std::string (core 2.x) or String (core 3.x)
    postEvent(EV_WRITE, v.c_str(), v.length());
  }
};

// The app turning notifications ON/OFF on 7add0003 (its "I'm listening" switch).
#if defined(CONFIG_NIMBLE_ENABLED)
class DataCallbacks : public BLECharacteristicCallbacks {
  void onSubscribe(BLECharacteristic* ch, ble_gap_conn_desc* desc, uint16_t subValue) override {
    postEvent(subValue ? EV_SUB : EV_UNSUB);
  }
};
#else
class CccdCallbacks : public BLEDescriptorCallbacks {
  void onWrite(BLEDescriptor* d) override {
    postEvent(((BLE2902*)d)->getNotifications() ? EV_SUB : EV_UNSUB);
  }
};
#endif

void startAdvertising() {
  BLEAdvertising* adv = BLEDevice::getAdvertising();
  BLEAdvertisementData advData;
  advData.setFlags(0x06);                                  // general discoverable, BLE only
  advData.setCompleteServices(BLEUUID(SERVICE_UUID));      // Android finds us by this
  BLEAdvertisementData scanData;
  scanData.setName(ADVERTISED_NAME.c_str());               // iOS finds us by this
  adv->setAdvertisementData(advData);
  adv->setScanResponseData(scanData);
  adv->start();
}

void setupBle() {
  if (ADVERTISED_NAME.length() == 0) {
    uint8_t mac[6];
    esp_read_mac(mac, ESP_MAC_BT);
    char suffix[5];
    sprintf(suffix, "%02X%02X", mac[4], mac[5]);
    ADVERTISED_NAME = String("ELD-MA:") + suffix;
  }
  BLEDevice::init(ADVERTISED_NAME.c_str());
  BLEDevice::setMTU(185);

  server = BLEDevice::createServer();
  server->setCallbacks(new ServerCallbacks());

  BLEService* svc = server->createService(SERVICE_UUID);

  BLECharacteristic* cmdChar = svc->createCharacteristic(
      TX_UUID, BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR);
  cmdChar->setCallbacks(new CommandCallbacks());

  dataChar = svc->createCharacteristic(RX_UUID, BLECharacteristic::PROPERTY_NOTIFY);
#if defined(CONFIG_NIMBLE_ENABLED)
  dataChar->setCallbacks(new DataCallbacks());       // NimBLE (ESP32-C3) adds the 0x2902 descriptor itself
#else
  BLE2902* cccd = new BLE2902();                     // Bluedroid (classic ESP32): add it by hand
  cccd->setCallbacks(new CccdCallbacks());
  dataChar->addDescriptor(cccd);
#endif

  svc->start();
  startAdvertising();
}

// ============================== SERIAL MONITOR CONTROLS ==============================
void printHelp() {
  Serial.println();
  Serial.println("===== Matrack ESP32 tracker — commands (type, then Enter) =====");
  Serial.println("  on                 ignition ON (engine idles)");
  Serial.println("  off                ignition OFF");
  Serial.println("  speed 65           drive at 65 mph (needs ignition on).  speed 0 = stop");
  Serial.println("  heading 90         direction in degrees (0=N 90=E 180=S 270=W)");
  Serial.println("  pos 37.78 -121.97  jump to a latitude/longitude");
  Serial.println("  fuel 50            set both fuel tanks to 50%");
  Serial.println("  fault P0143        add a fault code (app sees it on readdtc)");
  Serial.println("  clear              remove all fault codes");
  Serial.println("  time 2026-11-14 10:30:00   set the clock (UTC)");
  Serial.println("  storeint 30        offline recorder: one stored packet every 30 s (real tracker 1800)");
  Serial.println("  stored             how many stored packets are waiting for the app's readstr");
  Serial.println("  clearstored        erase the stored packets");
  Serial.println("  status             show everything");
  Serial.println("  help               this list");
  Serial.println();
}

void printStatus() {
  char hhmmss[8], ddmmyy[8]; utcTokens(hhmmss, ddmmyy);
  Serial.println();
  Serial.println("Name      : " + ADVERTISED_NAME);
  Serial.printf ("Phone     : %s%s\n", connected ? "CONNECTED" : "not connected (advertising)", streaming ? ", streaming" : "");
  Serial.printf ("Ignition  : %s   RPM %d   Speed %.1f mph (target %.0f)\n", eng.ignitionOn ? "ON" : "OFF", eng.rpm, eng.speedMph, eng.targetMph);
  Serial.printf ("Odometer  : %.1f mi   Engine hours %.2f\n", eng.odometerMi, eng.engineHours);
  Serial.printf ("Position  : %.6f, %.6f  heading %d\n", eng.lat, eng.lon, eng.heading);
  Serial.printf ("Fuel      : %.1f%% / %.1f%%\n", eng.fuel1, eng.fuel2);
  Serial.printf ("Faults    : %d\n", dtcCount);
  Serial.printf ("Stored    : %d packet(s), one every %.0f s while offline%s\n", storedCount, storedIntervalSec, dumping ? " (dumping)" : "");
  Serial.printf ("UTC time  : %s  date %s (HHMMSS / DDMMYY)\n", hhmmss, ddmmyy);
  Serial.println();
}

void handleSerialCommand(String line) {
  line.trim();
  if (line.length() == 0) return;
  String lower = line; lower.toLowerCase();
  int sp = lower.indexOf(' ');
  String cmd = sp < 0 ? lower : lower.substring(0, sp);
  String arg = sp < 0 ? "" : line.substring(sp + 1); arg.trim();

  if (cmd == "on")            { eng.ignitionOn = true;  Serial.println("Ignition ON"); }
  else if (cmd == "off")      { eng.ignitionOn = false; eng.targetMph = 0; Serial.println("Ignition OFF"); }
  else if (cmd == "speed")    {
    if (!eng.ignitionOn) Serial.println("Turn ignition on first:  on");
    else { eng.targetMph = constrain(arg.toFloat(), 0, 100); Serial.printf("Target speed %.0f mph\n", eng.targetMph); }
  }
  else if (cmd == "heading")  { eng.heading = ((arg.toInt() % 360) + 360) % 360; Serial.printf("Heading %d\n", eng.heading); }
  else if (cmd == "pos")      {
    int s2 = arg.indexOf(' ');
    if (s2 < 0) Serial.println("Usage: pos 37.78 -121.97");
    else { eng.lat = arg.substring(0, s2).toDouble(); eng.lon = arg.substring(s2 + 1).toDouble(); Serial.println("Position set"); }
  }
  else if (cmd == "fuel")     { eng.fuel1 = eng.fuel2 = constrain(arg.toFloat(), 0, 100); Serial.println("Fuel set"); }
  else if (cmd == "fault")    {
    if (dtcCount < 8 && arg.length() == 5) { dtcCodes[dtcCount++] = arg; arg.toUpperCase(); Serial.println("Fault " + arg + " added"); }
    else Serial.println("Usage: fault P0143  (max 8)");
  }
  else if (cmd == "clear")    { dtcCount = 0; Serial.println("Faults cleared"); }
  else if (cmd == "storeint") {
    double v = arg.toFloat();
    if (v >= 1) { storedIntervalSec = v; sinceLastStored = 0; Serial.printf("Offline recorder: one stored packet every %.0f s\n", v); }
    else Serial.println("Usage: storeint 30   (seconds; real tracker = 1800)");
  }
  else if (cmd == "stored")   { Serial.printf("Stored packets in flash: %d (every %.0f s while offline)\n", storedCount, storedIntervalSec); }
  else if (cmd == "clearstored") { storedCount = 0; dumping = false; outageStart = 0; Serial.println("Stored packets cleared"); }
  else if (cmd == "time")     {
    int y, mo, d, h, mi, s;
    if (sscanf(arg.c_str(), "%d-%d-%d %d:%d:%d", &y, &mo, &d, &h, &mi, &s) == 6) { setUtc(y, mo, d, h, mi, s); Serial.println("Clock set (UTC)"); }
    else Serial.println("Usage: time 2026-11-14 10:30:00   (UTC)");
  }
  else if (cmd == "status")   printStatus();
  else if (cmd == "help")     printHelp();
  else Serial.println("Unknown command. Type  help");
}

// ============================== SIMULATION TICK (mirror EngineState.Advance) ==============================
void advanceEngine(double dt) {
  if (!eng.ignitionOn) { eng.rpm = 0; eng.speedMph = 0; eng.targetMph = 0; return; }
  bool outOfFuel = eng.fuel1 <= 0 && eng.fuel2 <= 0;
  double target = outOfFuel ? 0 : eng.targetMph;
  if (eng.speedMph < target)      eng.speedMph = min(target, eng.speedMph + ACCEL_MPH_S * dt);
  else if (eng.speedMph > target) eng.speedMph = max(target, eng.speedMph - DECEL_MPH_S * dt);

  double miles = eng.speedMph * (dt / 3600.0);
  eng.odometerMi  += miles;
  eng.engineHours += dt / 3600.0;
  eng.rpm = eng.speedMph > 0 ? IDLE_RPM + (int)(eng.speedMph * RPM_PER_MPH) : IDLE_RPM;
  eng.fuel1 = max(0.0, eng.fuel1 - miles * FUEL_PCT_PER_MI);
  eng.fuel2 = max(0.0, eng.fuel2 - miles * FUEL_PCT_PER_MI * 0.85);

  // move the truck on the map along its heading
  double rad = eng.heading * PI / 180.0;
  eng.lat += miles * cos(rad) / 69.0;
  eng.lon += miles * sin(rad) / (69.0 * cos(eng.lat * PI / 180.0));
}

// ============================== ARDUINO ENTRY POINTS ==============================
void setup() {
  Serial.begin(115200);
  delay(500);
  if (LED_PIN >= 0) pinMode(LED_PIN, OUTPUT);
  Serial.println("\n\nMatrack ESP32 tracker starting...");

  cmdQueue = xQueueCreate(16, sizeof(CmdMsg));
  syncClock();
  setupBle();

  Serial.println("Advertising as \"" + ADVERTISED_NAME + "\" — open the Matrack ELD app and connect.");
  printHelp();
}

uint32_t lastTickMs = 0;
double   sincePacket = 0;
String   serialLine = "";

// ============================== PC MODE (Windows app protocol) ==============================
#include <esp_bt.h>   // ESP_PWR_LVL_* / ESP_BLE_PWR_TYPE_* enums

struct PowerStep { int dbm; esp_power_level_t level; };
static const PowerStep POWER_STEPS[] = {
  { -12, ESP_PWR_LVL_N12 }, { -9, ESP_PWR_LVL_N9 }, { -6, ESP_PWR_LVL_N6 }, { -3, ESP_PWR_LVL_N3 },
  {   0, ESP_PWR_LVL_N0  }, {  3, ESP_PWR_LVL_P3 }, {  6, ESP_PWR_LVL_P6 }, {  9, ESP_PWR_LVL_P9 },
};

void applyTxPower(int requestedDbm) {
  int best = 0, bestDiff = 1000;
  for (int i = 0; i < (int)(sizeof(POWER_STEPS) / sizeof(POWER_STEPS[0])); i++) {
    int diff = abs(requestedDbm - POWER_STEPS[i].dbm);
    if (diff < bestDiff) { bestDiff = diff; best = i; }
  }
  BLEDevice::setPower(POWER_STEPS[best].level, ESP_BLE_PWR_TYPE_ADV);      // advertising RSSI
  BLEDevice::setPower(POWER_STEPS[best].level, ESP_BLE_PWR_TYPE_DEFAULT);  // connected RSSI
  txDbm = POWER_STEPS[best].dbm;
}

void enterPcMode() {
  if (pcMode) return;
  pcMode = true;
  streaming = false;
  eng.targetMph = 0;
  Serial.println("Windows app took over: the board is now its Bluetooth radio (" + ADVERTISED_NAME + "). Press RST for standalone mode.");
  if (appUp) Serial.println("#connected");          // a phone was already on the link
}

void handlePcControl(const String& line) {
  if (line.startsWith("#txpower ")) {
    String arg = line.substring(9); arg.trim();
    if (arg.length() == 0) return;
    applyTxPower(arg.toInt());
    Serial.println("#txpower ok " + String(txDbm));
  } else if (line == "#adv off") {
    advEnabled = false;
    BLEDevice::getAdvertising()->stop();
    Serial.println("#adv off");
  } else if (line == "#adv on") {
    advEnabled = true;
    dropped = false;
    if (!connected) startAdvertising();
    Serial.println("#adv on");
  } else if (line == "#drop") {
    advEnabled = false;
    dropped = true;
    BLEDevice::getAdvertising()->stop();
    if (connected) server->disconnect(connId);
    Serial.println("#drop ok");
  } else if (line == "#status") {
    Serial.println("#status txpower=" + String(txDbm) + " adv=" + (advEnabled ? "on" : "off") +
                   " conn=" + (connected ? "1" : "0") + " name=" + ADVERTISED_NAME);
  }
  // any other '#' line: ignored
}

void onSerialLine(const String& line) {
  bool protocol = line.startsWith("#") || line.startsWith("$");
  if (!pcMode && !protocol) { handleSerialCommand(line); return; }   // standalone: a typed command
  enterPcMode();
  if (line.startsWith("#")) { handlePcControl(line); return; }
  notifyBytes((const uint8_t*)line.c_str(), line.length());          // a frame / raw reply from the PC
}

void loop() {
  // 1) lines from the USB serial port: Serial Monitor commands, or the Windows app's protocol lines
  while (Serial.available()) {
    char ch = Serial.read();
    if (ch == '\n') { if (serialLine.length() && serialLine.length() <= 512) onSerialLine(serialLine); serialLine = ""; }
    else if (ch != '\r' && serialLine.length() <= 512) serialLine += ch;   // >512 chars: dropped at '\n'
  }

  // 3) BLE events (connect / app command / disconnect), in the order they happened
  CmdMsg m;
  while (xQueueReceive(cmdQueue, &m, 0) == pdTRUE) {
    if (m.kind == EV_CONNECT) {
      appUp = true;
      subscribed = false;
      if (pcMode) Serial.println("#connected");
      else Serial.println("*** Phone CONNECTED (Bluetooth link up) ***");
    } else if (m.kind == EV_SUB) {
      subscribed = true;
      if (!appUp) {                                  // the app came back on a link that stayed up
        appUp = true;
        if (pcMode) Serial.println("#subscribed");
      }
      if (!pcMode) Serial.println("*** App subscribed to data ***");
    } else if (m.kind == EV_UNSUB) {
      // The app turned notifications OFF, e.g. the ELD app disconnected while another app (nRF Connect)
      // still holds the Bluetooth link. Report it as a disconnect, as the PC's own Bluetooth path does.
      subscribed = false;
      streaming = false;
      if (appUp) {
        appUp = false;
        if (pcMode) Serial.println("#disconnected");
        else Serial.println("*** App unsubscribed — streaming stopped ***");
      }
    } else if (m.kind == EV_DISCONNECT) {
      subscribed = false;
      streaming = false;
      if (appUp) { appUp = false; if (pcMode) Serial.println("#disconnected"); }
      if (!pcMode) Serial.println("*** Phone DISCONNECTED ***");
      if (dumping) {                                 // flash is only erased once the whole dump went out
        dumping = false;
        Serial.printf("↩ link dropped mid-dump — %d stored packets kept for the next readstr\n", storedCount);
      }
      if (!dropped) {                                // a real tracker advertises again after every disconnect
        advEnabled = true;
        delay(300);
        startAdvertising();
        if (!pcMode) Serial.println("Advertising again as \"" + ADVERTISED_NAME + "\"");
      }
    } else if (pcMode) {
      String cmd = String(m.text);
      cmd.replace("\r", ""); cmd.replace("\n", "");
      Serial.println("<" + cmd);                     // the ELD app's command -> PC
    } else {
      handleAppCommand(String(m.text));
    }
  }

  // 4) simulation tick every 200 ms (standalone mode only — in bridge mode the PC app is the engine)
  uint32_t now = millis();
  if (!pcMode && now - lastTickMs >= 200) {
    double dt = (now - lastTickMs) / 1000.0;
    if (lastTickMs == 0 || dt > 1.0) dt = 0.2;
    lastTickMs = now;
    advanceEngine(dt);

    // offline recorder: no app listening + engine on → one stored packet every storedIntervalSec
    if (!subscribed && eng.ignitionOn) {
      if (!outageStart) outageStart = time(nullptr);
      sinceLastStored += dt;
      if (sinceLastStored >= storedIntervalSec) {
        sinceLastStored = 0;
        if (storedCount < STORED_CAPACITY) {
          storedPkts[storedCount] = telemetry("SP");
          storedUtc[storedCount] = time(nullptr);
          storedCount++;
          Serial.printf("⏺ recording offline — %d stored packet(s) (sent on the app's next readstr)\n", storedCount);
        } else if (!flashFullWarned) {
          flashFullWarned = true;
          Serial.printf("⚠ stored flash full (%d packets) — older offline miles stop being recorded\n", STORED_CAPACITY);
        }
      }
    } else if (subscribed) {
      sinceLastStored = 0;
      if (!dumping && storedCount == 0) outageStart = 0;
    }

    // stored dump: one packet per STORED_CADENCE_SEC, then LAST_STORED_PACKET + the true count
    if (dumping && connected) {
      sinceDump += dt;
      if (sinceDump >= STORED_CADENCE_SEC) {
        sinceDump = 0;
        if (dumpIdx < storedCount) {
          sendFramed(storedPkts[dumpIdx++]);
        } else {
          sendRaw("LAST_STORED_PACKET");
          sendRaw("SAVED PACKET COUNT:" + String(dumpCount));
          dumping = false;
          storedCount = 0;                           // erased only after the whole dump went out
          outageStart = 0;
          Serial.println("✓ stored dump complete");
        }
      }
    }

    sincePacket += dt;
    if (connected && streaming && sincePacket >= PACKET_INTERVAL) {
      sincePacket = 0;
      int ign = eng.ignitionOn ? 1 : 0;
      if (lastIgnitionSent != ign) { sendFramed(telemetry("LI", ign)); lastIgnitionSent = ign; }
      lastLivePayload = telemetry("LP");
      sendFramed(lastLivePayload);
    }
    if (streaming && millis() - lastWatchdogMs > WATCHDOG_MS) {
      streaming = false;
      Serial.println("No $wdg from the app for 90 s — streaming paused (a real tracker does this). Resumes on readdata.");
    }
  }
  if (pcMode) lastTickMs = now;

  // 5) LED: slow blink = waiting for phone, solid = connected
  if (LED_PIN >= 0) digitalWrite(LED_PIN, connected ? HIGH : ((now / 500) % 2));
}
