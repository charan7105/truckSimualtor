import Foundation

/// All simulator behavior is driven by this config — nothing important is hardcoded.
/// Defaults are realistic for a typical drive; the UI and scenarios override as needed.
struct SimConfig: Codable, Equatable {

    // MARK: Timing
    /// How often a live packet is emitted (seconds of sim time).
    var packetIntervalSec: Double = 1.0
    /// Multiplies the passage of sim time (2.0 = engine hours/odometer accrue twice as fast).
    /// NOTE: HOS *duration* clocks in the app run on real wall-clock; this only affects the
    /// odometer/engine-hours we report, not the app's 11/14/70h timers. Documented limitation.
    var timeMultiplier: Double = 1.0
    /// Internal time compression while driving a planned route, so the truck visibly crosses the
    /// map (1.0 = real time, far too slow to watch). Kept modest so the map motion reads natural
    /// relative to the displayed speed; the mph SPEED control still sets the pace.
    var routeTimeScale: Double = 5

    // MARK: Driving dynamics
    var targetSpeedMph: Double = 65
    var accelMphPerSec: Double = 4
    var decelMphPerSec: Double = 7
    var idleRpm: Int = 750
    /// rpm = idleRpm + speedMph * rpmPerMph  (rough engine model)
    var rpmPerMph: Double = 26

    // MARK: DRIVE MY DAY (F3) — one-click full-day trip with baked-in event violations
    var dayCruiseMph: Double = 68
    var speedingViolationMph: Double = 82
    var violationEveryMiles: Double = 75
    var idleStopSec: Double = 45

    // MARK: Starting telemetry
    var startOdometerMiles: Double = 25_000
    var startEngineHours: Double = 4_352.5
    var startFuelPct: Double = 30                 // start low so a short leg reaches the low-fuel warning
    /// %/mile fuel burn while moving. High on purpose: a short leg (~50 mi) hits the warning and
    /// ~100 mi empties the tank, so testers reliably reach the "open the Fuel App / refuel" flow.
    var fuelBurnPctPerMile: Double = 0.3
    /// Tank-1 % at/under which the sim raises the "low fuel — open the Fuel App" prompt.
    var lowFuelWarnPct: Double = 15

    // MARK: Network / transport effects (0–100 = percent)
    var packetLossPct: Double = 0
    var duplicatePct: Double = 0
    var outOfOrderPct: Double = 0
    /// Extra random delay added before sending each packet (ms).
    var extraDelayMs: Double = 0
    /// Emulated BLE signal strength 0–100 (100 = full). Weak signal is modeled as added LATENCY
    /// (extraDelayMs), NOT packet loss — real BLE retransmits at the link layer. 0 = out of range.
    /// (macOS/Windows expose no TX-power API, so true RSSI can't be lowered; latency emulates the link.)
    var signalPct: Double = 100
    /// F1 flow control: when true, the live stream waits for the app's $ACK before sending the next
    /// packet (true ACK-gated cadence); when false (default) it streams on packetIntervalSec. Off by
    /// default because real-tracker ACK gating is unconfirmed — this lets devs exercise both modes.
    var ackGatedCadence: Bool = false

    // MARK: Disconnect / reconnect / stored backlog
    /// When a disconnect scenario fires, how long to stay disconnected (sim seconds).
    var reconnectDelaySec: Double = 600
    /// Packets buffered while disconnected, replayed (as stored 'S' packets) on reconnect.
    var storedBacklogCount: Int = 0
    /// F1 out-of-range outage: how long to go silent. Must exceed `appDisconnectsAfterSec` for a real
    /// disconnect+reconnect; anything shorter is a stall demo and the app stays connected throughout.
    var rangeOutageSec: Double = 140
    /// The silence the app actually needs before it drops the link — NOT the 75-80s this repo assumed.
    /// `packetTimeoutInterval = 15.0` in BleClass is the timer PERIOD, not the threshold:
    /// handle30SecondTimeout needs 30s since the last packet, every readdata retry re-arms
    /// lastPacketDate, and handleMaxRetries only fires at readDataTryCount == 3. Best case ~90s,
    /// realistically ~120s. An 80s outage therefore never disconnected anything — the F1
    /// reconnect->stored-replay demo silently degraded into a stall demo.
    /// ponytail: read from app source, not timed on a device; retime if the app's retry logic changes.
    var appDisconnectsAfterSec: Double = 130

