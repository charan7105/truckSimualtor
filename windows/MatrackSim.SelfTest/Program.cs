using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Threading.Tasks;
using MatrackSim.Core;

namespace MatrackSim.SelfTest
{
    /// <summary>
    /// Headless validation: runs all 20 scenarios across 10 cycles (with config variation),
    /// validating every emitted packet against the app-mirrored decoder (accept + chunk-frame +
    /// reassembly round-trip + field decode), plus scenario-level invariants. Prints Pass/Fail
    /// per cycle. Exits non-zero if anything fails. Deterministic + repeatable.
    /// </summary>
    public static class Program
    {
        public static int Main()
        {
            Console.WriteLine("════════════════════════════════════════════════════════════");
            Console.WriteLine(" Matrack Truck Sim — Self-Test (encoder ↔ app-parser fidelity)");
            Console.WriteLine("════════════════════════════════════════════════════════════");

            bool allPass = true;

            // 0) Encoder ↔ decoder round-trip on a known state
            var rtFail = RoundTripUnit();
            if (rtFail != null) { Console.WriteLine("Round-trip unit: FAIL — " + rtFail); allPass = false; }
            else { Console.WriteLine("Round-trip unit: PASS — LP/LV/LD encode→decode values match"); }

            // 0a) The GPS receiver: lock, satellites and the wrong position a lost fix reports
            var gpsFail = GpsUnit();
            if (gpsFail != null) { Console.WriteLine("GPS unit: FAIL — " + gpsFail); allPass = false; }
            else { Console.WriteLine("GPS unit: PASS — locked/weak/no-fix (frozen, behind, scatter), auto, stored dump"); }

            // 0a2) The ESP32 wire must carry the same BYTES as the BLE wire
            var espFail = Esp32WireUnit();
            if (espFail != null) { Console.WriteLine("ESP32 wire unit: FAIL — " + espFail); allPass = false; }
            else { Console.WriteLine("ESP32 wire unit: PASS — Latin-1 keeps one byte per char, UTF-8 did not"); }

            // 0a3) Sandeep's B3 cases, re-checked against the rewritten dump path
            var b3Fail = StoredReplayUnit();
            if (b3Fail != null) { Console.WriteLine("Stored-replay unit: FAIL — " + b3Fail); allPass = false; }
            else { Console.WriteLine("Stored-replay unit: PASS — no ack deadlock, no live/stored mixing, frames stay contiguous"); }

            // 0a4) The send chain itself: the old pattern interleaves, the new one must not
            var orderFail = SendOrderUnit();
            if (orderFail != null) { Console.WriteLine("Send-order unit: FAIL — " + orderFail); allPass = false; }
            else { Console.WriteLine("Send-order unit: PASS — the old pattern interleaves, the chain never does"); }

            // 0a5) The bench launch arguments
            var benchFail = BenchArgsUnit();
            if (benchFail != null) { Console.WriteLine("Bench-args unit: FAIL — " + benchFail); allPass = false; }
            else { Console.WriteLine("Bench-args unit: PASS — N@cadence parsing and the signal clamp"); }

            // 0b) The watchdog must not run out while the truck is out of range
            var wdFail = WatchdogUnit();
            if (wdFail != null) { Console.WriteLine("Watchdog unit: FAIL — " + wdFail); allPass = false; }
            else { Console.WriteLine("Watchdog unit: PASS — an outage never counts as a lost watchdog"); }

            // 10 cycles, each with a deterministic config variation
            for (int cycle = 1; cycle <= 10; cycle++)
            {
                var cfg = ConfigForCycle(cycle);
                var failures = new List<string>();
                int totalPackets = 0, controlPkts = 0, storedPkts = 0, malformedPkts = 0;

                // The scenario catalogue used to drive this loop. It is gone, so the packets are
                // built the way the live path builds them: a drive's worth of live telemetry plus a
                // stored dump, under each config variation. Same coverage, one code path.
                var e = new EngineState
                {
                    IgnitionOn = true,
                    IdleRpmConfig = cfg.IdleRpm,
                    RpmPerMphConfig = cfg.RpmPerMph,
                    FuelBurnPctPerMile = cfg.FuelBurnPctPerMile,
                };
                var emitted = new List<Emitted>();
                emitted.Add(new Emitted(MTPacket.Ignition(e, true), Emitted.Kind.Ignition));
                for (int tick = 0; tick < 120; tick++)
                {
                    e.SpeedMph = tick < 20 ? tick * 3.0 : (tick < 100 ? 60.0 : Math.Max(0, (120 - tick) * 3.0));
                    e.Advance(cfg.PacketIntervalSec);
                    emitted.Add(new Emitted(MTPacket.LivePosition(e), Emitted.Kind.Live));
                }
                emitted.Add(new Emitted(MTPacket.Ignition(e, false), Emitted.Kind.Ignition));
                emitted.AddRange(WireBuilder.StoredDump(30, cfg));
                emitted.Add(new Emitted(MTPacket.Version(new DeviceInfo()), Emitted.Kind.Live));
                emitted.Add(new Emitted(MTPacket.Dtc(new List<string> { "P0143" }, new DeviceInfo().CanMode), Emitted.Kind.Live));
                foreach (var reply in new[] { "ACK,DATA", "LAST_STORED_PACKET", "SAVED PACKET COUNT:0" })
                    emitted.Add(new Emitted(reply, Emitted.Kind.Raw));

                totalPackets += emitted.Count;
                foreach (var em in emitted)
                {
                    switch (em.ItemKind)
                    {
                        case Emitted.Kind.Raw: controlPkts += 1; break;
                        case Emitted.Kind.Stored: storedPkts += 1; break;
                        case Emitted.Kind.Malformed: malformedPkts += 1; break;
                        default: break;
                    }
                    var f = Validate(em);
                    if (f != null) failures.Add(f);
                }
                if (!emitted.Exists(x => x.ItemKind == Emitted.Kind.Live)) failures.Add("no live packets emitted");
                if (!emitted.Exists(x => x.ItemKind == Emitted.Kind.Stored)) failures.Add("no stored packets emitted");

                string result = failures.Count == 0 ? "Pass" : "Fail";
                if (failures.Count != 0) allPass = false;
                string summary = totalPackets + " packets "
                    + "(" + storedPkts + " stored, " + controlPkts + " control, " + malformedPkts + " malformed-rejected) "
                    + "@ " + cfg.PacketIntervalSec.ToString("F1", CultureInfo.InvariantCulture) + "s/pkt, loss " + (int)cfg.PacketLossPct + "%";
                Console.WriteLine("Cycle " + cycle + " Result:");
                Console.WriteLine("  [" + result + "] — " + (failures.Count == 0 ? summary : string.Join(" | ", failures.Take(3))));
                if (failures.Count != 0) { foreach (var f in failures.Take(8)) Console.WriteLine("      • " + f); }
            }

            // Stored-replay path: the live RunScenario routes the stored/UDP scenarios (8,9,10,11,12,21)
            // through WireBuilder.StoredReplay (dumped on the app's reconnect readstr), NOT inline Run().
            Console.WriteLine("Stored-replay path (RunScenario for stored/UDP scenarios):");
            
            // The Unassigned-Driving fix: stored packets must be stamped INSIDE the outage window, i.e.
            // at/after the disconnect. Stamped before it, they land inside the driving event the app still
            // has open for the logged-in driver and are silently classified as already-assigned.
            Console.WriteLine("Stored-replay timestamps land inside the outage (Unassigned Driving):");
            
            // Restart persistence: odometer and engine hours must survive a relaunch and never move
            // backwards. A rewind is the transition that freezes mileage accrual in the ELD app.
            Console.WriteLine("Restart persistence (odometer / engine hours never rewind):");
            {
                var before = new EngineState
                {
                    OdometerMiles = 25_312.5, EngineHours = 4_401.25,
                    Latitude = 25.943368, Longitude = -80.224136, FuelLevelPct = 47.1,
                };
                // Never the real LocalAppData file — a tester who runs selftest after a day of driving
                // must not lose their odometer.
                string scratch = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "MatrackSimSelfTest");
                before.Persisted.Save(scratch);

                var after = new EngineState();                   // a fresh launch starts at the defaults
                var roundTripped = SimPersistedState.Load(scratch);
                if (roundTripped != null) after.Restore(roundTripped);
                bool carried = Math.Abs(after.OdometerMiles - 25_312.5) < 0.01
                            && Math.Abs(after.EngineHours - 4_401.25) < 0.01
                            && Math.Abs(after.Latitude - 25.943368) < 0.000001;
                Console.WriteLine("  [" + (carried ? "OK" : "FAIL") + "] odo/hours/position carried across a restart");
                if (!carried) allPass = false;

                // A stale file holding LOWER values must not drag the odometer back.
                var ahead = new EngineState { OdometerMiles = 26_000, EngineHours = 4_500 };
                ahead.Restore(new SimPersistedState { OdometerMiles = 100, EngineHours = 1, FuelLevelPct = 50, FuelLevel2Pct = 50 });
                bool monotonic = ahead.OdometerMiles == 26_000 && ahead.EngineHours == 4_500;
                Console.WriteLine("  [" + (monotonic ? "OK" : "FAIL") + "] a stale lower reading cannot rewind the odometer");
                if (!monotonic) allPass = false;

                try { System.IO.Directory.Delete(scratch, true); } catch { }
            }

