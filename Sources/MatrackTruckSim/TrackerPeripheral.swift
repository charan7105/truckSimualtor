import Foundation
import CoreBluetooth
import CoreLocation
import SwiftUI

// The simulator core: a BLE peripheral that impersonates a legacy Matrack "MT" tracker,
// exposed as an ObservableObject so the SwiftUI control panel can drive + observe it.

/// Power-on state machine for the cinematic ignition sequence.
enum ClusterPhase { case cold, igniting, sweep, settle, live }

/// Who the dashboard scenario banner is waiting on, right now.
enum ScenarioActor { case working, yourTurn, done }

struct LogLine: Identifiable {
    enum Kind { case out, inbound, info, drop }
    let id = UUID()
    let time: String
    let text: String
    let kind: Kind
}

/// The four jobs the right-hand inspector does, in the order a tester meets them.
/// Lives here rather than in the view so the footer can jump straight to a tab.
enum InspectorTab: String, CaseIterable, Identifiable {
    case signal = "Signal"
    case stored = "Stored"
    case faults = "Bad data"
    case setup  = "Setup"
    var id: String { rawValue }
}

final class SimController: NSObject, ObservableObject, CBPeripheralManagerDelegate {
    // Connection / status
    /// Which inspector tab is showing. These used to be five sections stacked inside ONE scrolling
    /// card, and the bottom two (stored dump, packet effects) sat below the fold where nobody found
    /// them — the dump button a tester is told to press was invisible until they happened to scroll
    /// inside a card that looked complete.
    @Published var inspectorTab: InspectorTab = .signal
    @Published var status = "Starting…"
    @Published var statusColor = Theme.dim
    @Published var connected = false
    @Published var streaming = false
    @Published var linkDown = false                 // F1: emulated out-of-range (we go silent; the app times out)
    @Published var dropEndsAt: Date?                // F1: when the outage auto-recovers (for the UI countdown)
    @Published var phase: ClusterPhase = .cold      // ignition power-on state

    // Live telemetry (mirrored from EngineState each tick)
    @Published var ignitionOn = false
    @Published var autoDrive = false
    @Published var autoSignal = true                // AUTO: self-driving signal sweep (full↔weak↔poor), on by default
    @Published var speedMph = 0.0
    @Published var rpm = 0
    @Published var odometerMiles = 25_000.0
    @Published var engineHours = 4_352.5
    @Published var fuelPct = 78.0
    @Published var fuel2Pct = 60.0
    @Published var satellites = 11
    @Published var headingDeg = 103
    @Published var ecmActive = true
    // Read directly by the map's render loop — deliberately NOT @Published so position updates
    // don't re-render the whole dashboard every tick (which starved the map and caused stutter).
    var currentLat = 37.78687
    var currentLon = -121.977687

    // Identity / diagnostics
    @Published var vin = "" { didSet { device.vin = vin } }   // editable; flows into the LV/VIN packet
    /// Device MAC, field 8 of the LV packet. Editable so the app's MAC validation can be exercised:
    /// Teja added `^[0-9A-F]{12}$` on the app side (2026-10-29), and a real tracker can report a
    /// short MAC padded with 0xFF filler ("87CB6819A" + three 0xFF) which has to be rejected.
    /// NOTE the default is EMPTY, which already fails that regex — see sendMACNow().
    @Published var deviceMAC = "" { didSet { device.deviceMAC = deviceMAC } }
    @Published var firmware = ""
    @Published var faults: [String] = []
    @Published var log: [LogLine] = []

    // Config (everything tunable)
    @Published var config = SimConfig.default

    // Route driving
    @Published var drivingRoute = false
    @Published var dayDriving = false               // F3: DRIVE MY DAY (distinct from a plain ROUTE drive)
    @Published var routeInfo = ""
    @Published var routeProgress = 0.0
    @Published var routeCoords: [CLLocationCoordinate2D] = []
    @Published var routeBusy = false
    @Published var routeFrom = ""
    @Published var routeTo = ""
    @Published var routeVersion = 0          // bumps only when a new route is loaded (drives map redraw)

    // Guided scenario walkthrough — presented as a CENTERED overlay on the cockpit (not a corner sheet)

    // Low-fuel → "open the Fuel App / refuel" prompt, shown as a centered overlay. Edge-triggered so it
    // fires once when tank 1 crosses the warning level, and once more when both tanks run dry.
    @Published var showLowFuel = false
    private var lowFuelNotified = false
    private var outOfFuelNotified = false

    let route = RouteEngine()

    /// What the phone actually sees. In ESP32 mode the board appends its own MAC suffix
    /// (ELD-MA:1A2B), so prefer the name it reported over the one we configured.
    var advertisedName: String {
        config.link == .esp32Serial && !boardAdvertisedName.isEmpty ? boardAdvertisedName : config.advertisedName
    }
    /// Name read from the board's "#status ... name=" reply; empty until it answers.
    @Published var boardAdvertisedName = ""

    private var manager: CBPeripheralManager!
    private var dataChar: CBMutableCharacteristic!
    private var commandChar: CBMutableCharacteristic!
    private let engine = EngineState()
    private var device = DeviceInfo()
    private var tick: Timer?
    private var pending: [Data] = []
    private var lastIgnitionSent: Bool?
    private var heldPacket: String?            // for out-of-order injection
    private var lastDataPayload: String?       // F1: last live packet — re-emitted if the app NAKs ($ERR)
    private var awaitingAck = false            // F1: between a live packet and its $ACK (only when ackGatedCadence)
    private var awaitingAckSince: Date?
    /// Delayed sends get non-decreasing due times, so a weak signal jitters the latency without
    /// reordering packets. Mirrors nextSendAt in the C# build.
    private var nextSendAt = Date.distantPast
    private let serialWriteGate = NSLock()     // one line per frame: writes must not interleave
    private var espForcedDrop = false          // we sent "#drop" — the "#disconnected" that follows is ours, not the app's
    private var lastWatchdog = Date()          // app sends $wdg every ~20s; a real tracker stops streaming if it stops
    private let bootOdometerMiles = SimConfig.default.startOdometerMiles   // for trip distance
    private let uiTickSec = 0.2                // smooth sim/UI clock (decoupled from packet cadence)
    private var sinceLastPacket = 0.0
    private var autoSpeedCountdown = 0.0       // AUTO: seconds until the next random target-speed change
    private var autoSignalCountdown = 0.0      // AUTO signal: seconds until the next random signal level
    private var autoSignalDipCountdown = Double.random(in: 300...600)   // AUTO signal: seconds until the next out-of-range dip (dead zone)
    private var dropTimer: Timer?             // F1: out-of-range outage timer
    @Published var flickerOn = false          // edge-of-range signal wobble (see setFlicker)
    @Published var gpsMode: GpsFixMode = .locked   // GPS receiver: locked / weak / no fix / auto
    @Published var gpsState = "LOCKED · lock 3 · 11 sats"
    var lastGpsEffective: GpsFixMode = .locked
    private var flickerTimer: Timer?
    private var flickerLow = false
    // ESP32 serial transport (alternative to CoreBluetooth — see startSerial)
    private var serialFD: Int32 = -1
    private var serialSource: DispatchSourceRead?
    private var serialLineBuf = ""
    private var nextViolationAtMeters = 0.0   // F3: distance-triggered violation scheduler
    private var violationHoldSec = 0.0        // F3: remaining seconds of the active violation
    private var violationIsIdle = false       // F3: alternate speeding ↔ idle

    override init() {
        super.init()
        applyConfigToEngine()
        vin = device.vin
        deviceMAC = device.deviceMAC
        firmware = "\(device.mcuFW) · BLE \(device.bleFW)"
        // Fuel-app link: broadcast the live position on the LAN (the Fuel App's "Link to sim" reads it).
        // Started here — not in a view's onAppear — so it runs at launch regardless of window rendering.
        SimBridge.shared.position = { [weak self] in
            guard let self else { return (0, 0, 0, 0, "") }
            return (self.currentLat, self.currentLon, self.headingDeg, self.speedMph,
                    self.routeFrom.isEmpty ? "Free drive" : "\(self.routeFrom) → \(self.routeTo)")
        }
        SimBridge.shared.start()
    }

    func startBLE() {
        if config.link == .esp32Serial { startSerial(); return }
        guard manager == nil else { return }
        manager = CBPeripheralManager(delegate: self, queue: nil)
    }

    // MARK: - ESP32 serial transport (alternative to CoreBluetooth)
    // The desktop sim still generates every byte; the ESP32 is just the radio, fed over USB serial.
    // 1 framed line == 1 BLE notification (frames are ASCII with no newline — see MTPacket.frame).

    /// tty devices that look like a USB-serial adapter (the ESP32 shows up as /dev/cu.usb…/cu.SLAB…/cu.wchusb…).
    var availableSerialPorts: [String] {
        let all = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return all.filter { $0.hasPrefix("cu.") }.map { "/dev/\($0)" }.sorted()
    }

    func startSerial() {
        stopSerial()
        guard !config.serialPortName.isEmpty else { status = "No serial port selected"; statusColor = Theme.red; return }
        let fd = open(config.serialPortName, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            // EBUSY/EACCES is almost always the Arduino Serial Monitor still holding the board.
            if errno == EBUSY || errno == EACCES {
                status = "Port busy"; statusColor = Theme.red
                info("✗ \(config.serialPortName) is held by another program — close the Arduino Serial Monitor (or whatever has the board open) and turn ESP32 on again")
            } else {
                status = "Serial open failed"; statusColor = Theme.red
                info("✗ \(config.serialPortName): \(String(cString: strerror(errno)))")
            }
            return
        }
        // 115200 8N1, raw.
        var tio = termios()
        tcgetattr(fd, &tio)
        cfmakeraw(&tio)
        cfsetispeed(&tio, speed_t(B115200))
        cfsetospeed(&tio, speed_t(B115200))
        tio.c_cflag |= tcflag_t(CREAD | CLOCAL)
        tcsetattr(fd, TCSANOW, &tio)
        serialFD = fd
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        src.setEventHandler { [weak self] in self?.serialReadable() }
        src.setCancelHandler { close(fd) }
        serialSource = src
        src.resume()
        status = "ESP32 on \(config.serialPortName)"; statusColor = Theme.amber
        info("serial transport open on \(config.serialPortName) @115200")
        setTxPower(config.txPowerDbm)                 // push the current signal level to the board
        serialControl("#status")                      // and learn the name the phone will see
    }

    func stopSerial() {
        serialSource?.cancel(); serialSource = nil    // cancel handler closes the fd
        serialFD = -1
        serialLineBuf = ""
    }

