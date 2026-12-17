import Foundation

/// Builds legacy MT tracker ASCII packets and the BLE chunk framing the ELD app reassembles.
///
/// Telemetry packets (LP/SP/LI/SI/LS/SS/LE/SE) all share ONE 17-field layout
/// (confirmed from UtilParser.parsePacketGeneric, indices 0–16):
///   type,ign,rpm,speed(km/h),odo(×10 km),engHrs(×100),lat,lon,gpsLock(2|3),heading,HHMMSS,DDMMYY,ecm,fuel1,fuel2,sats,gpsSpeed
/// The app converts: speed ÷1.60934 → mph, odometer ×0.0621371 → miles, engineHours ÷100.
enum MTPacket {

    private static let kmhPerMph = 1.60934
    private static let milesPerRawOdo = 0.0621371   // miles = rawOdo * this  ⇒  rawOdo = miles / this

    static func livePosition(_ e: EngineState, date: Date = Date()) -> String { telemetry("LP", e, date) }
    static func speedChange(_ e: EngineState, date: Date = Date()) -> String { telemetry("LS", e, date) }
    static func engineEvent(_ e: EngineState, date: Date = Date()) -> String { telemetry("LE", e, date) }

    /// Ignition packet ("LI"): on == power-up (ign 1), off == shutdown (ign 0).
    static func ignition(_ e: EngineState, on: Bool, date: Date = Date()) -> String {
        telemetry("LI", e, date, ignitionOverride: on ? 1 : 0)
    }

    private static func telemetry(_ prefix: String, _ e: EngineState, _ date: Date, ignitionOverride: Int? = nil) -> String {
        let ign = ignitionOverride ?? (e.ignitionOn ? 1 : 0)
        let speedKmh = Int((e.speedMph * kmhPerMph).rounded())
        let rawOdo = Int((e.odometerMiles / milesPerRawOdo).rounded())
        let engHrsX100 = Int((e.engineHours * 100).rounded())
        let (hhmmss, ddmmyy) = utcTokens(date)
        // GPS receiver view (fields 6/7/8/15): without a fix a real tracker still sends a position -
        // a stale or approximate one - which is what makes the app's track jump back and forth.
        let gps = e.gps?.report(e) ?? GpsReport(latitude: e.latitude, longitude: e.longitude,
                                                lock: 3, satellites: e.satellites)
        let fields = [
            prefix,                                       // 0  type
            "\(ign)",                                     // 1  ignition
            "\(e.rpm)",                                   // 2  rpm
            "\(speedKmh)",                                // 3  speed km/h
            "\(rawOdo)",                                  // 4  odometer ×10 km
            "\(engHrsX100)",                              // 5  engine hours ×100
            String(format: "%.6f", gps.latitude),        // 6  latitude (receiver's view)
            String(format: "%.6f", gps.longitude),       // 7  longitude
            "\(gps.lock)",                                // 8  GPS lock (2|3 = locked, 0 = no fix)
            "\(e.headingDeg)",                            // 9  heading
            hhmmss,                                       // 10 HHMMSS utc
            ddmmyy,                                       // 11 DDMMYY utc
            e.ecmActive ? "1" : "0",                      // 12 ecm
            String(format: "%.1f", e.fuelLevelPct),       // 13 fuel tank 1 (%)
            String(format: "%.1f", e.fuelLevel2Pct),      // 14 fuel tank 2 (%)
            "\(gps.satellites)",                          // 15 satellites
            "\(e.gpsSpeedKmh)"                            // 16 gps speed
        ]
        // Fault injection: substitute any overridden field verbatim. Applied last so it can express
        // values the model itself cannot hold (the 4294967295 "unavailable" sentinel, a second ECU
        // odometer series, GPS lock 0 while moving).
        let faulted = e.faultedFields(roll: { Double.random(in: 0..<1) })
        guard !faulted.isEmpty else { return fields.joined(separator: ",") }
        return fields.enumerated()
            .map { faulted[$0.offset] ?? $0.element }
            .joined(separator: ",")
    }

    /// Version/VIN packet: LV,VIN,mcuHW,mcuFW,bleHW,bleFW,canMode,canMask,deviceMAC
    static func version(_ d: DeviceInfo) -> String {
        ["LV", d.vin, d.mcuHW, d.mcuFW, d.bleHW, d.bleFW, d.canMode, d.canMask, d.deviceMAC].joined(separator: ",")
    }