    // MARK: Stored replay (Unassigned Driving)
    /// Stored-replay scenarios record a drive that happened while the tracker was OFFLINE, so the
    /// packets must be stamped INSIDE the BLE outage — not in the minutes before it. Anything stamped
    /// before the disconnect still falls inside the driving event the app has open for the logged-in
    /// driver (the app keeps pushing that event's end time to the latest live packet), so every packet
    /// is classified as already-assigned and no Unassigned Driving Period is ever created.
    /// How long after the link drops the app finally CLOSES the driver's open Driving event.
    /// Verified in the iOS app: 300s of zero speed (`UtilDate.getZeroMonitorTargetDate`) + a 65s grace
    /// (`getZeroMonitorTargetDatePlus65Seconds`) + the 1s monitor tick. This is the number that matters,
    /// not the disconnect — the app stamps the closing On-Duty event at the moment the grace expires
    /// (`ProcessAction2.setEventtime(newVal: Date())`), and `getDrivingLog` then sets the Driving
    /// event's end to THAT timestamp. Stored packets stamped before it land inside a window the app has
    /// already attributed to the logged-in driver and are silently classified as assigned — no UDP.
    /// ponytail: measured from app source, not from a device run; re-check if the app's timers change.
    /// KNOWN RESIDUAL RISK: this assumes the window ends at the close. If the Driving event is still
    /// the NEWEST event, `getDrivingLog` leaves its end as the raw column — empty for an event that
    /// never got an intermediate update — and `sqlToDate("")` yields *now*, i.e. the window runs to the
    /// reconnect and NO lead-in is sufficient. Unverified either way. Until a device run settles it,
    /// the reliable route to an Unassigned Driving Period is for the driver not to be in Driving.
    var appDrivingCloseSec: Double = 370
    /// Lead-in before a stored-replay scenario's recorded drive begins. Must clear `appDrivingCloseSec`.
    var storedReplayLeadInSec: Double = 420
    /// The outage must also OUTLAST the app's Driving→On-Duty close — 300s of zero speed plus a 65s
    /// grace — so the open driving event ends at the disconnect, before the recorded drive begins.
    /// Shorter and the event stays open and swallows the dump. This is wall-clock and not compressible.
    var storedReplayMinOutageSec: Double = 395
    /// Flash depth for the offline recorder. A real MT tracker logs to flash whenever no phone is
    /// connected and hands the backlog over on the next `readstr`; without a recorder the sim simply
    /// loses every mile driven offline and answers "SAVED PACKET COUNT:0". ~83 min at 1s/packet.
    var storedFlashCapacity: Int = 5_000
    /// How often the offline recorder writes a flash record, in seconds.
    ///
    /// 30 MINUTES, confirmed by Teja (2026-10-26) as what the real tracker does: while the phone is
    /// disconnected it creates one stored packet every half hour. This replaces an earlier 30-SECOND
    /// guess — the old comment said outright it was plausible rather than measured, and it was 60x
    /// too fast, so an offline drive produced a flood of packets no real tracker would send.
    ///
    /// Adjustable because 30 minutes per packet is unusable for a quick test: drop it to 30s when you
    /// just want to see the recorder work, put it back for realistic data.
    var storedRecordIntervalSec: Double = 1800

    // MARK: Fault injection
    /// Seconds added to the UTC stamped into fields 10/11 of every live packet. The app compares the
    /// packet clock against the phone's and raises Timing malfunction "T" past its tolerance — the
    /// fastest unambiguous malfunction the simulator can provoke. 0 = clean.
    var timeSkewSec: Double = 0
    /// Field 4 value for the "unavailable" sentinel a tracker reports when it has no ECU odometer.
    /// The app skips the field and keeps the previous value (UtilParser.swift:1881) — so this is
    /// visible only in a stored dump, never live. Same sentinel applies to field 5.
    static let odometerUnavailableSentinel = "4294967295"
    /// The app treats speed >= 5 mph as moving; motion-gated faults use the same line so a test
    /// reads the same way on both sides.
    static let movingThresholdMph: Double = 5
    /// The instant the "future dated" stored dump stamps every packet at.
    /// The app refuses a stored packet whose time is a year or more from now (REQ-940), so this has
    /// to be comfortably past that line — 2030 is roughly four years out and unambiguous in a log.
    static let futureStoredPacketDate = Date(timeIntervalSince1970: 1_893_456_000)   // 2030-01-01 00:00:00 UTC
    /// Speed the stored dump drives at, in mph.
    ///
    /// Must be above the app's 5 mph movement line. The dump used to leave the engine at 0, so every
    /// stored packet took the app's `speed <= 5 && ignition == 1` on-duty branch and the driving
    /// branch (`speed >= 5`) was never exercised at all. 60 is a normal highway speed and well clear
    /// of the threshold.
    var storedDumpSpeedMph: Double = 60