    private func serialReadable() {
        guard serialFD >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 1024)
        let n = read(serialFD, &buf, buf.count)
        // 0 = EOF, and anything but EAGAIN is the device going away. Without this the source just stops
        // firing: the status still reads "ESP32 on /dev/cu.usbserial" with nothing behind it and every
        // packet silently going nowhere.
        if n == 0 || (n < 0 && errno != EAGAIN) { onSerialLost(); return }
        guard n > 0 else { return }
        serialLineBuf += String(decoding: buf[0..<n], as: UTF8.self)
        while let nl = serialLineBuf.firstIndex(of: "\n") {
            var line = String(serialLineBuf[serialLineBuf.startIndex..<nl])
            serialLineBuf.removeSubrange(serialLineBuf.startIndex...nl)
            if line.hasSuffix("\r") { line.removeLast() }
            if !line.isEmpty { onSerialLine(line) }
        }
    }

    // Map ESP32 events onto the SAME state the BLE path drives (connected/streaming, command responder).
    private func onSerialLine(_ line: String) {
        if line.hasPrefix("<") {                                             // a command the ELD app wrote
            let c = String(line.dropFirst())
            push(LogLine(time: stamp(), text: c, kind: .inbound)); handleTrackerCommand(c)
        } else if line.hasPrefix("#connected") || line.hasPrefix("#subscribed") {
            connected = true; status = "Device connected (ESP32)"; statusColor = Theme.green; info("✓ ELD app connected via ESP32")
        } else if line.hasPrefix("#disconnected") {
            // Same cleanup as the BLE path. But if WE dropped the link ("#drop" = out of range), the outage
            // must keep running until resumeLink, exactly as the CoreBluetooth path ignores its own teardown.
            if espForcedDrop && linkDown {
                onCentralDisconnected(endOutage: false)
                info("📵 phone link dropped (out of range) — stored packets recording until back in range")
            } else if connected || linkDown || !undeliveredStored.isEmpty {
                onCentralDisconnected()
            }
        } else if line.contains("tracker starting") {
            // The board rebooted under us (RST, a power blip, a fresh flash). It came up with its own
            // defaults, so the TX power and advertising state we set are gone - a test would silently
            // run at full power, or advertise in the middle of an out-of-range window.
            info("ESP32 rebooted — restoring TX power and advertising state")
            setTxPower(config.txPowerDbm)
            serialControl(linkDown ? "#adv off" : "#adv on")
            serialControl("#status")                                        // and re-read the real name
        } else if line.hasPrefix("#status") {
            // The board advertises ELD-MA:<last4 MAC>, not the bare ELD-MA we assumed. iOS
            // manual-connect shows that exact string, so the status line has to say what the phone
            // will actually see.
            if let r = line.range(of: "name="), case let rest = line[r.upperBound...],
               case let name = String(rest.prefix(while: { !$0.isWhitespace })),
               !name.isEmpty, name != boardAdvertisedName {
                boardAdvertisedName = name
                info("ESP32 advertises as \"\(name)\"")
                if !connected && !linkDown { status = "Advertising as \(advertisedName) (ESP32)" }
            }
            info(line)
        } else { info(line) }                                               // #txpower ok / banner

    }

    /// The board went away on its own (unplugged, or its USB bridge reset too hard).
    private func onSerialLost() {
        let port = config.serialPortName
        stopSerial()
        connected = false; streaming = false
        config.link = .ble                                                   // flip the toggle back for real
        status = "ESP32 unplugged (\(port))"; statusColor = Theme.red
        info("✗ lost the ESP32 on \(port) — plug it back in and turn ESP32 on again")
    }

    private func serialWrite(_ s: String) {
        guard serialFD >= 0 else { return }
        let bytes = Array(MTPacket.wireBytes(s))
        // Frames go out from the packet timers while serialControl can fire from the UI thread. One
        // line per frame is the board's whole protocol, so two unsynchronised writes can interleave
        // and hand it a frame spliced into a command.
        serialWriteGate.lock()
        _ = bytes.withUnsafeBytes { write(serialFD, $0.baseAddress, bytes.count) }
        serialWriteGate.unlock()
    }

    /// Send a local control command to the ESP32 (no-op unless the serial port is open).
    private func serialControl(_ cmd: String) {
        guard config.link == .esp32Serial, serialFD >= 0 else { return }
        serialWrite(cmd + "\n")
    }

    /// Command the ESP32's real BLE TX power (no-op in BLE mode — macOS has no TX-power API).
    func setTxPower(_ dbm: Int) {
        config.txPowerDbm = dbm
        serialControl("#txpower \(dbm)")
    }

    // FLICKER: emulate sitting at the very edge of range — the signal rapidly wobbles between
    // "barely there" and "almost gone", so the phone sees a flapping connection (the classic
    // weak-spot / doorway-of-the-truck behavior). ESP32 mode wobbles the REAL TX power
    // (-12 ⇄ -3 dBm every 1.5s); BLE mode wobbles the emulated latency instead.
    func setFlicker(_ on: Bool) {
        flickerOn = on
        flickerTimer?.invalidate(); flickerTimer = nil
        if on {
            autoSignal = false                        // manual effect takes over from AUTO (same rule as presets)
            info("〰 flicker on — signal wobbling at the edge of range")
            flickerTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.flickerLow.toggle()
                if self.config.link == .esp32Serial {
                    self.setTxPower(self.flickerLow ? -12 : -3)       // real RSSI flaps at the edge
                } else {
                    self.config.signalPct = self.flickerLow ? 5 : 25  // BLE mode: latency flaps (no real RSSI)
                    self.config.extraDelayMs = self.latencyMsFor(self.config.signalPct)
                }
            }
            flickerTimer?.fire()
        } else {
            info("〰 flicker off — signal restored")
            setSignal(100)                             // settle back to full, like AUTO-off does
        }
    }

    /// Tear down the current transport and start the other (UI toggle: BLE ⇄ ESP32).
    func switchTransport(_ t: SimConfig.Transport) {
        guard config.link != t else { return }
        if config.link == .ble { teardownBLE() } else { stopSerial() }
        config.link = t
        startBLE()   // routes to startSerial() when t == .esp32Serial
    }

    // MARK: - Cluster-derived display helpers (computed from existing state)
    var ambientTempC: Int { 22 }
    var tripMiles: Double { max(0, odometerMiles - bootOdometerMiles) }
    var routeRemainingMeters: Double { max(0, route.totalMeters * (1 - routeProgress)) }
    var routeMilesLeft: Int { Int((route.totalMiles * (1 - routeProgress)).rounded()) }
    var hasRoute: Bool { routeCoords.count >= 2 }
    var gear: String { !ignitionOn ? "P" : (speedMph > 0.5 ? "D" : "N") }
    var cardinal: String {
        let dirs = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let i = Int(((Double(headingDeg) + 22.5) / 45).rounded(.down))
        return dirs[((i % 8) + 8) % 8]
    }
    /// Next-turn icon + signed bearing delta, from a look-ahead along the route.
    var nextTurn: (icon: String, deltaDeg: Int) {
        guard route.hasRoute else { return ("location.slash", 0) }
        let t = route.traveledMeters
        let h1 = route.positionAt(t).headingDeg
        let h2 = route.positionAt(min(route.totalMeters, t + 400)).headingDeg
        var d = h2 - h1
        while d > 180 { d -= 360 }
        while d < -180 { d += 360 }
        let icon: String
        if abs(d) > 150 { icon = "arrow.uturn.up" }
        else if d > 25 { icon = "arrow.turn.up.right" }
        else if d < -25 { icon = "arrow.turn.up.left" }
        else { icon = "arrow.up" }
        return (icon, d)
    }

    // MARK: - Ignition power-on sequence (visual only; BLE keeps running)
    func beginStartup() {
        guard phase == .cold else { return }
        setEngine(true)                                   // real telemetry spins up "under the curtain"
        withAnimation(.easeIn(duration: 0.3)) { phase = .igniting }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            withAnimation(.easeOut(duration: 0.6)) { phase = .sweep }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            withAnimation(.easeOut(duration: 0.4)) { phase = .settle }
            try? await Task.sleep(nanoseconds: 900_000_000)
            withAnimation(.easeOut(duration: 0.45)) { phase = .live }
        }
    }
    func skipStartup() { withAnimation(.easeOut(duration: 0.3)) { phase = .live } }
    func rearmStartup() { withAnimation(.easeIn(duration: 0.3)) { phase = .cold } }

    private func applyConfigToEngine() {
        engine.odometerMiles = config.startOdometerMiles
        engine.engineHours = config.startEngineHours
        engine.fuelLevelPct = config.startFuelPct
        engine.idleRpmConfig = config.idleRpm
        engine.rpmPerMphConfig = config.rpmPerMph
        engine.fuelBurnPctPerMile = config.fuelBurnPctPerMile
        // A restart must look like a power cycle, not a factory reset. Carry the odometer, engine
        // hours, position and fuel across launches — see SimPersistedState for why the app cares.
        if let saved = SimPersistedState.load() {
            engine.restore(saved)
            // Setup the tester chose last time: a 17-character VIN is not worth re-typing every launch,
            // and the board is rarely on a different port than it was five minutes ago.
            if let v = saved.vin, !v.isEmpty { device.vin = v }
            if let p = saved.serialPortName, !p.isEmpty { config.serialPortName = p }
        }
        // The per-source offsets are config too. applyOdoSources re-syncs them every tick so live
        // slider edits take effect, but the ODOMETER SOURCES rows are read BEFORE the first tick —
        // without this every enabled source reads the bare odometer until the truck covers a mile.
        engine.odoSourceOffsetMiles = OdoLadder.offsets(config.odoSources)
        mirror()
    }

    // MARK: - Test setup: dial the truck to a starting state

    /// Set the odometer directly — park the truck just short of a threshold instead of driving to it.
    ///
    /// FORWARD ONLY while the app is streaming. A live rewind is the exact transition that freezes
    /// mileage accrual in the ELD app: it only accrues while the live odometer exceeds the current
    /// event's start odometer, so a lower reading silently stops the active event from gaining miles
    /// until the truck re-covers the lost distance. With no app subscribed there is nothing to
    /// confuse, so any value is allowed.
    @discardableResult
    func setOdometer(_ miles: Double) -> Bool {
        // A non-finite or absurd value is fatal, not cosmetic: MTPacket converts miles to the raw
        // x10-km integer, so anything outside Int range traps — and because the value is persisted on
        // the same call, the crash then repeats on every launch. Reject before it can be stored.
        guard SimConfig.isValidOdometer(miles) else {
            info("⚠ odometer must be 0…\(Int(SimConfig.maxOdometerMiles)) mi — \"\(miles)\" rejected")
            return false
        }
        // Forward-only while the app is ATTACHED. Gate on `connected`, not `streaming`: streaming also
        // goes false on a watchdog lapse and between stopdata/readdata while the GATT link is alive and
        // the app still holds an open duty event whose eventStartOdo it restores from the DB.
        if connected && miles < engine.odometerMiles {
            info("⚠ odometer can't go backwards while the app is connected — \(Int(engine.odometerMiles)) → \(Int(miles)) rejected (disconnect first)")
            return false
        }
        engine.odometerMiles = miles
        saveState(); mirror(); info("odometer set to \(String(format: "%.1f", miles)) mi")
        return true
    }

    /// Engine hours, same rules and for the same reasons.
    @discardableResult
    func setEngineHours(_ hours: Double) -> Bool {
        guard SimConfig.isValidEngineHours(hours) else {
            info("⚠ engine hours must be 0…\(Int(SimConfig.maxEngineHours)) h — \"\(hours)\" rejected")
            return false
        }
        if connected && hours < engine.engineHours {
            info("⚠ engine hours can't go backwards while the app is connected — \(String(format: "%.2f", engine.engineHours)) → \(String(format: "%.2f", hours)) rejected (disconnect first)")
            return false
        }
        engine.engineHours = hours
        saveState(); mirror(); info("engine hours set to \(String(format: "%.2f", hours)) h")
        return true
    }

    /// Fuel levels. Unlike odometer/hours these legitimately move both ways — refuelling is normal.
    func setFuel(tank1: Double? = nil, tank2: Double? = nil) {
        if let t1 = tank1 { engine.fuelLevelPct = min(100, max(0, t1)) }
        if let t2 = tank2 { engine.fuelLevel2Pct = min(100, max(0, t2)) }
        saveState(); mirror()
    }

    // MARK: - Manual controls
    func setEngine(_ on: Bool) {
        if runningDump != nil { stopDump() }
        autoDrive = false; drivingRoute = false; dayDriving = false
        engine.ignitionOn = on
        if !on { engine.speedMph = 0 }
        ensureClock(); mirror(); info("engine \(on ? "ON" : "OFF")")
    }

    func setSpeed(_ mph: Double) {
        if runningDump != nil { stopDump() }
        dayDriving = false                          // a manual speed set ends DRIVE MY DAY automation
        if drivingRoute {
            if mph <= 0 { stopRouteDrive(); return }    // STOP pauses (keeps position)
            autoDrive = false                           // manual speed override; keep driving
            config.targetSpeedMph = mph; ensureClock(); return
        }
        autoDrive = false
        if mph > 0 { engine.ignitionOn = true }
        engine.speedMph = mph
        ensureClock(); mirror()
    }

    /// AUTO = automatic (cruise) speed control. It does NOT reset position or load a new route —
    /// it takes over speed on the *current* drive and gradually settles to a cruising speed.
    func setAutoDrive(_ on: Bool) {
        if runningDump != nil { stopDump() }
        dayDriving = false                          // AUTO cruise takes over from DRIVE MY DAY automation
        autoDrive = on
        if on {
            engine.ignitionOn = true
            autoSpeedCountdown = 0                                  // pick a fresh auto speed immediately
            if route.hasRoute {
                if !drivingRoute { beginDrive() }                  // continue the current route, no reset
            } else if !routeBusy {                                 // no route yet → grab one (skip if a load is already in flight)
                Task { @MainActor in
                    await self.loadRandomRoute()
                    guard self.autoDrive, self.route.hasRoute else { return }
                    self.beginDrive()
                }
            }
            ensureClock()
        } else {
            config.targetSpeedMph = 65                              // restore a sane manual default after auto
        }
        mirror()
        info("auto speed \(on ? "on" : "off")")
    }
    func injectFault(_ code: String) { if !device.dtcCodes.contains(code) { device.dtcCodes.append(code) }; faults = device.dtcCodes; info("fault \(code) armed (app sees it on next readdtc)") }
    func clearFaults() { device.dtcCodes = []; faults = []; info("faults cleared") }

    func setFuel(_ pct: Double) { engine.fuelLevelPct = max(0, min(100, pct)); mirror() }
    func setFuel2(_ pct: Double) { engine.fuelLevel2Pct = max(0, min(100, pct)); mirror() }

    /// Refuel BOTH tanks to `pct` — the "arrived at a station, fill up" action from the low-fuel prompt.
    func refuel(toPct pct: Double) {
        let p = max(0, min(100, pct))
        engine.fuelLevelPct = p; engine.fuelLevel2Pct = p
        lowFuelNotified = false; outOfFuelNotified = false; showLowFuel = false
        mirror(); info("refueled to \(Int(p))%")
    }
    func dismissLowFuel() { showLowFuel = false }

    /// Edge-triggered low-fuel prompting: fire once when tank 1 hits the warning level, and once more when
    /// both tanks run dry (truck stalls). Each arm resets after a refuel so it can fire again next drain.
    private func detectLowFuel() {
        if engine.fuelLevelPct <= config.lowFuelWarnPct {
            if !lowFuelNotified { lowFuelNotified = true; showLowFuel = true
                info("low fuel \(Int(engine.fuelLevelPct))% — open the Fuel App, find a station, refuel") }
        } else if engine.fuelLevelPct > config.lowFuelWarnPct + 3 {
            lowFuelNotified = false
        }
        if engine.outOfFuel {
            if !outOfFuelNotified { outOfFuelNotified = true; showLowFuel = true
                status = "Out of fuel — refuel to continue"; statusColor = Theme.red
                info("OUT OF FUEL — truck stopped; refuel to continue") }
        } else {
            outOfFuelNotified = false
        }
    }
    func sendVINNow() { sendReliable(MTPacket.version(device)); info("↻ VIN packet sent (\(device.vin.isEmpty ? "empty" : device.vin))") }

    /// Resend the LV packet after changing the MAC. The app reads the MAC from the LV it gets on
    /// connect (readdata sends two, readvin one), so setting the MAC before the phone connects is
    /// what reproduces "the first LV packet after connect is invalid"; this button covers the case
    /// where the phone is already attached and you do not want to reconnect it.
    func sendMACNow() {
        sendReliable(MTPacket.version(device))
        let shown = deviceMAC.isEmpty ? "empty" : deviceMAC
        info("↻ LV packet sent — MAC \(shown)\(Self.macPassesAppCheck(deviceMAC) ? "" : "  [fails the app's ^[0-9A-F]{12}$ check]")")
    }

    /// Mirror of the app's MAC validation so the simulator can say, in its own log, whether what it
    /// just sent should be accepted. Kept beside the sender for the same reason MTPacketDecoder
    /// exists: a test is only useful if both sides agree on what the expected verdict was.
    static func macPassesAppCheck(_ mac: String) -> Bool {
        // Spelled out rather than isNumber/ranges: Character.isNumber accepts Unicode digits such
        // as "\u{663}" and "\u{BD}", and a String range "A"..."F" accepts "A" plus a combining mark —
        // all of which the app's ^[0-9A-F]{12}$ rejects. The mirror has to agree, or it reports
        // "phone accepts" for a value the phone throws away.
        mac.count == 12 && mac.allSatisfy { "0123456789ABCDEF".contains($0) }
    }

    // MARK: - Fault injection

    /// A greppable record of every fault, written to the persistent log as well as the on-screen
    /// stream.
    ///
    /// Why this exists: a fault arm/clear used to be one `info()` line among thousands of packets.
    /// When someone later asks "was that a real tracker problem or did we inject it?", the answer
    /// has to be findable months afterwards without reading the whole file. Every line is tagged
    /// FAULT# with a session id, so `grep FAULT#` on the log gives the complete timeline.
    ///
    /// NOTE: this is the SIMULATOR's record. The simulator cannot write into the ELD app's audit
    /// table, so correlate by timestamp — the app's own audit rows come from its BLE dump
    /// (Troubleshoot → support dump includes the `audit` table).
    private func faultJournal(_ event: String, _ detail: String) {
        faultSessionSeq += 1
        info("FAULT#\(faultSessionId)-\(faultSessionSeq) \(event) — \(detail)")
    }

    /// Names for the wire fields, so the UI and the log can say what is being faked rather than
    /// printing a bare index. Index matches the 17-field telemetry layout.
    static let wireFieldNames = ["type", "ignition", "rpm", "speed", "odometer", "engine hours",
                                 "latitude", "longitude", "GPS lock", "heading", "time", "date",
                                 "ECM", "fuel 1", "fuel 2", "satellites", "GPS speed"]

    /// Override one telemetry field on the wire, or pass nil to clear it.
    /// Arm or clear a wire fault. `probability` < 1 makes it intermittent — the shape most of the
    /// requested faults actually need, because a constant fault is trivially visible while a
    /// 1-in-5 fault is the one that finds ordering bugs in the consumer.
    func setWireOverride(field: Int, value: String?, probability: Double = 1, requiresMotion: Bool = false) {
        guard (0..<Self.wireFieldNames.count).contains(field) else { return }
        let name = Self.wireFieldNames[field]
        if let value = value, !value.isEmpty {
            // TWO ECU ODOMETERS rewrites field 4 on every tick, so it would silently overwrite any
            // other odometer fault the tester arms. Turn it off rather than let them fight — a
            // control that appears armed while something else wins is exactly the confusion this
            // panel exists to avoid.
            if field == 4 {
                // Hand field 4 over completely: stop the flip AND drop our ownership claim, or the
                // next tick would clear the fault we are about to arm.
                if config.odoFlipEnabled {
                    config.odoFlipEnabled = false
                    info("  (odometer-source flip turned off — it would overwrite this)")
                }
                odoOwnsField4 = false
            }
            engine.wireFaults[field] = WireFault(value: value, probability: probability, requiresMotion: requiresMotion)
            let how = probability >= 1 ? "every packet" : "~\(Int(probability * 100))% of packets"
            let gate = requiresMotion ? " (only above \(Int(SimConfig.movingThresholdMph)) mph)" : ""
            info("⚠ faking \(name) = \(value) on \(how)\(gate)")
            faultJournal("ARMED", "field \(field) (\(name)) = \(value), \(how)\(gate)")
        } else if engine.wireFaults.removeValue(forKey: field) != nil {
            info("✓ \(name) back to the real value")
            faultJournal("CLEARED", "field \(field) (\(name))")
        }
        faultRevision += 1
        mirror()
    }

    /// Everything currently being faked, in field order — drives the UI's "what is armed" line.
    var activeFaults: [(field: Int, name: String, value: String, probability: Double)] {
        engine.wireFaults.keys.sorted().map {
            ($0, Self.wireFieldNames[$0], engine.wireFaults[$0]?.value ?? "", engine.wireFaults[$0]?.probability ?? 1)
        }
    }

    var faultsArmed: Bool {
        // The odometer-source flip has to be in here. It writes field 4 every tick, so leaving it
        // out would let RESET TO CLEAN DATA report a clean wire while the odometer kept flipping.
        !engine.wireFaults.isEmpty || config.timeSkewSec != 0 || config.odoFlipEnabled
    }

    /// One button back to a clean wire — the tester must never have to remember what they armed.
    func clearAllFaults() {
        let n = engine.wireFaults.count + (config.timeSkewSec != 0 ? 1 : 0) + (config.odoFlipEnabled ? 1 : 0)
        engine.wireFaults.removeAll()
        config.timeSkewSec = 0
        config.odoFlipEnabled = false      // the flip is a fault too — clearing must stop it
        faultRevision += 1
        mirror()
        info(n > 0 ? "✓ wire is clean again — \(n) fault\(n == 1 ? "" : "s") cleared" : "wire was already clean")
        if n > 0 { faultJournal("ALL CLEARED", "\(n) fault\(n == 1 ? "" : "s") removed — wire is clean") }
    }


    /// Re-send the previous dump byte for byte.
    ///
    /// This is the cross-connection duplicate case: dump, let the app process it, disconnect,
    /// reconnect, then send the SAME packets again. The app's packet-level de-dup only compares
    /// against the immediately previous stored packet and that value is never reset on connect, so
    /// whether the repeat is caught depends on what the app saw last — which is exactly what the
    /// test is there to find out.
    func repeatLastStoredDump(cadenceSec: Double) {
        guard !lastStoredBatch.isEmpty else { info("no previous stored dump to repeat"); return }
        let n = lastStoredBatch.filter { $0.kind == .stored }.count
        scenarioQueue = lastStoredBatch
        runningDump = "Repeat stored dump (\(n))"
        info("▶ repeating the previous dump — \(n) identical stored packets")
        faultJournal("ONE-SHOT", "repeat of previous stored dump, \(n) packets, byte-identical")
        scenarioTimer?.invalidate()
        scenarioTimer = Timer.scheduledTimer(withTimeInterval: max(0.05, cadenceSec), repeats: true) { [weak self] _ in
            self?.popScenario()
        }
    }

    /// A single deliberately broken packet. This is the one thing the live path genuinely cannot
    /// produce on its own — every packet the engine builds is well formed by construction — so it
    /// lives here rather than needing a scenario to exist for it.
    func sendMalformedPacket() {
        sendRaw("ZZ,not,a,valid,packet")
        info("☠︎ malformed packet sent — the app should reject it and keep running")
        faultJournal("ONE-SHOT", "malformed packet")
    }

    // MARK: - Odometer sources
    //
    // Sandeep (13 Nov 2026): the simulator needs two or more odo sources, each starting from a
    // DIFFERENT value, and must emit the 00FD `LO` report when more than one is present — so the
    // flip seen in the customer's 00F6 data can be reproduced on a bench, and Pranav's lock fix
    // can be checked.

    /// What a slot reads right now, in miles — for the UI, which has no access to `engine`.
    func engineOdoSourceMiles(_ slot: Int) -> Double { engine.odoSourceMiles(slot) }

    /// Slots that are switched on, in priority order (best first). Virtual is last in the list but
    /// "overrides all" per the firmware's ladder, so it is pulled to the front when enabled.
    var activeOdoSlots: [Int] { OdoLadder.activeSlots(config.odoSources) }

    /// The slot the live odometer currently reads from. Locked wins over everything — that IS the
    /// 00FD fix under test. Otherwise the flip alternates between the top two, and with no flip the
    /// highest-priority source wins.
    var currentOdoSlot: Int? {
        OdoLadder.selected(sources: config.odoSources, flipEnabled: config.odoFlipEnabled,
                           lockedSlot: config.odoLockedSlot, onSecond: odoFlipOnSecond)
    }

    /// Push the selected source onto the wire, and run the flip clock.
    ///
    /// Writes field 4 through the same `wireFaults` channel the old two-series fault used, so the
    /// value reaches the packet without touching `engine.odometerMiles` — the truck's own odometer
    /// must keep running underneath, which is what makes every source rise together.
    // MARK: - GPS receiver (Sandeep, 19 Nov 2026)
    // Mirrors MatrackSim.App/TrackerPeripheral.Gps.cs in the C# build. The model (GpsModel) feeds fields
    // 6/7/8/15 of every live AND offline-recorded stored packet; the map keeps the true track. A no-fix
    // tracker reports a stale/approximate position, which is what makes the app's track jump backward
    // and snap back on re-lock.

    /// Make sure the engine's receiver uses the current config's settings.
    var gpsRx: GpsModel {
        if engine.gps == nil || engine.gps!.settings != config.gps {
            engine.gps = GpsModel(config.gps)
        }
        return engine.gps!
    }

    /// Called every sim tick (step).
    func tickGps(dt: Double) {
        let rx = gpsRx
        rx.tick(engine, dt: dt)
        let now = rx.effective
        if now != lastGpsEffective {
            if now == .noFix {
                info("🛰 GPS fix lost — packets now carry lock 0 and a wrong position (\(rx.describe()))")
            } else if lastGpsEffective == .noFix {
                info("🛰 GPS fix back (\(rx.describe())) — position snaps to the true track")
            } else {
                info("🛰 GPS \(rx.describe())")
            }
            lastGpsEffective = now
            gpsState = rx.describe()
        }
    }

    func setGpsMode(_ mode: GpsFixMode) {
        config.gps.mode = mode
        let rx = gpsRx
        info(mode == .auto
             ? "🛰 GPS AUTO — random fix losses (frozen / behind / scatter, 100–2000 m) and weak spells"
             : "🛰 GPS set to \(rx.describe())")
        lastGpsEffective = rx.effective
        gpsMode = mode
        gpsState = rx.describe()
    }

    func setGpsStyle(_ style: NoFixStyle) {
        guard config.gps.style != style else { return }
        config.gps.style = style
        info("🛰 no-fix position: \(String(describing: style))")
        gpsState = gpsRx.describe()
    }

    func setGpsError(_ meters: Double) {
        let v = (min(5000, max(50, meters)) / 50).rounded() * 50
        guard abs(v - config.gps.errorMeters) >= 1 else { return }
        config.gps.errorMeters = v
        gpsState = gpsRx.describe()
    }

    private func applyOdoSources(dt: Double) {
        engine.odoSourceOffsetMiles = OdoLadder.offsets(config.odoSources)

        if config.odoFlipEnabled && config.odoLockedSlot == nil && activeOdoSlots.count >= 2 {
            // Simulated time, not wall clock: every other clock in step() is scaled, so at 30x the
            // flip would otherwise fire 30x too often relative to the miles the truck covers.
            odoFlipCountdown -= dt * config.timeMultiplier
            if odoFlipCountdown <= 0 {
                odoFlipCountdown = max(0.25, config.odoFlipIntervalSec)
                odoFlipOnSecond.toggle()
            }
        } else {
            odoFlipCountdown = max(0.25, config.odoFlipIntervalSec)
            odoFlipOnSecond = false
        }

        // Only steer field 4 when a source other than the plain odometer is in charge, and only
        // CLEAR it when this code is the thing that set it.
        //
        // Clearing unconditionally was a regression: with the default slot 0 at offset 0 this runs
        // every tick, so ODOMETER STUCK / ODOMETER JUMP / DEFAULT ODOMETER 1-IN-5 / ODOMETER & HOURS
        // MISSING were all wiped before a single packet could carry them.
        // Anything sitting in field 4 that we did not put there belongs to the tester.
        let userFault = engine.wireFaults[4] != nil && !odoOwnsField4
        switch OdoLadder.field4Action(selected: currentOdoSlot, sources: config.odoSources,
                                      weOwnIt: odoOwnsField4, userFaultPresent: userFault) {
        case .leaveAlone:
            break
        case .clearOurs:
            engine.wireFaults[4] = nil
            odoOwnsField4 = false
        case .write(let slot):
            engine.wireFaults[4] = WireFault(value: "\(MTPacket.rawOdometer(engine.odoSourceMiles(slot)))")
            odoOwnsField4 = true
        }
    }

    /// Build the odo-report packet for the current state. `nil` when fewer than two sources are
    /// present: the firmware only reports when there is something to choose between ("why? odo
    /// packets will be visible only if multiple sources present").
    func odoReportWire(prefix: String? = nil) -> String? {
        let slots = activeOdoSlots
        guard OdoLadder.shouldReport(config.odoSources) else { return nil }
        // One field per slot, in slot order — the app reads them positionally. "0" means absent,
        // which is what the 00FD capture shows for a source the truck does not have.
        let raws = OdoSourceSlot.allCases.map { s -> String in
            guard slots.contains(s.rawValue) else { return "0" }
            return "\(MTPacket.rawOdometer(engine.odoSourceMiles(s.rawValue)))"
        }
        let shown = currentOdoSlot.map { engine.odoSourceMiles($0) } ?? engine.odometerMiles
        return MTPacket.odoReport(prefix: prefix ?? config.odoReportPrefix,
                                  lockedSlot: config.odoLockedSlot,
                                  overrideActive: config.odoLockedSlot != nil,
                                  virtualEnabled: config.odoSources.indices.contains(OdoSourceSlot.virtualGps.rawValue)
                                      && config.odoSources[OdoSourceSlot.virtualGps.rawValue].enabled,
                                  discoveryActive: false,
                                  canMode: config.odoCanMode,
                                  odometerRaw: MTPacket.rawOdometer(shown),
                                  sourceRaws: raws)
    }

    /// Send the odo-report packet now. Live only — never buffered into the stored backlog, because
    /// the firmware never saves it ("never reported as saved packets. Only available as live").
    func sendOdoReport() {
        guard let wire = odoReportWire() else {
            info("⚠ odo report needs 2+ sources switched on — only \(activeOdoSlots.count) is")
            return
        }
        sendRaw(wire)
        let names = activeOdoSlots.compactMap { OdoSourceSlot(rawValue: $0)?.displayName }.joined(separator: " + ")
        info("↻ \(config.odoReportPrefix) odo report sent — \(activeOdoSlots.count) sources (\(names))")
        faultJournal("ONE-SHOT", "odo report (\(activeOdoSlots.count) sources)")
    }

    /// A burst of alternating ignition packets. Cannot go through step(): that path is edge-triggered
    /// on `lastIgnitionSent`, so it emits at most one LI per real ignition change. 500ms spacing is
    /// deliberate — whole-second spacing between same-direction packets hits the app's own de-dup.
    func powerCycleBurst(cycles: Int = 10, intervalSec: Double = 0.5) {
        guard cycles > 0 else { return }
        powerBurstTimer?.invalidate()
        var remaining = cycles * 2
        var on = !engine.ignitionOn
        info("⚡️ power-cycle burst — \(cycles) power-up/shutdown pairs at \(Int(1 / max(0.05, intervalSec)))/s")
        faultJournal("ONE-SHOT", "power-cycle burst, \(cycles) pairs at \(Int(1 / max(0.05, intervalSec)))/s")
        powerBurstTimer = Timer.scheduledTimer(withTimeInterval: max(0.05, intervalSec), repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            guard remaining > 0 else {
                t.invalidate(); self.powerBurstTimer = nil
                self.lastIgnitionSent = self.engine.ignitionOn      // resync so step() doesn't re-announce
                self.info("⚡️ power-cycle burst finished")
                return
            }
            self.sendReliable(MTPacket.ignition(self.engine, on: on))
            on.toggle()
            remaining -= 1
        }
    }

    // MARK: - F1: signal strength + out-of-range emulation
    /// Signal 100→0. Weak signal = added LATENCY (not packet loss): real BLE retransmits at the link layer,
    /// so a fringe link delivers every packet, just slower — then cleanly disconnects at the edge. (We can't
    /// fake RSSI itself: a Mac/PC peripheral has no TX-power API, so the phone's signal bar reflects real
    /// distance, not this control.) At 0 it goes out of range = silent → the app eventually times out
    /// and reconnects; see SimConfig.rangeOutageSec for why that takes longer than it looks.
    private var preDropSignalPct: Double = 100          // signal level to restore after a transient outage
    private func latencyMsFor(_ pct: Double) -> Double { max(0, (100 - pct) * 9) }   // FULL 0ms · WEAK(70) ~270ms · POOR(40) ~540ms
    func setSignal(_ pct: Double) {
        config.signalPct = pct
        setTxPower(SimConfig.signalPctToDbm(pct))       // ESP32 mode → real RSSI on the phone; BLE mode → no-op
        config.extraDelayMs = latencyMsFor(pct)         // weak signal → jittery latency via the emitNow() delay
        config.packetLossPct = 0                         // BLE does NOT drop app packets on weak signal — it retransmits
        if pct <= 0 { if !linkDown { dropLink(seconds: config.rangeOutageSec) } }   // idempotent: a slider drag to 0 arms once
        else if linkDown { resumeLink() }
    }

    /// AUTO signal = self-driving connection demo: periodically reassign the emulated BLE signal
    /// strength so the link sweeps full ↔ weak ↔ poor on its own. A manual preset or DROP turns it
    /// off (a deliberate override), mirroring how a manual speed set ends AUTO cruise.
    func setAutoSignal(_ on: Bool) {
        autoSignal = on
        if on { autoSignalCountdown = 0; autoSignalDipCountdown = Double.random(in: 300...600); ensureClock() }   // reassign a level next tick; schedule first dead-zone dip
        else { setSignal(100) }                            // switching AUTO off leaves the link at full
        info("auto signal \(on ? "on" : "off")")
    }

    /// EMULATED out-of-range: suppress telemetry for `seconds`. We never stop advertising (the app
    /// reconnects by scanning, so it must stay discoverable). After roughly 90-120s of silence the app disconnects
    /// and auto-reconnects on its own — exactly the real out-of-range round-trip.
    func dropLink(seconds: Double) {
        preDropSignalPct = config.signalPct >= 1 ? config.signalPct : 100   // remember weak level to restore on return
        linkDown = true
        config.signalPct = 0
        status = "OUT OF RANGE — silent \(Int(seconds))s"; statusColor = Theme.red
        let disconnects = seconds >= config.appDisconnectsAfterSec
        // ESP32 mode: a real out-of-range truck is not discoverable at all. A LONG outage cuts the link
        // now ("#drop") and keeps the board invisible until resumeLink's "#adv on" - what the phone really
        // sees. A short one stays a silent stall ("#adv off", link kept) so the "the app must NOT
        // disconnect under 75 s" demo still works.
        if disconnects { espForcedDrop = true; serialControl("#drop") }
        else { serialControl("#adv off") }
        info("📵 out of range: telemetry suppressed for \(Int(seconds))s — \(disconnects ? "long enough for the app to drop and reconnect" : "a stall demo; the app will NOT disconnect under \(Int(config.appDisconnectsAfterSec))s")")
        dropEndsAt = Date().addingTimeInterval(max(1, seconds))
        dropTimer?.invalidate()
        dropTimer = Timer.scheduledTimer(withTimeInterval: max(1, seconds), repeats: false) { [weak self] _ in self?.resumeLink() }
    }

    /// Immediate FORCED disconnect — exactly what the app sees in the field. macOS has no per-central
    /// disconnect API, so we tear down the whole peripheral session (stop advertising + remove services +
    /// drop the manager); the connected central drops within ~1–2s. On return (timer or BACK) we re-advertise
    /// and the app auto-reconnects via its scan — the real out-of-range → back-in-range cycle.
    func forceDisconnect(seconds: Double) {
        preDropSignalPct = config.signalPct >= 1 ? config.signalPct : 100
        linkDown = true
        config.signalPct = 0
        status = "OUT OF RANGE — link dropped"; statusColor = Theme.red
        info("⛔️ forced disconnect — link torn down (app sees a real disconnect)")
        dropEndsAt = Date().addingTimeInterval(max(1, seconds))
        espForcedDrop = true
        serialControl("#drop")      // ESP32 mode: drop the phone NOW and stop advertising (was "#adv off": the link stayed up)
        teardownBLE()               // BLE mode: drop the CB manager (no-op in ESP32 mode)
        dropTimer?.invalidate()
        dropTimer = Timer.scheduledTimer(withTimeInterval: max(1, seconds), repeats: false) { [weak self] _ in self?.resumeLink() }
    }

    /// Drop the peripheral session so the central is forced to disconnect immediately.
    private func teardownBLE() {
        manager?.stopAdvertising()
        manager?.removeAllServices()
        manager = nil                                  // releasing the session severs the active connection
        dataChar = nil; commandChar = nil
        connected = false; streaming = false; heldPacket = nil; pending.removeAll()
    }

    /// Back in range: resume. If we forced a disconnect (manager torn down) we re-advertise so the app
    /// reconnects; otherwise just restore the stream/status.
    /// Persist the session. The engine owns the telemetry half; the VIN and the chosen port live out
    /// here, so they are stamped on before the write rather than lost on every launch.
    private func saveState() {
        var st = engine.persisted
        st.vin = device.vin
        st.serialPortName = config.serialPortName
        st.save()
    }

    func resumeLink() {
        dropTimer?.invalidate(); dropTimer = nil; dropEndsAt = nil
        linkDown = false
        // The app keeps sending $wdg while we are silent, but nothing reaches us, so the 90 s window
        // ran out during the outage and the tracker stopped streaming the moment it came back.
        // Restart the window here: the first watchdog after the outage is the one that counts.
        lastWatchdog = Date()
        if config.signalPct < 1 { config.signalPct = preDropSignalPct }    // restore the pre-drop weak level (or 100)
        config.extraDelayMs = latencyMsFor(config.signalPct); config.packetLossPct = 0
        if config.link == .esp32Serial {                                   // ESP32: re-advertise on the board, don't reopen the port
            espForcedDrop = false
            serialControl("#adv on")                                       // recover if a forced disconnect stopped advertising
            info("📶 back in range — telemetry resumes")
            if connected && streaming { status = "Connected · streaming"; statusColor = Theme.green }
            else if connected { status = "Device connected"; statusColor = Theme.green }
            else { status = "Advertising as \(advertisedName) (ESP32)"; statusColor = Theme.amber }
        } else if manager == nil {                                         // forced-disconnect teardown → bring the radio back
            info("📶 back in range — re-advertising for reconnect")
            startBLE()                                                     // recreates the peripheral → re-advertises → app rescans & reconnects
        } else {
            info("📶 back in range — telemetry resumes")
            if connected && streaming { status = "Connected · streaming"; statusColor = Theme.green }
            else if connected { status = "Device connected"; statusColor = Theme.green }
        }
    }

    // MARK: - Route driving (from → to)
    @MainActor
    func loadRoute(from: String, to: String) async {
        routeBusy = true; defer { routeBusy = false }
        do {
            let pts = try await Directions.route(from: from, to: to)
            route.setRoute(pts)
            routeCoords = pts
            drivingRoute = false            // freshly planned route returns to overview; press DRIVE to go
            routeVersion += 1
            routeInfo = "\(from) → \(to) · \(String(format: "%.0f", route.totalMiles)) mi"
            routeProgress = 0
            info("route loaded: \(routeInfo)")
        } catch {
            info("route error: \(error.localizedDescription)")    // keep prior route shown; surface error in log only
        }
    }

    /// Pick a random real city pair and load a drivable route between them.
    @MainActor
    func loadRandomRoute() async {
        let pairs: [(String, String)] = [
            ("Dallas, TX", "Houston, TX"),
            ("Los Angeles, CA", "San Diego, CA"),
            ("Chicago, IL", "Milwaukee, WI"),
            ("Phoenix, AZ", "Tucson, AZ"),
            ("Atlanta, GA", "Macon, GA"),
            ("Denver, CO", "Colorado Springs, CO"),
            ("Seattle, WA", "Portland, OR"),
            ("Miami, FL", "Orlando, FL"),
            ("New York, NY", "Philadelphia, PA"),
            ("San Francisco, CA", "Sacramento, CA"),
        ]
        let pick = pairs.randomElement() ?? ("Dallas, TX", "Houston, TX")
        routeFrom = pick.0; routeTo = pick.1
        await loadRoute(from: pick.0, to: pick.1)
    }

    func startRouteDrive() { beginDrive() }     // DRIVE ROUTE button

    /// Start/continue driving the loaded route from the current position (no reset), so toggling
    /// speed/auto/stop never teleports back to the start. Only a finished route restarts.
    private func beginDrive() {
        guard route.hasRoute else { info("load a route first"); return }
        if runningDump != nil { stopDump() }
        if route.progressFraction >= 0.999 { route.reset() }   // re-drive a finished route from the start
        drivingRoute = true
        engine.ignitionOn = true
        routeProgress = route.progressFraction
        let p = route.positionAt(route.traveledMeters)
        engine.latitude = p.coord.latitude; engine.longitude = p.coord.longitude; engine.headingDeg = p.headingDeg
        ensureClock()
        mirror()
        info("driving route…")
    }

    func stopRouteDrive() { drivingRoute = false; dayDriving = false; engine.speedMph = 0; mirror(); info("route drive stopped") }

    /// No route loaded but the truck is moving (manual speed / quick-set): advance the GPS along the
    /// current heading. Without this the sim reports speed > 0 with a frozen lat/lon forever — a
    /// combination no real tracker can produce, and the reason the truck never moved on the app's map.
    private func deadReckon(dt: Double) {
        guard engine.speedMph > 0, dt > 0 else { return }
        let meters = engine.speedMph * 0.44704 * dt
        let rad = Double(engine.headingDeg) * .pi / 180
        engine.latitude += meters * cos(rad) / 111_320.0
        // Guard the cos(lat) term so a near-polar latitude can't divide by ~0.
        let scale = max(0.05, cos(engine.latitude * .pi / 180))
        engine.longitude += meters * sin(rad) / (111_320.0 * scale)
    }

    // MARK: - F3: DRIVE MY DAY (one-click full-day, state-crossing, with event violations)
    /// Curated long interstate pairs so the day crosses a state line (IFTA is per-jurisdiction mileage).
    private let dayRoutes: [(String, String)] = [
        ("Dallas, TX", "Oklahoma City, OK"),
        ("Atlanta, GA", "Nashville, TN"),
        ("Phoenix, AZ", "Las Vegas, NV"),
        ("Chicago, IL", "Indianapolis, IN"),
        ("Portland, OR", "Seattle, WA"),
        ("Kansas City, MO", "Omaha, NE"),
    ]

    /// One click: load a long state-crossing route and drive it end-to-end at 30×, with baked-in
    /// speeding + idle EVENT violations — a full day of IFTA per-jurisdiction mileage in ~10 min.
    /// HONEST LIMIT: the app's 11/14/70h HOS *hour* clocks run on real wall-clock and CANNOT be
    /// compressed — use 1× + a long route for genuine HOS exhaustion. This produces mileage + events.
    @MainActor
    func driveMyDay() async {
        let pick = dayRoutes.randomElement() ?? ("Dallas, TX", "Oklahoma City, OK")
        routeFrom = pick.0; routeTo = pick.1
        await loadRoute(from: pick.0, to: pick.1)
        guard route.hasRoute else { info("DRIVE MY DAY: route load failed (check network)"); return }
        config.routeTimeScale = 30
        autoDrive = false                                   // steady cruise → deterministic IFTA mileage
        config.targetSpeedMph = config.dayCruiseMph
        nextViolationAtMeters = config.violationEveryMiles / 0.000621371
        violationHoldSec = 0; violationIsIdle = false
        dayDriving = true
        beginDrive()
        info("▶ DRIVE MY DAY — \(pick.0) → \(pick.1) at 30× with auto speeding/idle events")
    }

    func stopDay() { dayDriving = false; stopRouteDrive() }

    /// F3 event scheduler — alternates a speeding spike and an idle stop every `violationEveryMiles`,
    /// distance-triggered so it fires identically at any timescale. Holds are real-time so the LP
    /// stream (sampled ~1/s) actually records each event.
    private func runDayViolations(dt: Double) {
        if violationHoldSec > 0 {
            violationHoldSec -= dt
            if violationHoldSec <= 0 { config.targetSpeedMph = config.dayCruiseMph }   // resume cruise
            return
        }
        guard route.traveledMeters >= nextViolationAtMeters else { return }
        let atMi = Int(route.totalMiles * route.progressFraction)
        if violationIsIdle {
            config.targetSpeedMph = 0; violationHoldSec = config.idleStopSec            // idle stop, ignition stays on
            info("⚠︎ DRIVE MY DAY: idle stop ~\(Int(config.idleStopSec))s at \(atMi) mi")
        } else {
            config.targetSpeedMph = config.speedingViolationMph; violationHoldSec = 6   // speeding spike
            info("⚠︎ DRIVE MY DAY: speeding \(Int(config.speedingViolationMph)) mph at \(atMi) mi")
        }
        violationIsIdle.toggle()
        nextViolationAtMeters += config.violationEveryMiles / 0.000621371
    }

    // MARK: - Live scenario playback (plays a scenario's exact packet sequence over BLE)
    private var scenarioTimer: Timer?
    private var scenarioQueue: [Emitted] = []
    private var stateSaveCountdown: Double = 0    // periodic persist of odo/hours/position (SimPersistedState)
    private var sinceLastStored: Double = 0       // offline flash recorder cadence
    private var powerBurstTimer: Timer?           // fault injection: rapid ignition storm
    private var lastStoredBatch: [Emitted] = []   // so a dump can be repeated byte-for-byte after a reconnect
    /// Stable for the life of the process, so every fault line in the log belongs to one run.
    private let faultSessionId = String(UInt32.random(in: 0x1000...0xFFFF), radix: 16).uppercased()
    private var faultSessionSeq = 0
    /// Bumped whenever a fault is armed or cleared. `engine` is not an ObservableObject, so mutating
    /// `engine.wireFaults` publishes nothing on its own — with the truck parked, `mirror()` finds no
    /// changed telemetry and the button would not light up until something else moved. This is the
    /// "looks armed but isn't" failure the panel exists to prevent, so it gets its own signal.
    @Published private(set) var faultRevision = 0
    private var odoFlipOnSecond = false       // which of the top two sources field 4 is reading
    private var odoOwnsField4 = false         // true while the source model is the thing writing field 4
    private var odoFlipCountdown: Double = 0
    private var outageStartedAt: Date?            // when the current offline window began (see step())
    private var undeliveredStored: [Emitted] = [] // backlog handed to the dump but not yet fully sent
    private var flashFullWarned = false
    private var pendingStored: [Emitted] = []     // stored packets, dumped on the app's next readstr (post-reconnect)
    private var pendingStoredCadence: Double = 1.0
    @Published var runningDump: String?

    // Live dashboard banner for a running scenario — so the user always sees what's happening,
    // even when the gauges are idle (stored-replay scenarios re-send a past drive, so speed stays 0).
    @Published var scenarioStatus: String?            // banner text; nil = no banner
    @Published var scenarioActor: ScenarioActor = .working
    @Published var scenarioProgress: Double?          // 0…1, or nil for indeterminate (spinner)
    private var scenarioTotal = 0
    private var bannerClearTimer: Timer?

    private func banner(_ text: String, _ actor: ScenarioActor = .working, _ progress: Double? = nil) {
        bannerClearTimer?.invalidate()
        scenarioStatus = text; scenarioActor = actor; scenarioProgress = progress
    }
    private func bannerDone(_ text: String) {
        banner(text, .done, 1)
        bannerClearTimer = Timer.scheduledTimer(withTimeInterval: 7, repeats: false) { [weak self] _ in self?.clearBanner() }
    }
    private func clearBanner() {
        bannerClearTimer?.invalidate()
        scenarioStatus = nil; scenarioActor = .working; scenarioProgress = nil; scenarioTotal = 0
    }

    
    /// Scenarios whose `expect:` depends on the app processing STORED packets (replay or Unassigned Driving):
    /// they only fire after a genuine disconnect→reconnect→readstr, never from an inline live stream.
    
    /// Stash backdated stored packets and force a REAL BLE disconnect. When the app reconnects and sends
    /// readstr, the handler dumps them + LAST_STORED_PACKET + the true count — the only sequence that makes
    /// both apps run stored replay / UDP classification.
    
    /// Split the flash backlog into what is worth sending and what the app would silently discard.
    ///
    /// The app does NOT treat the disconnect as the boundary. It keeps the driver's Driving event open
    /// for `appDrivingCloseSec` after the link drops, and stamps the closing On-Duty event at the moment
    /// that grace expires — so `getDrivingLog` reports the Driving window as ending there, not at the
    /// disconnect. Records stamped inside that window are classified as already assigned to the logged-in
    /// driver and produce nothing at all: no Unassigned Driving Period, no error, no UI. Sending them
    /// anyway is what made the old build look like it was working when it was not.
    private func storedRecordsWorthSending() -> (deliverable: [Emitted], suppressed: Int) {
        guard !pendingStored.isEmpty else { return ([], 0) }
        guard let outageStart = outageStartedAt else { return (pendingStored, 0) }   // scenario-armed batch: already anchored
        let (keep, dropped) = WireBuilder.deliverableStored(pendingStored, outageStart: outageStart,
                                                               appDrivingCloseSec: config.appDrivingCloseSec)
        if keep.isEmpty {
            let gap = Int(Date().timeIntervalSince(outageStart))
            info("⚠ offline gap \(gap)s is under \(Int(config.appDrivingCloseSec))s — the app still has the driver's Driving event open and would file every one of these against it. Nothing to send; drive offline longer for an Unassigned Driving Period.")
        } else if dropped > 0 {
            info("⚠ withholding \(dropped) packets from the first \(Int(config.appDrivingCloseSec))s of the outage — the app's Driving event was still open then, so it would classify them as already assigned")
        }
        return (keep, dropped)
    }

    /// Arm a backlog the way an offline stretch would have, so the app's own readstr delivers it.
    /// This is the ONLY path the app processes stored packets on: it resets storedEventsProcessed
    /// right before readstr, so a dump pushed at any other moment is read as ordinary traffic.
    /// outageStartedAt stays nil, which marks the batch as scenario-armed and already anchored.
    /// Bench only, and deliberately NOT on SimConfig: that type is Codable, so a flag living there
    /// could one day be written into a saved session and quietly leave the clamp off on a later launch.
    /// The readstr path clamps the replay cadence to >=1s because a faster dump was found to break the
    /// link (b62726a, 25 Sep 2026); reproducing that on purpose needs the clamp lifted for one run only.
    var allowFastStoredReplay = false

    // Read-only views of the armed batch, so the self-test can check armBacklog without opening up
    // the replay state itself.
    var benchPendingStoredCount: Int { pendingStored.count }
    var benchPendingStoredCadence: Double { pendingStoredCadence }
    var benchBatchIsAnchored: Bool { outageStartedAt == nil }

    func armBacklog(count: Int, cadenceSec: Double) {
        var options = WireBuilder.StoredDumpOptions.normal
        options.startOdometerMiles = engine.odometerMiles
        options.startEngineHours = engine.engineHours
        let batch = WireBuilder.storedDump(count: count, config: config, options: options)
        pendingStored = batch.filter { $0.kind == .stored }
        pendingStoredCadence = cadenceSec
        outageStartedAt = nil
        info("BENCH BACKLOG: armed \(pendingStored.count) stored packets @ \(cadenceSec)s — the app's readstr will pull them")
    }

    func stopDump() {
        scenarioTimer?.invalidate(); scenarioQueue.removeAll(); runningDump = nil; clearBanner(); info("scenario stopped")
    }

    /// F2: replay N stored 'S' packets at a configurable cadence to reproduce Harshith's fast-dump
    /// disconnect (≈0.5s breaks the app; 1.0s completes cleanly). The SIM never fails — it reproduces
    /// the STIMULUS for the app to react to. Reuses the scenario playback path with its own cadence timer.
    func dumpStoredPackets(count: Int, cadenceSec: Double, stopDrive: Bool = true,
                           options: WireBuilder.StoredDumpOptions = .normal, label: String? = nil) {
        if stopDrive { autoDrive = false; drivingRoute = false; dayDriving = false }   // app-issued readstr keeps the drive (resumes when queue drains)
        // The backlog is the SAME truck, so it starts where the live one is now and the live one
        // carries on where the backlog ended. Without this the dump ran its own odometer from the
        // config's start value — at 30-minute spacing that is ~2,400 miles over 80 records — and the
        // live stream then resumed 2,400 miles BEHIND the newest stored record. The app saw the
        // odometer and engine hours jump backwards, which is the same shape as the restart bug.
        var options = options
        if options.startOdometerMiles == nil { options.startOdometerMiles = engine.odometerMiles }
        if options.startEngineHours == nil { options.startEngineHours = engine.engineHours }
        let batch = WireBuilder.storedDump(count: count, config: config, options: options)
        let carried = WireBuilder.carryForward(batch, odometerMiles: engine.odometerMiles,
                                               engineHours: engine.engineHours)
        engine.odometerMiles = carried.odometerMiles
        engine.engineHours = carried.engineHours
        // Kept so the same bytes can be sent again after a reconnect — the cross-connection
        // duplicate test needs the SECOND dump to be identical to the first, not merely similar.
        lastStoredBatch = batch
        scenarioQueue = batch
        runningDump = label ?? "Stored dump (\(count) @ \(Int(cadenceSec * 1000))ms)"
        info("▶ \(label ?? "stored dump") — \(batch.filter { $0.kind == .stored }.count) packets @ \(Int(cadenceSec * 1000))ms cadence")
        scenarioTimer?.invalidate()
        scenarioTimer = Timer.scheduledTimer(withTimeInterval: max(0.05, cadenceSec), repeats: true) { [weak self] _ in
            self?.popScenario()
        }
    }

    private func popScenario() {
        guard !scenarioQueue.isEmpty else {
            scenarioTimer?.invalidate(); scenarioTimer = nil; runningDump = nil
            // The dump finished, so the flash records really did go out — only now is it safe to
            // forget them. If the app had dropped mid-dump they would still be in pendingStored.
            if !undeliveredStored.isEmpty { undeliveredStored = []; pendingStored = [] }
            bannerDone("Done — check the app.")
            mirror(); info("✓ scenario complete"); return
        }
        let em = scenarioQueue.removeFirst()
        if scenarioTotal > 0 { scenarioProgress = min(1, 1 - Double(scenarioQueue.count) / Double(scenarioTotal)) }
        switch em.kind {
        case .raw:
            sendRaw(em.wire)
        case .malformed:
            push(LogLine(time: stamp(), text: em.wire + "  [malformed — app should reject]", kind: .drop))
            transmit(MTPacket.wireBytes(em.wire))            // sent un-framed; the app validator rejects it
        default:
            push(LogLine(time: stamp(), text: em.wire, kind: em.kind == .stored ? .info : .out))
            MTPacket.frame(em.wire).forEach { queue($0) }    // network effects already applied by the runner
        }
    }

    // MARK: - Logging
    private static let stampFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
    private func stamp() -> String { Self.stampFormatter.string(from: Date()) }
    func info(_ s: String) { push(LogLine(time: stamp(), text: s, kind: .info)) }
    private func push(_ l: LogLine) {
        log.append(l); if log.count > 250 { log.removeFirst(log.count - 250) }
        let sym = l.kind == .out ? "→" : (l.kind == .inbound ? "←" : (l.kind == .drop ? "⨯" : "•"))
        print("[\(l.time)] \(sym) \(l.text)")
        Self.appendToLogFile(time: l.time, sym: sym, text: l.text)
    }

    // Persistent on-disk log (mirror of TrackerPeripheral.cs). The in-UI list is capped at 250 lines and
    // vanishes on exit, so every LogLine is also appended here to diagnose BLE/connection problems after
    // the fact. Path is announced in the log on startup. All file I/O is best-effort — logging must never
    // crash the app.
    private static let logFileLock = NSLock()
    private static var _logFilePath: String?
    private static var logSessionStarted = false
    private static let sessionStampFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()
    static var logFilePath: String {
        if let p = _logFilePath { return p }
        do {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = base.appendingPathComponent("MatrackSim/logs", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            _logFilePath = dir.appendingPathComponent("matracksim.log").path
        } catch {
            _logFilePath = ""   // unwritable → disable file logging
        }
        return _logFilePath!
    }

    private static func appendToLogFile(time: String, sym: String, text: String) {
        let path = logFilePath
        if path.isEmpty { return }
        logFileLock.lock(); defer { logFileLock.unlock() }
        if !logSessionStarted {
            logSessionStarted = true
            // Keep the file from growing without bound across many sessions.
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let size = attrs[.size] as? Int, size > 2_000_000 {
                try? Data().write(to: URL(fileURLWithPath: path))
            }
            appendString("\n===== MatrackSim session started \(sessionStampFormatter.string(from: Date())) =====\n", to: path)
        }
        appendString("[\(time)] \(sym) \(text)\n", to: path)
    }

    private static func appendString(_ s: String, to path: String) {
        guard let data = s.data(using: .utf8) else { return }
        if let fh = FileHandle(forWritingAtPath: path) {
            defer { try? fh.close() }
            fh.seekToEndOfFile(); fh.write(data)   // append
        } else {
            try? data.write(to: URL(fileURLWithPath: path))   // file didn't exist yet → create it
        }
    }

    /// Publish telemetry to the UI, but only the values that actually changed — otherwise the
    /// 5 Hz clock would re-render the whole dashboard (and the map) every tick and lag interaction.
    private func mirror() {
        // Position is plain (read by the map loop) — always fresh, no UI publish.
        currentLat = engine.latitude
        currentLon = engine.longitude
        // Publish UI values only when the *displayed* value changes, so steady cruise doesn't
        // re-render the dashboard every tick and starve the map's render loop.
        if speedMph != engine.speedMph { speedMph = engine.speedMph }
        if rpm != engine.rpm { rpm = engine.rpm }
        if odometerMiles.rounded() != engine.odometerMiles.rounded() { odometerMiles = engine.odometerMiles }
        if (engineHours * 10).rounded() != (engine.engineHours * 10).rounded() { engineHours = engine.engineHours }
        if fuelPct.rounded() != engine.fuelLevelPct.rounded() { fuelPct = engine.fuelLevelPct }
        if fuel2Pct.rounded() != engine.fuelLevel2Pct.rounded() { fuel2Pct = engine.fuelLevel2Pct }
        if satellites != engine.satellites { satellites = engine.satellites }
        if headingDeg != engine.headingDeg { headingDeg = engine.headingDeg }
        if ignitionOn != engine.ignitionOn { ignitionOn = engine.ignitionOn }
        if ecmActive != engine.ecmActive { ecmActive = engine.ecmActive }
    }

    // MARK: - Outbound (raw control replies vs framed data packets) + network effects
    private func sendRaw(_ s: String) { transmit(MTPacket.wireBytes(s)); push(LogLine(time: stamp(), text: s, kind: .out)) }

    /// Command reply / important state packet — always delivered cleanly.
    /// Network effects (loss/dup/out-of-order) apply only to the live telemetry stream,
    /// never to replies the app is actively waiting for.
    private func sendReliable(_ payload: String) {
        push(LogLine(time: stamp(), text: payload, kind: .out))
        MTPacket.frame(payload).forEach { queue($0) }
    }

    private func sendPacket(_ payload: String) {
        // Out-of-order: hold this one, emit the previously-held first.
        if Double.random(in: 0...100) < config.outOfOrderPct, heldPacket == nil {
            heldPacket = payload
            push(LogLine(time: stamp(), text: "\(payload)  [held: out-of-order]", kind: .drop))
            return
        }
        emitNow(payload)
        if let held = heldPacket { heldPacket = nil; emitNow(held) }
    }

    private func emitNow(_ payload: String) {
        // Weak signal adds LATENCY, never drops: real BLE retransmits at the link layer, so the app gets
        // every packet — just later (and jittered). Silent packet loss is not a real BLE failure mode.
        lastDataPayload = payload                                   // F1: remember it in case the app NAKs
        if config.ackGatedCadence { awaitingAck = true; awaitingAckSince = Date() }
        push(LogLine(time: stamp(), text: payload, kind: .out))
        let chunks = MTPacket.frame(payload)
        let send = { [weak self] in chunks.forEach { self?.queue($0) } }
        if config.extraDelayMs > 0 {
            // Each packet got its own random delay, so a later packet could be scheduled BEFORE an
            // earlier one and the app saw them out of order. A real BLE link adds latency, it does not
            // reorder: the link layer retransmits in order. Give each send an absolute due time that
            // never goes backwards - the delay still jitters, the order holds. Deliberate reordering
            // stays where it belongs, behind outOfOrderPct. (The C# build also interleaved the frames
            // themselves; on the main queue each send is already atomic.)
            let d = Double.random(in: 0...config.extraDelayMs) / 1000
            let at = max(Date().addingTimeInterval(d), nextSendAt)
            nextSendAt = at
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, at.timeIntervalSinceNow), execute: send)
        } else { send() }
        // Duplicate
        if Double.random(in: 0...100) < config.duplicatePct {
            push(LogLine(time: stamp(), text: "\(payload)  [duplicate]", kind: .out))
            chunks.forEach { queue($0) }
        }
    }

    private func transmit(_ data: Data) { queue(data) }
    private func queue(_ data: Data) { pending.append(data); drain() }

    private func drain() {
        if config.link == .esp32Serial {
            guard serialFD >= 0 else { pending.removeAll(); return }
            while let next = pending.first {
                serialWrite(String(decoding: next, as: UTF8.self) + "\n")   // 1 frame = 1 line = 1 BLE notify
                pending.removeFirst()
            }
            return
        }
        guard manager != nil, dataChar != nil else { return }
        while let next = pending.first {
            if manager.updateValue(next, for: dataChar, onSubscribedCentrals: nil) { pending.removeFirst() } else { break }
        }
    }

    // MARK: - Continuous sim clock (runs whether or not the app is connected)
    private func ensureClock() {
        guard tick == nil else { return }
        tick = Timer.scheduledTimer(withTimeInterval: uiTickSec, repeats: true) { [weak self] _ in self?.step() }
    }

    private func startStreaming() {
        // Do NOT clear lastIgnitionSent here. Real firmware sends LI only on an ignition CHANGE; the
        // app has no dedup (UtilParser has no check against its own engineIgnition), so re-announcing
        // on every resubscribe files a phantom PowerUp/Shutdown event per reconnect. It is still nil on
        // the first connect of a session, so the genuine opening LI is unaffected.
        streaming = true; lastWatchdog = Date()
        sinceLastPacket = config.packetIntervalSec          // emit the first live packet promptly
        if !linkDown { status = "Connected · streaming"; statusColor = Theme.green }  // don't override OUT OF RANGE
        ensureClock()
    }

    /// One simulation step. Always advances motion + telemetry (so the map moves standalone);
    /// only transmits packets while the app is subscribed.
    private func step() {
        guard runningDump == nil else { return }        // scenario playback owns the stream
        let dt = uiTickSec
        if autoSignal && !linkDown {                        // AUTO: sweep signal strength on its own (skip while out of range)
            autoSignalCountdown -= dt
            if autoSignalCountdown <= 0 {
                autoSignalCountdown = Double.random(in: 3...6)
                setSignal(Double(Int.random(in: 20...100)))
            }
            autoSignalDipCountdown -= dt                     // occasional dead-zone: a real out-of-range dip (tunnel / rural gap)
            if autoSignalDipCountdown <= 0 {
                autoSignalDipCountdown = Double.random(in: 300...600)
                dropLink(seconds: config.rangeOutageSec)
            }
        }
        if drivingRoute && route.hasRoute {
            engine.ignitionOn = true
            if autoDrive {                                  // AUTO: vary cruise speed like real driving
                autoSpeedCountdown -= dt
                if autoSpeedCountdown <= 0 {
                    autoSpeedCountdown = Double.random(in: 4...9)
                    config.targetSpeedMph = Double(Int.random(in: 38...70))
                }
            }
            let driveDt = dt * config.routeTimeScale        // compress time so the truck visibly crosses the route
            if engine.outOfFuel {                           // stalled: empty tanks → coast to a stop, ignore the target
                engine.speedMph = max(0, engine.speedMph - config.decelMphPerSec * driveDt)
            } else {
                updateRouteSpeed(dt: driveDt)
            }
            let metersThisTick = engine.speedMph * 0.44704 * driveDt
            if let pos = route.advance(meters: metersThisTick) {
                engine.latitude = pos.coord.latitude; engine.longitude = pos.coord.longitude; engine.headingDeg = pos.headingDeg
            }
            if dayDriving { runDayViolations(dt: dt) }       // F3: bake in speeding + idle events along the day
            let pf = route.progressFraction                  // publish only on whole-% change (avoid 5 Hz churn)
            if Int(pf * 100) != Int(routeProgress * 100) { routeProgress = pf }
            engine.advance(dt: driveDt)
            if route.isComplete || route.progressFraction >= 0.999 {
                engine.speedMph = 0; drivingRoute = false; routeProgress = 1
                if dayDriving { dayDriving = false; info("✓ DRIVE MY DAY complete — full day of IFTA mileage logged") }
                info("route complete — arrived")
            }
        } else {
            if engine.outOfFuel { engine.speedMph = 0 }     // stalled: can't move on empty tanks
            engine.advance(dt: dt * config.timeMultiplier)
            deadReckon(dt: dt * config.timeMultiplier)      // no route loaded: still move the GPS
        }
        applyOdoSources(dt: dt)                             // multi-source odometer + the customer's flip
        tickGps(dt: dt)                                     // GPS receiver: lock / satellites / reported position
        stateSaveCountdown -= dt                            // persist so a restart resumes, not resets
        if stateSaveCountdown <= 0 { stateSaveCountdown = 5; saveState() }
        mirror()
        detectLowFuel()                                     // raise the "open the Fuel App / refuel" prompt when low

        // Offline flash recorder. A real tracker keeps logging while no phone is connected and hands
        // the backlog to the app on its next readstr. Without this, driving the sim with the app
        // disconnected produced NOTHING — the app asked, got "SAVED PACKET COUNT:0", and the whole
        // offline drive never existed (no miles, no Unassigned Driving Period).
        // Gate on `connected`, not `streaming`: streaming also goes false on a 90s watchdog lapse and
        // between stopdata/readdata while the GATT link is alive. In those windows the app is still
        // attached but will never re-issue readstr (it sends it once per connection), so anything
        // buffered there would sit in flash forever with both sides thinking they were fine.
        if (!connected || linkDown) && engine.ignitionOn {
            if outageStartedAt == nil { outageStartedAt = Date() }
            sinceLastStored += dt
            if sinceLastStored >= config.storedRecordIntervalSec {
                sinceLastStored = 0
                if pendingStored.count < config.storedFlashCapacity {
                    pendingStored.append(Emitted(wire: WireBuilder.toStored(MTPacket.livePosition(engine)), kind: .stored))
                    // Tell the operator it is recording — otherwise an offline drive looks like the sim
                    // is doing nothing, which is exactly how the missing recorder went unnoticed.
                    if pendingStored.count % 20 == 0 {
                        info("⏺ recording offline — \(pendingStored.count) packets buffered (sent on the app's next readstr)")
                    }
                } else if !flashFullWarned {
                    flashFullWarned = true
                    info("⚠ stored flash full (\(config.storedFlashCapacity) packets) — older offline miles stop being recorded")
                }
            }
        } else {
            sinceLastStored = 0
            outageStartedAt = nil
        }

        sinceLastPacket += dt
        // F1: when ack-gated, hold the next packet until the app's $ACK — but never stall forever
        // (a lost ACK proceeds after 3 intervals), so the stream is robust if the app misses one.
        let ackReady = LinkRules.ackReady(ackGated: config.ackGatedCadence, awaitingAck: awaitingAck,
                                          secondsSinceAck: awaitingAckSince.map { Date().timeIntervalSince($0) } ?? .greatestFiniteMagnitude,
                                          packetIntervalSec: config.packetIntervalSec)
        if LinkRules.liveSendAllowed(streaming: streaming, linkDown: linkDown, dumpRunning: runningDump != nil)
            && ackReady && sinceLastPacket >= config.packetIntervalSec {   // linkDown = out of range → silent
            sinceLastPacket = 0
            if lastIgnitionSent != engine.ignitionOn { sendReliable(MTPacket.ignition(engine, on: engine.ignitionOn)); lastIgnitionSent = engine.ignitionOn }
            // Fault injection: timeSkewSec shifts the clock the app sees in fields 10/11.
            sendPacket(MTPacket.livePosition(engine, date: Date().addingTimeInterval(config.timeSkewSec)))
        }
        // Real-tracker watchdog: app sends $wdg every ~20s; if it stops, the tracker stops streaming
        // (resumes on the next readdata). 90s is a safe margin so normal operation never trips it.
        if LinkRules.watchdogExpired(streaming: streaming, linkDown: linkDown,
                                     secondsSinceWatchdog: Date().timeIntervalSince(lastWatchdog)) {
            streaming = false
            status = "Watchdog lost — stream paused"; statusColor = Theme.amber
            info("no watchdog ≥90s — a real tracker stops streaming (resumes on readdata)")
        }
    }

    private func updateRouteSpeed(dt: Double) {
        let target = config.targetSpeedMph
        let remaining = route.totalMeters - route.traveledMeters
        let v = engine.speedMph * 0.44704
        let brakeM = (v * v) / (2 * max(0.2, config.decelMphPerSec * 0.44704))
        let stepM = v * dt                                       // distance covered this (compressed) tick
        if remaining <= brakeM + stepM + 8 {                     // begin braking ≥1 tick early so we don't blow past the stop
            engine.speedMph = max(0, engine.speedMph - config.decelMphPerSec * dt)
        } else if engine.speedMph < target {
            engine.speedMph = min(target, engine.speedMph + config.accelMphPerSec * dt)
        } else if engine.speedMph > target {
            engine.speedMph = max(target, engine.speedMph - config.decelMphPerSec * dt)
        }
    }

    // MARK: - Command responder (mirrors real MT firmware)
    private func handleTrackerCommand(_ raw: String) {
        let c = raw.lowercased()
        guard !linkDown else { return }   // OUT OF RANGE: total silence — don't answer commands either, so the app times out and disconnects
        if c.hasPrefix("readdata") {
            sendRaw("ACK,DATA")
            sendReliable(MTPacket.version(device)); sendReliable(MTPacket.version(device))   // ≥2 LV so app learns VIN/firmware
            startStreaming()
        } else if c.hasPrefix("readvin") { sendReliable(MTPacket.version(device)) }
        else if c.hasPrefix("readstr") {
            // The app sends readstr automatically after every connect, and resets its
            // storedEventsProcessed flag to false right before it — so THIS is the moment to deliver a
            // backlog. If a stored-replay/UDP scenario armed one (via replayStored → forceDisconnect),
            // dump it now so the app actually runs replay/UDP classification. Otherwise reply empty.
            let (deliverable, suppressed) = storedRecordsWorthSending()
            if !deliverable.isEmpty {
                let n = deliverable.count
                var q = deliverable
                q.append(Emitted(wire: "LAST_STORED_PACKET", kind: .raw))
                q.append(Emitted(wire: "SAVED PACKET COUNT:\(n)", kind: .raw))
                // Keep the backlog until it has actually gone out. Real flash is not erased when the
                // dump STARTS — if the app drops mid-dump (write backpressure, a background
                // transition), clearing here loses the drive for good and the next readstr answers
                // "SAVED PACKET COUNT:0". popScenario() clears it once the queue drains.
                undeliveredStored = deliverable
                flashFullWarned = false
                if !allowFastStoredReplay {
                    pendingStoredCadence = max(1.0, pendingStoredCadence)   // never dump faster than the app tolerates
                }
                scenarioQueue = q
                scenarioTotal = q.count
                runningDump = "Stored replay (\(n))"
                banner("Reconnected — sending the recorded trip to the app…", .working, 0)
                scenarioTimer?.invalidate()
                scenarioTimer = Timer.scheduledTimer(withTimeInterval: pendingStoredCadence, repeats: true) { [weak self] _ in self?.popScenario() }
                // Don't assert an outcome the sim cannot observe: the app still has to have a vehicle
                // assigned, and it alone decides whether these become an Unassigned Driving Period.
                info("▶ app sent readstr → dumping \(n) stored packets recorded while offline (the app decides if a UDP is filed; it needs a vehicle assigned)")
                if suppressed > 0 {
                    info("   (\(suppressed) earlier packets withheld — see the note above)")
                }
            } else {
                pendingStored = []
                sendRaw("LAST_STORED_PACKET"); sendRaw("SAVED PACKET COUNT:0")
            }
        }
        else if c.hasPrefix("readdtc") { sendReliable(MTPacket.dtc(device.dtcCodes, canMode: device.canMode)) }   // real LD layout: time, date, CAN mode
        else if c.hasPrefix("clrdtc") { device.dtcCodes = []; faults = [] }
        else if c.hasPrefix("stopdata") { sendRaw("ACK,STOP") }
        else if c.hasPrefix("$ack") || c.hasPrefix("ack") { awaitingAck = false }   // F1: app confirmed the last frame (mirrors real $ACK flow control)
        else if c.hasPrefix("$err") || c.hasPrefix("err") {                          // F1: app rejected a frame → retransmit, like real firmware
            awaitingAck = false
            if let p = lastDataPayload { push(LogLine(time: stamp(), text: "\(p)  [retransmit ← $ERR]", kind: .out)); emitNow(p) }
        }
        else if c.hasPrefix("$wdg") || c.hasPrefix("wdg") { lastWatchdog = Date() }   // keepalive: consume like a real tracker (no reply)
    }

    // MARK: - CBPeripheralManagerDelegate
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        switch peripheral.state {
        case .poweredOn:
            commandChar = CBMutableCharacteristic(type: CBUUID(string: "7add0002-f286-4c78-adda-520c4ba3500c"),
                                                  properties: [.write, .writeWithoutResponse], value: nil, permissions: [.writeable])
            dataChar = CBMutableCharacteristic(type: CBUUID(string: "7add0003-f286-4c78-adda-520c4ba3500c"),
                                               properties: [.notify], value: nil, permissions: [.readable])
            let service = CBMutableService(type: CBUUID(string: "7add0001-f286-4c78-adda-520c4ba3500c"), primary: true)
            service.characteristics = [commandChar, dataChar]
            peripheral.add(service)
            ensureClock()
            info("Bluetooth on — publishing tracker service")
            info("log file: \(Self.logFilePath)")
        case .poweredOff: status = "Bluetooth OFF"; statusColor = Theme.red; info("Bluetooth is OFF")
        case .unauthorized: status = "Bluetooth denied"; statusColor = Theme.red
            info("Bluetooth permission denied — allow it for Terminal in System Settings ▸ Privacy & Security ▸ Bluetooth")
        default: status = "Bluetooth \(peripheral.state.rawValue)"; statusColor = Theme.amber
        }
    }

    func peripheralManager(_ p: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error { info("failed to add service: \(error.localizedDescription)"); return }
        p.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [service.uuid],
                            CBAdvertisementDataLocalNameKey: advertisedName])
        status = "Advertising as \(advertisedName)"; statusColor = Theme.amber
        info("advertising as \"\(advertisedName)\" — waiting for the ELD app")
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        connected = true; status = "Device connected"; statusColor = Theme.green
        info("✓ Device subscribed to data characteristic")
    }
    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        onCentralDisconnected()
    }

    /// The app's link is gone. Shared by the CoreBluetooth path (didUnsubscribeFrom) and the ESP32 path
    /// ("#disconnected"), so both transports clean up identically: a mid-dump backlog is kept for the next
    /// readstr, the ack-gate is cleared, and an out-of-range window ends because the link really dropped.
    /// Mirrors OnCentralDisconnected in the C# build.
    func onCentralDisconnected(endOutage: Bool = true) {
        // A drop mid-dump must NOT lose the drive: restore whatever was handed to the dump but never
        // confirmed, so the next readstr can deliver it again. Real flash is only erased once read.
        if !undeliveredStored.isEmpty {
            pendingStored = undeliveredStored + pendingStored
            undeliveredStored = []
            scenarioQueue.removeAll(); scenarioTimer?.invalidate(); scenarioTimer = nil; runningDump = nil
            info("↩︎ link dropped mid-dump — \(pendingStored.count) stored packets kept for the next readstr")
        }
        connected = false; streaming = false; heldPacket = nil; pending.removeAll()   // drop stale out-of-order hold + unsent chunks
        awaitingAck = false; awaitingAckSince = nil                                    // F1: clear ack-gate so reconnect streams cleanly
        if runningDump != nil { stopDump() }             // a disconnect mid-dump clears it so live streaming resumes on reconnect
        guard endOutage else { return }                  // our own "#drop": the outage runs on until resumeLink
        dropTimer?.invalidate(); dropTimer = nil; linkDown = false; dropEndsAt = nil   // out-of-range ends when the link actually drops → reconnect resumes streaming
        let esp = config.link == .esp32Serial
        status = "Advertising as \(advertisedName)\(esp ? " (ESP32)" : "")"; statusColor = Theme.amber
        info(esp ? "ELD app disconnected (ESP32 re-advertises; stored packets go out on the next readstr)" : "Device disconnected")
    }
    func peripheralManager(_ p: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for req in requests {
            if let v = req.value, let s = String(data: v, encoding: .utf8) {
                push(LogLine(time: stamp(), text: s, kind: .inbound)); handleTrackerCommand(s)
            }
        }
        if let first = requests.first { p.respond(to: first, withResult: .success) }
    }
    func peripheralManagerIsReady(toUpdateSubscribers p: CBPeripheralManager) { drain() }
}