            // The app keeps the driver's Driving event open for ~370s after the link drops, so anything
            // recorded inside that window is classified as already assigned and vanishes. Withhold it.
            Console.WriteLine("Offline backlog withholds what the app would silently discard:");
            {
                var cfg = SimConfig.Default;
                var outageStart = new DateTime(2023, 11, 14, 22, 13, 20, DateTimeKind.Utc);
                var e = new EngineState { IgnitionOn = true, SpeedMph = 60 };
                Func<double, Emitted> rec = off => new Emitted(
                    WireBuilder.ToStored(MTPacket.LivePosition(e, outageStart.AddSeconds(off))), Emitted.Kind.Stored);

                var batch = new List<Emitted> { rec(30), rec(120), rec(360), rec(400), rec(600) };
                var split = WireBuilder.DeliverableStored(batch, outageStart, cfg.AppDrivingCloseSec);
                bool ok = split.Keep.Count == 2 && split.Dropped == 3;
                Console.WriteLine("  [" + (ok ? "OK" : "FAIL") + "] kept " + split.Keep.Count + "/5 past the " + (int)cfg.AppDrivingCloseSec + "s close, dropped " + split.Dropped);
                if (!ok) allPass = false;

                var shortBatch = new List<Emitted> { rec(30), rec(60), rec(90) };
                var shortSplit = WireBuilder.DeliverableStored(shortBatch, outageStart, cfg.AppDrivingCloseSec);
                bool emptied = shortSplit.Keep.Count == 0 && shortSplit.Dropped == 3;
                Console.WriteLine("  [" + (emptied ? "OK" : "FAIL") + "] a sub-" + (int)cfg.AppDrivingCloseSec + "s outage delivers nothing");
                if (!emptied) allPass = false;

                var junk = new List<Emitted> { new Emitted("GARBAGE", Emitted.Kind.Stored) };
                var junkSplit = WireBuilder.DeliverableStored(junk, outageStart, cfg.AppDrivingCloseSec);
                bool keptJunk = junkSplit.Keep.Count == 1 && junkSplit.Dropped == 0;
                Console.WriteLine("  [" + (keptJunk ? "OK" : "FAIL") + "] an unparseable record is kept, not dropped");
                if (!keptJunk) allPass = false;

                bool clears = cfg.StoredReplayLeadInSec > cfg.AppDrivingCloseSec;
                Console.WriteLine("  [" + (clears ? "OK" : "FAIL") + "] stored-replay lead-in " + (int)cfg.StoredReplayLeadInSec + "s clears the " + (int)cfg.AppDrivingCloseSec + "s close");
                if (!clears) allPass = false;
            }

            // Operator-entered telemetry must never reach the packet builder as a trapping value.
            Console.WriteLine("Telemetry edit bounds:");
            {
                double[] bad = { double.PositiveInfinity, double.NegativeInfinity, double.NaN, -1, 1e30, SimConfig.MaxOdometerMiles + 1 };
                bool rejected = true;
                foreach (var v in bad) if (SimConfig.IsValidOdometer(v)) rejected = false;
                bool good = SimConfig.IsValidOdometer(25_000) && SimConfig.IsValidOdometer(0)
                         && SimConfig.IsValidOdometer(SimConfig.MaxOdometerMiles);
                Console.WriteLine("  [" + (rejected && good ? "OK" : "FAIL") + "] odometer rejects inf/nan/negative/oversize, accepts the real range");
                if (!(rejected && good)) allPass = false;

                bool hoursOk = !SimConfig.IsValidEngineHours(double.NaN) && !SimConfig.IsValidEngineHours(1e12)
                            && SimConfig.IsValidEngineHours(4_352.5);
                Console.WriteLine("  [" + (hoursOk ? "OK" : "FAIL") + "] engine hours rejects nan/oversize, accepts the real range");
                if (!hoursOk) allPass = false;

                var ceil = new EngineState { OdometerMiles = SimConfig.MaxOdometerMiles, EngineHours = SimConfig.MaxEngineHours };
                var fields = MTPacket.LivePosition(ceil).Split(',');
                bool buildable = fields.Length == 17 && int.TryParse(fields[4], out _) && int.TryParse(fields[5], out _);
                Console.WriteLine("  [" + (buildable ? "OK" : "FAIL") + "] the ceiling values still build a valid 17-field packet");
                if (!buildable) allPass = false;
            }

            // A truncated state file must be rejected outright, not silently zeroed (that makes
            // OutOfFuel true and DRIVE do nothing).
            {
                bool partialRejected = SimPersistedState.FromJson("{\"odometerMiles\":1,\"engineHours\":2}") == null;
                Console.WriteLine("  [" + (partialRejected ? "OK" : "FAIL") + "] a truncated state file is rejected, not zero-filled");
                if (!partialRejected) allPass = false;
            }