    // MARK: Odometer sources
    /// Per-slot configuration, indexed by `OdoSourceSlot.rawValue`.
    ///
    /// Defaults give TWO enabled sources at DIFFERENT offsets, which is requirement #1 and #2 from
    /// Sandeep: with both sources reading the same number a flip is invisible, which is exactly what
    /// his 00FD capture showed (`...,1000013,1000013,...`). 3,700 miles apart is large enough to be
    /// unmistakable in the app's day log and matches the gap the old two-series fault used.
    var odoSources: [OdoSourceConfig] = [
        OdoSourceConfig(enabled: true,  offsetMiles: 0),       // PGN 65248 - priority 1, reads the truth
        OdoSourceConfig(enabled: true,  offsetMiles: 3_700),   // PGN 65217 SA17 - priority 2
        OdoSourceConfig(enabled: false, offsetMiles: 7_400),   // PGN 65217 SA0 - priority 3
        OdoSourceConfig(enabled: false, offsetMiles: -1_250),  // Virtual (GPS) - overrides all
    ]
    /// Alternate the LIVE odometer between the two highest-priority enabled sources, reproducing the
    /// customer's flip. Off by default - a truck with several sources is not supposed to flip.
    var odoFlipEnabled: Bool = false
    /// Seconds between flips. 21 s is the median gap measured in the customer capture.
    var odoFlipIntervalSec: Double = 21
    /// Slot the firmware has LOCKED on, or nil for "not locked". This is the 00FD fix under test:
    /// once locked the live odometer must stay on that source even with the flip running.
    var odoLockedSlot: Int? = nil
    /// Reported in field 7 of the odo-report packet. 2 = J1939, matching Sandeep's 00FD sample.
    var odoCanMode: Int = 2

    /// GPS receiver simulation (CONNECTION panel -> Signal tab). `.locked` = the original behaviour.
    /// noFix/weak/auto put lock 0/2, few satellites and a WRONG nearby position (frozen / behind /
    /// scatter) into live AND stored packets - the "track jumps backward, then snaps back on re-lock"
    /// field issue. Mirrors SimConfig.Gps in the C# build.
    var gps = GpsSettings()
    /// Prefix for the odo-report packet.
    ///
    /// 00FD firmware sends `LO`, which is what Sandeep asked for and so is the default. BUT the ELD
    /// app only dispatches on `XO,` (BleClass.swift `case let v where v.hasPrefix("XO,")`) and its
    /// parser rejects anything whose first field is not "XO"
    /// (MatrackELD/Utils/OdoSource.swift: `first.uppercased() == "XO"`). Checked in both the current
    /// build and r5176. So an `LO` packet is correct firmware behaviour but the phone will drop it
    /// silently — switch this to `XO` when the point of the test is to see the app parse it.
    var odoReportPrefix: String = "LO"

    // MARK: Hard limits on operator-entered telemetry
    /// Ceilings for the TEST SETUP fields. Two reasons they exist. (1) MTPacket converts miles to a
    /// raw x10-km Int, so a non-finite or astronomically large value traps the packet builder — and the
    /// value is persisted, so the crash repeats on every launch. (2) These match the widths the app's
    /// own FMCSA output file allows, so the sim can never set a number the output silently rewrites.
    static let maxOdometerMiles: Double = 9_999_999
    static let maxEngineHours: Double = 99_999.9

    static func isValidOdometer(_ miles: Double) -> Bool {
        miles.isFinite && miles >= 0 && miles <= maxOdometerMiles
    }
    static func isValidEngineHours(_ hours: Double) -> Bool {
        hours.isFinite && hours >= 0 && hours <= maxEngineHours
    }
    /// F2 stored-dump repro: count + cadence. ~80 @ 0.5s reproduces Harshith's fast-dump disconnect; 1.0s is safe.
    var storedDumpCount: Int = 80
    var storedDumpCadenceSec: Double = 0.5

    // MARK: HOS cycle (for cycle-exhaustion/reset scenarios)
    var cycleDriveLimitHours: Double = 11
    var cycleShiftLimitHours: Double = 14
    var cycleWeeklyLimitHours: Double = 70

    // MARK: Identity (device info defaults live in DeviceInfo)
    var advertisedName: String = "ELD-MA"