    /// Odometer-report packet — `LO,...$$` on 00FD firmware, `xO,...$$` on the older build.
    ///
    /// The layout is NOT guessed: it is copied from the ELD app's own parser,
    /// `MatrackELD/Utils/OdoSource.swift`, which documents nine fixed header fields followed by a
    /// DYNAMIC source list ("the number of odo-source value fields may be 5 or 6 in future firmware
    /// — do NOT hardcode 3"). Verified field-for-field against Sandeep's 00FD capture
    /// `LO,002910,010100,1,0,0,0,2,1000013,1000013,0,1500000,863$$`.
    ///
    ///   [0] prefix        [1] UTC time HHMMSS   [2] UTC date DDMMYY
    ///   [3] locked source [4] override          [5] virtual enabled
    ///   [6] discovery     [7] CAN mode          [8] odometer (the value in use)
    ///   [9...] one field per source slot, in priority order
    ///
    /// The previous builder got eight of these thirteen fields wrong — it put "1" where the UTC time
    /// belongs, never sent a date or an odometer, and emitted a single source value, so it could
    /// never have shown a flip.
    ///
    /// `sourceRaws` are already in wire units (x10 km); pass "0" for a slot that is not present,
    /// which is what the capture shows for an absent source.
    static func odoReport(prefix: String = "LO",
                          date: Date = Date(),
                          lockedSlot: Int?,
                          overrideActive: Bool,
                          virtualEnabled: Bool,
                          discoveryActive: Bool,
                          canMode: Int,
                          odometerRaw: Int,
                          sourceRaws: [String]) -> String {
        let (hhmmss, ddmmyy) = utcTokens(date)
        // The app reads this with Int(field); it treats a non-numeric value as "unlocked" (nil).
        // 0 is the firmware's own "not locked" marker in the capture, so use it rather than a blank.
        let locked = lockedSlot.map { $0 + 1 } ?? 0      // 1-based, matching OdoSourceEntry.commandValue
        let f = [prefix, hhmmss, ddmmyy, "\(locked)",
                 overrideActive ? "1" : "0",
                 virtualEnabled ? "1" : "0",
                 discoveryActive ? "1" : "0",
                 "\(canMode)", "\(odometerRaw)"] + sourceRaws
        return f.joined(separator: ",") + "$$"
    }

    /// Miles -> the raw x10 km integer the wire carries, same conversion the telemetry packet uses.
    static func rawOdometer(_ miles: Double) -> Int { Int((miles / milesPerRawOdo).rounded()) }

    /// DTC packet, as the real MT tracker sends it (protocol doc + 33,847 customer LD/SD packets):
    ///   LD,UTCTime,UTCDate,CANmode,DTCcount,MILstatus,DTC1DTC2…   (no faults: "LD,t,d,1,0,0," — empty list)
    /// The app (UtilParser) reads field 3 as the CAN mode, 4 as the count and 6 as the code list, and
    /// splits that list by mode: 1/2 = J1939, 8 hex per code (DM1: SPN, FMI, OC); anything else = OBD-II,
    /// 4 hex per code. Codes come in as OBD-II ("P0143") or J1939 ("SPN:FMI[:OC]", e.g. "110:0").
    /// (Was: LD,ign,rpm,0,count,0,blob — fields 1-3 were wrong, so the app read CAN mode 0 and never
    /// matched a J1939 tracker's code width.)
    /// Mirrors MTPacket.Dtc in the C# build.
    static func dtc(_ codes: [String], canMode: String, date: Date = Date()) -> String {
        let j1939 = canMode == "1" || canMode == "2"
        let encoded = codes.compactMap { j1939 ? encodeJ1939($0) : encodeObd2Code($0) }
        let (hhmmss, ddmmyy) = utcTokens(date)
        return ["LD", hhmmss, ddmmyy, canMode, "\(encoded.count)",
                encoded.isEmpty ? "0" : "1",            // MIL (check-engine lamp) on while faults are active
                encoded.joined()].joined(separator: ",")
    }

    /// J1939 equivalents for the sim's OBD-II fault buttons (same failure, J1939 SPN/FMI).
    private static let obdToJ1939: [String: String] = [
        "P0217": "110:0",    // engine over-temperature   -> SPN 110 Engine Coolant Temp, FMI 0 above normal
        "P0143": "3217:4",   // O2 sensor circuit low     -> SPN 3217 Aftertreatment Intake O2, FMI 4 voltage low
        "C0035": "904:2",    // wheel speed sensor        -> SPN 904 Front Axle Speed, FMI 2 erratic
        "U0101": "639:9",    // lost comm with TCM        -> SPN 639 J1939 Network #1, FMI 9 abnormal update rate
    ]

