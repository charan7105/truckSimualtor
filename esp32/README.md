# ESP32 `ELD-MA` advertiser (BLE ⇄ USB-serial bridge)

A ~$5 ESP32 that **is** the BLE tracker the iOS ELD app connects to — advertising as `ELD-MA` with the exact
Matrack GATT contract — while the desktop simulator (Mac/Windows) keeps generating all the telemetry and just
streams the packet bytes to the board over USB.

## Why
Windows can't reliably be a BLE peripheral (central-only adapters → `StartAdvertising` no-ops/Aborts; it
broadcasts the *PC name*, not a per-app name). macOS had its own local-name quirk. The ESP32 has none of
those limits, so it's the bullet-proof, works-on-every-machine path.

```
 ┌─────────────────────┐   USB serial    ┌──────────────┐    BLE (ELD-MA)    ┌──────────────┐
 │ Desktop simulator   │ ───packets────▶ │   ESP32      │ ─────notify──────▶ │  iOS ELD app │
 │ (route/telemetry/UI)│ ◀──commands──── │ (this sketch)│ ◀────write──────── │              │
 └─────────────────────┘                 └──────────────┘                    └──────────────┘
```

## Which sketch

Two firmwares, same USB protocol. Pick by board:

| Board | Sketch | Notes |
|---|---|---|
| ESP32-C3 (and classic ESP32) | **`MatrackTrackerESP32/`** | From Sandeep, 19 Nov 2026. Tested on his C3. Use this one. |
| classic ESP32 only | `MatrackEldAdvertiser/` | The original. Does NOT compile for the C3 on core 3.3.12 (`String` → `std::string`). |

`MatrackTrackerESP32` also advertises as `ELD-MA:<last4 MAC>` (the name iOS manual-connect expects),
stays silent after `#adv off` instead of re-advertising during an outage, reports the real advertising
state in `#status`, notices the ELD app unsubscribing while another app holds the link, answers `#drop`
(cut the phone now, stop advertising), and runs standalone from the Serial Monitor with no PC app.

The desktop app's DROP sends `#drop` on a long outage, so **use `MatrackTrackerESP32` with the current
build** — `MatrackEldAdvertiser` has no `#drop` and the phone will stay connected.

Board settings for the C3: `ESP32C3 Dev Module`, partition **Huge APP**, USB CDC On Boot **Disabled**
(CP210x boards). Its own notes: [`MatrackTrackerESP32/README.md`](MatrackTrackerESP32/README.md).

## Testing the board paths with no board

`fake_esp32.py` stands in for the ESP32 on a pseudo-terminal, so reset, unplug and the name the board
reports can be exercised without hardware:

```
python3 esp32/fake_esp32.py .build/debug/MatrackTruckSim      # macOS
```

It opens a pty, launches the sim with `serial=<device>`, then plays the board's boot line, a `#status`
reply and finally an unplug. Run 18 Dec 2026:

```
1) on open, the app asked: ['#txpower 9', '#status']
2) after a board reset, the app sent: ['#txpower 9', '#adv on', '#status']
   ESP32 advertises as "ELD-MA:1A2B"
   ✗ lost the ESP32 on /dev/ttys000 — plug it back in and turn ESP32 on again
```

What it does NOT cover: real USB enumeration, the Windows device-name lookup (A6, WMI), and whether
the phone likes the bytes. Those still need the board.

## Sandeep's open list — status (18 Dec 2026)

| | Was | Now |
|---|---|---|
| A1 | DROP only sent `#adv off`, phone stayed connected | `#drop` |
| A2 | `#disconnected` cleaned up differently to BLE | one shared path |
| A3 | serial writes unsynchronised | locked |
| A4 | unplug killed the reader thread silently | "ESP32 unplugged", transport switched off |
| A5 | a board reset lost TX power + adv state | restored on its boot line |
| A6 | bare `COM3`, not remembered, "Access denied" | device names, port remembered, "close the Serial Monitor" |
| A7 | frames written as UTF-8 (0xFF → C3 BF) | Latin-1, 1 byte per char, self-tested both builds |
| A8 | status/footer said `ELD-MA` | the name from `#status`, e.g. `ELD-MA:1A2B` |
| B4 | VIN lost on every launch | VIN and port persisted |