    // MARK: ESP32 serial transport (new)
    enum Transport: String, Codable { case ble, esp32Serial }
    /// Which radio the sim uses: built-in CoreBluetooth, or the ESP32 over USB serial.
    var link: Transport = .ble
    /// tty path of the ESP32 (e.g. "/dev/cu.usbserial-0001"). Chosen in the UI.
    var serialPortName: String = ""
    /// Currently-applied ESP32 TX power in dBm (echoed by "#txpower ok").
    var txPowerDbm: Int = 9

    // Signal% (0–100) → TX power (dBm). Linear across the C3 step range, snapped by the firmware.
    //   100% → +9 (near/full) · 25% (POOR) → ~-6 · 0% → -12 (out of range).
    static func signalPctToDbm(_ pct: Double) -> Int {
        let dbm = -12 + (max(0, min(100, pct)) / 100.0) * 21.0    // -12..+9
        return Int((dbm / 3.0).rounded()) * 3                     // snap to 3-dBm grid
    }

    static let `default` = SimConfig()
}

// MARK: - Odometer sources (Sandeep, 13 Nov 2026)
//
// A real MT tracker can read the odometer from several places at once and picks one by a priority
// ladder. The customer case (00F6) shows the live LP odometer alternating between TWO counters about
// every 21 s — both rising with the truck, but from different bases. To reproduce that on a bench the
// simulator needs real sources, not one number: each slot keeps its own offset from the truck's
// odometer, so every source counts with the truck while reading differently.
//
// Slots are POSITIONAL: they map 1:1 onto the source fields of the odo-report packet, which the ELD
// app parses from index 9 onward (MatrackELD/Utils/OdoSource.swift). Order here must not change.
enum OdoSourceSlot: Int, CaseIterable, Codable, Identifiable {
    var id: Int { rawValue }
    case pgn65248 = 0        // J1939 PGN 65248 (SPN 245, by request every 10 s) - priority 1 (best)
    case pgn65217sa17 = 1    // J1939 PGN 65217 from SA 0x17 (broadcast)         - priority 2
    case pgn65217sa00 = 2    // J1939 PGN 65217 from SA 0x00 (broadcast)         - priority 3
    case virtualGps = 3      // J1939 Virtual (GPS/speed accumulator)            - overrides all

    /// Name the ELD app shows for this slot, copied from `OdoPacket.knownSourceNames` so the two
    /// sides cannot drift apart.
    var displayName: String {
        switch self {
        case .pgn65248:     return "Odo PGN65248"
        case .pgn65217sa17: return "Odo PGN65217 SA17"
        case .pgn65217sa00: return "Odo PGN65217 SA0"
        case .virtualGps:   return "Virtual (GPS)"
        }
    }

    /// The command value the firmware expects in `odosrc,<n>` — 1-based, matching the app's
    /// `OdoSourceEntry.commandValue`.
    var commandValue: Int { rawValue + 1 }
}

/// The source-selection ladder, as a pure function so both the app and the self-test exercise the
/// SAME code. The flip and the lock are the whole point of the requirement, and they used to live
/// inside the controller's tick where no headless test could reach them.
enum OdoLadder {
    /// Enabled slots in priority order. Virtual is last in the table but "overrides all" in the
    /// firmware's ladder, so it is pulled to the front when present.
    /// Per-slot offsets for the engine. One place, so the controller, the config seeding and the
    /// self-test cannot drift apart — the rows once read the bare odometer because the seeding and
    /// the test each built this dictionary themselves.
    static func offsets(_ sources: [OdoSourceConfig]) -> [Int: Double] {
        Dictionary(uniqueKeysWithValues: sources.enumerated().map { ($0.offset, $0.element.offsetMiles) })
    }

    static func activeSlots(_ sources: [OdoSourceConfig]) -> [Int] {
        var slots = OdoSourceSlot.allCases
            .filter { sources.indices.contains($0.rawValue) && sources[$0.rawValue].enabled }
            .map { $0.rawValue }
        if let v = slots.firstIndex(of: OdoSourceSlot.virtualGps.rawValue) {
            slots.insert(slots.remove(at: v), at: 0)
        }
        return slots
    }

    /// Which slot the live odometer reads from.
    ///
    /// Order matters: a LOCKED slot wins over the flip. That is exactly the 00FD behaviour under
    /// test — "once locked, whatever is the locked one" — so if this ever returns the flipping
    /// source while locked, the fix is not working.
    static func selected(sources: [OdoSourceConfig], flipEnabled: Bool,
                         lockedSlot: Int?, onSecond: Bool) -> Int? {
        let slots = activeSlots(sources)
        if let locked = lockedSlot, slots.contains(locked) { return locked }
        guard let first = slots.first else { return nil }
        guard flipEnabled, slots.count >= 2 else { return first }
        return onSecond ? slots[1] : first
    }

