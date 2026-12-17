using System;
using System.Collections.Generic;
using System.Globalization;

namespace MatrackSim.Core
{
    /// <summary>One emitted item on the wire (what the tracker would send the app).</summary>
    public struct Emitted
    {
        public enum Kind { Live, Stored, Ignition, Raw, Malformed }
        public string Wire;
        public Kind ItemKind;

        public Emitted(string wire, Kind kind)
        {
            Wire = wire;
            ItemKind = kind;
        }
    }


    /// <summary>
    /// Deterministically simulates a scenario tick-by-tick and returns the exact wire sequence.
    /// Shares the real packet builders (MTPacket) so output is byte-identical to the live sim.
    /// </summary>
    /// <summary>
    /// Wire-packet helpers shared by the offline recorder, the stored dump and the self-test.
    /// This used to also run a catalogue of twelve scenarios; every one turned out to be a dashboard
    /// control with extra steps, and the duplicate path is how the Unassigned Driving timing shipped
    /// broken while its own self-test stayed green.
    /// </summary>
    public static class WireBuilder
    {
        

        // MARK: helpers
        

        

        public static string ToStored(string live)
        {
            if (string.IsNullOrEmpty(live) || live[0] != 'L') return live;
            return "S" + live.Substring(1);
        }

        /// <summary>
        /// Split a flash backlog into what the app can actually use and what it would silently discard.
        ///
        /// The app does NOT treat the disconnect as the boundary: it keeps the driver's Driving event
        /// open for appDrivingCloseSec after the link drops, then stamps the closing On-Duty event when
        /// that grace expires and reports the Driving window as ending THERE. Records stamped inside
        /// that window are classified as already assigned and produce nothing — no Unassigned Driving
        /// Period, no error, no UI. Unparseable records are kept, never silently dropped.
        /// </summary>
        public static (List<Emitted> Keep, int Dropped) DeliverableStored(
            List<Emitted> records, DateTime outageStart, double appDrivingCloseSec)
        {
            var cutoff = outageStart.AddSeconds(appDrivingCloseSec);
            var keep = new List<Emitted>();
            foreach (var em in records)
            {
                var utc = UtcOf(em.Wire);
                if (!utc.HasValue || utc.Value >= cutoff) keep.Add(em);
            }
            return (keep, records.Count - keep.Count);
        }

        /// <summary>
        /// Read the odometer / engine hours / position back off a telemetry packet, so the caller can
        /// advance the live engine to exactly where a recorded drive ended and the stored dump and the
        /// live stream never disagree about how far the truck has gone.
        /// </summary>
        public static (double OdometerMiles, double EngineHours, double Latitude, double Longitude)? TelemetryOf(string wire)
        {
            if (string.IsNullOrEmpty(wire)) return null;
            var f = wire.Split(',');
            var inv = System.Globalization.CultureInfo.InvariantCulture;
            if (f.Length <= 7) return null;
            if (!double.TryParse(f[4], System.Globalization.NumberStyles.Float, inv, out double rawOdo)) return null;
            if (!double.TryParse(f[5], System.Globalization.NumberStyles.Float, inv, out double rawHrs)) return null;
            if (!double.TryParse(f[6], System.Globalization.NumberStyles.Float, inv, out double lat)) return null;
            if (!double.TryParse(f[7], System.Globalization.NumberStyles.Float, inv, out double lon)) return null;
            return (rawOdo * 0.0621371, rawHrs / 100.0, lat, lon);
        }

        /// <summary>
        /// Parse the UTC a telemetry packet carries back out of the wire (fields 10 = HHMMSS, 11 = DDMMYY).
        /// Used by the self-test to prove stored packets are stamped inside the outage window.
        /// </summary>
        public static DateTime? UtcOf(string wire)
        {
            if (string.IsNullOrEmpty(wire)) return null;
            var f = wire.Split(',');
            if (f.Length <= 11 || f[10].Length != 6 || f[11].Length != 6) return null;
            if (DateTime.TryParseExact(f[10] + " " + f[11], "HHmmss ddMMyy",
                                       System.Globalization.CultureInfo.InvariantCulture,
                                       System.Globalization.DateTimeStyles.AssumeUniversal
                                     | System.Globalization.DateTimeStyles.AdjustToUniversal,
                                       out DateTime parsed))
                return parsed;
            return null;
        }

