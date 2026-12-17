using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;

namespace MatrackSim.Core
{
    /// <summary>
    /// Builds legacy MT tracker ASCII packets and the BLE chunk framing the ELD app reassembles.
    ///
    /// Telemetry packets (LP/SP/LI/SI/LS/SS/LE/SE) all share ONE 17-field layout
    /// (confirmed from UtilParser.parsePacketGeneric, indices 0–16):
    ///   type,ign,rpm,speed(km/h),odo(×10 km),engHrs(×100),lat,lon,gpsLock(2|3),heading,HHMMSS,DDMMYY,ecm,fuel1,fuel2,sats,gpsSpeed
    /// The app converts: speed ÷1.60934 → mph, odometer ×0.0621371 → miles, engineHours ÷100.
    /// </summary>
    public static class MTPacket
    {
        private const double KmhPerMph = 1.60934;
        private const double MilesPerRawOdo = 0.0621371;   // miles = rawOdo * this  ⇒  rawOdo = miles / this

        public static string LivePosition(EngineState e) => Telemetry("LP", e, DateTime.UtcNow);
        public static string LivePosition(EngineState e, DateTime date) => Telemetry("LP", e, date);

        public static string SpeedChange(EngineState e) => Telemetry("LS", e, DateTime.UtcNow);
        public static string SpeedChange(EngineState e, DateTime date) => Telemetry("LS", e, date);

        public static string EngineEvent(EngineState e) => Telemetry("LE", e, DateTime.UtcNow);
        public static string EngineEvent(EngineState e, DateTime date) => Telemetry("LE", e, date);

        /// <summary>Ignition packet ("LI"): on == power-up (ign 1), off == shutdown (ign 0).</summary>
        public static string Ignition(EngineState e, bool on) => Ignition(e, on, DateTime.UtcNow);

        public static string Ignition(EngineState e, bool on, DateTime date) =>
            Telemetry("LI", e, date, on ? 1 : 0);

        private static string Telemetry(string prefix, EngineState e, DateTime date, int? ignitionOverride = null)
        {
            int ign = ignitionOverride ?? (e.IgnitionOn ? 1 : 0);
            int speedKmh = (int)Math.Round(e.SpeedMph * KmhPerMph, MidpointRounding.AwayFromZero);
            int rawOdo = (int)Math.Round(e.OdometerMiles / MilesPerRawOdo, MidpointRounding.AwayFromZero);
            int engHrsX100 = (int)Math.Round(e.EngineHours * 100, MidpointRounding.AwayFromZero);
            var (hhmmss, ddmmyy) = UtcTokens(date);
            // GPS receiver view (fields 6/7/8/15): without a fix a real tracker still sends a position -
            // a stale or approximate one - which is what makes the app's track jump back and forth.
            var gps = e.Gps != null
                ? e.Gps.Report(e)
                : new GpsReport { Latitude = e.Latitude, Longitude = e.Longitude, Lock = 3, Satellites = e.Satellites };
            var fields = new[]
            {
                prefix,                                                              // 0  type
                ign.ToString(CultureInfo.InvariantCulture),                         // 1  ignition
                e.Rpm.ToString(CultureInfo.InvariantCulture),                       // 2  rpm
                speedKmh.ToString(CultureInfo.InvariantCulture),                    // 3  speed km/h
                rawOdo.ToString(CultureInfo.InvariantCulture),                      // 4  odometer ×10 km
                engHrsX100.ToString(CultureInfo.InvariantCulture),                  // 5  engine hours ×100
                gps.Latitude.ToString("F6", CultureInfo.InvariantCulture),         // 6  latitude (receiver's view)
                gps.Longitude.ToString("F6", CultureInfo.InvariantCulture),        // 7  longitude
                gps.Lock.ToString(CultureInfo.InvariantCulture),                   // 8  GPS lock (2|3 = locked, 0 = no fix)
                e.HeadingDeg.ToString(CultureInfo.InvariantCulture),               // 9  heading
                hhmmss,                                                              // 10 HHMMSS utc
                ddmmyy,                                                              // 11 DDMMYY utc
                e.EcmActive ? "1" : "0",                                            // 12 ecm
                e.FuelLevelPct.ToString("F1", CultureInfo.InvariantCulture),       // 13 fuel tank 1 (%)
                e.FuelLevel2Pct.ToString("F1", CultureInfo.InvariantCulture),      // 14 fuel tank 2 (%)
                gps.Satellites.ToString(CultureInfo.InvariantCulture),             // 15 satellites
                e.GpsSpeedKmh.ToString(CultureInfo.InvariantCulture)               // 16 gps speed
            };
            // Fault injection: substitute any overridden field verbatim. Applied last so it can express
            // values the model itself cannot hold (the 4294967295 "unavailable" sentinel, a second ECU
            // odometer series, GPS lock 0 while moving).
            var faulted = e.FaultedFields(() => Rng.NextDouble());
            if (faulted.Count > 0)
                for (int i = 0; i < fields.Length; i++)
                    if (faulted.TryGetValue(i, out string ov)) fields[i] = ov;
            return string.Join(",", fields);
        }

