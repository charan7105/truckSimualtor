using System;

namespace MatrackSim.Core
{
    /// <summary>
    /// All simulator behavior is driven by this config — nothing important is hardcoded.
    /// Defaults are realistic for a typical drive; the UI and scenarios override as needed.
    /// </summary>
    public class SimConfig
    {
        // Timing
        /// <summary>How often a live packet is emitted (seconds of sim time).</summary>
        public double PacketIntervalSec = 1.0;
        /// <summary>
        /// Multiplies the passage of sim time (2.0 = engine hours/odometer accrue twice as fast).
        /// NOTE: HOS *duration* clocks in the app run on real wall-clock; this only affects the
        /// odometer/engine-hours we report, not the app's 11/14/70h timers. Documented limitation.
        /// </summary>
        public double TimeMultiplier = 1.0;
        /// <summary>
        /// Internal time compression while driving a planned route, so the truck visibly crosses the
        /// map (1.0 = real time, far too slow to watch). Kept modest so the map motion reads natural
        /// relative to the displayed speed; the mph SPEED control still sets the pace.
        /// </summary>
        public double RouteTimeScale = 5;

        // Driving dynamics
        public double TargetSpeedMph = 65;
        public double AccelMphPerSec = 4;
        public double DecelMphPerSec = 7;
        public int IdleRpm = 750;
        /// <summary>rpm = idleRpm + speedMph * rpmPerMph  (rough engine model)</summary>
        public double RpmPerMph = 26;

        // DRIVE MY DAY (F3) — one-click full-day trip with baked-in event violations
        public double DayCruiseMph = 68;
        public double SpeedingViolationMph = 82;
        public double ViolationEveryMiles = 75;
        public double IdleStopSec = 45;

        // Starting telemetry
        public double StartOdometerMiles = 25_000;
        public double StartEngineHours = 4_352.5;
        public double StartFuelPct = 30;              // start low so a short leg reaches the low-fuel warning
        /// <summary>%/mile fuel burn while moving. High on purpose: a short leg (~50 mi) hits the warning
        /// and ~100 mi empties the tank, so testers reliably reach the "open the Fuel App / refuel" flow.</summary>
        public double FuelBurnPctPerMile = 0.3;
        /// <summary>Tank-1 % at/under which the sim raises the "low fuel — open the Fuel App" prompt.</summary>
        public double LowFuelWarnPct = 15;

        // Network / transport effects (0–100 = percent)
        public double PacketLossPct = 0;
        public double DuplicatePct = 0;
        public double OutOfOrderPct = 0;
        /// <summary>Extra random delay added before sending each packet (ms).</summary>
        public double ExtraDelayMs = 0;
        /// <summary>
        /// Emulated BLE signal strength 0–100 (100 = full). Weak signal is modeled as added LATENCY
        /// (ExtraDelayMs), NOT packet loss — real BLE retransmits at the link layer. 0 = out of range.
        /// (macOS/Windows expose no TX-power API, so true RSSI can't be lowered; latency emulates the link.)
        /// </summary>
        public double SignalPct = 100;
        /// <summary>
        /// F1 flow control: when true, the live stream waits for the app's $ACK before sending the next
        /// packet (true ACK-gated cadence); when false (default) it streams on PacketIntervalSec. Off by
        /// default because real-tracker ACK gating is unconfirmed — this lets devs exercise both modes.
        /// </summary>
        public bool AckGatedCadence = false;

        // Disconnect / reconnect / stored backlog
        /// <summary>When a disconnect scenario fires, how long to stay disconnected (sim seconds).</summary>
        public double ReconnectDelaySec = 600;
        /// <summary>Packets buffered while disconnected, replayed (as stored 'S' packets) on reconnect.</summary>
        public int StoredBacklogCount = 0;
        /// <summary>
        /// F1 out-of-range outage: how long to go silent. The ELD app only DISCONNECTS after ~75s of
        /// silence (15s+30s+30s retry escalation), so ≥80 = a real disconnect+reconnect; 15–75 = a stall demo.
        /// </summary>
        public double RangeOutageSec = 140;
        /// <summary>
        /// The silence the app actually needs before it drops the link — NOT the 75-80s this repo
        /// assumed. packetTimeoutInterval = 15.0 in BleClass is the timer PERIOD, not the threshold:
        /// handle30SecondTimeout needs 30s since the last packet, every readdata retry re-arms
        /// lastPacketDate, and handleMaxRetries only fires at readDataTryCount == 3. Best case ~90s,
        /// realistically ~120s. An 80s outage therefore never disconnected anything — the F1
        /// reconnect->stored-replay demo silently degraded into a stall demo.
        /// ponytail: read from app source, not timed on a device; retime if the app's retries change.
        /// </summary>
        public double AppDisconnectsAfterSec = 130;