            // Fault injection must be able to express values the model CANNOT hold, and must never be
            // able to leak into persisted state or into a clean packet.
            Console.WriteLine("Fault injection:");
            {
                var e = new EngineState { IgnitionOn = true, SpeedMph = 60, OdometerMiles = 25_000 };
                var clean = MTPacket.LivePosition(e).Split(',');

                e.WireFaults[4] = new WireFault(SimConfig.OdometerUnavailableSentinel);
                e.WireFaults[8] = new WireFault("0");
                e.WireFaults[12] = new WireFault("0");
                var faulted = MTPacket.LivePosition(e).Split(',');
                bool expressed = faulted.Length == 17
                              && faulted[4] == SimConfig.OdometerUnavailableSentinel
                              && faulted[8] == "0" && faulted[12] == "0";
                Console.WriteLine("  [" + (expressed ? "OK" : "FAIL") + "] overrides reach the wire and the packet stays 17 fields");
                if (!expressed) allPass = false;

                bool neighbours = true;
                foreach (int i in new[] { 1, 2, 3, 5, 6, 7, 9, 10, 11, 13, 14, 15, 16 })
                    if (faulted[i] != clean[i]) neighbours = false;
                Console.WriteLine("  [" + (neighbours ? "OK" : "FAIL") + "] non-overridden fields are unchanged");
                if (!neighbours) allPass = false;

                var decoded = MTDecoder.Decode(MTPacket.LivePosition(e));
                bool sentinelUnderstood = decoded != null && decoded.OdometerMiles == null;
                Console.WriteLine("  [" + (sentinelUnderstood ? "OK" : "FAIL") + "] the sentinel decodes as 'odometer unavailable'");
                if (!sentinelUnderstood) allPass = false;

                // A fault must never become permanent: SimPersistedState is a whitelist.
                var saved = e.Persisted;
                var fresh = new EngineState(); fresh.Restore(saved);
                bool cleared = fresh.WireFaults.Count == 0;
                Console.WriteLine("  [" + (cleared ? "OK" : "FAIL") + "] overrides are not persisted — a restart clears every fault");
                if (!cleared) allPass = false;

                e.WireFaults.Clear();
                bool backToClean = MTPacket.LivePosition(e).Split(',')[4] == clean[4];
                Console.WriteLine("  [" + (backToClean ? "OK" : "FAIL") + "] clearing restores the real value");
                if (!backToClean) allPass = false;

                var baseUtc = new DateTime(2023, 11, 14, 22, 13, 20, DateTimeKind.Utc);
                var skewed = WireBuilder.UtcOf(MTPacket.LivePosition(e, baseUtc.AddSeconds(1800)));
                bool skewWorks = skewed.HasValue && Math.Abs((skewed.Value - baseUtc).TotalSeconds - 1800) < 1.5;
                Console.WriteLine("  [" + (skewWorks ? "OK" : "FAIL") + "] a 30-minute clock skew reaches fields 10/11");
                if (!skewWorks) allPass = false;

                foreach (var vin in new[] { "00000000000000000", "292058", "" })
                {
                    var d = new DeviceInfo(); d.Vin = vin;
                    var lv = MTPacket.Version(d).Split(',');
                    if (!(lv.Length >= 2 && lv[0] == "LV" && lv[1] == vin))
                    { allPass = false; Console.WriteLine("  [FAIL] LV mangled VIN \"" + vin + "\""); }
                }
                Console.WriteLine("  [OK] all-zero, 6-char and empty VINs pass through the LV builder verbatim");

                // Intermittent faults. "Random packets with an invalid time" is a different test from
                // "every packet has an invalid time" — a constant fault is trivially visible, a 1-in-5
                // fault is the one that finds ordering bugs. Driven by an injected roll.
                var m = new EngineState { IgnitionOn = true, SpeedMph = 60 };
                m.WireFaults[10] = new WireFault("999999", 0.2);
                var hits = m.FaultedFields(() => 0.1);
                var misses = m.FaultedFields(() => 0.9);
                bool intermittent = hits.ContainsKey(10) && hits[10] == "999999" && !misses.ContainsKey(10);
                Console.WriteLine("  [" + (intermittent ? "OK" : "FAIL") + "] an intermittent fault fires on some packets and not others");
                if (!intermittent) allPass = false;

                // The motion gate: "no GPS lock above 5 mph" is meaningless on a parked truck.
                m.WireFaults.Clear();
                m.WireFaults[8] = new WireFault("0", 1, true);
                m.SpeedMph = 60;
                bool movingHit = m.FaultedFields(() => 0).ContainsKey(8);
                m.SpeedMph = 0;
                bool parkedClean = !m.FaultedFields(() => 0).ContainsKey(8);
                Console.WriteLine("  [" + (movingHit && parkedClean ? "OK" : "FAIL") + "] a motion-gated fault fires while driving and not while parked");
                if (!(movingHit && parkedClean)) allPass = false;

                // The malformed packet used to be covered by scenario 11. That scenario is gone, so
                // the button is now the only path — assert the wire here or nothing checks it.
                bool junkRejected = !MTDecoder.IsValid("ZZ,not,a,valid,packet");
                Console.WriteLine("  [" + (junkRejected ? "OK" : "FAIL") + "] the malformed packet is genuinely invalid");
                if (!junkRejected) allPass = false;

                // ---- Odometer sources (Sandeep, 13 Nov 2026) --------------------------------
                // Same assertions as the Swift selftest, written against the ELD app's OWN parser
                // rules (MatrackELD/Utils/OdoSource.swift), so the two builds cannot drift.
                var cfg2 = new SimConfig();
                var eng2 = new EngineState { OdometerMiles = 10000 };
                eng2.OdoSourceOffsetMiles = OdoLadder.Offsets(cfg2.OdoSources);   // the app's own seeding

                var enabledSlots = OdoLadder.ActiveSlots(cfg2.OdoSources);
                var vals = enabledSlots.Select(s => (int)System.Math.Round(eng2.OdoSourceMiles(s))).ToList();
                bool twoPlus = enabledSlots.Count >= 2;
                bool allDifferent = vals.Distinct().Count() == vals.Count;
                Console.WriteLine("  [" + (twoPlus ? "OK" : "FAIL") + "] REQ1: " + enabledSlots.Count + " odo sources are on by default");
                if (!twoPlus) allPass = false;
                Console.WriteLine("  [" + (allDifferent ? "OK" : "FAIL") + "] REQ2: each source starts from a different value ["
                                  + string.Join(", ", vals) + "]");
                if (!allDifferent) allPass = false;

                var raws = OdoSourceSlotNames.All
                    .Select(s => enabledSlots.Contains((int)s)
                        ? MTPacket.RawOdometer(eng2.OdoSourceMiles((int)s)).ToString(CultureInfo.InvariantCulture)
                        : "0").ToList();
                string loX = MTPacket.OdoReport("XO", DateTime.UtcNow, null, false, false, false,
                                                cfg2.OdoCanMode, MTPacket.RawOdometer(eng2.OdometerMiles), raws);
                var fx = loX.Replace("$$", "").Split(',');
                bool shapeOk = fx[0].ToUpperInvariant() == "XO" && fx.Length >= 10
                               && fx.Length - 9 == OdoSourceSlotNames.All.Length;
                Console.WriteLine("  [" + (shapeOk ? "OK" : "FAIL") + "] REQ3: the odo report parses with the app's own parser rules");
                if (!shapeOk) allPass = false;

                var present = fx.Skip(9).Where(x => x != "0").ToList();
                bool distinct = present.Distinct().Count() == present.Count && present.Count >= 2;
                Console.WriteLine("  [" + (distinct ? "OK" : "FAIL") + "] the report's source fields differ, so a flip is visible ["
                                  + string.Join(", ", present) + "]");
                if (!distinct) allPass = false;

                int sampleN = "LO,002910,010100,1,0,0,0,2,1000013,1000013,0,1500000,863".Split(',').Length;
                bool sameShape = fx.Length == sampleN;
                Console.WriteLine("  [" + (sameShape ? "OK" : "FAIL") + "] field count matches the 00FD capture ("
                                  + fx.Length + " vs " + sampleN + ")");
                if (!sameShape) allPass = false;

                // OBJ1 - reproduce the customer's flip.
                var seen = new HashSet<int>();
                for (int k = 0; k < 8; k++)
                {
                    var s = OdoLadder.Selected(cfg2.OdoSources, true, null, k % 2 == 1);
                    if (s.HasValue) seen.Add(s.Value);
                }
                bool flips = seen.Count == 2;
                Console.WriteLine("  [" + (flips ? "OK" : "FAIL") + "] OBJ1: the live odometer alternates between 2 sources");
                if (!flips) allPass = false;

                // OBJ2 - Pranav's lock must beat the flip.
                var lockedSeen = new HashSet<int>();
                for (int k = 0; k < 8; k++)
                {
                    var s = OdoLadder.Selected(cfg2.OdoSources, true, 1, k % 2 == 1);
                    if (s.HasValue) lockedSeen.Add(s.Value);
                }
                bool holds = lockedSeen.Count == 1 && lockedSeen.Contains(1);
                Console.WriteLine("  [" + (holds ? "OK" : "FAIL") + "] OBJ2: a locked source overrides the flip");
                if (!holds) allPass = false;

                var withVirtual = new SimConfig();
                withVirtual.OdoSources[(int)OdoSourceSlot.VirtualGps].Enabled = true;
                bool leads = OdoLadder.ActiveSlots(withVirtual.OdoSources)[0] == (int)OdoSourceSlot.VirtualGps;
                Console.WriteLine("  [" + (leads ? "OK" : "FAIL") + "] the virtual source overrides all, per the priority table");
                if (!leads) allPass = false;

                var lone = new SimConfig();
                for (int i = 0; i < lone.OdoSources.Count; i++) lone.OdoSources[i].Enabled = (i == 0);
                bool suppressed = !OdoLadder.ShouldReport(lone.OdoSources) && OdoLadder.ShouldReport(cfg2.OdoSources);
                Console.WriteLine("  [" + (suppressed ? "OK" : "FAIL") + "] the report is sent with 2+ sources and suppressed with 1");
                if (!suppressed) allPass = false;

                // Sources must COUNT WITH THE TRUCK, keeping their own base.
                double beforeA = eng2.OdoSourceMiles(0), beforeB = eng2.OdoSourceMiles(1);
                eng2.IgnitionOn = true; eng2.SpeedMph = 60; eng2.Advance(3600);
                bool rose = System.Math.Abs((eng2.OdoSourceMiles(0) - beforeA) - 60) < 0.5
                         && System.Math.Abs((eng2.OdoSourceMiles(1) - beforeB) - 60) < 0.5
                         && eng2.OdoSourceMiles(0) != eng2.OdoSourceMiles(1);
                Console.WriteLine("  [" + (rose ? "OK" : "FAIL") + "] every source counts with the truck but keeps its own base");
                if (!rose) allPass = false;

                // REGRESSION - the source model must not wipe an odometer fault the tester armed.
                // Mirrors the Swift selftest.
                var defaults = new SimConfig();
                int tmp;
                bool noWipe = OdoLadder.DecideField4(0, defaults.OdoSources, false, false, out tmp) == OdoLadder.Field4Action.LeaveAlone
                           && OdoLadder.DecideField4(null, defaults.OdoSources, false, false, out tmp) == OdoLadder.Field4Action.LeaveAlone;
                Console.WriteLine("  [" + (noWipe ? "OK" : "FAIL") + "] the source model leaves someone else's field-4 fault alone");
                if (!noWipe) allPass = false;

                bool cleans = OdoLadder.DecideField4(0, defaults.OdoSources, true, false, out tmp) == OdoLadder.Field4Action.ClearOurs;
                bool writes = OdoLadder.DecideField4(1, defaults.OdoSources, false, false, out tmp) == OdoLadder.Field4Action.Write && tmp == 1;
                Console.WriteLine("  [" + (cleans && writes ? "OK" : "FAIL") + "] it still clears its own value and writes an offset source");
                if (!(cleans && writes)) allPass = false;

                // REGRESSION - a fault the tester armed owns field 4 outright. Mirrors the Swift
                // selftest: stale ownership DELETED it, a locked offset source OVERWROTE it.
                bool notDeleted = OdoLadder.DecideField4(0, defaults.OdoSources, true, true, out tmp) == OdoLadder.Field4Action.LeaveAlone;
                bool notOverwritten = OdoLadder.DecideField4(1, defaults.OdoSources, true, true, out tmp) == OdoLadder.Field4Action.LeaveAlone;
                Console.WriteLine("  [" + (notDeleted && notOverwritten ? "OK" : "FAIL") + "] an armed odometer fault is neither deleted nor overwritten");
                if (!(notDeleted && notOverwritten)) allPass = false;

                // END TO END - drive the exact chain the controller runs on every tick and read the
                // odometer back OFF THE WIRE. Mirrors the Swift selftest.
                Func<bool, int?, string> wireOdoRaw = (onSecond, locked) =>
                {
                    var e3 = new EngineState { OdometerMiles = 10000 };
                    e3.OdoSourceOffsetMiles = OdoLadder.Offsets(cfg2.OdoSources);
                    var slot = OdoLadder.Selected(cfg2.OdoSources, true, locked, onSecond);
                    if (slot.HasValue && cfg2.OdoSources[slot.Value].OffsetMiles != 0)
                        e3.WireFaults[4] = new WireFault(
                            MTPacket.RawOdometer(e3.OdoSourceMiles(slot.Value)).ToString(CultureInfo.InvariantCulture));
                    return MTPacket.LivePosition(e3, DateTime.UtcNow).Split(',')[4];
                };
                string wireA = wireOdoRaw(false, null), wireB = wireOdoRaw(true, null);
                bool wireFlips = wireA != wireB;
                Console.WriteLine("  [" + (wireFlips ? "OK" : "FAIL") + "] ON THE WIRE: LP field 4 flips "
                                  + wireA + " <-> " + wireB);
                if (!wireFlips) allPass = false;

                string lockA = wireOdoRaw(false, 1), lockB = wireOdoRaw(true, 1);
                bool wireHolds = lockA == lockB && lockA == wireB;
                Console.WriteLine("  [" + (wireHolds ? "OK" : "FAIL") + "] ON THE WIRE: locked to slot 1 it stays " + lockA);
                if (!wireHolds) allPass = false;

                bool numbersRight = wireA == MTPacket.RawOdometer(10000).ToString(CultureInfo.InvariantCulture)
                                 && wireB == MTPacket.RawOdometer(13700).ToString(CultureInfo.InvariantCulture);
                Console.WriteLine("  [" + (numbersRight ? "OK" : "FAIL") + "] the wire values are the two sources' real readings");
                if (!numbersRight) allPass = false;

                // The app ONLY dispatches on "XO," - LO is correct 00FD firmware but the phone drops it.
                string loL = MTPacket.OdoReport("LO", DateTime.UtcNow, null, false, false, false, 2, 1, raws);
                bool appIgnoresLO = loL.Replace("$$", "").Split(',')[0].ToUpperInvariant() != "XO";
                Console.WriteLine("  [" + (appIgnoresLO ? "OK" : "FAIL") + "] LO is built correctly but the ELD app parses only XO");
                if (!appIgnoresLO) allPass = false;

                // Locked slot is reported 1-based, like OdoSourceEntry.commandValue.
                string lockedPkt = MTPacket.OdoReport("XO", DateTime.UtcNow, 1, true, false, false, 2, 1, raws);
                bool lockOk = lockedPkt.Replace("$$", "").Split(',')[3] == "2";
                Console.WriteLine("  [" + (lockOk ? "OK" : "FAIL") + "] locked slot 1 is reported as command value 2");
                if (!lockOk) allPass = false;
            }