        /// <summary>Version/VIN packet: LV,VIN,mcuHW,mcuFW,bleHW,bleFW,canMode,canMask,deviceMAC</summary>
        public static string Version(DeviceInfo d) =>
            string.Join(",", new[] { "LV", d.Vin, d.McuHW, d.McuFW, d.BleHW, d.BleFW, d.CanMode, d.CanMask, d.DeviceMAC });

        private static readonly Random Rng = new Random();

        /// <summary>
        /// Odometer-report packet - `LO,...$$` on 00FD firmware, `xO,...$$` on the older build.
        ///
        /// Layout copied from the ELD app's own parser, MatrackELD/Utils/OdoSource.swift: nine fixed
        /// header fields then a DYNAMIC source list. Verified field-for-field against Sandeep's 00FD
        /// capture LO,002910,010100,1,0,0,0,2,1000013,1000013,0,1500000,863$$.
        ///   [0] prefix [1] UTC time [2] UTC date [3] locked [4] override [5] virtual
        ///   [6] discovery [7] CAN mode [8] odometer in use, then one field per source slot.
        /// Mirrors MTPacket.odoReport in the Swift build.
        /// </summary>
        public static string OdoReport(string prefix, DateTime date, int? lockedSlot,
                                       bool overrideActive, bool virtualEnabled, bool discoveryActive,
                                       int canMode, int odometerRaw, IReadOnlyList<string> sourceRaws)
        {
            var (hhmmss, ddmmyy) = UtcTokens(date);
            // The app reads this with Int(field); 0 is the firmware's own "not locked" marker in the
            // capture, so use it rather than a blank. 1-based, matching OdoSourceEntry.commandValue.
            int locked = lockedSlot.HasValue ? lockedSlot.Value + 1 : 0;
            var f = new List<string>
            {
                prefix, hhmmss, ddmmyy, locked.ToString(CultureInfo.InvariantCulture),
                overrideActive ? "1" : "0", virtualEnabled ? "1" : "0", discoveryActive ? "1" : "0",
                canMode.ToString(CultureInfo.InvariantCulture),
                odometerRaw.ToString(CultureInfo.InvariantCulture)
            };
            f.AddRange(sourceRaws);
            return string.Join(",", f) + "$$";
        }

        /// <summary>Miles -> the raw x10 km integer the wire carries. Mirrors MTPacket.rawOdometer.</summary>
        public static int RawOdometer(double miles) =>
            (int)Math.Round(miles / MilesPerRawOdo, MidpointRounding.AwayFromZero);

        /// <summary>
        /// DTC packet, as the real MT tracker sends it (protocol doc + 33,847 customer LD/SD packets):
        ///   LD,UTCTime,UTCDate,CANmode,DTCcount,MILstatus,DTC1DTC2…   (no faults: "LD,t,d,1,0,0," — empty list, then $$)
        /// The app (UtilParser) reads the code list by CAN mode: 1/2 = J1939, 8 hex per code (DM1: SPN, FMI, OC);
        /// 3–6 = OBD-II, 4 hex per code. Any other mode → the app ignores the list.
        /// Codes may be OBD-II ("P0143") or J1939 ("SPN:FMI[:OC]", e.g. "110:0"); each is encoded for the CAN mode.
        /// (Was: LD,ign,rpm,0,count,0,blob — fields 1–3 were wrong, so the app read CAN mode 0 and ignored the codes.)
        /// </summary>
        public static string Dtc(IReadOnlyList<string> codes, string canMode) => Dtc(codes, canMode, DateTime.UtcNow);

