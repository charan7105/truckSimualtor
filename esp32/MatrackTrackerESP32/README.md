# ESP32 Matrack Tracker — step-by-step (beginner)

The ESP32-WROOM **is** the tracker. It advertises over Bluetooth, the Matrack ELD app connects to it,
and it streams engine/GPS data every second. You drive the "truck" by typing commands on the PC.
The PC's own Bluetooth is not used at all, so the "Adapter can't advertise" problem goes away.

> Test account on the TEST server only.

---

## Step 1 — Install Arduino IDE
1. Download **Arduino IDE 2.x** from https://www.arduino.cc/en/software and install it (all defaults).
2. Open it once.

## Step 2 — Add ESP32 support to Arduino IDE
1. **File → Preferences**.
2. In **"Additional boards manager URLs"** paste:
   `https://espressif.github.io/arduino-esp32/package_esp32_index.json`
3. Click **OK**.
4. **Tools → Board → Boards Manager…** (or the board icon on the left).
5. Search **esp32**. Install **"esp32 by Espressif Systems"**. This takes a few minutes.

## Step 3 — Plug in the ESP32
1. Connect the ESP32 to the PC with a USB cable. **Use a data cable.** Some cheap cables only charge.
2. Open **Device Manager → Ports (COM & LPT)**. You should see something like
   `Silicon Labs CP210x … (COM5)` or `USB-SERIAL CH340 (COM5)`. Note the **COM number**.
3. If no port appears, install the USB driver for the chip printed near the USB socket:
   - **CP2102** → https://www.silabs.com/developers/usb-to-uart-bridge-vcp-drivers
   - **CH340** → https://www.wch-ic.com/downloads/CH341SER_EXE.html
   Then unplug and replug the board.

## Step 4 — Open the sketch
1. Arduino IDE → **File → Open…**
2. Open `esp32\MatrackTrackerESP32\MatrackTrackerESP32.ino` from this project.
   (The folder name and file name must stay the same. Arduino requires this.)

## Step 5 — Optional: set Wi-Fi for the correct clock
At the top of the sketch:
```cpp
const char* WIFI_SSID = "YourWifiName";
const char* WIFI_PASS = "YourWifiPassword";
```
The ESP32 has no clock battery. Wi-Fi is used once at boot to get the exact time, then switched off.
If you leave these empty, the clock starts from the time you compiled the sketch, which is close enough
for testing. You can also set the clock later with the `time` command.

## Step 6 — Board settings (Tools menu)
| Setting | Value |
|---|---|
| **Board** | `ESP32 Dev Module` |
| **Port** | the COM port from Step 3 |
| **Partition Scheme** | **`Huge APP (3MB No OTA/1MB SPIFFS)`** ← important: Bluetooth + Wi-Fi is too big for the default |
| Upload Speed | 921600 (if upload fails, use 115200) |

### If your board is an **ESP32-C3** (e.g. "ESP32-C3-WROOM", "C3 Super Mini")
| Setting | Value |
|---|---|
| **Board** | **`ESP32C3 Dev Module`** |
| **Port** | the COM port from Step 3 |
| **Partition Scheme** | **`Huge APP (3MB No OTA/1MB SPIFFS)`** |
| **USB CDC On Boot** | **`Enabled`** if the board has only one USB-C port and no separate CP2102/CH340 chip. Otherwise the Serial Monitor shows nothing. |
| Flash Mode | `DIO` if the upload works but the board doesn't start |

On a C3 the button names are **BOOT** and **RST**. The C3 has no simple blue LED, so the sketch doesn't
use the LED. Watch the Serial Monitor instead.

## Step 7 — Upload
1. Click the **→ Upload** button (top-left).
2. Wait for `Connecting.......` in the bottom panel.
   **If it stays stuck on "Connecting…", press and hold the `BOOT` button on the board until the upload starts.**
3. Wait for `Hard resetting via RTS pin...`. That means the upload is done.

## Step 8 — Open the Serial Monitor (your control panel)
1. **Tools → Serial Monitor**.
2. At the bottom right, set **115200 baud** and **"Newline"**.
3. Press the board's **EN / RST** button once. You should see:
   ```
   Matrack ESP32 tracker starting...
   Advertising as "ELD-MA:1A2B" — open the Matrack ELD app and connect.
   ```
   The blue LED blinks while it waits for a phone.

## Step 9 — Connect the ELD app
1. Log into the ELD app on the phone with the **test account**.
2. Connect to the tracker named **`ELD-MA:xxxx`**. Android finds it automatically by its service ID.
3. In the Serial Monitor you'll see `*** Phone CONNECTED ***`, then `<- app: readdata`, and then
   packets going out (`-> LP,...`) every second. The blue LED stays on.

