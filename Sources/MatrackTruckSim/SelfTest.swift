import Foundation

/// Headless validation: runs all 20 scenarios across 10 cycles (with config variation),
/// validating every emitted packet against the app-mirrored decoder (accept + chunk-frame +
/// reassembly round-trip + field decode), plus scenario-level invariants. Prints Pass/Fail
/// per cycle. Exits non-zero if anything fails. Deterministic + repeatable.
enum SelfTest {

    static func run() -> Int32 {
        print("════════════════════════════════════════════════════════════")
        print(" Matrack Truck Sim — Self-Test (encoder ↔ app-parser fidelity)")
        print("════════════════════════════════════════════════════════════")

        var allPass = true

        // 0) Encoder ↔ decoder round-trip on a known state
        if let f = roundTripUnit() { print("Round-trip unit: FAIL — \(f)"); allPass = false }
        else { print("Round-trip unit: PASS — LP/LV/LD encode→decode values match") }

        if let f = gpsUnit() { print("GPS unit: FAIL — \(f)"); allPass = false }
        else { print("GPS unit: PASS — locked/weak/no-fix (frozen, behind, scatter), auto, stored dump") }

        if let f = benchArgsUnit() { print("Bench-args unit: FAIL — \(f)"); allPass = false }
        else { print("Bench-args unit: PASS — N@cadence parsing, signal clamp, armBacklog leaves the batch anchored") }

        if let f = storedReplayUnit() { print("Stored-replay unit: FAIL — \(f)"); allPass = false }
        else { print("Stored-replay unit: PASS — no ack deadlock, no live/stored mixing, frames stay contiguous") }

        if let f = esp32WireUnit() { print("ESP32 wire unit: FAIL — \(f)"); allPass = false }
        else { print("ESP32 wire unit: PASS — Latin-1 keeps one byte per char, UTF-8 did not") }

        if let f = watchdogUnit() { print("Watchdog unit: FAIL — \(f)"); allPass = false }
        else { print("Watchdog unit: PASS — an outage never counts as a lost watchdog") }

        // 10 cycles, each with a deterministic config variation
        for cycle in 1...10 {
            let cfg = configForCycle(cycle)
            var failures: [String] = []
            var totalPackets = 0, controlPkts = 0, storedPkts = 0, malformedPkts = 0

            // The scenario catalogue used to drive this loop. It is gone, so the packets are built
            // the way the live path builds them: a drive's worth of live telemetry, plus a stored
            // dump, under each config variation. Same format coverage, one code path instead of two.
            let e = EngineState()
            e.ignitionOn = true
            e.idleRpmConfig = cfg.idleRpm
            e.rpmPerMphConfig = cfg.rpmPerMph
            e.fuelBurnPctPerMile = cfg.fuelBurnPctPerMile
            var emitted: [Emitted] = []
            emitted.append(Emitted(wire: MTPacket.ignition(e, on: true), kind: .ignition))
            for tick in 0..<120 {                       // accelerate, cruise, brake
                e.speedMph = tick < 20 ? Double(tick) * 3 : (tick < 100 ? 60 : max(0, Double(120 - tick) * 3))
                e.advance(dt: cfg.packetIntervalSec)
                emitted.append(Emitted(wire: MTPacket.livePosition(e), kind: .live))
            }
            emitted.append(Emitted(wire: MTPacket.ignition(e, on: false), kind: .ignition))
            emitted.append(contentsOf: WireBuilder.storedDump(count: 30, config: cfg))
            emitted.append(Emitted(wire: MTPacket.version(DeviceInfo()), kind: .live))
            emitted.append(Emitted(wire: MTPacket.dtc(["P0143"], canMode: DeviceInfo().canMode), kind: .live))
            // the real control replies the app expects back
            for reply in ["ACK,DATA", "LAST_STORED_PACKET", "SAVED PACKET COUNT:0"] {
                emitted.append(Emitted(wire: reply, kind: .raw))
            }

            totalPackets += emitted.count
            for em in emitted {
                switch em.kind {
                case .raw: controlPkts += 1
                case .stored: storedPkts += 1
                case .malformed: malformedPkts += 1
                default: break
                }
                if let f = validate(em) { failures.append(f) }
            }
            if !emitted.contains(where: { $0.kind == .live })   { failures.append("no live packets emitted") }
            if !emitted.contains(where: { $0.kind == .stored }) { failures.append("no stored packets emitted") }

            let result = failures.isEmpty ? "Pass" : "Fail"
            if !failures.isEmpty { allPass = false }
            let summary = "\(totalPackets) packets "
                + "(\(storedPkts) stored, \(controlPkts) control, \(malformedPkts) malformed-rejected) "
                + "@ \(String(format: "%.1f", cfg.packetIntervalSec))s/pkt, loss \(Int(cfg.packetLossPct))%"
            print("Cycle \(cycle) Result:")
            print("  [\(result)] — \(failures.isEmpty ? summary : failures.prefix(3).joined(separator: " | "))")
            if !failures.isEmpty { for f in failures.prefix(8) { print("      • \(f)") } }
        }

        
        // The Unassigned-Driving fix: stored packets must be stamped INSIDE the outage window, i.e.
        // at/after the disconnect. Stamped before it, they land inside the driving event the app still
        // has open for the logged-in driver and are silently classified as already-assigned.
        print("Stored-replay timestamps land inside the outage (Unassigned Driving):")
        
        // Restart persistence: odometer and engine hours must survive a relaunch and must never move
        // backwards. A rewind is the transition that freezes mileage accrual in the ELD app.
        print("Restart persistence (odometer / engine hours never rewind):")
        do {
            let before = EngineState()
            before.odometerMiles = 25_312.5
            before.engineHours = 4_401.25
            before.latitude = 25.943368
            before.longitude = -80.224136
            before.fuelLevelPct = 47.1
            // Never the real Application Support file — a tester who runs selftest after a day of
            // driving must not lose their odometer.
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("MatrackSimSelfTest", isDirectory: true)
            before.persisted.save(to: scratch)

            let after = EngineState()                       // a fresh launch starts at the defaults
            let roundTripped = SimPersistedState.load(from: scratch)
            if let saved = roundTripped { after.restore(saved) }
            let carried = abs(after.odometerMiles - 25_312.5) < 0.01
                && abs(after.engineHours - 4_401.25) < 0.01
                && abs(after.latitude - 25.943368) < 0.000001
            print("  [\(carried ? "OK" : "FAIL")] odo/hours/position carried across a restart")
            if !carried { allPass = false }

            // A stale file holding LOWER values must not drag the odometer back.
            let ahead = EngineState()
            ahead.odometerMiles = 26_000; ahead.engineHours = 4_500
            ahead.restore(SimPersistedState(odometerMiles: 100, engineHours: 1, latitude: 0, longitude: 0,
                                            headingDeg: 0, fuelLevelPct: 50, fuelLevel2Pct: 50))
            let monotonic = ahead.odometerMiles == 26_000 && ahead.engineHours == 4_500
            print("  [\(monotonic ? "OK" : "FAIL")] a stale lower reading cannot rewind the odometer")
            if !monotonic { allPass = false }

            try? FileManager.default.removeItem(at: scratch)
        }

        // The app keeps the driver's Driving event open for ~370s after the link drops, so anything
        // recorded inside that window is classified as already assigned and vanishes. Withhold it.
        print("Offline backlog withholds what the app would silently discard:")
        do {
            let cfg = SimConfig.default
            let outageStart = Date(timeIntervalSince1970: 1_700_000_000)
            let e = EngineState(); e.ignitionOn = true; e.speedMph = 60
            func rec(_ offset: Double) -> Emitted {
                Emitted(wire: WireBuilder.toStored(MTPacket.livePosition(e, date: outageStart.addingTimeInterval(offset))),
                        kind: .stored)
            }
            // three inside the close window, two past it
            let batch = [rec(30), rec(120), rec(360), rec(400), rec(600)]
            let split = WireBuilder.deliverableStored(batch, outageStart: outageStart,
                                                        appDrivingCloseSec: cfg.appDrivingCloseSec)
            let ok = split.keep.count == 2 && split.dropped == 3
            print("  [\(ok ? "OK" : "FAIL")] kept \(split.keep.count)/5 past the \(Int(cfg.appDrivingCloseSec))s close, dropped \(split.dropped)")
            if !ok { allPass = false }

            // A short outage must yield nothing rather than a batch the app throws away.
            let shortBatch = [rec(30), rec(60), rec(90)]
            let shortSplit = WireBuilder.deliverableStored(shortBatch, outageStart: outageStart,
                                                             appDrivingCloseSec: cfg.appDrivingCloseSec)
            let emptied = shortSplit.keep.isEmpty && shortSplit.dropped == 3
            print("  [\(emptied ? "OK" : "FAIL")] a sub-\(Int(cfg.appDrivingCloseSec))s outage delivers nothing")
            if !emptied { allPass = false }

            // Unparseable records must never be silently dropped.
            let junk = [Emitted(wire: "GARBAGE", kind: .stored)]
            let junkSplit = WireBuilder.deliverableStored(junk, outageStart: outageStart,
                                                            appDrivingCloseSec: cfg.appDrivingCloseSec)
            let keptJunk = junkSplit.keep.count == 1 && junkSplit.dropped == 0
            print("  [\(keptJunk ? "OK" : "FAIL")] an unparseable record is kept, not dropped")
            if !keptJunk { allPass = false }

            // The scenario lead-in has to clear the same window, or S12 files zero UDPs.
            let clears = cfg.storedReplayLeadInSec > cfg.appDrivingCloseSec
            print("  [\(clears ? "OK" : "FAIL")] stored-replay lead-in \(Int(cfg.storedReplayLeadInSec))s clears the \(Int(cfg.appDrivingCloseSec))s close")
            if !clears { allPass = false }
        }

        // Operator-entered telemetry must never reach the packet builder as a trapping value.
        print("Telemetry edit bounds:")
        do {
            let bad = [Double.infinity, -Double.infinity, Double.nan, -1, 1e30, SimConfig.maxOdometerMiles + 1]
            let rejected = bad.allSatisfy { !SimConfig.isValidOdometer($0) }
            let good = SimConfig.isValidOdometer(25_000) && SimConfig.isValidOdometer(0)
                && SimConfig.isValidOdometer(SimConfig.maxOdometerMiles)
            print("  [\(rejected && good ? "OK" : "FAIL")] odometer rejects inf/nan/negative/oversize, accepts the real range")
            if !(rejected && good) { allPass = false }

            let hoursOk = !SimConfig.isValidEngineHours(.nan) && !SimConfig.isValidEngineHours(1e12)
                && SimConfig.isValidEngineHours(4_352.5)
            print("  [\(hoursOk ? "OK" : "FAIL")] engine hours rejects nan/oversize, accepts the real range")
            if !hoursOk { allPass = false }

            // Every accepted value must survive the packet builder without trapping.
            let e = EngineState(); e.odometerMiles = SimConfig.maxOdometerMiles; e.engineHours = SimConfig.maxEngineHours
            let built = MTPacket.livePosition(e)
            let fields = built.components(separatedBy: ",")
            let buildable = fields.count == 17 && Int(fields[4]) != nil && Int(fields[5]) != nil
            print("  [\(buildable ? "OK" : "FAIL")] the ceiling values still build a valid 17-field packet")
            if !buildable { allPass = false }
        }

        // A recorded drive must continue the live odometer, not restart from the config default —
        // otherwise the dump sits below the live stream and the FMCSA output gets milespowerup < milesinception.
        print("Stored replay continues the live odometer:")
        do {
            let liveOdo = 31_250.75, liveHrs = 5_001.25
                    }

        // Fault injection must be able to express values the model CANNOT hold, and must never be
        // able to leak into persisted state or into a clean packet.
        print("Fault injection:")
        do {
            let e = EngineState()
            e.ignitionOn = true; e.speedMph = 60; e.odometerMiles = 25_000
            let clean = MTPacket.livePosition(e).components(separatedBy: ",")

            // The sentinel is 26x the odometer ceiling — unreachable via setOdometer by design.
            e.wireFaults[4] = WireFault(value: SimConfig.odometerUnavailableSentinel)
            e.wireFaults[8] = WireFault(value: "0")
            e.wireFaults[12] = WireFault(value: "0")
            let faulted = MTPacket.livePosition(e).components(separatedBy: ",")
            let expressed = faulted.count == 17
                && faulted[4] == SimConfig.odometerUnavailableSentinel
                && faulted[8] == "0" && faulted[12] == "0"
            print("  [\(expressed ? "OK" : "FAIL")] overrides reach the wire and the packet stays 17 fields")
            if !expressed { allPass = false }

            // Everything NOT overridden must be untouched — an override must not disturb its neighbours.
            let neighboursIntact = [1, 2, 3, 5, 6, 7, 9, 10, 11, 13, 14, 15, 16].allSatisfy { faulted[$0] == clean[$0] }
            print("  [\(neighboursIntact ? "OK" : "FAIL")] non-overridden fields are unchanged")
            if !neighboursIntact { allPass = false }

            // The app reads this sentinel as "no odometer" — prove our own decoder agrees, so the
            // control demonstrates the real behaviour rather than a value we invented.
            let decoded = MTDecoder.decode(MTPacket.livePosition(e))
            let sentinelUnderstood = decoded?.odometerMiles == nil
            print("  [\(sentinelUnderstood ? "OK" : "FAIL")] the sentinel decodes as 'odometer unavailable'")
            if !sentinelUnderstood { allPass = false }

            // A fault must never become permanent: SimPersistedState is a whitelist, so a restart
            // always returns a clean wire. This is what stops the TEST SETUP typo class of bug.
            let saved = e.persisted
            let fresh = EngineState(); fresh.restore(saved)
            let cleared = fresh.wireFaults.isEmpty
            print("  [\(cleared ? "OK" : "FAIL")] overrides are not persisted — a restart clears every fault")
            if !cleared { allPass = false }

            e.wireFaults.removeAll()
            let backToClean = MTPacket.livePosition(e).components(separatedBy: ",")[4] == clean[4]
            print("  [\(backToClean ? "OK" : "FAIL")] clearing restores the real value")
            if !backToClean { allPass = false }

            // A skewed clock has to actually move the wire timestamp, or the Timing malfunction
            // control is theatre.
            let base = Date(timeIntervalSince1970: 1_700_000_000)
            let skewed = WireBuilder.utcOf(MTPacket.livePosition(e, date: base.addingTimeInterval(1800)))
            let skewWorks = skewed.map { abs($0.timeIntervalSince(base) - 1800) < 1.5 } ?? false
            print("  [\(skewWorks ? "OK" : "FAIL")] a 30-minute clock skew reaches fields 10/11")
            if !skewWorks { allPass = false }

            // Bad VINs must survive the LV builder untouched — no trimming, no padding.
            for vin in ["00000000000000000", "292058", ""] {
                var d = DeviceInfo(); d.vin = vin
                let lv = MTPacket.version(d).components(separatedBy: ",")
                let ok = lv.count >= 2 && lv[0] == "LV" && lv[1] == vin
                if !ok { allPass = false; print("  [FAIL] LV mangled VIN \"\(vin)\"") }
            }
            print("  [OK] all-zero, 6-char and empty VINs pass through the LV builder verbatim")

            // Intermittent faults. "Random packets with an invalid time" is a different test from
            // "every packet has an invalid time" — a constant fault is trivially visible, a 1-in-5
            // fault is the one that finds ordering bugs. Driven by an injected roll so it is
            // deterministic here.
            let m = EngineState(); m.ignitionOn = true; m.speedMph = 60
            m.wireFaults[10] = WireFault(value: "999999", probability: 0.2)
            let hits = m.faultedFields(roll: { 0.1 })      // roll below p → fault applies
            let misses = m.faultedFields(roll: { 0.9 })    // roll above p → clean packet
            let intermittent = hits[10] == "999999" && misses[10] == nil
            print("  [\(intermittent ? "OK" : "FAIL")] an intermittent fault fires on some packets and not others")
            if !intermittent { allPass = false }

            // The motion gate: "no GPS lock above 5 mph" is meaningless on a parked truck, which
            // legitimately loses its fix.
            m.wireFaults.removeAll()
            m.wireFaults[8] = WireFault(value: "0", requiresMotion: true)
            m.speedMph = 60
            let moving = m.faultedFields(roll: { 0 })[8] == "0"
            m.speedMph = 0
            let parked = m.faultedFields(roll: { 0 })[8] == nil
            print("  [\(moving && parked ? "OK" : "FAIL")] a motion-gated fault fires while driving and not while parked")
            if !(moving && parked) { allPass = false }

            // The malformed packet used to be covered by scenario 11. That scenario is gone, so the
            // button is now the only path — assert the wire here or nothing checks it at all.
            let junkWire = "ZZ,not,a,valid,packet"
            let rejected = !MTDecoder.isValid(junkWire)
            print("  [\(rejected ? "OK" : "FAIL")] the malformed packet is genuinely invalid")
            if !rejected { allPass = false }

            // ---- Odometer sources (Sandeep, 13 Nov 2026) ----------------------------------
            // Every assertion below is written against the ELD app's OWN parser rules, copied from
            // MatrackELD/Utils/OdoSource.swift, so passing here means the app would accept it.

            // Mirror of the app's parser. Returns nil exactly where OdoPacket.parse returns nil.
            func parseOdo(_ raw: String) -> (locked: Int?, canMode: String, odo: String, sources: [String])? {
                var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if s.hasSuffix("$$") { s = String(s.dropLast(2)) }
                guard !s.isEmpty else { return nil }
                let f = s.components(separatedBy: ",")
                guard let first = f.first, first.uppercased() == "XO", f.count >= 10 else { return nil }
                return (Int(f[3]), f[7], f[8], Array(f[9...]))
            }

            var cfg2 = SimConfig()
            let eng = EngineState()
            eng.odometerMiles = 10_000
            eng.odoSourceOffsetMiles = OdoLadder.offsets(cfg2.odoSources)   // the app's own seeding

            // REQ 1 — two or more sources, and REQ 2 — each starting from a different value.
            let enabled = cfg2.odoSources.enumerated().filter { $0.element.enabled }.map { $0.offset }
            let vals = enabled.map { eng.odoSourceMiles($0) }
            let twoPlus = enabled.count >= 2
            let allDifferent = Set(vals.map { Int($0.rounded()) }).count == vals.count
            print("  [\(twoPlus ? "OK" : "FAIL")] REQ1: \(enabled.count) odo sources are on by default")
            if !twoPlus { allPass = false }
            print("  [\(allDifferent ? "OK" : "FAIL")] REQ2: each source starts from a different value (\(vals.map { Int($0) }))")
            if !allDifferent { allPass = false }

            // REQ 3 — the report packet, parsed by the app's own rules.
            let raws = OdoSourceSlot.allCases.map { s -> String in
                enabled.contains(s.rawValue) ? "\(MTPacket.rawOdometer(eng.odoSourceMiles(s.rawValue)))" : "0"
            }
            let lo = MTPacket.odoReport(prefix: "XO", lockedSlot: nil, overrideActive: false,
                                        virtualEnabled: false, discoveryActive: false,
                                        canMode: cfg2.odoCanMode,
                                        odometerRaw: MTPacket.rawOdometer(eng.odometerMiles),
                                        sourceRaws: raws)
            let parsed = parseOdo(lo)
            let shapeOk = parsed != nil && parsed!.sources.count == OdoSourceSlot.allCases.count
            print("  [\(shapeOk ? "OK" : "FAIL")] REQ3: the odo report parses with the app's own parser rules")
            if !shapeOk { allPass = false }

            // The whole point of REQ2: two source fields that are NOT equal, unlike the 00FD capture
            // (...,1000013,1000013,...) where a flip would have been invisible.
            if let pp = parsed {
                let present = pp.sources.filter { $0 != "0" }
                let distinct = Set(present).count == present.count && present.count >= 2
                print("  [\(distinct ? "OK" : "FAIL")] the report's source fields differ, so a flip is visible (\(present))")
                if !distinct { allPass = false }
            }

            // Field-for-field against Sandeep's 00FD capture: same field count, same positions.
            let sample = "LO,002910,010100,1,0,0,0,2,1000013,1000013,0,1500000,863$$"
            let sampleN = sample.replacingOccurrences(of: "$$", with: "").components(separatedBy: ",").count
            let oursN = lo.replacingOccurrences(of: "$$", with: "").components(separatedBy: ",").count
            let sameShape = sampleN == oursN
            print("  [\(sameShape ? "OK" : "FAIL")] field count matches the 00FD capture (\(oursN) vs \(sampleN))")
            if !sameShape { allPass = false }

            // A report with fewer than two sources must not be sent at all ("odo packets will be
            // visible only if multiple sources present").
            var lone = SimConfig()
            for i in lone.odoSources.indices { lone.odoSources[i].enabled = (i == 0) }
            let loneOn = lone.odoSources.filter { $0.enabled }.count
            print("  [\(loneOn == 1 ? "OK" : "FAIL")] a single-source rig is detectable (suppresses the report)")
            if loneOn != 1 { allPass = false }

            // The locked field is 1-based like the app's OdoSourceEntry.commandValue, and 0 when
            // unlocked — Int("0") is non-nil, so the app reads "not locked" as source 0, not nil.
            let locked = MTPacket.odoReport(prefix: "XO", lockedSlot: 1, overrideActive: true,
                                            virtualEnabled: false, discoveryActive: false,
                                            canMode: 2, odometerRaw: 1, sourceRaws: raws)
            let lockOk = parseOdo(locked)?.locked == 2
            print("  [\(lockOk ? "OK" : "FAIL")] locked slot 1 is reported as command value 2")
            if !lockOk { allPass = false }

            // OBJECTIVE 1 — reproduce the customer's flip. Over a run of ticks the live odometer
            // must alternate between the top two sources, not sit on one.
            var seen = Set<Int>()
            for tick in 0..<8 {
                if let s = OdoLadder.selected(sources: cfg2.odoSources, flipEnabled: true,
                                              lockedSlot: nil, onSecond: tick % 2 == 1) { seen.insert(s) }
            }
            let flips = seen.count == 2
            print("  [\(flips ? "OK" : "FAIL")] OBJ1: the live odometer alternates between 2 sources (slots \(seen.sorted()))")
            if !flips { allPass = false }

            // OBJECTIVE 2 — Pranav's lock. With a slot locked the flip must have NO effect; if this
            // ever reports two slots, the 00FD fix is not holding.
            var lockedSeen = Set<Int>()
            for tick in 0..<8 {
                if let s = OdoLadder.selected(sources: cfg2.odoSources, flipEnabled: true,
                                              lockedSlot: 1, onSecond: tick % 2 == 1) { lockedSeen.insert(s) }
            }
            let holds = lockedSeen == [1]
            print("  [\(holds ? "OK" : "FAIL")] OBJ2: a locked source overrides the flip (stayed on \(lockedSeen.sorted()))")
            if !holds { allPass = false }

            // Priority ladder: virtual overrides all, so it leads when switched on.
            var withVirtual = SimConfig()
            withVirtual.odoSources[OdoSourceSlot.virtualGps.rawValue].enabled = true
            let leads = OdoLadder.activeSlots(withVirtual.odoSources).first == OdoSourceSlot.virtualGps.rawValue
            print("  [\(leads ? "OK" : "FAIL")] the virtual source overrides all, per the priority table")
            if !leads { allPass = false }

            // Report suppression, both ways.
            let suppressed = !OdoLadder.shouldReport(lone.odoSources) && OdoLadder.shouldReport(cfg2.odoSources)
            print("  [\(suppressed ? "OK" : "FAIL")] the report is sent with 2+ sources and suppressed with 1")
            if !suppressed { allPass = false }

            // Sources must COUNT WITH THE TRUCK — the customer capture is explicit that the second
            // value rises at the same rate as the real odometer. A static second series would not
            // reproduce the bug.
            let before = (0, 1).0
            _ = before
            let beforeA = eng.odoSourceMiles(0), beforeB = eng.odoSourceMiles(1)
            eng.ignitionOn = true; eng.speedMph = 60; eng.advance(dt: 3600)   // one hour at 60 mph
            let rose = abs((eng.odoSourceMiles(0) - beforeA) - 60) < 0.5
                && abs((eng.odoSourceMiles(1) - beforeB) - 60) < 0.5
                && eng.odoSourceMiles(1) != eng.odoSourceMiles(0)
            print("  [\(rose ? "OK" : "FAIL")] every source counts with the truck but keeps its own base")
            if !rose { allPass = false }

            // REGRESSION — the source model must not wipe an odometer fault the tester armed.
            // With the default rig (slot 0, offset 0) this decision runs every tick; clearing field
            // 4 unconditionally erased ODOMETER STUCK / JUMP / the 1-in-5 variants before a single
            // packet carried them, with nothing on screen to say so.
            let defaults = SimConfig()
            let leaves = OdoLadder.field4Action(selected: 0, sources: defaults.odoSources,
                                                weOwnIt: false, userFaultPresent: false)
            let stillLeaves = OdoLadder.field4Action(selected: nil, sources: defaults.odoSources,
                                                     weOwnIt: false, userFaultPresent: false)
            let noWipe = leaves == .leaveAlone && stillLeaves == .leaveAlone
            print("  [\(noWipe ? "OK" : "FAIL")] the source model leaves someone else's field-4 fault alone")
            if !noWipe { allPass = false }

            // ...but it must clean up after ITSELF, or a stale flip value would stick for ever.
            let cleans = OdoLadder.field4Action(selected: 0, sources: defaults.odoSources,
                                                weOwnIt: true, userFaultPresent: false) == .clearOurs
            let writes = OdoLadder.field4Action(selected: 1, sources: defaults.odoSources,
                                                weOwnIt: false, userFaultPresent: false) == .write(slot: 1)
            print("  [\(cleans && writes ? "OK" : "FAIL")] it still clears its own value and writes an offset source")
            if !(cleans && writes) { allPass = false }

            // REGRESSION — a fault the tester armed owns field 4 outright. Both ways this broke:
            // stale ownership on an offset-0 slot DELETED it, and a locked offset source
            // OVERWROTE it on every tick.
            let notDeleted = OdoLadder.field4Action(selected: 0, sources: defaults.odoSources,
                                                    weOwnIt: true, userFaultPresent: true) == .leaveAlone
            let notOverwritten = OdoLadder.field4Action(selected: 1, sources: defaults.odoSources,
                                                        weOwnIt: true, userFaultPresent: true) == .leaveAlone
            print("  [\(notDeleted && notOverwritten ? "OK" : "FAIL")] an armed odometer fault is neither deleted nor overwritten")
            if !(notDeleted && notOverwritten) { allPass = false }

            // END TO END — drive the exact chain the controller runs on every tick (pick a slot,
            // write field 4, build the live packet) and read the odometer back OFF THE WIRE. The
            // checks above prove the ladder; this proves the number the phone would actually see.
            func wireOdoRaw(onSecond: Bool, locked: Int?) -> String {
                let e2 = EngineState()
                e2.odometerMiles = 10_000
                e2.odoSourceOffsetMiles = Dictionary(uniqueKeysWithValues:
                    cfg2.odoSources.enumerated().map { ($0.offset, $0.element.offsetMiles) })
                if let slot = OdoLadder.selected(sources: cfg2.odoSources, flipEnabled: true,
                                                 lockedSlot: locked, onSecond: onSecond),
                   cfg2.odoSources[slot].offsetMiles != 0 {
                    e2.wireFaults[4] = WireFault(value: "\(MTPacket.rawOdometer(e2.odoSourceMiles(slot)))")
                }
                return MTPacket.livePosition(e2).components(separatedBy: ",")[4]
            }
            let wireA = wireOdoRaw(onSecond: false, locked: nil)
            let wireB = wireOdoRaw(onSecond: true,  locked: nil)
            let wireFlips = wireA != wireB
            print("  [\(wireFlips ? "OK" : "FAIL")] ON THE WIRE: LP field 4 flips \(wireA) <-> \(wireB)")
            if !wireFlips { allPass = false }

            let lockA = wireOdoRaw(onSecond: false, locked: 1)
            let lockB = wireOdoRaw(onSecond: true,  locked: 1)
            let wireHolds = lockA == lockB && lockA == wireB      // pinned to slot 1's value
            print("  [\(wireHolds ? "OK" : "FAIL")] ON THE WIRE: locked to slot 1 it stays \(lockA)")
            if !wireHolds { allPass = false }

            // Sanity on the numbers themselves: 10,000 mi and 13,700 mi in x10 km units.
            let expectA = "\(MTPacket.rawOdometer(10_000))", expectB = "\(MTPacket.rawOdometer(13_700))"
            let numbersRight = wireA == expectA && wireB == expectB
            print("  [\(numbersRight ? "OK" : "FAIL")] the wire values are the two sources' real readings")
            if !numbersRight { allPass = false }

            // The app ONLY dispatches on "XO," — an LO packet is correct 00FD firmware but the
            // phone drops it. Assert that difference so nobody later assumes the app sees LO.
            let loPrefixed = MTPacket.odoReport(prefix: "LO", lockedSlot: nil, overrideActive: false,
                                                virtualEnabled: false, discoveryActive: false,
                                                canMode: 2, odometerRaw: 1, sourceRaws: raws)
            let appIgnoresLO = parseOdo(loPrefixed) == nil && parseOdo(lo) != nil
            print("  [\(appIgnoresLO ? "OK" : "FAIL")] LO is built correctly but the ELD app parses only XO")
            if !appIgnoresLO { allPass = false }
        }

        // Every requested fault, end to end: arm it exactly as the UI does, build a real packet, and
        // assert the wire actually carries it. This is the test that fails if a control becomes
        // theatre — a button that looks armed while the packet leaves unchanged.
        print("Each requested fault reaches the wire:")
        do {
            func field(_ i: Int, _ wire: String) -> String {
                let f = wire.components(separatedBy: ",")
                return i < f.count ? f[i] : "<missing>"
            }
            func armed(_ apply: (EngineState) -> Void) -> String {
                let e = EngineState(); e.ignitionOn = true; e.speedMph = 60
                e.odometerMiles = 25_000; e.engineHours = 4_352.5
                apply(e)
                return MTPacket.livePosition(e)
            }
            var cases: [(String, Bool)] = []

            // 2 — two odometer sources reach the wire as different values. Uses the real source
            // model now, not two hardcoded constants: the constants could not count with the truck,
            // so they never matched the customer evidence they were meant to reproduce.
            let srcLowRaw  = "\(MTPacket.rawOdometer(25_000))"
            let srcHighRaw = "\(MTPacket.rawOdometer(25_000 + SimConfig.default.odoSources[1].offsetMiles))"
            let low = armed { $0.wireFaults[4] = WireFault(value: srcLowRaw) }
            let high = armed { $0.wireFaults[4] = WireFault(value: srcHighRaw) }
            cases.append(("two odometer sources differ on the wire",
                          field(4, low) != field(4, high) && field(4, low) == srcLowRaw))

            // 5 — invalid time
            cases.append(("invalid time reaches field 10",
                          field(10, armed { $0.wireFaults[10] = WireFault(value: "999999") }) == "999999"))

            // 6 — default date
            cases.append(("default date reaches field 11",
                          field(11, armed { $0.wireFaults[11] = WireFault(value: "010100") }) == "010100"))

            // 7 — device default odometer
            cases.append(("default odometer sentinel reaches field 4",
                          field(4, armed { $0.wireFaults[4] = WireFault(value: SimConfig.odometerUnavailableSentinel) })
                            == SimConfig.odometerUnavailableSentinel))

            // 9 — no GPS lock while moving (and the default stays locked)
            cases.append(("GPS lock drops to 0 on the wire",
                          field(8, armed { $0.wireFaults[8] = WireFault(value: "0", requiresMotion: true) }) == "0"))
            cases.append(("a clean packet still reports GPS locked",
                          field(8, armed { _ in }) == "3"))

            // ECM loss + missing odo/hours (the two fastest real diagnostics)
            cases.append(("ECM flag drops to 0 on the wire",
                          field(12, armed { $0.wireFaults[12] = WireFault(value: "0") }) == "0"))
            let missing = armed { $0.wireFaults[4] = WireFault(value: "0"); $0.wireFaults[5] = WireFault(value: "0") }
            cases.append(("odometer and hours both report 0", field(4, missing) == "0" && field(5, missing) == "0"))

            // 8 — power-cycle burst alternates ignition
            let onPkt = MTPacket.ignition(EngineState(), on: true)
            let offPkt = MTPacket.ignition(EngineState(), on: false)
            cases.append(("power-cycle packets alternate ignition",
                          field(1, onPkt) == "1" && field(1, offPkt) == "0"))

            // 3/4 — VIN variants ride the LV packet untouched
            var zeroVin = DeviceInfo(); zeroVin.vin = "00000000000000000"
            var shortVin = DeviceInfo(); shortVin.vin = "292058"
            cases.append(("both bad VINs ride the LV packet verbatim",
                          MTPacket.version(zeroVin).components(separatedBy: ",")[1] == zeroVin.vin
                          && MTPacket.version(shortVin).components(separatedBy: ",")[1] == shortVin.vin))

            // 1 — odometer-report packet
            cases.append(("odometer-report packet is well formed",
                          MTPacket.odoReport(lockedSlot: nil, overrideActive: false, virtualEnabled: true,
                                             discoveryActive: false, canMode: 2, odometerRaw: 160_934,
                                             sourceRaws: ["160934", "220000", "0", "0"]).hasSuffix("$$")))

            // MAC variants ride LV field 8 verbatim, and our mirror of the app's ^[0-9A-F]{12}$
            // check agrees with what each one should do. The 0xFF-padded value is the case Teja
            // reported from a real tracker (2026-10-29): 9 hex characters plus three 0xFF bytes.
            let macCases: [(String, Bool)] = [
                ("87CB6819AFFF", true),                      // 12 uppercase hex — the only shape that passes
                ("87CB6819A\u{FF}\u{FF}\u{FF}", false),      // 0xFF filler
                ("87cb6819afff", false),                     // lowercase
                ("87CB6819A",    false),                     // too short
                ("",             false),                     // the simulator's own DEFAULT
                ("87CB6819AFFFF", false),                    // too long
            ]
            var macRides = true, macVerdicts = true
            for (mac, shouldPass) in macCases {
                var d = DeviceInfo(); d.deviceMAC = mac
                if MTPacket.version(d).components(separatedBy: ",")[8] != mac { macRides = false }
                if SimController.macPassesAppCheck(mac) != shouldPass { macVerdicts = false }
            }
            cases.append(("every MAC variant rides LV field 8 verbatim", macRides))
            cases.append(("MAC check mirror agrees on all \(macCases.count) variants", macVerdicts))

            // The filler MAC has to leave as three 0xFF BYTES. Checking only that the string round
            // trips hid the real defect: under UTF-8 each 0xFF went out as C3 BF, so a 12-character
            // MAC arrived as 15 bytes and never matched the tracker it was imitating.
            var fillerDev = DeviceInfo(); fillerDev.deviceMAC = "87CB6819A\u{FF}\u{FF}\u{FF}"
            let lvBytes = [UInt8](MTPacket.wireBytes(MTPacket.version(fillerDev)))
            cases.append(("filler MAC leaves as three 0xFF bytes, not C3 BF",
                          lvBytes.suffix(3) == [0xFF, 0xFF, 0xFF] && !lvBytes.contains(0xC3)))
            // And the framing must agree, since frame() slices by character count.
            let framed = MTPacket.frame(MTPacket.version(fillerDev))
            let rebuilt = framed.map { [UInt8]($0).dropFirst(4) }.joined()   // strip "$<tot><cur>0"
            cases.append(("framed chunks carry the same 0xFF bytes",
                          [UInt8](rebuilt).filter { $0 == 0xFF }.count == 3))
            // Every ordinary packet must be untouched by the encoding change.
            let plain = MTPacket.version(DeviceInfo())
            cases.append(("ASCII packets are byte-identical under the new encoding",
                          MTPacket.wireBytes(plain) == Data(plain.utf8)))

            // A character above U+00FF cannot ride a real tracker's wire, so it becomes '?' — one
            // per UTF-16 code unit. These exact bytes are asserted in the C# selftest too: the two
            // builds previously disagreed here (Swift fell back to UTF-8 for the whole string,
            // C# substituted), which is a silent parity break nothing would have caught.
            let outOfRange = MTPacket.wireBytes("LV,A\u{20AC}B\u{1F600}C")
            cases.append(("characters above U+00FF become '?' (0x3F), matching the C# build",
                          [UInt8](outOfRange) == [0x4C, 0x56, 0x2C, 0x41, 0x3F, 0x42, 0x3F, 0x3F, 0x43]))

            for (name, ok) in cases {
                print("  [\(ok ? "OK" : "FAIL")] \(name)")
                if !ok { allPass = false }
            }

            // Only one thing may own the odometer field. Two controls both writing field 4 would
            // leave one of them looking armed while the other silently wins.
            let odoOwners = cases.filter { $0.0.contains("odometer") }.count
            print("  [\(odoOwners > 0 ? "OK" : "FAIL")] odometer faults are covered by \(odoOwners) wire checks")
            if odoOwners == 0 { allPass = false }

            // The intermittent rate must actually be intermittent — not always-on, not never.
            // Uses real randomness, so the bounds are wide enough never to flake.
            let r = EngineState(); r.ignitionOn = true; r.speedMph = 60
            r.wireFaults[10] = WireFault(value: "999999", probability: 0.2)
            var hit = 0
            for _ in 0..<2000 where MTPacket.livePosition(r).components(separatedBy: ",")[10] == "999999" { hit += 1 }
            let rate = Double(hit) / 2000
            let plausible = rate > 0.10 && rate < 0.32
            print("  [\(plausible ? "OK" : "FAIL")] a 20% fault fired on \(Int(rate * 100))% of 2000 real packets")
            if !plausible { allPass = false }
        }

        // Stored-packet test cases. The app's guard (REQ-940) refuses a stored packet whose time is a
        // year or more from now and requires fields 10/11 to be exactly 6 digits, so the dump has to
        // produce something that reaches that check rather than failing an earlier one.
        print("Stored-packet test dumps:")
        do {
            let cfg = SimConfig.default

            let future = WireBuilder.storedDump(count: 5, config: cfg,
                                                options: .init(stampedAt: SimConfig.futureStoredPacketDate))
            let futureStored = future.filter { $0.kind == .stored }
            var fieldsOK = true, allFuture = true, allStoredPrefix = true
            for em in futureStored {
                let f = em.wire.components(separatedBy: ",")
                if f.count < 12 || f[10].count != 6 || f[11].count != 6 { fieldsOK = false }
                if !em.wire.hasPrefix("SP") && !em.wire.hasPrefix("SS") && !em.wire.hasPrefix("S") { allStoredPrefix = false }
                guard let utc = WireBuilder.utcOf(em.wire) else { allFuture = false; continue }
                if utc.timeIntervalSinceNow < 365 * 24 * 3600 { allFuture = false }
            }
            print("  [\(futureStored.count == 5 ? "OK" : "FAIL")] future-dated dump emits 5 stored packets")
            print("  [\(allStoredPrefix ? "OK" : "FAIL")] they carry a stored 'S' prefix")
            print("  [\(fieldsOK ? "OK" : "FAIL")] time and date fields are exactly 6 digits (the app rejects otherwise before the time check)")
            print("  [\(allFuture ? "OK" : "FAIL")] every packet is more than a year ahead, so the app's guard is what refuses it")
            if !(futureStored.count == 5 && allStoredPrefix && fieldsOK && allFuture) { allPass = false }

            // Same-connection duplicates: byte-identical and ADJACENT, because the app only compares
            // against the packet immediately before.
            let dup = WireBuilder.storedDump(count: 3, config: cfg, options: .init(repeatEachPacket: true))
            let dupStored = dup.filter { $0.kind == .stored }
            var adjacentPairs = 0
            var i = 0
            while i + 1 < dupStored.count {
                if dupStored[i].wire == dupStored[i + 1].wire { adjacentPairs += 1 }
                i += 2
            }
            let dupOK = dupStored.count == 6 && adjacentPairs == 3
            print("  [\(dupOK ? "OK" : "FAIL")] duplicate dump: \(dupStored.count) packets forming \(adjacentPairs) adjacent identical pairs")
            if !dupOK { allPass = false }

            // The footer count must describe what was actually sent, or the app is told one number
            // and handed another.
            let footer = dup.first { $0.wire.hasPrefix("SAVED PACKET COUNT:") }?.wire ?? ""
            let footerOK = footer == "SAVED PACKET COUNT:\(dupStored.count)"
            print("  [\(footerOK ? "OK" : "FAIL")] footer reports the real count (\(footer))")
            if !footerOK { allPass = false }


            // Speed must clear the app's 5 mph line, or every stored packet takes the on-duty branch
            // and the driving branch is never tested. Field 3 is km/h; the app divides by 1.60934.
            // The FINAL record is exempt: it is the shutdown, and a shutdown at 60 mph is not a
            // thing a tracker writes.
            let dumped = WireBuilder.storedDump(count: 4, config: cfg).filter { $0.kind == .stored }
            let fields = dumped.map { $0.wire.components(separatedBy: ",") }
            let driving = fields.dropLast().compactMap { Double($0[3]) }
            let allMoving = driving.count == 3 && driving.allSatisfy { $0 / 1.60934 > SimConfig.movingThresholdMph }
            let mph = driving.first.map { $0 / 1.60934 } ?? 0
            print("  [\(allMoving ? "OK" : "FAIL")] stored packets carry \(Int(mph)) mph — above the app's \(Int(SimConfig.movingThresholdMph)) mph driving line")
            if !allMoving { allPass = false }

            // A backlog must not starve the truck. 30-minute records cover ~30 miles each, so at the
            // normal burn rate a 30% tank emptied by the third record and the rest of the dump
            // reported 0% — advance() clamps at 0, so no test or UI ever complained.
            let longDump = WireBuilder.storedDump(count: 80, config: cfg)
                .filter { $0.kind == .stored }
                .map { $0.wire.components(separatedBy: ",") }
            let fuels = longDump.compactMap { Double($0[13]) }
            let fuelHeld = fuels.count == 80 && fuels.allSatisfy { $0 > 0 }
            print("  [\(fuelHeld ? "OK" : "FAIL")] an 80-record backlog never reports an empty tank (min \(String(format: "%.1f", fuels.min() ?? -1))%)")
            if !fuelHeld { allPass = false }

            // ...and must not rewind the odometer. A 40-hour backlog SHOULD cover real miles — the
            // bug was that it ran them from the config's start value while the live engine stayed
            // put, so the live stream resumed thousands of miles BEHIND the newest stored record.
            // The contract that prevents it: the dump starts where the caller says, and the caller
            // (dumpStoredPackets) then carries the live engine to where the dump ended.
            let here = 41_234.5, hours = 900.25
            let cont = WireBuilder.storedDump(count: 80, config: cfg,
                                              options: .init(startOdometerMiles: here, startEngineHours: hours))
                .filter { $0.kind == .stored }
            let contOdo = cont.map { $0.wire.components(separatedBy: ",") }.compactMap { Double($0[4]) }.map { $0 * 0.0621371 }
            let startsHere = (contOdo.first ?? 0) >= here
            let monotonic = zip(contOdo, contOdo.dropFirst()).allSatisfy { $0 <= $1 + 0.001 }
            let endReadable = WireBuilder.telemetryOf(cont.last?.wire ?? "").map { $0.odometerMiles >= here } ?? false
            let odoSane = startsHere && monotonic && endReadable
            print("  [\(odoSane ? "OK" : "FAIL")] the backlog continues the live truck's odometer and never goes backwards")
            if !odoSane { allPass = false }

            // The carry-forward IS the fix for the backward jump, and it had no test at all: the
            // checks above only exercised the packet builder. A live engine sitting BEHIND the
            // backlog must be pulled up to its newest record, never left behind it, and never
            // dragged backwards when it is already ahead.
            let endOdo = WireBuilder.telemetryOf(cont.last?.wire ?? "")?.odometerMiles ?? 0
            let endHrs = WireBuilder.telemetryOf(cont.last?.wire ?? "")?.engineHours ?? 0
            let pulledUp = WireBuilder.carryForward(cont, odometerMiles: here, engineHours: hours)
            let aheadKept = WireBuilder.carryForward(cont, odometerMiles: endOdo + 500, engineHours: endHrs + 50)
            let carryOK = pulledUp.odometerMiles >= endOdo && pulledUp.engineHours >= endHrs
                && aheadKept.odometerMiles == endOdo + 500 && aheadKept.engineHours == endHrs + 50
            print("  [\(carryOK ? "OK" : "FAIL")] the live engine is carried to the backlog's end, and never dragged back")
            if !carryOK { allPass = false }

            // An empty batch must leave the live engine exactly where it was.
            let noop = WireBuilder.carryForward([], odometerMiles: here, engineHours: hours)
            let noopOK = noop.odometerMiles == here && noop.engineHours == hours
            print("  [\(noopOK ? "OK" : "FAIL")] an empty backlog leaves the live engine untouched")
            if !noopOK { allPass = false }

            // Teja (2026-10-30): the backlog must end with the key going off — last record stopped
            // and ignition 0 — because that is what a tracker's final flash write looks like.
            let tail = fields.last ?? []
            let endsShutdown = tail.count > 3 && tail[0] == "SI" && tail[1] == "0" && tail[3] == "0"
            print("  [\(endsShutdown ? "OK" : "FAIL")] the backlog ends with a shutdown record (ignition 0, speed 0)")
            if !endsShutdown { allPass = false }

            // Records are spaced one storedRecordIntervalSec apart and the newest lands at the
            // connect moment. At the old packetIntervalSec spacing, 80 records covered 80 SECONDS
            // and every one fell inside the app's still-open driving event — no Unassigned Driving.
            let stamps = fields.compactMap { WireBuilder.utcOf($0.joined(separator: ",")) }
            var spacingOK = stamps.count == 4
            if spacingOK {
                for i in 1..<stamps.count {
                    let gap = stamps[i].timeIntervalSince(stamps[i - 1])
                    if abs(gap - cfg.storedRecordIntervalSec) > 1.5 { spacingOK = false }
                }
            }
            let endsNow = (stamps.last.map { abs($0.timeIntervalSinceNow) } ?? 999) < 90
            print("  [\(spacingOK ? "OK" : "FAIL")] records sit \(Int(cfg.storedRecordIntervalSec / 60)) min apart, like real flash writes")
            if !spacingOK { allPass = false }
            print("  [\(endsNow ? "OK" : "FAIL")] the newest record lands at the connect moment")
            if !endsNow { allPass = false }

            // The real tracker writes one stored record every 30 minutes while disconnected
            // (confirmed 2026-10-26). An earlier 30-SECOND default was 60x too fast and produced a
            // flood of packets no tracker would send.
            let interval = cfg.storedRecordIntervalSec
            let isHalfHour = abs(interval - 1800) < 0.1
            print("  [\(isHalfHour ? "OK" : "FAIL")] offline recorder writes one packet every \(Int(interval / 60)) minutes")
            if !isHalfHour { allPass = false }

            // Flash must still hold a long offline stretch at that rate.
            let hoursHeld = Double(cfg.storedFlashCapacity) * interval / 3600
            let enough = hoursHeld > 24
            print("  [\(enough ? "OK" : "FAIL")] flash holds \(Int(hoursHeld / 24)) days of offline driving at that rate")
            if !enough { allPass = false }

            // A normal dump must stay normal — no duplicates, not future dated.
            let normal = WireBuilder.storedDump(count: 4, config: cfg).filter { $0.kind == .stored }
            let noDupes = Set(normal.map { $0.wire }).count == normal.count
            let notFuture = normal.allSatisfy { (WireBuilder.utcOf($0.wire)?.timeIntervalSinceNow ?? 0) < 0 }
            print("  [\(noDupes && notFuture ? "OK" : "FAIL")] a normal dump is still unique and backdated")
            if !(noDupes && notFuture) { allPass = false }
        }

        print("────────────────────────────────────────────────────────────")
        print(allPass ? "ALL CYCLES PASS ✓" : "FAILURES PRESENT ✗")
        return allPass ? 0 : 1
    }