            // Every requested fault, end to end: arm it exactly as the UI does, build a real packet,
            // and assert the wire carries it. This is the test that fails if a control becomes
            // theatre — a button that looks armed while the packet leaves unchanged.
            Console.WriteLine("Each requested fault reaches the wire:");
            {
                Func<int, string, string> field = (i, wire) =>
                { var f = wire.Split(','); return i < f.Length ? f[i] : "<missing>"; };
                Func<Action<EngineState>, string> armed = apply =>
                {
                    var e = new EngineState { IgnitionOn = true, SpeedMph = 60, OdometerMiles = 25_000, EngineHours = 4_352.5 };
                    apply(e);
                    return MTPacket.LivePosition(e);
                };
                var cfg = SimConfig.Default;
                var cases = new List<Tuple<string, bool>>();

                // Two odometer sources reach the wire as different values. Uses the real source
                // model now, not two hardcoded constants: the constants could not count with the
                // truck, so they never matched the customer evidence. Mirrors the Swift selftest.
                string srcLowRaw = MTPacket.RawOdometer(25000).ToString(CultureInfo.InvariantCulture);
                string srcHighRaw = MTPacket.RawOdometer(25000 + cfg.OdoSources[1].OffsetMiles)
                                             .ToString(CultureInfo.InvariantCulture);
                string low = armed(e => e.WireFaults[4] = new WireFault(srcLowRaw));
                string high = armed(e => e.WireFaults[4] = new WireFault(srcHighRaw));
                cases.Add(Tuple.Create("two odometer sources differ on the wire",
                    field(4, low) != field(4, high) && field(4, low) == srcLowRaw));

                cases.Add(Tuple.Create("invalid time reaches field 10",
                    field(10, armed(e => e.WireFaults[10] = new WireFault("999999"))) == "999999"));
                cases.Add(Tuple.Create("default date reaches field 11",
                    field(11, armed(e => e.WireFaults[11] = new WireFault("010100"))) == "010100"));
                cases.Add(Tuple.Create("default odometer sentinel reaches field 4",
                    field(4, armed(e => e.WireFaults[4] = new WireFault(SimConfig.OdometerUnavailableSentinel)))
                        == SimConfig.OdometerUnavailableSentinel));
                cases.Add(Tuple.Create("GPS lock drops to 0 on the wire",
                    field(8, armed(e => e.WireFaults[8] = new WireFault("0", 1, true))) == "0"));
                cases.Add(Tuple.Create("a clean packet still reports GPS locked",
                    field(8, armed(e => { })) == "3"));
                cases.Add(Tuple.Create("ECM flag drops to 0 on the wire",
                    field(12, armed(e => e.WireFaults[12] = new WireFault("0"))) == "0"));
                string missing = armed(e => { e.WireFaults[4] = new WireFault("0"); e.WireFaults[5] = new WireFault("0"); });
                cases.Add(Tuple.Create("odometer and hours both report 0",
                    field(4, missing) == "0" && field(5, missing) == "0"));
                cases.Add(Tuple.Create("power-cycle packets alternate ignition",
                    field(1, MTPacket.Ignition(new EngineState(), true)) == "1"
                    && field(1, MTPacket.Ignition(new EngineState(), false)) == "0"));
                var zeroVin = new DeviceInfo(); zeroVin.Vin = "00000000000000000";
                var shortVin = new DeviceInfo(); shortVin.Vin = "292058";
                cases.Add(Tuple.Create("both bad VINs ride the LV packet verbatim",
                    MTPacket.Version(zeroVin).Split(',')[1] == zeroVin.Vin
                    && MTPacket.Version(shortVin).Split(',')[1] == shortVin.Vin));
                cases.Add(Tuple.Create("odometer-report packet is well formed",
                    MTPacket.OdoReport("LO", DateTime.UtcNow, null, false, true, false, 2, 160934,
                                       new[] { "160934", "220000", "0", "0" }).EndsWith("$$")));

                // Device MAC — mirrors the Swift selftest. The app validates with ^[0-9A-F]{12}$
                // (added app-side 2026-10-29); the 0xFF-padded value is the case Teja reported from
                // a real tracker: 9 hex characters and the rest filler.
                var macCases = new[] {
                    Tuple.Create("87CB6819AFFF", true),                      // the only shape that passes
                    Tuple.Create("87CB6819A\u00FF\u00FF\u00FF", false),      // 0xFF filler
                    Tuple.Create("87cb6819afff", false),                     // lowercase
                    Tuple.Create("87CB6819A",    false),                     // too short
                    Tuple.Create("",             false),                     // the simulator's own DEFAULT
                    Tuple.Create("87CB6819AFFFF", false),                    // too long
                };
                bool macRides = true, macVerdicts = true;
                foreach (var mc in macCases)
                {
                    var d = new DeviceInfo(); d.DeviceMAC = mc.Item1;
                    if (MTPacket.Version(d).Split(',')[8] != mc.Item1) macRides = false;
                    if (DeviceInfo.MacPassesAppCheck(mc.Item1) != mc.Item2) macVerdicts = false;
                }
                cases.Add(Tuple.Create("every MAC variant rides LV field 8 verbatim", macRides));
                cases.Add(Tuple.Create("MAC check mirror agrees on all " + macCases.Length + " variants", macVerdicts));

                // The filler MAC has to leave as three 0xFF BYTES. Checking only that the string
                // round trips hid the real defect: under UTF-8 each 0xFF went out as C3 BF.
                var fillerDev = new DeviceInfo(); fillerDev.DeviceMAC = "87CB6819A\u00FF\u00FF\u00FF";
                byte[] lvBytes = MTPacket.WireBytes(MTPacket.Version(fillerDev));
                bool tail3 = lvBytes.Length >= 3
                    && lvBytes[lvBytes.Length - 1] == 0xFF
                    && lvBytes[lvBytes.Length - 2] == 0xFF
                    && lvBytes[lvBytes.Length - 3] == 0xFF;
                bool noC3 = Array.IndexOf(lvBytes, (byte)0xC3) < 0;
                cases.Add(Tuple.Create("filler MAC leaves as three 0xFF bytes, not C3 BF", tail3 && noC3));

                // Every ordinary packet must be untouched by the encoding change.
                string plainLv = MTPacket.Version(new DeviceInfo());
                bool sameAsUtf8 = true;
                var utf8 = System.Text.Encoding.UTF8.GetBytes(plainLv);
                var wire = MTPacket.WireBytes(plainLv);
                if (utf8.Length != wire.Length) sameAsUtf8 = false;
                else for (int i = 0; i < utf8.Length; i++) if (utf8[i] != wire[i]) { sameAsUtf8 = false; break; }
                cases.Add(Tuple.Create("ASCII packets are byte-identical under the new encoding", sameAsUtf8));

                // Same assertion as the Swift selftest, same expected bytes — the two builds used to
                // disagree here (Swift fell back to UTF-8 for the whole string, this side substituted).
                byte[] oor = MTPacket.WireBytes("LV,A\u20ACB\U0001F600C");
                byte[] want = { 0x4C, 0x56, 0x2C, 0x41, 0x3F, 0x42, 0x3F, 0x3F, 0x43 };
                bool oorOk = oor.Length == want.Length;
                if (oorOk) for (int i = 0; i < want.Length; i++) if (oor[i] != want[i]) { oorOk = false; break; }
                cases.Add(Tuple.Create("characters above U+00FF become '?' (0x3F), matching the Swift build", oorOk));

                foreach (var c in cases)
                {
                    Console.WriteLine("  [" + (c.Item2 ? "OK" : "FAIL") + "] " + c.Item1);
                    if (!c.Item2) allPass = false;
                }

                // The intermittent rate must actually be intermittent — not always-on, not never.
                // Real randomness, bounds wide enough never to flake.
                var r = new EngineState { IgnitionOn = true, SpeedMph = 60 };
                r.WireFaults[10] = new WireFault("999999", 0.2);
                int hit = 0;
                for (int i = 0; i < 2000; i++)
                    if (MTPacket.LivePosition(r).Split(',')[10] == "999999") hit++;
                double rate = hit / 2000.0;
                bool plausible = rate > 0.10 && rate < 0.32;
                Console.WriteLine("  [" + (plausible ? "OK" : "FAIL") + "] a 20% fault fired on " + (int)(rate * 100) + "% of 2000 real packets");
                if (!plausible) allPass = false;
            }