## Step 10 — Drive the truck (type in the Serial Monitor box, press Enter)
| Command | What it does |
|---|---|
| `on` | ignition ON (engine idles at 750 rpm) |
| `speed 65` | accelerate to 65 mph (truck moves on the map) |
| `speed 0` | brake to a stop |
| `heading 90` | direction: 0 = North, 90 = East, 180 = South, 270 = West |
| `pos 37.78 -121.97` | jump to a lat/lon |
| `fuel 50` | set fuel tanks to 50% |
| `fault P0143` / `clear` | add a fault code / clear them |
| `off` | ignition OFF |
| `time 2026-11-14 10:30:00` | set the clock (**UTC**) |
| `status` | show everything |
| `help` | show the list |

Typical test: `on` → wait 10 s → `speed 65` → watch the app go to Driving → `speed 0` → `off`.

---

## Troubleshooting
| Problem | Fix |
|---|---|
| Compile error: *"Sketch too big"* | Step 6: Partition Scheme = **Huge APP** |
| Upload stuck at `Connecting…` | Hold **BOOT** while uploading. Try another USB cable or port. |
| No COM port | Use a data cable and install the driver (Step 3) |
| Serial Monitor shows garbage | Set baud to **115200** |
| Phone doesn't see `ELD-MA:…` | Press **EN** to restart the board. Make sure the phone's Bluetooth is on. Unplug the PC sim / other trackers. |
| Connects then drops after ~90 s | The app stopped sending `$wdg`. Reconnect from the app. |
| Wrong times in the app | Add Wi-Fi (Step 5) or use the `time` command (UTC!) |

## Using it with the Windows simulator app (full dashboard, scenarios, routes)
The board has two modes:
- **Standalone** (no PC app): you drive with Serial Monitor commands, as above.
- **PC mode:** the Windows app uses the board as its Bluetooth radio and builds every packet. The board
  switches to PC mode by itself when the app opens the port. Press **RST** to go back to standalone.

Steps:
1. Upload the sketch once (Steps 6–7), then **close Arduino IDE**. Only one program can use the COM port.
2. Start the Windows app. In the **CONNECTION** panel (right side), pick the board's **COM port** in the port
   box, then switch **ESP32** on.
3. The app's log shows `Windows app took over: the board is now its Bluetooth radio (ELD-MA:XXXX)`.
4. Connect from the ELD app. Drive from the Windows app.
5. The **RSSI** slider now sets the board's real transmit power (−12 … +9 dBm). The phone sees a real
   weaker or stronger signal.

USB protocol (must match `MatrackSim.App/TrackerPeripheral.cs` → `StartSerial` / `Drain` / `OnSerialLine`):

| Direction | Line | Meaning |
|---|---|---|
| PC → board | any line not starting with `#` | send it to the phone as one BLE notification |
| PC → board | `#txpower <dBm>` | real TX power → reply `#txpower ok <dBm>` |
| PC → board | `#adv off` / `#adv on` | stop / restart advertising (out-of-range test). A connected phone is kept. **After any disconnect the board advertises again** (like a real tracker) |
| PC → board | `#drop` | disconnect the phone and stop advertising (forced disconnect) → `#drop ok`. Stays silent until `#adv on` |
| PC → board | `#status` | → `#status txpower=.. adv=on/off conn=0/1 name=ELD-MA:XXXX` |
| board → PC | `<readdata` | the phone wrote a command |
| board → PC | `#connected` / `#subscribed` | phone connected / app listening again on a live link |
| board → PC | `#disconnected` | app unsubscribed or link dropped |

## Stored packets (offline recorder)
Like a real tracker, the board keeps recording while no app is connected (engine on) and sends the backlog when
the app asks with `readstr` after reconnecting: the stored `SP` packets one per second, then
`LAST_STORED_PACKET` and `SAVED PACKET COUNT:n`. If the link drops mid-dump, nothing is lost.
- Real tracker: one stored packet every **30 min**. For a quick test type `storeint 30` (every 30 s).
- `stored` shows how many are waiting, and `clearstored` erases them.
- Packets inside the first 370 s after the disconnect are held back, because the app would silently discard
  them (same rule as the PC app).
- In **PC mode** the Windows app does the recording and the dump itself (Settings: `StoredRecordIntervalSec`).

## What it does NOT do (yet)
- In standalone mode: no scenarios, routes, stored-packet replay or out-of-range tests. Use PC mode for those.

## Keeping it in sync
The standalone packet format, framing and command replies are ported from `MatrackSim.Core/MTPacket.cs`,
`EngineState.cs` and `TrackerPeripheral.cs` (`HandleTrackerCommand`). The `LD` packet uses the **real tracker
layout** (`LD,time,date,CANmode,count,MIL,codes`). The C# app in this folder still has the old layout; see
`MERGE_REPORT.md` B2.