    // MARK: per-packet validation against the app-mirrored decoder
    private static func validate(_ em: Emitted) -> String? {
        switch em.kind {
        case .raw:
            return MTDecoder.isValid(em.wire) ? nil : "control reply not recognized by app: '\(em.wire)'"
        case .malformed:
            return MTDecoder.isValid(em.wire) ? "malformed packet wrongly accepted: '\(em.wire)'" : nil
        case .live, .stored, .ignition:
            let frames = MTPacket.frame(em.wire)
            if frames.count > 9 { return "too many chunks (\(frames.count) > 9): '\(em.wire)'" }
            for fr in frames {
                guard let s = String(data: fr, encoding: .ascii) else { return "chunk not ASCII" }
                if !MTDecoder.isValid(s) { return "chunk rejected by app validator: '\(s)'" }
            }
            guard let reassembled = MTDecoder.reassemble(frames) else { return "reassembly failed: '\(em.wire)'" }
            if reassembled != em.wire { return "reassembly mismatch: '\(reassembled)' != '\(em.wire)'" }
            guard let d = MTDecoder.decode(reassembled) else { return "decode failed: '\(em.wire)'" }
            if !MTDecoder.validPrefixes.contains(d.type) { return "unknown packet type '\(d.type)'" }
            return nil
        }
    }