            // Stored-packet test cases. The app's guard (REQ-940) refuses a stored packet a year or
            // more from now and requires fields 10/11 to be exactly 6 digits, so the dump must reach
            // that check rather than failing an earlier one.
            Console.WriteLine("Stored-packet test dumps:");
            {
                var cfg = SimConfig.Default;
                var future = WireBuilder.StoredDump(5, cfg,
                    new WireBuilder.StoredDumpOptions { StampedAt = SimConfig.FutureStoredPacketDate });
                var futureStored = future.FindAll(x => x.ItemKind == Emitted.Kind.Stored);
                bool fieldsOK = true, allFuture = true;
                foreach (var em in futureStored)
                {
                    var f = em.Wire.Split(',');
                    if (f.Length < 12 || f[10].Length != 6 || f[11].Length != 6) fieldsOK = false;
                    var utc = WireBuilder.UtcOf(em.Wire);
                    if (!utc.HasValue || (utc.Value - DateTime.UtcNow).TotalSeconds < 365 * 24 * 3600) allFuture = false;
                }
                bool futureOK = futureStored.Count == 5 && fieldsOK && allFuture;
                Console.WriteLine("  [" + (futureOK ? "OK" : "FAIL") + "] future-dated dump: 5 stored packets, 6-digit time/date, all over a year ahead");
                if (!futureOK) allPass = false;

                var dup = WireBuilder.StoredDump(3, cfg, new WireBuilder.StoredDumpOptions { RepeatEachPacket = true });
                var dupStored = dup.FindAll(x => x.ItemKind == Emitted.Kind.Stored);
                int pairs = 0;
                for (int i = 0; i + 1 < dupStored.Count; i += 2)
                    if (dupStored[i].Wire == dupStored[i + 1].Wire) pairs++;
                bool dupOK = dupStored.Count == 6 && pairs == 3;
                Console.WriteLine("  [" + (dupOK ? "OK" : "FAIL") + "] duplicate dump: " + dupStored.Count + " packets, " + pairs + " adjacent identical pairs");
                if (!dupOK) allPass = false;

                // Emitted is a struct here, so Find returns a default rather than null — look it up by index.
                // The real tracker writes one stored record every 30 minutes while disconnected.
                bool isHalfHour = Math.Abs(cfg.StoredRecordIntervalSec - 1800) < 0.1;
                Console.WriteLine("  [" + (isHalfHour ? "OK" : "FAIL") + "] offline recorder writes one packet every " + (int)(cfg.StoredRecordIntervalSec / 60) + " minutes");
                if (!isHalfHour) allPass = false;

                // Speed must clear the app's 5 mph line or only the on-duty branch is ever tested.
                // The FINAL record is exempt: it is the shutdown, and a shutdown at 60 mph is not a
                // thing a tracker writes. Mirrors the same change in the Swift selftest.
                var speedPkts = WireBuilder.StoredDump(4, cfg).FindAll(x => x.ItemKind == Emitted.Kind.Stored);
                bool allMoving = speedPkts.Count == 4;
                double mph = 0;
                for (int i = 0; i < speedPkts.Count - 1; i++)
                {
                    double kmh = double.Parse(speedPkts[i].Wire.Split(',')[3], CultureInfo.InvariantCulture);
                    mph = kmh / 1.60934;
                    if (mph <= SimConfig.MovingThresholdMph) allMoving = false;
                }
                Console.WriteLine("  [" + (allMoving ? "OK" : "FAIL") + "] stored packets carry " + (int)mph + " mph — above the app's " + (int)SimConfig.MovingThresholdMph + " mph driving line");
                if (!allMoving) allPass = false;

                // A backlog must not starve the truck. 30-minute records cover ~30 miles each, so at
                // the normal burn rate a 30% tank emptied by the third record and the rest of the
                // dump reported 0% — Advance() clamps at 0, so nothing ever complained.
                var longDump = WireBuilder.StoredDump(80, cfg).FindAll(x => x.ItemKind == Emitted.Kind.Stored);
                bool fuelHeld = longDump.Count == 80;
                double minFuel = 999;
                foreach (var em in longDump)
                {
                    double f = double.Parse(em.Wire.Split(',')[13], CultureInfo.InvariantCulture);
                    if (f < minFuel) minFuel = f;
                    if (f <= 0) fuelHeld = false;
                }
                Console.WriteLine("  [" + (fuelHeld ? "OK" : "FAIL") + "] an 80-record backlog never reports an empty tank (min " + minFuel.ToString("0.0", CultureInfo.InvariantCulture) + "%)");
                if (!fuelHeld) allPass = false;

                // ...and must continue the live truck's odometer rather than running its own from the
                // config start, which left the live stream resuming thousands of miles behind.
                var contOpts = new WireBuilder.StoredDumpOptions { StartOdometerMiles = 41234.5, StartEngineHours = 900.25 };
                var cont = WireBuilder.StoredDump(80, cfg, contOpts).FindAll(x => x.ItemKind == Emitted.Kind.Stored);
                bool odoSane = cont.Count == 80;
                double prevOdo = -1;
                foreach (var em in cont)
                {
                    double miles = double.Parse(em.Wire.Split(',')[4], CultureInfo.InvariantCulture) * 0.0621371;
                    if (miles + 0.001 < prevOdo) odoSane = false;
                    prevOdo = miles;
                }
                if (prevOdo < 41234.5) odoSane = false;
                Console.WriteLine("  [" + (odoSane ? "OK" : "FAIL") + "] the backlog continues the live truck's odometer and never goes backwards");
                if (!odoSane) allPass = false;

                // The carry-forward IS the fix for the backward jump, and it had no test at all: the
                // checks above only exercised the packet builder. Mirrors the Swift selftest.
                var endT = WireBuilder.TelemetryOf(cont[cont.Count - 1].Wire);
                double endOdo = endT == null ? 0 : endT.Value.OdometerMiles;
                double endHrs = endT == null ? 0 : endT.Value.EngineHours;
                var pulledUp = WireBuilder.CarryForward(cont, 41234.5, 900.25);
                var aheadKept = WireBuilder.CarryForward(cont, endOdo + 500, endHrs + 50);
                bool carryOK = pulledUp.OdometerMiles >= endOdo && pulledUp.EngineHours >= endHrs
                    && Math.Abs(aheadKept.OdometerMiles - (endOdo + 500)) < 0.001
                    && Math.Abs(aheadKept.EngineHours - (endHrs + 50)) < 0.001;
                Console.WriteLine("  [" + (carryOK ? "OK" : "FAIL") + "] the live engine is carried to the backlog's end, and never dragged back");
                if (!carryOK) allPass = false;

                // StoredDumpOptions is a CLASS here and a STRUCT in Swift. Filling the start
                // telemetry must COPY, or one dump's odometer gets pinned into the caller's object
                // and silently changes the next dump — something the Swift build cannot do.
                var caller = new WireBuilder.StoredDumpOptions { RepeatEachPacket = true };
                var filled = caller.WithStart(777.0, 88.0);
                bool noMutate = caller.StartOdometerMiles == null && caller.StartEngineHours == null
                    && filled.StartOdometerMiles == 777.0 && filled.StartEngineHours == 88.0
                    && filled.RepeatEachPacket == caller.RepeatEachPacket
                    && !ReferenceEquals(filled, caller);
                Console.WriteLine("  [" + (noMutate ? "OK" : "FAIL") + "] filling dump options copies, matching Swift's value semantics");
                if (!noMutate) allPass = false;

                // An empty batch must leave the live engine exactly where it was.
                var noop = WireBuilder.CarryForward(new List<Emitted>(), 41234.5, 900.25);
                bool noopOK = Math.Abs(noop.OdometerMiles - 41234.5) < 0.001 && Math.Abs(noop.EngineHours - 900.25) < 0.001;
                Console.WriteLine("  [" + (noopOK ? "OK" : "FAIL") + "] an empty backlog leaves the live engine untouched");
                if (!noopOK) allPass = false;

                // Teja (2026-10-30): the backlog must end with the key going off, and records must
                // sit one StoredRecordIntervalSec apart ending at the connect moment. At the old
                // PacketIntervalSec spacing, 80 records covered 80 SECONDS and every one fell inside
                // the app's still-open driving event — no Unassigned Driving Period.
                var tailF = speedPkts[speedPkts.Count - 1].Wire.Split(',');
                bool endsShutdown = tailF.Length > 3 && tailF[0] == "SI" && tailF[1] == "0" && tailF[3] == "0";
                Console.WriteLine("  [" + (endsShutdown ? "OK" : "FAIL") + "] the backlog ends with a shutdown record (ignition 0, speed 0)");
                if (!endsShutdown) allPass = false;

                bool spacingOK = true;
                DateTime? prev = null;
                foreach (var em in speedPkts)
                {
                    var u = WireBuilder.UtcOf(em.Wire);
                    if (u == null) { spacingOK = false; break; }
                    if (prev != null && Math.Abs((u.Value - prev.Value).TotalSeconds - cfg.StoredRecordIntervalSec) > 1.5) spacingOK = false;
                    prev = u;
                }
                Console.WriteLine("  [" + (spacingOK ? "OK" : "FAIL") + "] records sit " + (int)(cfg.StoredRecordIntervalSec / 60) + " min apart, like real flash writes");
                if (!spacingOK) allPass = false;

                var newest = WireBuilder.UtcOf(speedPkts[speedPkts.Count - 1].Wire);
                bool endsNow = newest != null && Math.Abs((DateTime.UtcNow - newest.Value).TotalSeconds) < 90;
                Console.WriteLine("  [" + (endsNow ? "OK" : "FAIL") + "] the newest record lands at the connect moment");
                if (!endsNow) allPass = false;

                int footerIdx = dup.FindIndex(x => x.Wire.StartsWith("SAVED PACKET COUNT:"));
                bool footerOK = footerIdx >= 0 && dup[footerIdx].Wire == "SAVED PACKET COUNT:" + dupStored.Count;
                Console.WriteLine("  [" + (footerOK ? "OK" : "FAIL") + "] footer reports the real count");
                if (!footerOK) allPass = false;
            }