        public static string Dtc(IReadOnlyList<string> codes, string canMode, DateTime date)
        {
            bool j1939 = canMode == "1" || canMode == "2";
            var encoded = codes.Select(c => j1939 ? EncodeJ1939(c) : EncodeObd2Code(c)).Where(x => x != null).ToList();
            var (hhmmss, ddmmyy) = UtcTokens(date);
            return string.Join(",", new[]
            {
                "LD", hhmmss, ddmmyy, canMode,
                encoded.Count.ToString(CultureInfo.InvariantCulture),
                encoded.Count > 0 ? "1" : "0",            // MIL (check-engine lamp) on while faults are active
                string.Concat(encoded)                     // empty when no faults → trailing comma, like the tracker
            });
        }

        /// <summary>J1939 equivalents for the sim's OBD-II fault buttons (same failure, J1939 SPN/FMI).</summary>
        private static readonly Dictionary<string, string> ObdToJ1939 = new Dictionary<string, string>
        {
            { "P0217", "110:0" },   // engine over-temperature   → SPN 110 Engine Coolant Temp, FMI 0 above normal
            { "P0143", "3217:4" },  // O2 sensor circuit low     → SPN 3217 Aftertreatment Intake O2, FMI 4 voltage low
            { "C0035", "904:2" },   // wheel speed sensor        → SPN 904 Front Axle Speed, FMI 2 erratic
            { "U0101", "639:9" },   // lost comm with TCM        → SPN 639 J1939 Network #1, FMI 9 abnormal update rate
        };