        // ---- Stored replay (Unassigned Driving) -------------------------------------------------
        /// <summary>Lead-in after the disconnect before the recorded drive starts.</summary>
        /// <summary>
        /// How long after the link drops the app finally CLOSES the driver's open Driving event.
        /// Verified in the iOS app: 300s of zero speed + a 65s grace + the 1s monitor tick. This is the
        /// number that matters, not the disconnect — the app stamps the closing On-Duty event when the
        /// grace expires and reports the Driving window as ending THERE. Stored packets stamped before
        /// it are classified as already assigned to the logged-in driver and produce nothing at all.
        /// ponytail: measured from app source, not a device run; re-check if the app's timers change.
        /// </summary>
        public double AppDrivingCloseSec = 370;
        /// <summary>Lead-in before a recorded drive begins. Must clear <see cref="AppDrivingCloseSec"/>.</summary>
        public double StoredReplayLeadInSec = 420;
        /// <summary>
        /// The outage must OUTLAST the app's Driving→On-Duty close — 300s of zero speed plus a 65s
        /// grace — so the open driving event ends at the disconnect, before the recorded drive begins.
        /// Shorter and the event stays open and swallows the dump. Wall-clock; not compressible.
        /// </summary>
        public double StoredReplayMinOutageSec = 395;
        /// <summary>
        /// Flash depth for the offline recorder. A real MT tracker logs to flash whenever no phone is
        /// connected and hands the backlog over on the next `readstr`; without a recorder the sim loses
        /// every mile driven offline and answers "SAVED PACKET COUNT:0". ~83 min at 1s/packet.
        /// </summary>
        public int StoredFlashCapacity = 5_000;
        /// <summary>
        /// How often the offline recorder writes a flash record, in seconds.
        ///
        /// 30 MINUTES, confirmed by Teja (2026-10-26) as what the real tracker does: while the phone
        /// is disconnected it creates one stored packet every half hour. This replaces an earlier
        /// 30-SECOND guess which was 60x too fast, so an offline drive produced a flood of packets no
        /// real tracker would send.
        ///
        /// Adjustable because 30 minutes per packet is unusable for a quick test.
        /// </summary>
        public double StoredRecordIntervalSec = 1800;

        // ---- Fault injection --------------------------------------------------------------------
        /// <summary>
        /// Seconds added to the UTC stamped into fields 10/11 of every live packet. The app compares
        /// the packet clock against the phone's and raises Timing malfunction "T" past its tolerance —
        /// the fastest unambiguous malfunction the simulator can provoke. 0 = clean.
        /// </summary>
        public double TimeSkewSec = 0;
        /// <summary>
        /// Field 4 value for the "unavailable" sentinel a tracker reports with no ECU odometer. The app
        /// skips the field and keeps the previous value — visible only in a stored dump, never live.
        /// </summary>
        public const string OdometerUnavailableSentinel = "4294967295";
        /// <summary>The app treats speed >= 5 mph as moving; motion-gated faults use the same line.</summary>
        public const double MovingThresholdMph = 5;
        /// <summary>
        /// The instant the "future dated" stored dump stamps every packet at. The app refuses a
        /// stored packet whose time is a year or more from now (REQ-940), so this must sit well past
        /// that line — 2030 is roughly four years out and unambiguous in a log.
        /// </summary>
        /// <summary>
        /// Speed the stored dump drives at, in mph. Must be above the app's 5 mph movement line: the
        /// dump used to leave the engine at 0, so every stored packet took the app's
        /// `speed &lt;= 5 &amp;&amp; ignition == 1` on-duty branch and the driving branch was never exercised.
        /// </summary>
        public double StoredDumpSpeedMph = 60;

        public static readonly DateTime FutureStoredPacketDate =
            new DateTime(2030, 1, 1, 0, 0, 0, DateTimeKind.Utc);