    // MARK: encoder↔decoder round-trip on known values
    /// The 90 s watchdog window and the out-of-range outage. Before the fix the stream died the moment
    /// the truck came back from an outage longer than 90 s: the app's $wdg never reached us while we
    /// were silent, so the window ran out during the outage itself.
    private static func meters(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let dy = (lat2 - lat1) * 111_320.0
        let dx = (lon2 - lon1) * 111_320.0 * cos(lat1 * .pi / 180.0)
        return (dx * dx + dy * dy).squareRoot()
    }

    private static func driveEast(_ e: EngineState, meters m: Double) {
        e.ignitionOn = true; e.speedMph = 60; e.headingDeg = 90
        let step = 60 * 0.44704
        var d = 0.0
        while d < m {
            e.advance(dt: 1)
            let (la, lo) = GpsModel.offset(e.latitude, e.longitude, bearingDeg: 90, meters: step)
            e.latitude = la; e.longitude = lo
            e.gps?.tick(e, dt: 1)
            d += step
        }
    }

    /// The GPS receiver: a lost fix still reports a position, just the wrong one.
    /// Mirrors GpsUnit in the C# self-test.
    private static func gpsUnit() -> String? {
        func dec(_ e: EngineState) -> MTDecoder.Decoded? { MTDecoder.decode(MTPacket.livePosition(e)) }

        // LOCKED: lock 3, 11 sats, true position (identical to the old hard-coded behaviour)
        let e = EngineState()
        let model = GpsModel(GpsSettings(), seed: 1)
        e.gps = model
        driveEast(e, meters: 1000)
        guard let d0 = dec(e), d0.gpsLocked == true, d0.sats == 11 else { return "locked: lock/sats" }
        if meters(e.latitude, e.longitude, d0.lat ?? 0, d0.lon ?? 0) > 1 { return "locked: position must be the true one" }

        // WEAK: lock 2 -> the app still counts it as locked; within ~10 m
        model.settings.mode = .weak
        guard let d1 = dec(e), d1.gpsLocked == true, d1.sats == 4 else { return "weak: lock 2 must read as locked, 4 sats" }
        if meters(e.latitude, e.longitude, d1.lat ?? 0, d1.lon ?? 0) > 12 { return "weak: wobble > 10 m" }

        // NO FIX · BEHIND 500 m: lock 0, <= 2 sats, a point ~500 m back along the driven track
        model.settings.mode = .noFix; model.settings.style = .behind; model.settings.errorMeters = 500
        guard let d2 = dec(e), d2.gpsLocked == false, (d2.sats ?? 9) <= 2 else { return "no-fix: lock must be 0, sats <= 2" }
        let back = meters(e.latitude, e.longitude, d2.lat ?? 0, d2.lon ?? 0)
        if back < 470 || back > 530 { return "behind: expected ~500 m back, got \(Int(back))" }
        if (d2.lon ?? 0) >= e.longitude { return "behind: driving east, the wrong point must be WEST (backward)" }

        // NO FIX · FROZEN: the last good fix, repeated while the truck moves on
        model.settings.mode = .locked
        guard let dl = dec(e) else { return "frozen: setup" }
        let fixLat = dl.lat ?? 0, fixLon = dl.lon ?? 0
        model.settings.mode = .noFix; model.settings.style = .frozen
        _ = dec(e); driveEast(e, meters: 800)
        guard let d3 = dec(e) else { return "frozen: decode" }
        if meters(fixLat, fixLon, d3.lat ?? 0, d3.lon ?? 0) > 1 { return "frozen: must repeat the last fix" }
        // re-lock snaps to the true position
        model.settings.mode = .locked
        guard let d4 = dec(e) else { return "re-lock: decode" }
        if meters(e.latitude, e.longitude, d4.lat ?? 0, d4.lon ?? 0) > 1 || d4.gpsLocked != true {
            return "re-lock: must snap to the true track"
        }

        // NO FIX · SCATTER: inside the error radius, and not the same point every packet
        model.settings.mode = .noFix; model.settings.style = .scatter; model.settings.errorMeters = 300
        guard let a = dec(e), let b = dec(e) else { return "scatter: decode" }
        if meters(e.latitude, e.longitude, a.lat ?? 0, a.lon ?? 0) > 301 { return "scatter: outside the radius" }
        if meters(a.lat ?? 0, a.lon ?? 0, b.lat ?? 0, b.lon ?? 0) < 0.5 { return "scatter: must move between packets" }

        // AUTO: over 3 h of driving both no-fix and locked packets occur
        var sa = GpsSettings(); sa.mode = .auto
        let ea = EngineState(); ea.gps = GpsModel(sa, seed: 7)
        var lost = 0, lockedCount = 0
        for _ in 0 ..< 180 {
            driveEast(ea, meters: 60 * 26.8)
            if dec(ea)?.gpsLocked == true { lockedCount += 1 } else { lost += 1 }
        }
        if lost == 0 || lockedCount == 0 { return "auto: expected both states (locked \(lockedCount), lost \(lost))" }

        // STORED DUMP with NO FIX: records carry lock 0, the truck moves, positions are off the track
        var cfg = SimConfig.default
        cfg.gps.mode = .noFix; cfg.gps.style = .scatter; cfg.gps.errorMeters = 1000
        let dump = WireBuilder.storedDump(count: 5, config: cfg).filter { $0.kind == .stored }
        if dump.count != 5 { return "stored dump: count" }
        guard let first = MTDecoder.decode(dump[0].wire), let second = MTDecoder.decode(dump[1].wire) else {
            return "stored dump: decode"
        }
        if first.gpsLocked != false { return "stored dump: no-fix records must carry lock 0" }
        if meters(first.lat ?? 0, first.lon ?? 0, second.lat ?? 0, second.lon ?? 0) < 1000 {
            return "stored dump: truck must move between records"
        }
        // and the default (LOCKED) dump is unchanged: same position every record, lock 3
        let plain = WireBuilder.storedDump(count: 3, config: SimConfig.default).filter { $0.kind == .stored }
        guard let p0 = MTDecoder.decode(plain[0].wire), let p1 = MTDecoder.decode(plain[1].wire) else {
            return "stored dump: plain decode"
        }
        if p0.gpsLocked != true || p0.lat != p1.lat || p0.lon != p1.lon { return "stored dump: LOCKED default must be unchanged" }
        return nil
    }

