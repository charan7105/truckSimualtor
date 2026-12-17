import Foundation

// Simulated GPS receiver. Mirrors MatrackSim.Core/GpsModel.cs in the C# build.
//
// From Sandeep, 19 Nov 2026. A tracker without a fix does NOT send "no position" - it sends a stale or
// approximate one. On the app's map and in a stored replay that shows up as the truck stopping, jumping
// backward or zig-zagging, and then snapping to the right place on re-lock. The true position
// (EngineState.latitude/longitude) is never touched, so the map and the route keep the real track while
// the packets carry the receiver's view of it.

/// GPS receiver state the tracker reports.
enum GpsFixMode: Int, CaseIterable, Codable {
    /// Normal: lock 3, 11 satellites, true position.
    case locked = 0
    /// Few satellites: lock 2 (the app still counts 2|3 as locked), ±10 m wobble.
    case weak = 1
    /// No fix: lock 0, 0-2 satellites, and a WRONG position nearby (see `NoFixStyle`).
    case noFix = 2
    /// Random spells of noFix / weak with random style and error - covers mixed real-world cases.
    case auto = 3
}

/// Which wrong position a tracker without a fix reports.
enum NoFixStyle: Int, CaseIterable, Codable {
    /// Last good fix repeated - the truck seems to stop, then jumps ahead on re-lock.
    case frozen = 0
    /// A point `errorMeters` back along the driven track - jumps BACKWARD on loss, forward on re-lock.
    case behind = 1
    /// A random point within `errorMeters` of the true position, new every packet - zig-zag.
    case scatter = 2
}

/// User-facing GPS settings (shared by the live engine and generated stored dumps).
struct GpsSettings: Codable, Equatable {
    var mode: GpsFixMode = .locked
    var style: NoFixStyle = .behind
    /// How far off the reported position is without a fix (meters).
    var errorMeters: Double = 500

    // AUTO timing (seconds of sim time)
    var autoMinGapSec: Double = 120
    var autoMaxGapSec: Double = 600
    var autoMinSpellSec: Double = 20
    var autoMaxSpellSec: Double = 180
    /// Share of AUTO spells that are a full loss (noFix); the rest are weak.
    var autoNoFixShare: Double = 0.75
}

/// What goes on the wire for fields 6, 7, 8 and 15.
struct GpsReport {
    var latitude: Double
    var longitude: Double
    var lock: Int        // field 8: 3 = good fix, 2 = weak (still "locked" for the app), 0 = no fix
    var satellites: Int  // field 15
    /// The app's rule (UtilParser: lockValue 2 || 3 -> lock = 1).
    var hasFix: Bool { lock == 2 || lock == 3 }
}

final class GpsModel {
    var settings: GpsSettings
    private var rng: SystemRandomNumberGenerator
    private var seededRng: SeededGenerator?

    // breadcrumb of the true track: (distance driven in meters, lat, lon)
    private var track: [(distM: Double, lat: Double, lon: Double)] = []
    private let trackKeepMeters: Double = 25_000

    private var lastFixLat = Double.nan, lastFixLon = Double.nan
    private var frozenLat = Double.nan, frozenLon = Double.nan
    private var wasNoFix = false

    // AUTO state
    private var autoTimer: Double = 0
    private var autoState: GpsFixMode = .locked
    private var autoStyle: NoFixStyle = .behind
    private var autoError: Double = 500

    init(_ settings: GpsSettings, seed: UInt64? = nil) {
        self.settings = settings
        self.rng = SystemRandomNumberGenerator()
        if let s = seed { seededRng = SeededGenerator(seed: s) }
        autoTimer = between(settings.autoMinGapSec, settings.autoMaxGapSec)
    }

    private func next() -> Double {
        if seededRng != nil { return Double.random(in: 0 ..< 1, using: &seededRng!) }
        return Double.random(in: 0 ..< 1, using: &rng)
    }
    private func between(_ a: Double, _ b: Double) -> Double { a + (b - a) * next() }

    /// The state in force right now (AUTO resolved to locked / weak / noFix).
    var effective: GpsFixMode { settings.mode == .auto ? autoState : settings.mode }
    var effectiveStyle: NoFixStyle { settings.mode == .auto ? autoStyle : settings.style }
    var effectiveError: Double { settings.mode == .auto ? autoError : settings.errorMeters }