        // ---- Odometer sources (Sandeep, 13 Nov 2026) ------------------------------------------
        // Mirrors SimConfig.odoSources in the Swift build. Two sources ON at DIFFERENT offsets by
        // default: with both reading the same number a flip is invisible, which is exactly what the
        // 00FD capture showed (...,1000013,1000013,...).
        public System.Collections.Generic.List<OdoSourceConfig> OdoSources =
            new System.Collections.Generic.List<OdoSourceConfig>
            {
                new OdoSourceConfig(true,      0),   // PGN 65248       - priority 1, reads the truth
                new OdoSourceConfig(true,   3700),   // PGN 65217 SA17  - priority 2
                new OdoSourceConfig(false,  7400),   // PGN 65217 SA0   - priority 3
                new OdoSourceConfig(false, -1250),   // Virtual (GPS)   - overrides all
            };
        /// <summary>Alternate the live odometer between the top two sources (the customer's flip).</summary>
        public bool OdoFlipEnabled = false;
        /// <summary>Seconds between flips. 21 s is the median gap in the customer capture.</summary>
        public double OdoFlipIntervalSec = 21;
        /// <summary>Slot the firmware has locked on, or null. This is the 00FD fix under test.</summary>
        public int? OdoLockedSlot = null;
        /// <summary>Field 7 of the odo report. 2 = J1939, matching the 00FD sample.</summary>
        public int OdoCanMode = 2;

        /// <summary>
        /// GPS receiver simulation (CONNECTION panel -> Signal tab). Locked = the original behaviour.
        /// NoFix/Weak/Auto put lock 0/2, few satellites and a WRONG nearby position (frozen / behind /
        /// scatter) into live AND stored packets - the "track jumps backward, then snaps back on re-lock"
        /// field issue. Mirrors SimConfig.gps in the Swift build.
        /// </summary>
        public GpsSettings Gps = new GpsSettings();
        /// <summary>
        /// Prefix for the odo report. 00FD sends LO, which is the default. BUT the ELD app only
        /// dispatches on "XO," (BleClass) and its parser rejects anything whose first field is not
        /// "XO" (MatrackELD/Utils/OdoSource.swift) - checked in the current build and r5176. So LO is
        /// correct firmware behaviour but the phone drops it silently.
        /// </summary>
        public string OdoReportPrefix = "LO";

        // ---- Hard limits on operator-entered telemetry -----------------------------------------
        /// <summary>
        /// Ceilings for the TEST SETUP fields. MTPacket converts miles to a raw x10-km int, so a
        /// non-finite or astronomically large value breaks the packet builder — and the value is
        /// persisted, so it would repeat on every launch. These also match the widths the app's FMCSA
        /// output file allows, so the sim can never set a number the output silently rewrites.
        /// </summary>
        public const double MaxOdometerMiles = 9_999_999;
        public const double MaxEngineHours = 99_999.9;

        public static bool IsValidOdometer(double miles) =>
            !double.IsNaN(miles) && !double.IsInfinity(miles) && miles >= 0 && miles <= MaxOdometerMiles;
        public static bool IsValidEngineHours(double hours) =>
            !double.IsNaN(hours) && !double.IsInfinity(hours) && hours >= 0 && hours <= MaxEngineHours;
        /// <summary>F2 stored-dump repro: count + cadence. ~80 @ 0.5s reproduces Harshith's fast-dump disconnect; 1.0s is safe.</summary>
        public int StoredDumpCount = 80;
        public double StoredDumpCadenceSec = 0.5;

        // HOS cycle (for cycle-exhaustion/reset scenarios)
        public double CycleDriveLimitHours = 11;
        public double CycleShiftLimitHours = 14;
        public double CycleWeeklyLimitHours = 70;

        // Identity (device info defaults live in DeviceInfo)
        public string AdvertisedName = "ELD-MA";

        // ── ESP32 serial transport (new) ─────────────────────────────────────
        public enum Transport { Ble, Esp32Serial }
        /// <summary>Which radio the sim uses: built-in WinRT BLE, or the ESP32 over USB serial.</summary>
        public Transport Link = Transport.Ble;
        /// <summary>COM port (Windows) / tty path (macOS) of the ESP32. Chosen in the UI.</summary>
        public string SerialPortName = "";
        /// <summary>Currently-applied ESP32 TX power in dBm (echoed by "#txpower ok").</summary>
        public int TxPowerDbm = 9;

        // Signal% (0–100) → TX power (dBm). Linear across the C3 step range, snapped by the firmware.
        //   100% → +9 (near/full) · 25% (POOR) → ~-6 · 0% → -12 (out of range).
        public static int SignalPctToDbm(double pct)
        {
            double dbm = -12 + (Math.Max(0, Math.Min(100, pct)) / 100.0) * 21.0;   // -12..+9
            return (int)Math.Round(dbm / 3.0, MidpointRounding.AwayFromZero) * 3;   // snap to 3-dBm grid
        }

        public static SimConfig Default => new SimConfig();
    }
}