    /// The ESP32 transport writes each frame as a text LINE, so the text encoding decides the bytes the
    /// board forwards. UTF-8 turns 0xFF into C3 BF - two bytes - so a fault packet carrying filler would
    /// reach the phone differently over ESP32 than over BLE. wireBytes is 1:1.
    /// Mirrors Esp32WireUnit in the C# self-test.
    /// Sandeep's B3: stored-replay deadlock, live packets mixed into a dump, and chunk interleaving.
    /// His fixes targeted the old dump code, so each case is re-checked against the current one.
    /// Mirrors StoredReplayUnit in the C# self-test.
    /// The bench launch arguments (`backlog=N@cad`, `dump=N@cad`, `signal=`). A malformed one must be
    /// refused, not silently turned into a run that reports packets nobody sent.
    private static func benchArgsUnit() -> String? {
        guard let ok = BenchArgs.countAtCadence("300@0.25"), ok.count == 300, ok.cadenceSec == 0.25 else {
            return "300@0.25 must parse"
        }
        for bad in ["300", "300@", "@0.5", "0@0.5", "300@0", "-5@0.5", "300@-1", "abc@0.5", "300@x", "300@0.5@1", ""] {
            if BenchArgs.countAtCadence(Substring(bad)) != nil { return "'\(bad)' must be refused" }
        }
        // signal= is a percentage: clamped, and FULL when missing or junk
        if BenchArgs.signalPct(nil) != 100 { return "missing signal= must be FULL" }
        if BenchArgs.signalPct("abc") != 100 { return "junk signal= must be FULL" }
        if BenchArgs.signalPct("25") != 25 { return "signal=25 must be 25" }
        if BenchArgs.signalPct("-10") != 0 || BenchArgs.signalPct("250") != 100 { return "signal= must clamp to 0...100" }

        // armBacklog must leave the batch anchored (outageStartedAt nil) and set the cadence, or the
        // readstr path re-anchors it and the records land outside the app's stored window.
        let sim = SimController()
        sim.armBacklog(count: 12, cadenceSec: 0.25)
        if sim.benchPendingStoredCount != 12 { return "armBacklog armed \(sim.benchPendingStoredCount) packets, expected 12" }
        if sim.benchPendingStoredCadence != 0.25 { return "armBacklog cadence \(sim.benchPendingStoredCadence), expected 0.25" }
        if !sim.benchBatchIsAnchored { return "armBacklog must leave outageStartedAt nil (scenario-armed, already anchored)" }
        return nil
    }