    /// What the source model should do with wire field 4 on this tick.
    ///
    /// Pulled out as a pure function because getting it wrong is invisible: clearing field 4
    /// unconditionally wipes any odometer fault the tester armed (ODOMETER STUCK, ODOMETER JUMP,
    /// the 1-in-5 variants) before a single packet carries it, and nothing on screen says so.
    enum Field4Action: Equatable {
        case leaveAlone          // some other fault owns the field, or nothing to do
        case write(slot: Int)    // this slot's reading goes on the wire
        case clearOurs           // we set it last tick and no longer should
    }

    static func field4Action(selected: Int?, sources: [OdoSourceConfig],
                             weOwnIt: Bool, userFaultPresent: Bool) -> Field4Action {
        // A fault the tester armed owns field 4 outright. Without this the source model either
        // DELETED it (stale ownership, offset-0 slot -> clearOurs) or OVERWROTE it every tick (a
        // locked slot with a non-zero offset -> write), and the armed control would sit there
        // looking active while the wire carried something else.
        if userFaultPresent { return .leaveAlone }
        let offset = selected.flatMap { sources.indices.contains($0) ? sources[$0].offsetMiles : nil } ?? 0
        guard let slot = selected, offset != 0 else { return weOwnIt ? .clearOurs : .leaveAlone }
        return .write(slot: slot)
    }

    /// The report is only emitted when there is more than one source to choose between
    /// ("odo packets will be visible only if multiple sources present").
    static func shouldReport(_ sources: [OdoSourceConfig]) -> Bool { activeSlots(sources).count >= 2 }
}

/// One configured odometer source.
struct OdoSourceConfig: Codable, Equatable {
    var enabled: Bool
    /// Miles this source reads ABOVE the truck's odometer. An offset rather than an absolute start
    /// because the customer evidence is explicit that both counters rise with the truck ("within an
    /// episode it rises at the same rate as the real odometer"); a fixed start would stop counting
    /// the moment the operator edited the odometer in TEST SETUP.
    var offsetMiles: Double
}

/// Bench launch arguments (`backlog=300@0.25`, `dump=300@0.5`, `signal=25`). Parsing lives here, apart
/// from the view, so a malformed argument is caught by the self-test rather than at 2am on a bench.
/// Mirrors BenchArgs in the C# build.
enum BenchArgs {
    /// "300@0.25" -> (300, 0.25). nil for anything that is not a positive count AND a positive cadence.
    static func countAtCadence(_ spec: Substring) -> (count: Int, cadenceSec: Double)? {
        let parts = spec.split(separator: "@")
        guard parts.count == 2, let n = Int(parts[0]), let cad = Double(parts[1]), n > 0, cad > 0 else { return nil }
        return (n, cad)
    }

    /// `signal=` is a percentage: anything outside 0...100 is clamped, a missing or bad value is FULL.
    static func signalPct(_ raw: String?) -> Double {
        guard let raw, let v = Double(raw) else { return 100 }
        return min(100, max(0, v))
    }
}

/// When a real tracker stops streaming for want of the app's $wdg keepalive.
/// Pure so both builds can check the same rule. Mirrors LinkRules in the C# build.
enum LinkRules {
    static let watchdogTimeoutSec: Double = 90   // app sends $wdg every ~20 s; 90 s never trips in normal use

    /// The link being DOWN (out of range) is not a missing watchdog: the app is still sending one,
    /// nothing is reaching us. Counting it stopped the stream the moment the truck came back.
    static func watchdogExpired(streaming: Bool, linkDown: Bool, secondsSinceWatchdog: Double) -> Bool {
        streaming && !linkDown && secondsSinceWatchdog > watchdogTimeoutSec
    }

    /// Ack-gated cadence holds the next packet until the app's $ACK - but a LOST ack must not stall the
    /// stream for ever, or a dropped frame deadlocks the replay. After 3 intervals, go anyway.
    static func ackReady(ackGated: Bool, awaitingAck: Bool, secondsSinceAck: Double, packetIntervalSec: Double) -> Bool {
        !ackGated || !awaitingAck || secondsSinceAck > packetIntervalSec * 3
    }

    /// Whether live telemetry may go out. A stored dump owns the stream while it runs: a live packet
    /// mixed into a replay is read by the app as part of the backlog, at the wrong time.
    static func liveSendAllowed(streaming: Bool, linkDown: Bool, dumpRunning: Bool) -> Bool {
        streaming && !linkDown && !dumpRunning
    }
}