        /// <summary>
        /// Stamp for a stored packet recorded DURING an outage that began at `start`.
        ///
        /// The old behaviour backdated every packet into the minutes immediately BEFORE the disconnect,
        /// which is exactly the span the ELD app has already attributed to the logged-in driver — so all
        /// of them were classified as assigned and no Unassigned Driving Period was ever produced. Anchor
        /// the recorded drive to the start of the outage instead, where nothing is attributed to anyone.
        /// </summary>
        public static DateTime Recorded(int i, double dt, DateTime start)
        {
            return start.AddSeconds(i * dt);
        }

        /// <summary>
        /// Stamp for record i of count, spaced dt apart and ENDING at the connect moment. The last
        /// record lands on "now": a real backlog runs right up to the moment the phone connects, and
        /// the app reads the newest record as where the truck was when it arrived.
        /// Mirrors WireBuilder.backdated in the Swift build.
        /// </summary>
        public static DateTime Backdated(int i, int count, double dt)
        {
            return DateTime.UtcNow.AddSeconds(-(double)(count - 1 - i) * dt);
        }

        /// <summary>
        /// F2: the exact wire sequence a real `readstr` dump produces — N stored 'S' packets + footers.
        /// Played back at a configurable cadence to reproduce the fast-dump disconnect (≈0.5s breaks, 1s is fine).
        /// </summary>
        /// <summary>
        /// How a stored dump should deviate from a normal one, for the REQ-940 / REQ-942 test cases.
        /// StampedAt replaces the usual backdating so every packet carries one chosen instant.
        /// RepeatEachPacket emits every packet twice back to back — the app's only packet-level
        /// de-dup compares against the IMMEDIATELY previous stored packet, so adjacency matters.
        /// </summary>
        public sealed class StoredDumpOptions
        {
            public DateTime? StampedAt;
            public bool RepeatEachPacket;
            /// <summary>
            /// Where the backlog starts counting from. Defaults to the config's starting telemetry,
            /// but the live sim passes its CURRENT odometer/hours so the recorded drive continues the
            /// truck the app has already been watching instead of restarting it somewhere else.
            /// </summary>
            public double? StartOdometerMiles;
            public double? StartEngineHours;
            public static StoredDumpOptions Normal => new StoredDumpOptions();

            /// <summary>
            /// A COPY with the start telemetry filled in. This type is a class here and a struct in
            /// Swift, where assignment already copies; filling the defaults in place would pin one
            /// dump's odometer into a caller's object and change the next dump — behaviour the Swift
            /// build cannot reproduce. Returning a copy keeps the two platforms identical.
            /// </summary>
            public StoredDumpOptions WithStart(double odometerMiles, double engineHours)
            {
                return new StoredDumpOptions
                {
                    StampedAt = this.StampedAt,
                    RepeatEachPacket = this.RepeatEachPacket,
                    StartOdometerMiles = this.StartOdometerMiles ?? odometerMiles,
                    StartEngineHours = this.StartEngineHours ?? engineHours,
                };
            }
        }

        /// <summary>
        /// Where the LIVE engine must stand once a backlog has been handed to the app: at or past
        /// the newest stored record, never behind it. Pulled out of DumpStoredPackets so both
        /// selftests can exercise the carry-forward itself rather than only the packet builder.
        /// Mirrors WireBuilder.carryForward in the Swift build.
        /// </summary>
        public static (double OdometerMiles, double EngineHours) CarryForward(
            List<Emitted> batch, double odometerMiles, double engineHours)
        {
            // Emitted is a STRUCT, so FindLast(...) != null does not compile — index it.
            int idx = batch.FindLastIndex(x => x.ItemKind == Emitted.Kind.Stored);
            if (idx < 0) return (odometerMiles, engineHours);
            var end = TelemetryOf(batch[idx].Wire);
            if (end == null) return (odometerMiles, engineHours);
            return (Math.Max(odometerMiles, end.Value.OdometerMiles),
                    Math.Max(engineHours, end.Value.EngineHours));
        }