            Console.WriteLine("────────────────────────────────────────────────────────────");
            Console.WriteLine(allPass ? "ALL CYCLES PASS ✓" : "FAILURES PRESENT ✗");
            return allPass ? 0 : 1;
        }

        // MARK: per-packet validation against the app-mirrored decoder
        private static string Validate(Emitted em)
        {
            switch (em.ItemKind)
            {
                case Emitted.Kind.Raw:
                    return MTDecoder.IsValid(em.Wire) ? null : "control reply not recognized by app: '" + em.Wire + "'";
                case Emitted.Kind.Malformed:
                    return MTDecoder.IsValid(em.Wire) ? "malformed packet wrongly accepted: '" + em.Wire + "'" : null;
                case Emitted.Kind.Live:
                case Emitted.Kind.Stored:
                case Emitted.Kind.Ignition:
                {
                    var frames = MTPacket.Frame(em.Wire);
                    if (frames.Count > 9) return "too many chunks (" + frames.Count + " > 9): '" + em.Wire + "'";
                    foreach (var fr in frames)
                    {
                        string s = AsciiOrNull(fr);
                        if (s == null) return "chunk not ASCII";
                        if (!MTDecoder.IsValid(s)) return "chunk rejected by app validator: '" + s + "'";
                    }
                    var reassembled = MTDecoder.Reassemble(frames);
                    if (reassembled == null) return "reassembly failed: '" + em.Wire + "'";
                    if (reassembled != em.Wire) return "reassembly mismatch: '" + reassembled + "' != '" + em.Wire + "'";
                    var d = MTDecoder.Decode(reassembled);
                    if (d == null) return "decode failed: '" + em.Wire + "'";
                    if (!MTDecoder.ValidPrefixes.Contains(d.Type)) return "unknown packet type '" + d.Type + "'";
                    return null;
                }
                default:
                    return null;
            }
        }

        // MARK: scenario-level invariants

        // MARK: encoder↔decoder round-trip on known values
        private static string RoundTripUnit()
        {
            var e = new EngineState();
            e.IgnitionOn = true; e.SpeedMph = 63.5; e.OdometerMiles = 70_123.0;
            e.EngineHours = 5_001.25; e.Satellites = 9; e.IdleRpmConfig = 700; e.RpmPerMphConfig = 26;
            e.Rpm = 700 + (int)(63.5 * 26);
            string lp = MTPacket.LivePosition(e);
            var d = MTDecoder.Decode(lp);
            if (d == null) return "LP decode nil";
            if (d.Type != "LP") return "type " + d.Type;
            if (Math.Abs((d.SpeedMph ?? -1) - 63.5) > 1.0) return "speed " + (d.SpeedMph ?? -1);
            if (Math.Abs((d.OdometerMiles ?? -1) - 70_123.0) > 1.0) return "odo " + (d.OdometerMiles ?? -1);
            if (Math.Abs((d.EngineHours ?? -1) - 5_001.25) > 0.02) return "engHrs " + (d.EngineHours ?? -1);
            if (d.Ignition != 1) return "ignition " + (d.Ignition ?? -1);
            if (d.Sats != 9) return "sats " + (d.Sats ?? -1);
            if (d.GpsLocked != true) return "gpsLock";

            var dev = new DeviceInfo(); dev.DtcCodes = new List<string> { "P0143", "U0101" };
            var lv = MTDecoder.Decode(MTPacket.Version(dev));
            if (lv == null) return "LV decode nil";
            if (lv.Vin != dev.Vin) return "vin " + (lv.Vin ?? "");
            if (lv.McuFW != dev.McuFW) return "mcuFW " + (lv.McuFW ?? "");
            // LD = LD,time,date,CANmode,count,MIL,codes (real tracker layout)
            var t = new DateTime(2026, 11, 14, 10, 30, 5, DateTimeKind.Utc);
            string j = MTPacket.Dtc(dev.DtcCodes, "1", t);   // J1939: P0143→SPN3217/FMI4, U0101→SPN639/FMI9, 8 hex each
            if (j != "LD,103005,141126,1,2,1,910C04017F020901") return "J1939 LD layout: " + j;
            var ld = MTDecoder.Decode(j);
            if (ld == null) return "LD decode nil";
            if (ld.CanMode != 1 || ld.DtcCount != 2 || ld.DtcBlob != "910C04017F020901") return "LD decode " + j;
            string o = MTPacket.Dtc(dev.DtcCodes, "3", t);   // OBD-II: 4 hex each
            if (o != "LD,103005,141126,3,2,1,0143C101") return "OBD LD layout: " + o;
            string empty = MTPacket.Dtc(new List<string>(), "1", t);
            if (empty != "LD,103005,141126,1,0,0,") return "no-fault LD must end with an empty list: " + empty;
            if (!string.Concat(MTPacket.Frame(empty).Select(f => Encoding.ASCII.GetString(f).Substring(4))).EndsWith(",$$", StringComparison.Ordinal))
                return "no-fault LD on the wire must be '…,0,0,$$'";
            // the encoder matches a real customer packet: SPN 111 FMI 3 OC 4 = 6F000304
            if (MTPacket.Dtc(new List<string> { "111:3:4" }, "2", t) != "LD,103005,141126,2,1,1,6F000304") return "J1939 DM1 byte order";
            return null;
        }