    /// Short status for the UI, e.g. "NO FIX · behind 500 m".
    func describe() -> String {
        let auto = settings.mode == .auto ? "AUTO · " : ""
        switch effective {
        case .weak: return auto + "WEAK · lock 2 · 4 sats"
        case .noFix:
            let how: String
            switch effectiveStyle {
            case .frozen: how = "frozen at last fix"
            case .behind: how = String(format: "%.0f m behind", effectiveError)
            case .scatter: how = String(format: "scatter ±%.0f m", effectiveError)
            }
            return auto + "NO FIX · " + how
        default: return auto + "LOCKED · lock 3 · 11 sats"
        }
    }

    /// Feed the true position. dt = sim seconds since the last call.
    func tick(_ e: EngineState, dt: Double) {
        let dist = e.odometerMiles * 1609.344
        if track.isEmpty || dist - track[track.count - 1].distM >= 5 || dist < track[track.count - 1].distM {
            if !track.isEmpty && dist < track[track.count - 1].distM { track.removeAll() }   // odometer reset/jump back
            track.append((dist, e.latitude, e.longitude))
            while track.count > 2 && track[0].distM < dist - trackKeepMeters { track.removeFirst() }
        }

        guard settings.mode == .auto else { return }
        if dt > settings.autoMaxSpellSec {
            // Coarse steps (e.g. a 30-minute stored record): decide the state for this step by chance.
            let r = next()
            if r < 0.35 * settings.autoNoFixShare { startSpell(.noFix) }
            else if r < 0.35 { startSpell(.weak) }
            else { autoState = .locked }
            return
        }
        autoTimer -= dt
        guard autoTimer <= 0 else { return }
        if autoState == .locked {
            startSpell(next() < settings.autoNoFixShare ? .noFix : .weak)
            autoTimer = between(settings.autoMinSpellSec, settings.autoMaxSpellSec)
        } else {
            autoState = .locked
            autoTimer = between(settings.autoMinGapSec, settings.autoMaxGapSec)
        }
    }

    private func startSpell(_ state: GpsFixMode) {
        autoState = state
        autoStyle = NoFixStyle(rawValue: Int(next() * 3) % 3) ?? .behind
        autoError = (between(100, 2000) / 50).rounded() * 50
    }

    /// What the tracker puts on the wire for this packet.
    func report(_ e: EngineState) -> GpsReport {
        let mode = effective
        if mode == .noFix {
            if !wasNoFix {
                wasNoFix = true
                frozenLat = lastFixLat.isNaN ? e.latitude : lastFixLat
                frozenLon = lastFixLon.isNaN ? e.longitude : lastFixLon
            }
            let lat: Double, lon: Double
            switch effectiveStyle {
            case .frozen: lat = frozenLat; lon = frozenLon
            case .behind: (lat, lon) = behindOnTrack(e, meters: effectiveError)
            case .scatter: (lat, lon) = GpsModel.offset(e.latitude, e.longitude,
                                                        bearingDeg: next() * 360,
                                                        meters: effectiveError * (0.3 + 0.7 * next()))
            }
            return GpsReport(latitude: lat, longitude: lon, lock: 0, satellites: Int(next() * 3))
        }

        wasNoFix = false
        if mode == .weak {
            let (lat, lon) = GpsModel.offset(e.latitude, e.longitude, bearingDeg: next() * 360, meters: 10 * next())
            lastFixLat = lat; lastFixLon = lon
            return GpsReport(latitude: lat, longitude: lon, lock: 2, satellites: 4)
        }
        lastFixLat = e.latitude; lastFixLon = e.longitude
        return GpsReport(latitude: e.latitude, longitude: e.longitude, lock: 3, satellites: e.satellites)
    }

    /// The true track point `meters` back from where the truck is now.
    private func behindOnTrack(_ e: EngineState, meters: Double) -> (Double, Double) {
        let target = e.odometerMiles * 1609.344 - meters
        guard let first = track.first else { return (e.latitude, e.longitude) }
        for p in track.reversed() where p.distM <= target { return (p.lat, p.lon) }
        // Not enough history (just started / stood still): step back along the heading instead.
        let missing = max(0, first.distM - target)
        return GpsModel.offset(first.lat, first.lon, bearingDeg: Double(e.headingDeg) + 180, meters: missing)
    }

    static func offset(_ lat: Double, _ lon: Double, bearingDeg: Double, meters: Double) -> (Double, Double) {
        let rad = bearingDeg * .pi / 180.0
        let dLat = meters * cos(rad) / 111_320.0
        let scale = max(0.05, cos(lat * .pi / 180.0))
        let dLon = meters * sin(rad) / (111_320.0 * scale)
        return (lat + dLat, lon + dLon)
    }
}

/// Deterministic generator, so a seeded model replays the same spells in a test.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407 }
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