        public static List<Emitted> StoredDump(int count, SimConfig config, StoredDumpOptions options = null)
        {
            var optsEarly = options ?? StoredDumpOptions.Normal;
            var e = new EngineState();
            e.OdometerMiles = optsEarly.StartOdometerMiles ?? config.StartOdometerMiles;
            e.EngineHours = optsEarly.StartEngineHours ?? config.StartEngineHours;
            e.FuelLevelPct = config.StartFuelPct;
            e.IdleRpmConfig = config.IdleRpm;
            e.RpmPerMphConfig = config.RpmPerMph;
            // A backlog does NOT burn fuel. At 30-minute spacing each record covers ~30 miles, which
            // at the normal burn rate empties a 30% tank by the THIRD record — so 77 of an 80-record
            // dump reported 0% and the app was told the truck drove two days on an empty tank.
            // Modelling refuelling across a backlog is not what this dump is for; holding the level
            // is the honest reading. EngineState.Advance clamps at 0, so nothing ever flagged it.
            e.FuelBurnPctPerMile = 0;
            e.IgnitionOn = true;
            // A stored packet with speed 0 takes the app's on-duty branch; the driving branch needs
            // speed >= 5. Without this every dump exercised only half the stored-packet handling.
            e.SpeedMph = config.StoredDumpSpeedMph;
            // Flash records, NOT live packets. The old spacing was PacketIntervalSec — one SECOND
            // apart — so "80 stored packets" covered the last 80 seconds instead of the last 40
            // hours. Every one then landed inside the driving event the app still has open
            // (AppDrivingCloseSec), was classified as already assigned, and produced no Unassigned
            // Driving Period. A real tracker writes one record every StoredRecordIntervalSec.
            double dt = config.StoredRecordIntervalSec;
            // GPS simulation: with a non-LOCKED GPS mode the dump's truck really drives along its heading
            // (it used to sit still), so lost-fix records have a true track to be wrong against.
            bool gpsSim = config.Gps != null && config.Gps.Mode != GpsFixMode.Locked;
            if (gpsSim) e.Gps = new GpsModel(config.Gps);
            var opts = options ?? StoredDumpOptions.Normal;
            var output = new List<Emitted>();
            int n = Math.Max(0, count);
            int last = n - 1;
            for (int i = 0; i < n; i++)
            {
                double milesBefore = e.OdometerMiles;
                e.Advance(dt);
                if (gpsSim)
                {
                    var (la, lo) = GpsModel.Offset(e.Latitude, e.Longitude, e.HeadingDeg, (e.OdometerMiles - milesBefore) * 1609.344);
                    e.Latitude = la; e.Longitude = lo;
                    e.Gps.Tick(e, dt);
                }
                // The newest record is the key going off: a tracker's final flash write before it
                // sleeps is a shutdown, so the backlog ends stopped rather than mid-drive at 60 mph.
                if (i == last) { e.SpeedMph = 0; e.IgnitionOn = false; }
                var at = opts.StampedAt ?? Backdated(i, count, dt);
                string wire = ToStored(i == last ? MTPacket.Ignition(e, false, at)
                                                 : MTPacket.LivePosition(e, at));
                output.Add(new Emitted(wire, Emitted.Kind.Stored));
                // Byte-identical repeat, immediately after — the only shape the app's de-dup looks for.
                if (opts.RepeatEachPacket) output.Add(new Emitted(wire, Emitted.Kind.Stored));
            }
            int sent = output.FindAll(x => x.ItemKind == Emitted.Kind.Stored).Count;
            output.Add(new Emitted("LAST_STORED_PACKET", Emitted.Kind.Raw));
            output.Add(new Emitted("SAVED PACKET COUNT:" + sent.ToString(CultureInfo.InvariantCulture), Emitted.Kind.Raw));
            return output;
        }

        // Backdated stored 'S' packets for a stored-replay / unassigned-driving scenario. NO footer here:
        // the readstr handler appends LAST_STORED_PACKET + the count AFTER the app reconnects, because that
        // post-reconnect readstr is the only state in which both apps run stored replay (and UDP) classification.
        /// <summary>
        /// `start` is the instant the BLE link drops; the recorded drive is stamped forward from there.
        /// Null keeps the legacy pre-disconnect backdating so the headless self-test keeps its shape.
        /// </summary>
        /// <summary>
        /// seedOdometer/seedEngineHours/seedLat/seedLon carry the LIVE engine's state. Without them the
        /// replay started from StartOdometerMiles while the live engine is persisted across launches, so
        /// the dump could sit hundreds of miles BELOW the live stream — the app writes milesinception
        /// from the stored packet but milesinceptionlatest from the live status, then re-seeds odoPowerup
        /// from the newest PowerUpShutdown row, putting milespowerup below milesinception in the output.
        /// </summary>
        
    }

    // MARK: - The 20 required scenarios
    
}