**B3** was re-checked case by case against the rewritten dump code (18 Dec 2026), as he asked:

| Case | Current code |
|---|---|
| stored-replay deadlock | already safe - the ack gate gives up after 3 intervals and the dump pump is timer-driven, so a lost `$ACK` cannot stall it |
| live mixed into a dump | already safe - live telemetry is suppressed while a dump owns the stream |
| chunk interleaving | **was still broken.** Fixed. |

The interleaving one survived the rewrite because the rewrite was about the dump, not the latency
path: with a weak signal every packet got its own delayed task, two overlapped, and their frames
went out mixed. The app wipes its reassembly buffer whenever it sees `current == 0`
(`BleClass.processMultiPartPacketImproved`), so an interleaved chunk destroyed BOTH packets - and a
weaker signal made it likelier, the opposite of what the slider should do.

**B6** cannot be done here: the nine fixes live in `ESP32_BRIDGE_CHANGES.md` and
`porting/MatrackSim-changes.patch`, which the merge report names but the zip does not contain.
Asked Sandeep for them.

## Status
**Scaffold only — not yet wired to the desktop app, untested (no hardware yet).** The firmware is complete;
the desktop side still needs a small "serial transport" that mirrors its BLE send path to the COM/tty port
(see *PC integration* below). Pick this up when a board is in hand.

## Hardware
Any ESP32 dev board (ESP32-WROOM / -S3 / -C3, e.g. DevKitC, a generic "ESP32 DevKit"). USB cable. That's it.

## Flash it
**Arduino IDE**
1. File ▸ Preferences ▸ *Additional Boards Manager URLs*: `https://espressif.github.io/arduino-esp32/package_esp32_index.json`
2. Tools ▸ Board ▸ Boards Manager → install **esp32**.
3. Open `esp32/MatrackEldAdvertiser/MatrackEldAdvertiser.ino`, select your board + port, **Upload**.

**arduino-cli**
```bash
arduino-cli core install esp32:esp32
arduino-cli compile -b esp32:esp32:esp32 esp32/MatrackEldAdvertiser
arduino-cli upload  -b esp32:esp32:esp32 -p /dev/cu.SLAB_USBtoUART esp32/MatrackEldAdvertiser
```

## Verify (before any PC wiring)
Power the board, open a BLE scanner (nRF Connect / LightBlue) → you should see **`ELD-MA`** advertising the
`7add0001…` service. That alone proves the radio works where Windows couldn't.

## Serial protocol (115200 baud)
- **PC → ESP32:** each `\n`-terminated line is notified verbatim on the Data char `7add0003` (the desktop app
  already chunk-frames to the MTU, so 1 line == 1 notification).
- **ESP32 → PC:** `#connected` / `#disconnected` events, and `<…` for every command the ELD app writes to
  `7add0002` (so the PC can answer `readdata`, reset the watchdog, etc.).

## PC integration (the remaining work)
Add a serial transport alongside the existing BLE one:
- **macOS** (`Sources/MatrackTruckSim/TrackerPeripheral.swift`): where it calls `transmit()`/`emitNow()` for BLE,
  also write the framed bytes to the serial port; read the port for `<…` lines and feed them to
  `handleTrackerCommand`.
- **Windows** (`windows/MatrackSim.App/TrackerPeripheral.cs`): same idea using `System.IO.Ports.SerialPort`.
- A small UI toggle: **BLE (built-in)** vs **ESP32 (serial)**.

The packet framing, command handling, scenarios and watchdog are all unchanged — only the *transport* moves
from the OS BLE stack to the serial port.