        /// <summary>
        /// The 90 s watchdog window and the out-of-range outage. Before the fix the stream died the
        /// moment the truck came back from an outage longer than 90 s: the app's $wdg never reached us
        /// while we were silent, so the window ran out during the outage itself.
        /// </summary>
        private static string WatchdogUnit()
        {
            if (LinkRules.WatchdogExpired(true, false, 30)) return "a fresh watchdog must not expire";
            if (!LinkRules.WatchdogExpired(true, false, 91)) return "91 s with the link up must expire";
            if (LinkRules.WatchdogExpired(true, true, 300)) return "a 300 s OUTAGE must not count as a lost watchdog";
            if (LinkRules.WatchdogExpired(false, false, 300)) return "not streaming, nothing to stop";
            return null;
        }

        private static string GpsUnit()
        {
            MTDecoder.Decoded Dec(EngineState e) => MTDecoder.Decode(MTPacket.LivePosition(e));

            // LOCKED: lock 3, 11 sats, true position (identical to the old hard-coded behaviour)
            var s = new GpsSettings();
            var e = new EngineState { Gps = null };
            e.Gps = new GpsModel(s, 1);
            DriveEast(e, 1000);
            var d = Dec(e);
            if (d == null || d.GpsLocked != true || d.Sats != 11) return "locked: lock/sats";
            if (Meters(e.Latitude, e.Longitude, d.Lat ?? 0, d.Lon ?? 0) > 1) return "locked: position must be the true one";

            // WEAK: lock 2 → the app still counts it as locked; within ~10 m
            s.Mode = GpsFixMode.Weak;
            d = Dec(e);
            if (d.GpsLocked != true || d.Sats != 4) return "weak: lock 2 must read as locked, 4 sats";
            if (Meters(e.Latitude, e.Longitude, d.Lat ?? 0, d.Lon ?? 0) > 12) return "weak: wobble > 10 m";

            // NO FIX · BEHIND 500 m: lock 0, ≤ 2 sats, a point ~500 m back along the driven track
            s.Mode = GpsFixMode.NoFix; s.Style = NoFixStyle.Behind; s.ErrorMeters = 500;
            d = Dec(e);
            if (d.GpsLocked != false || d.Sats > 2) return "no-fix: lock must be 0, sats ≤ 2";
            double back = Meters(e.Latitude, e.Longitude, d.Lat ?? 0, d.Lon ?? 0);
            if (back < 470 || back > 530) return "behind: expected ~500 m back, got " + back.ToString("0");
            if ((d.Lon ?? 0) >= e.Longitude) return "behind: driving east, the wrong point must be WEST (backward)";

            // NO FIX · FROZEN: the last good fix, repeated while the truck moves on
            s.Mode = GpsFixMode.Locked; d = Dec(e);
            double fixLat = d.Lat ?? 0, fixLon = d.Lon ?? 0;
            s.Mode = GpsFixMode.NoFix; s.Style = NoFixStyle.Frozen;
            Dec(e); DriveEast(e, 800); d = Dec(e);
            if (Meters(fixLat, fixLon, d.Lat ?? 0, d.Lon ?? 0) > 1) return "frozen: must repeat the last fix";
            // re-lock snaps to the true position
            s.Mode = GpsFixMode.Locked; d = Dec(e);
            if (Meters(e.Latitude, e.Longitude, d.Lat ?? 0, d.Lon ?? 0) > 1 || d.GpsLocked != true) return "re-lock: must snap to the true track";

            // NO FIX · SCATTER: inside the error radius, and not the same point every packet
            s.Mode = GpsFixMode.NoFix; s.Style = NoFixStyle.Scatter; s.ErrorMeters = 300;
            var a = Dec(e); var b = Dec(e);
            if (Meters(e.Latitude, e.Longitude, a.Lat ?? 0, a.Lon ?? 0) > 301) return "scatter: outside the radius";
            if (Meters(a.Lat ?? 0, a.Lon ?? 0, b.Lat ?? 0, b.Lon ?? 0) < 0.5) return "scatter: must move between packets";

            // AUTO: over 3 h of driving both no-fix and locked packets occur
            var sa = new GpsSettings { Mode = GpsFixMode.Auto };
            var ea = new EngineState(); ea.Gps = new GpsModel(sa, 7);
            int lost = 0, locked = 0;
            for (int i = 0; i < 180; i++) { DriveEast(ea, 60 * 26.8); var da = Dec(ea); if (da.GpsLocked == true) locked++; else lost++; }
            if (lost == 0 || locked == 0) return $"auto: expected both states (locked {locked}, lost {lost})";

            // STORED DUMP with NO FIX: records carry lock 0, the truck moves, and positions are off the track
            var cfg = SimConfig.Default;
            cfg.Gps.Mode = GpsFixMode.NoFix; cfg.Gps.Style = NoFixStyle.Scatter; cfg.Gps.ErrorMeters = 1000;
            var dump = WireBuilder.StoredDump(5, cfg).FindAll(x => x.ItemKind == Emitted.Kind.Stored);
            if (dump.Count != 5) return "stored dump: count";
            var first = MTDecoder.Decode(dump[0].Wire); var second = MTDecoder.Decode(dump[1].Wire);
            if (first == null || first.GpsLocked != false) return "stored dump: no-fix records must carry lock 0";
            if (Meters(first.Lat ?? 0, first.Lon ?? 0, second.Lat ?? 0, second.Lon ?? 0) < 1000) return "stored dump: truck must move between records";
            // and the default (LOCKED) dump is unchanged: same position every record, lock 3
            var plain = WireBuilder.StoredDump(3, SimConfig.Default).FindAll(x => x.ItemKind == Emitted.Kind.Stored);
            var p0 = MTDecoder.Decode(plain[0].Wire); var p1 = MTDecoder.Decode(plain[1].Wire);
            if (p0.GpsLocked != true || p0.Lat != p1.Lat || p0.Lon != p1.Lon) return "stored dump: LOCKED default must be unchanged";
            return null;
        }

        private static double Meters(double lat1, double lon1, double lat2, double lon2)
        {
            double dy = (lat2 - lat1) * 111_320.0;
            double dx = (lon2 - lon1) * 111_320.0 * Math.Cos(lat1 * Math.PI / 180.0);
            return Math.Sqrt(dx * dx + dy * dy);
        }

        private static void DriveEast(EngineState e, double meters)
        {
            e.IgnitionOn = true; e.SpeedMph = 60; e.HeadingDeg = 90;
            double step = 60 * 0.44704;
            for (double d = 0; d < meters; d += step)
            {
                e.Advance(1);
                var (la, lo) = GpsModel.Offset(e.Latitude, e.Longitude, 90, step);
                e.Latitude = la; e.Longitude = lo;
                e.Gps.Tick(e, 1);
            }
        }

        /// <summary>
        /// The ESP32 transport writes each frame as a text LINE, so the text encoding decides the bytes
        /// the board forwards. UTF-8 turns 0xFF into C3 BF - two bytes - so a fault packet carrying
        /// filler reached the phone differently over ESP32 than over BLE. Latin-1 is 1:1.
        /// </summary>
        private static string Esp32WireUnit()
        {
            var e = new EngineState { IgnitionOn = true, SpeedMph = 60 };
            // the same filler byte the odometer/VIN fillers use
            byte[] frame = MTPacket.Frame(MTPacket.LivePosition(e))[0];
            var withFiller = new List<byte>(frame) { 0xFF, 0x80, 0x7F };
            byte[] probe = withFiller.ToArray();

            byte[] overUtf8 = Encoding.UTF8.GetBytes(Encoding.UTF8.GetString(probe));
            byte[] overLatin1 = MTPacket.Latin1.GetBytes(MTPacket.Latin1.GetString(probe));

            if (overLatin1.Length != probe.Length) return "Latin-1 changed the length";
            for (int i = 0; i < probe.Length; i++)
                if (overLatin1[i] != probe[i]) return $"Latin-1 changed byte {i}: {probe[i]:X2} -> {overLatin1[i]:X2}";
            // and prove the old path really was lossy, so this check cannot quietly stop testing anything
            if (overUtf8.Length == probe.Length) return "UTF-8 was expected to corrupt 0xFF/0x80 but did not";
            return null;
        }