        /// <summary>J1939 DM1 entry, 4 bytes as 8 hex: SPN bits 0–7, SPN bits 8–15, (SPN bits 16–18 &lt;&lt; 5 | FMI), OC (CM=0).</summary>
        private static string EncodeJ1939(string code)
        {
            string c = (code ?? "").Trim().ToUpperInvariant();
            if (ObdToJ1939.TryGetValue(c, out var mapped)) c = mapped;
            var p = c.Split(':');
            if (p.Length < 2 || !int.TryParse(p[0], NumberStyles.Integer, CultureInfo.InvariantCulture, out int spn)
                || !int.TryParse(p[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out int fmi)) return null;
            int oc = p.Length > 2 && int.TryParse(p[2], NumberStyles.Integer, CultureInfo.InvariantCulture, out int o) ? o : 1;
            byte b1 = (byte)(spn & 0xFF), b2 = (byte)((spn >> 8) & 0xFF), b3 = (byte)((((spn >> 16) & 0x7) << 5) | (fmi & 0x1F)), b4 = (byte)(oc & 0x7F);
            return b1.ToString("X2", CultureInfo.InvariantCulture) + b2.ToString("X2", CultureInfo.InvariantCulture)
                 + b3.ToString("X2", CultureInfo.InvariantCulture) + b4.ToString("X2", CultureInfo.InvariantCulture);
        }

        /// <summary>OBD-II code ("P0143") → 4 hex; J1939 "SPN:FMI" codes can't be shown on an OBD tracker → null.</summary>
        private static string EncodeObd2Code(string code)
        {
            string c = (code ?? "").Trim().ToUpperInvariant();
            if (c.Contains(":")) return null;
            return EncodeObd2(c);
        }

        /// <summary>
        /// Encode an OBD-II code (e.g. "P0143") into its 4 hex chars.
        /// High 2 bits of nibble 0 = system (P=0,C=1,B=2,U=3), next 2 bits = first digit, then 3 hex digits.
        /// </summary>
        private static string EncodeObd2(string code)
        {
            var sys = new Dictionary<char, int> { { 'P', 0 }, { 'C', 1 }, { 'B', 2 }, { 'U', 3 } };
            string upper = code.ToUpperInvariant();
            char[] c = upper.ToCharArray();
            if (c.Length != 5 || !sys.TryGetValue(c[0], out int s)) return "0000";
            int d0 = HexDigitValue(c[1]);
            if (d0 < 0 || d0 > 3) return "0000";
            int firstNibble = s * 4 + d0;
            return firstNibble.ToString("X", CultureInfo.InvariantCulture) + upper.Substring(2, 3);
        }

        /// <summary>Mirror of Swift's Character.hexDigitValue: 0–9/A–F/a–f → value, else -1.</summary>
        private static int HexDigitValue(char ch)
        {
            if (ch >= '0' && ch <= '9') return ch - '0';
            if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
            if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
            return -1;
        }

        private static (string, string) UtcTokens(DateTime date)
        {
            DateTime u = date.ToUniversalTime();
            string hhmmss = string.Format(CultureInfo.InvariantCulture, "{0:D2}{1:D2}{2:D2}", u.Hour, u.Minute, u.Second);
            string ddmmyy = string.Format(CultureInfo.InvariantCulture, "{0:D2}{1:D2}{2:D2}", u.Day, u.Month, u.Year % 100);
            return (hhmmss, ddmmyy);
        }

        /// <summary>
        /// Split a payload into the app's BLE chunk frames.
        /// Each frame = "$" + &lt;total digit&gt; + &lt;current digit&gt; + &lt;1 reserved char&gt; + &lt;payload slice&gt;;
        /// the assembled payload ends with "$$"; total/current are single HEX digits — the iOS/Android
        /// parsers both read them with radix 16, so we emit hex to match byte-exactly (≤9 chunks here).
        /// </summary>
        /// <summary>
        /// Encode a packet for the wire as Latin-1, so one character is one byte.
        /// A real tracker sends single bytes and some fields carry raw 0xFF filler; under UTF-8 each
        /// 0xFF went out as C3 BF, so a MAC padded with three filler bytes arrived 15 bytes long
        /// instead of 12. Latin-1 maps U+0000-U+00FF to 0x00-0xFF one to one, and every packet the
        /// simulator builds is otherwise ASCII where the two encodings are byte-identical — so
        /// nothing else on the wire changes. It also makes Frame's chunk arithmetic honest: it
        /// slices by CHARACTER count, which only equals the byte count at one byte per character.
        /// Anything above U+00FF cannot be put on the wire by a real tracker, so it is replaced with
        /// '?' (0x3F) — one per UTF-16 code unit, which is why an emoji yields two. Swift spells the
        /// same rule out by hand rather than relying on an encoder fallback, because its optional
        /// `data(using:)` API previously fell back to UTF-8 for the whole string while this side
        /// substituted, giving different wire bytes for the same input.
        /// Mirrors MTPacket.wireBytes in the Swift build — verified byte-for-byte in both selftests.
        /// </summary>
        public static byte[] WireBytes(string s) => Latin1.GetBytes(s);

        /// <summary>
        /// Latin-1: one char == one byte. Public because the ESP32 transport writes each frame as a text
        /// LINE, so this encoding decides the bytes the board forwards; UTF-8 turned a 0xFF filler into
        /// C3 BF and the phone saw a different packet over ESP32 than it did over BLE.
        /// </summary>
        public static readonly Encoding Latin1 = Encoding.GetEncoding(28591);   // ISO-8859-1

        public static List<byte[]> Frame(string payload)
        {
            char[] body = (payload + "$$").ToCharArray();
            int size = Math.Max(16, (int)Math.Ceiling(body.Length / 9.0));
            var slices = new List<char[]>();
            for (int start = 0; start < body.Length; start += size)
            {
                int end = Math.Min(start + size, body.Length);
                var slice = new char[end - start];
                Array.Copy(body, start, slice, 0, end - start);
                slices.Add(slice);
            }
            int total = slices.Count;
            var frames = new List<byte[]>(total);
            for (int i = 0; i < total; i++)
            {
                // reserved char = '0' (app ignores index 3); hex digits match the apps' radix-16 parse
                string frame = "$" + total.ToString("x", CultureInfo.InvariantCulture)
                                   + i.ToString("x", CultureInfo.InvariantCulture)
                                   + "0" + new string(slices[i]);
                frames.Add(WireBytes(frame));
            }
            return frames;
        }
    }
}