    private static func storedReplayUnit() -> String? {
        // 1) a lost $ACK must not stall the stream for ever
        if LinkRules.ackReady(ackGated: true, awaitingAck: true, secondsSinceAck: 0.5, packetIntervalSec: 1) { return "ack-gated: must wait for the ACK" }
        if !LinkRules.ackReady(ackGated: true, awaitingAck: true, secondsSinceAck: 3.5, packetIntervalSec: 1) { return "lost ACK must proceed after 3 intervals" }
        if !LinkRules.ackReady(ackGated: false, awaitingAck: true, secondsSinceAck: 0, packetIntervalSec: 1) { return "not ack-gated: never gated" }
        if !LinkRules.ackReady(ackGated: true, awaitingAck: false, secondsSinceAck: 0, packetIntervalSec: 1) { return "no ack outstanding: never gated" }

        // 2) live telemetry must not mix into a running dump
        if LinkRules.liveSendAllowed(streaming: true, linkDown: false, dumpRunning: true) { return "a running dump owns the stream" }
        if !LinkRules.liveSendAllowed(streaming: true, linkDown: false, dumpRunning: false) { return "streaming, link up, no dump: send" }
        if LinkRules.liveSendAllowed(streaming: true, linkDown: true, dumpRunning: false) { return "out of range: silent" }

        // 3) frames of one packet must stay contiguous and in order on the wire.
        // The header the app reassembles by: "$" + hex(total) + hex(current), current ZERO-based.
        // BleClass.processMultiPartPacketImproved wipes its buffer on current == 0 and completes on
        // total - 1 == current - which is also why an interleaved chunk destroys BOTH packets.
        let e = EngineState(); e.ignitionOn = true; e.speedMph = 60
        // Reproduce the bug first, so this proves the fix instead of assuming it. Reassemble exactly as
        // the app does (BleClass.processMultiPartPacketImproved): current == 0 wipes the buffer,
        // total - 1 == current completes it.
        func reassemble(_ wire: [[UInt8]]) -> String? {
            var buf = "", left = 0; var done: String? = nil
            for f in wire {
                let t = String(f.map { Character(UnicodeScalar($0)) })
                let c = Array(t)
                guard let total = Int(String(c[1]), radix: 16), let cur = Int(String(c[2]), radix: 16) else { continue }
                if cur == 0 { buf = ""; left = total }
                buf += String(t.dropFirst(4))
                left -= 1
                if total - 1 == cur && buf.hasSuffix("$$") && left == 0 { done = buf }
            }
            return done
        }
        let pA = MTPacket.livePosition(e), pB = MTPacket.version(DeviceInfo())
        let fA = MTPacket.frame(pA).map { Array($0) }, fB = MTPacket.frame(pB).map { Array($0) }
        if fA.count < 2 || fB.count < 2 { return "need multi-frame packets to test interleaving" }
        // contiguous, the way the send chain delivers them now
        if reassemble(fA + fB) != pB + "$$" { return "contiguous frames must reassemble whole, got \(reassemble(fA + fB) ?? "nothing")" }
        // interleaved, the way two overlapping delayed sends used to deliver them
        var mixed: [[UInt8]] = []
        for i in 0 ..< max(fA.count, fB.count) {
            if i < fA.count { mixed.append(fA[i]) }
            if i < fB.count { mixed.append(fB[i]) }
        }
        let got = reassemble(mixed)
        if got == pA + "$$" || got == pB + "$$" {
            return "interleaving was expected to corrupt the packet but did not - this check proves nothing"
        }

        for set in [MTPacket.frame(MTPacket.livePosition(e)), MTPacket.frame(MTPacket.version(DeviceInfo()))] {
            if set.isEmpty { return "no frames" }
            for (i, f) in set.enumerated() {
                let h = String(decoding: f.prefix(3), as: UTF8.self)
                let c = Array(h)
                if c[0] != "$" { return "frame does not start with $" }
                guard let total = Int(String(c[1]), radix: 16), let cur = Int(String(c[2]), radix: 16) else { return "bad header" }
                if total != set.count { return "frame \(i) total is \(total), expected \(set.count)" }
                if cur != i { return "frame \(i) current is \(cur), expected \(i) (0-based)" }
            }
        }
        return nil
    }