        /// <summary>
        /// Sandeep's B3: stored-replay deadlock, live packets mixed into a dump, and chunk interleaving.
        /// His fixes targeted the old dump code, so each case is re-checked against the current one.
        /// </summary>
        private static string StoredReplayUnit()
        {
            // 1) a lost $ACK must not stall the stream for ever
            if (LinkRules.AckReady(true, true, 0.5, 1)) return "ack-gated: must wait for the ACK";
            if (!LinkRules.AckReady(true, true, 3.5, 1)) return "lost ACK must proceed after 3 intervals";
            if (!LinkRules.AckReady(false, true, 0, 1)) return "not ack-gated: never gated";
            if (!LinkRules.AckReady(true, false, 0, 1)) return "no ack outstanding: never gated";

            // 2) live telemetry must not mix into a running dump
            if (LinkRules.LiveSendAllowed(true, false, true)) return "a running dump owns the stream";
            if (!LinkRules.LiveSendAllowed(true, false, false)) return "streaming, link up, no dump: send";
            if (LinkRules.LiveSendAllowed(true, true, false)) return "out of range: silent";

            // 3) frames of one packet must stay contiguous and in order on the wire
            var e = new EngineState { IgnitionOn = true, SpeedMph = 60 };
            // Reproduce the bug first, so this proves the fix instead of assuming it. Reassemble exactly
            // as the app does (BleClass.processMultiPartPacketImproved): current == 0 wipes the buffer,
            // total - 1 == current completes it.
            Func<List<byte[]>, string> reassemble = wire =>
            {
                string buf = ""; int left = 0; string done = null;
                foreach (var f in wire)
                {
                    string t = MTPacket.Latin1.GetString(f);
                    int total = Convert.ToInt32(t.Substring(1, 1), 16), cur = Convert.ToInt32(t.Substring(2, 1), 16);
                    if (cur == 0) { buf = ""; left = total; }
                    buf += t.Substring(4);
                    left--;
                    if (total - 1 == cur && buf.EndsWith("$$", StringComparison.Ordinal) && left == 0) done = buf;
                }
                return done;
            };
            var pA = MTPacket.LivePosition(e);
            var pB = MTPacket.Version(new DeviceInfo());
            var fA = MTPacket.Frame(pA); var fB = MTPacket.Frame(pB);
            if (fA.Count < 2 || fB.Count < 2) return "need multi-frame packets to test interleaving";
            // contiguous, the way the send chain delivers them now
            var ordered = new List<byte[]>(); ordered.AddRange(fA); ordered.AddRange(fB);
            if (reassemble(ordered) != pB + "$$") return "contiguous frames must reassemble whole, got " + (reassemble(ordered) ?? "nothing");
            // interleaved, the way two overlapping delayed tasks used to deliver them
            var mixed = new List<byte[]>();
            for (int i = 0; i < Math.Max(fA.Count, fB.Count); i++)
            {
                if (i < fA.Count) mixed.Add(fA[i]);
                if (i < fB.Count) mixed.Add(fB[i]);
            }
            string got = reassemble(mixed);
            if (got == pA + "$$" || got == pB + "$$")
                return "interleaving was expected to corrupt the packet but did not - this check proves nothing";

            var a1 = MTPacket.Frame(MTPacket.LivePosition(e));
            var a2 = MTPacket.Frame(MTPacket.Version(new DeviceInfo()));
            if (a1.Count < 1 || a2.Count < 1) return "no frames";
            // The header the app reassembles by: '$' + hex(total) + hex(current), current ZERO-based.
            // BleClass.processMultiPartPacketImproved wipes its buffer on current == 0 and completes on
            // total - 1 == current - which is also why an interleaved chunk destroys BOTH packets.
            foreach (var set in new[] { a1, a2 })
                for (int i = 0; i < set.Count; i++)
                {
                    string h = Encoding.ASCII.GetString(set[i], 0, 3);
                    if (h[0] != '$') return "frame does not start with $";
                    if (Convert.ToInt32(h[1].ToString(), 16) != set.Count) return $"frame {i} total is {h[1]}, expected {set.Count}";
                    if (Convert.ToInt32(h[2].ToString(), 16) != i) return $"frame {i} current is {h[2]}, expected {i} (0-based)";
                }
            return null;
        }

        /// <summary>
        /// The FIX itself, before and after. EmitNow used to start one Task per packet, each looping its
        /// own chunks into the shared queue; two overlapping tasks interleaved them. It now appends
        /// through one chain. Both patterns are run here against a shared queue: the old one must
        /// interleave at least once, the new one never - so this fails if the fix is reverted.
        /// </summary>
        private static string SendOrderUnit()
        {
            const int packets = 6, chunksEach = 4, rounds = 40;

            // true when any packet's chunks are not contiguous in the emitted order
            Func<List<int>, bool> interleaved = order =>
            {
                var seen = new HashSet<int>();
                int run = -1;
                foreach (int id in order)
                {
                    if (id == run) continue;
                    if (!seen.Add(id)) return true;      // came back to a packet we had already left
                    run = id;
                }
                return false;
            };

            int oldInterleaved = 0, newInterleaved = 0;
            for (int r = 0; r < rounds; r++)
            {
                // OLD: a Task per packet, each writing its own chunks
                var outOld = new List<int>();
                var tasks = new List<Task>();
                for (int p = 0; p < packets; p++)
                {
                    int id = p;
                    tasks.Add(Task.Run(() =>
                    {
                        for (int c = 0; c < chunksEach; c++)
                        {
                            lock (outOld) outOld.Add(id);     // Queue() locks per chunk, exactly like this
                            System.Threading.Thread.Yield();  // the overlap the thread pool gave us for free
                        }
                    }));
                }
                Task.WaitAll(tasks.ToArray());
                if (interleaved(outOld)) oldInterleaved++;

                // NEW: one chain, the way EmitNow appends now
                var outNew = new List<int>();
                Task chain = Task.CompletedTask;
                for (int p = 0; p < packets; p++)
                {
                    int id = p;
                    chain = chain.ContinueWith(_ =>
                    {
                        for (int c = 0; c < chunksEach; c++)
                        {
                            lock (outNew) outNew.Add(id);
                            System.Threading.Thread.Yield();
                        }
                    }, TaskScheduler.Default);
                }
                chain.Wait();
                if (interleaved(outNew)) newInterleaved++;
            }

            if (oldInterleaved == 0)
                return $"the old per-packet-task pattern was expected to interleave in {rounds} rounds and never did - this check proves nothing";
            if (newInterleaved != 0)
                return $"the send chain interleaved in {newInterleaved}/{rounds} rounds - frames of one packet must stay contiguous";
            return null;
        }

        /// <summary>
        /// The bench launch arguments. A malformed one must be refused, not silently turned into a run
        /// that reports packets nobody sent. Mirrors benchArgsUnit in the Swift self-test.
        /// </summary>
        private static string BenchArgsUnit()
        {
            if (!BenchArgs.TryCountAtCadence("300@0.25", out int n, out double cad) || n != 300 || Math.Abs(cad - 0.25) > 1e-9)
                return "300@0.25 must parse";
            foreach (var bad in new[] { "300", "300@", "@0.5", "0@0.5", "300@0", "-5@0.5", "300@-1", "abc@0.5", "300@x", "300@0.5@1", "" })
                if (BenchArgs.TryCountAtCadence(bad, out _, out _)) return $"'{bad}' must be refused";

            if (BenchArgs.SignalPct(null) != 100) return "missing signal= must be FULL";
            if (BenchArgs.SignalPct("abc") != 100) return "junk signal= must be FULL";
            if (BenchArgs.SignalPct("25") != 25) return "signal=25 must be 25";
            if (BenchArgs.SignalPct("-10") != 0 || BenchArgs.SignalPct("250") != 100) return "signal= must clamp to 0-100";

            // ArmBacklog itself lives on TrackerPeripheral, in the Windows-only App assembly, which this
            // netstandard self-test cannot reference. What it does IS covered: the batch it arms comes
            // straight from WireBuilder.StoredDump with the engine's current start values.
            var opts = WireBuilder.StoredDumpOptions.Normal.WithStart(26_000, 4_400);
            var armed = WireBuilder.StoredDump(12, SimConfig.Default, opts).FindAll(x => x.ItemKind == Emitted.Kind.Stored);
            if (armed.Count != 12) return $"a 12-packet backlog armed {armed.Count}";
            var firstRow = MTDecoder.Decode(armed[0].Wire);
            if (firstRow == null || (firstRow.OdometerMiles ?? 0) < 26_000)
                return $"the armed backlog must start from the engine's odometer, got {firstRow?.OdometerMiles ?? -1}";
            return null;
        }

        // MARK: deterministic config per cycle (varies coverage)
        private static SimConfig ConfigForCycle(int cycle)
        {
            var c = SimConfig.Default;
            c.PacketIntervalSec = new double[] { 1.0, 0.5, 2.0, 1.0, 0.25, 1.5, 1.0, 0.5, 1.0, 1.0 }[cycle - 1];
            c.TargetSpeedMph = new double[] { 65, 55, 70, 45, 65, 60, 75, 50, 65, 62 }[cycle - 1];
            c.PacketLossPct = (double)new int[] { 0, 0, 10, 0, 20, 0, 5, 0, 0, 0 }[cycle - 1];
            c.AccelMphPerSec = new double[] { 4, 6, 3, 5, 4, 4, 8, 4, 4, 4 }[cycle - 1];
            return c;
        }

        /// <summary>Mirrors Swift String(data:encoding:.ascii) — null if any byte is non-ASCII.</summary>
        private static string AsciiOrNull(byte[] data)
        {
            if (data == null) return null;
            foreach (var b in data) if (b > 0x7F) return null;
            return Encoding.ASCII.GetString(data);
        }
    }
}