    /// J1939 DM1 entry, 4 bytes as 8 hex: SPN bits 0-7, SPN bits 8-15, (SPN bits 16-18 << 5 | FMI), OC (CM=0).
    private static func encodeJ1939(_ code: String) -> String? {
        var c = code.trimmingCharacters(in: .whitespaces).uppercased()
        if let mapped = obdToJ1939[c] { c = mapped }
        let p = c.split(separator: ":", omittingEmptySubsequences: false)
        guard p.count >= 2, let spn = Int(p[0]), let fmi = Int(p[1]) else { return nil }
        let oc = p.count > 2 ? (Int(p[2]) ?? 1) : 1
        let b = [spn & 0xFF, (spn >> 8) & 0xFF, (((spn >> 16) & 0x7) << 5) | (fmi & 0x1F), oc & 0x7F]
        return b.map { String(format: "%02X", $0) }.joined()
    }

    /// OBD-II code ("P0143") -> 4 hex; a J1939 "SPN:FMI" code cannot be shown on an OBD tracker -> nil.
    private static func encodeObd2Code(_ code: String) -> String? {
        let c = code.trimmingCharacters(in: .whitespaces).uppercased()
        return c.contains(":") ? nil : encodeObd2(c)
    }

    /// Encode an OBD-II code (e.g. "P0143") into its 4 hex chars.
    /// High 2 bits of nibble 0 = system (P=0,C=1,B=2,U=3), next 2 bits = first digit, then 3 hex digits.
    private static func encodeObd2(_ code: String) -> String {
        let sys: [Character: Int] = ["P": 0, "C": 1, "B": 2, "U": 3]
        let c = Array(code.uppercased())
        guard c.count == 5, let s = sys[c[0]], let d0 = c[1].hexDigitValue, d0 <= 3 else { return "0000" }
        let firstNibble = s * 4 + d0
        return String(firstNibble, radix: 16).uppercased() + String(c[2 ... 4])
    }

    private static func utcTokens(_ date: Date) -> (String, String) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let hhmmss = String(format: "%02d%02d%02d", c.hour!, c.minute!, c.second!)
        let ddmmyy = String(format: "%02d%02d%02d", c.day!, c.month!, c.year! % 100)
        return (hhmmss, ddmmyy)
    }

    /// Split a payload into the app's BLE chunk frames.
    /// Each frame = "$" + <total digit> + <current digit> + <1 reserved char> + <payload slice>;
    /// the assembled payload ends with "$$"; total/current are single HEX digits — the iOS/Android
    /// parsers both read them with radix 16, so we emit hex to match byte-exactly (≤9 chunks here).
    /// Encode a packet for the wire as Latin-1, falling back to UTF-8 only if a character cannot be
    /// represented. A real tracker sends single bytes, and some fields carry raw 0xFF filler — under
    /// UTF-8 that went out as C3 BF, so a MAC padded with three filler bytes arrived 15 bytes long
    /// instead of 12 and could never reproduce the device it was imitating. Latin-1 maps U+0000-U+00FF
    /// to 0x00-0xFF one to one, and every packet the simulator builds is otherwise ASCII, where the
    /// two encodings are byte-identical — so nothing else on the wire changes.
    /// It also makes the chunk arithmetic in `frame` honest: that slices by CHARACTER count, which
    /// only equals the byte count when one character is one byte.
    ///
    /// Anything above U+00FF cannot be put on the wire by a real tracker, so it is replaced with
    /// '?' (0x3F) — one per UTF-16 code unit, which is why an emoji yields two. That is exactly what
    /// `Encoding.GetEncoding(28591)` does in the C# build, and matching it matters: the previous
    /// version fell back to UTF-8 for the WHOLE string while C# silently substituted, so the same
    /// input produced different bytes on the two platforms. Written as a total function on purpose —
    /// the optional `data(using:)` API is what forced a fallback decision and caused that split.
    static func wireBytes(_ s: String) -> Data {
        Data(s.utf16.map { $0 <= 0xFF ? UInt8($0) : 0x3F })
    }

    static func frame(_ payload: String) -> [Data] {
        let body = Array(payload + "$$")
        let size = max(16, Int((Double(body.count) / 9.0).rounded(.up)))
        let slices = stride(from: 0, to: body.count, by: size).map {
            Array(body[$0 ..< min($0 + size, body.count)])
        }
        let total = slices.count
        return slices.enumerated().map { (i, slice) in
            // reserved char = '0' (app ignores index 3); hex digits match the apps' radix-16 parse
            wireBytes("$\(String(total, radix: 16))\(String(i, radix: 16))0" + String(slice))
        }
    }
}