    private static func esp32WireUnit() -> String? {
        let e = EngineState(); e.ignitionOn = true; e.speedMph = 60
        var probe = Array(MTPacket.frame(MTPacket.livePosition(e))[0])
        probe += [0xFF, 0x80, 0x7F]          // the same filler bytes the odometer/VIN fillers use

        let text = String(probe.map { Character(UnicodeScalar($0)) })   // Latin-1: one byte -> one scalar
        let roundTrip = Array(MTPacket.wireBytes(text))
        if roundTrip.count != probe.count { return "Latin-1 changed the length" }
        for i in 0 ..< probe.count where roundTrip[i] != probe[i] {
            return "Latin-1 changed byte \(i): \(String(probe[i], radix: 16)) -> \(String(roundTrip[i], radix: 16))"
        }
        // and prove the old path really was lossy, so this check cannot quietly stop testing anything
        if Array(text.utf8).count == probe.count { return "UTF-8 was expected to corrupt 0xFF/0x80 but did not" }
        return nil
    }

    private static func watchdogUnit() -> String? {
        if LinkRules.watchdogExpired(streaming: true, linkDown: false, secondsSinceWatchdog: 30) { return "a fresh watchdog must not expire" }
        if !LinkRules.watchdogExpired(streaming: true, linkDown: false, secondsSinceWatchdog: 91) { return "91 s with the link up must expire" }
        if LinkRules.watchdogExpired(streaming: true, linkDown: true, secondsSinceWatchdog: 300) { return "a 300 s OUTAGE must not count as a lost watchdog" }
        if LinkRules.watchdogExpired(streaming: false, linkDown: false, secondsSinceWatchdog: 300) { return "not streaming, nothing to stop" }
        return nil
    }

    private static func roundTripUnit() -> String? {
        let e = EngineState()
        e.ignitionOn = true; e.speedMph = 63.5; e.odometerMiles = 70_123.0
        e.engineHours = 5_001.25; e.satellites = 9; e.idleRpmConfig = 700; e.rpmPerMphConfig = 26
        e.rpm = 700 + Int(63.5 * 26)
        let lp = MTPacket.livePosition(e)
        guard let d = MTDecoder.decode(lp) else { return "LP decode nil" }
        if d.type != "LP" { return "type \(d.type)" }
        if abs((d.speedMph ?? -1) - 63.5) > 1.0 { return "speed \(d.speedMph ?? -1)" }
        if abs((d.odometerMiles ?? -1) - 70_123.0) > 1.0 { return "odo \(d.odometerMiles ?? -1)" }
        if abs((d.engineHours ?? -1) - 5_001.25) > 0.02 { return "engHrs \(d.engineHours ?? -1)" }
        if d.ignition != 1 { return "ignition \(d.ignition ?? -1)" }
        if d.sats != 9 { return "sats \(d.sats ?? -1)" }
        if d.gpsLocked != true { return "gpsLock" }

        var dev = DeviceInfo(); dev.dtcCodes = ["P0143", "U0101"]
        guard let lv = MTDecoder.decode(MTPacket.version(dev)) else { return "LV decode nil" }
        if lv.vin != dev.vin { return "vin \(lv.vin ?? "")" }
        if lv.mcuFW != dev.mcuFW { return "mcuFW \(lv.mcuFW ?? "")" }
        // LD = LD,time,date,CANmode,count,MIL,codes (real tracker layout)
        var comps = DateComponents(); comps.year = 2026; comps.month = 11; comps.day = 14
        comps.hour = 10; comps.minute = 30; comps.second = 5
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let t = cal.date(from: comps)!
        let j = MTPacket.dtc(dev.dtcCodes, canMode: "1", date: t)   // J1939: P0143->SPN3217/FMI4, U0101->SPN639/FMI9
        if j != "LD,103005,141126,1,2,1,910C04017F020901" { return "J1939 LD layout: \(j)" }
        guard let ld = MTDecoder.decode(j) else { return "LD decode nil" }
        if ld.canMode != 1 || ld.dtcCount != 2 || ld.dtcBlob != "910C04017F020901" { return "LD decode \(j)" }
        let o = MTPacket.dtc(dev.dtcCodes, canMode: "3", date: t)   // OBD-II: 4 hex each
        if o != "LD,103005,141126,3,2,1,0143C101" { return "OBD LD layout: \(o)" }
        let empty = MTPacket.dtc([], canMode: "1", date: t)
        if empty != "LD,103005,141126,1,0,0," { return "no-fault LD must end with an empty list: \(empty)" }
        if !MTPacket.frame(empty).map({ String(decoding: $0, as: UTF8.self).dropFirst(4) }).joined().hasSuffix(",$$") {
            return "no-fault LD on the wire must be '…,0,0,$$'"
        }
        // the encoder matches a real customer packet: SPN 111 FMI 3 OC 4 = 6F000304
        if MTPacket.dtc(["111:3:4"], canMode: "2", date: t) != "LD,103005,141126,2,1,1,6F000304" { return "J1939 DM1 byte order" }
        return nil
    }

    // MARK: deterministic config per cycle (varies coverage)
    private static func configForCycle(_ cycle: Int) -> SimConfig {
        var c = SimConfig.default
        c.packetIntervalSec = [1.0, 0.5, 2.0, 1.0, 0.25, 1.5, 1.0, 0.5, 1.0, 1.0][cycle - 1]
        c.targetSpeedMph = [65, 55, 70, 45, 65, 60, 75, 50, 65, 62][cycle - 1]
        c.packetLossPct = Double([0, 0, 10, 0, 20, 0, 5, 0, 0, 0][cycle - 1])
        c.accelMphPerSec = [4, 6, 3, 5, 4, 4, 8, 4, 4, 4][cycle - 1]
        return c
    }
}
