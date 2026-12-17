using System;
using System.Collections.Generic;

namespace MatrackSim.Core
{
    /// <summary>GPS receiver state the tracker reports.</summary>
    public enum GpsFixMode
    {
        /// <summary>Normal: lock 3, 11 satellites, true position.</summary>
        Locked,
        /// <summary>Few satellites: lock 2 (the app still counts 2|3 as locked), ±10 m wobble.</summary>
        Weak,
        /// <summary>No fix: lock 0, 0–2 satellites, and a WRONG position nearby (see <see cref="NoFixStyle"/>).</summary>
        NoFix,
        /// <summary>Random spells of NoFix / Weak with random style and error — covers mixed real-world cases.</summary>
        Auto,
    }

    /// <summary>
    /// Which wrong position a tracker without a fix reports. A real receiver does not send "no position";
    /// it sends a stale or approximate one. On the app's map / in a stored replay that shows up as the
    /// truck stopping, jumping BACKWARD, or zig-zagging, and then snapping to the right place on re-lock.
    /// </summary>
    public enum NoFixStyle
    {
        /// <summary>Last good fix repeated — the truck seems to stop, then jumps ahead on re-lock.</summary>
        Frozen,
        /// <summary>A point ErrorMeters back along the driven track — jumps BACKWARD on loss, forward on re-lock.</summary>
        Behind,
        /// <summary>A random point within ErrorMeters of the true position, new every packet — zig-zag.</summary>
        Scatter,
    }

    /// <summary>User-facing GPS settings (shared by the live engine and generated stored dumps).</summary>
    public sealed class GpsSettings
    {
        public GpsFixMode Mode = GpsFixMode.Locked;
        public NoFixStyle Style = NoFixStyle.Behind;
        /// <summary>How far off the reported position is without a fix (meters).</summary>
        public double ErrorMeters = 500;

        // AUTO timing (seconds of sim time)
        public double AutoMinGapSec = 120;
        public double AutoMaxGapSec = 600;
        public double AutoMinSpellSec = 20;
        public double AutoMaxSpellSec = 180;
        /// <summary>Share of AUTO spells that are a full loss (NoFix); the rest are Weak.</summary>
        public double AutoNoFixShare = 0.75;
    }

    /// <summary>What goes on the wire for fields 6, 7, 8 and 15.</summary>
    public struct GpsReport
    {
        public double Latitude;
        public double Longitude;
        public int Lock;          // field 8: 3 = good fix, 2 = weak (still "locked" for the app), 0 = no fix
        public int Satellites;    // field 15
        public bool HasFix => Lock == 2 || Lock == 3;   // the app's rule (UtilParser: 2 || 3 → lock = 1)
    }

    /// <summary>
    /// Simulated GPS receiver. Fed the TRUE position every tick (Tick); produces what the tracker REPORTS
    /// (Report). The true position (EngineState.Latitude/Longitude) is never modified, so the map and the
    /// route keep the real track while the packets carry the receiver's view of it.
    /// </summary>
    public sealed class GpsModel
    {
        public readonly GpsSettings Settings;
        private readonly Random rng;

        // breadcrumb of the true track: (distance driven in meters, lat, lon)
        private readonly List<(double DistM, double Lat, double Lon)> track = new List<(double, double, double)>();
        private const double TrackKeepMeters = 25_000;

        private double lastFixLat = double.NaN, lastFixLon = double.NaN;
        private double frozenLat = double.NaN, frozenLon = double.NaN;
        private bool wasNoFix;

        // AUTO state
        private double autoTimer;
        private GpsFixMode autoState = GpsFixMode.Locked;
        private NoFixStyle autoStyle = NoFixStyle.Behind;
        private double autoError = 500;

        public GpsModel(GpsSettings settings, int? seed = null)
        {
            Settings = settings ?? new GpsSettings();
            rng = seed.HasValue ? new Random(seed.Value) : new Random();
            autoTimer = Between(Settings.AutoMinGapSec, Settings.AutoMaxGapSec);
        }

        /// <summary>The state in force right now (AUTO resolved to Locked / Weak / NoFix).</summary>
        public GpsFixMode Effective => Settings.Mode == GpsFixMode.Auto ? autoState : Settings.Mode;
        public NoFixStyle EffectiveStyle => Settings.Mode == GpsFixMode.Auto ? autoStyle : Settings.Style;
        public double EffectiveError => Settings.Mode == GpsFixMode.Auto ? autoError : Settings.ErrorMeters;

        /// <summary>Short status for the UI, e.g. "NO FIX · behind 500 m".</summary>
        public string Describe()
        {
            string auto = Settings.Mode == GpsFixMode.Auto ? "AUTO · " : "";
            switch (Effective)
            {
                case GpsFixMode.Weak: return auto + "WEAK · lock 2 · 4 sats";
                case GpsFixMode.NoFix:
                    string how = EffectiveStyle == NoFixStyle.Frozen ? "frozen at last fix"
                               : EffectiveStyle == NoFixStyle.Behind ? $"{EffectiveError:0} m behind"
                               : $"scatter ±{EffectiveError:0} m";
                    return auto + "NO FIX · " + how;
                default: return auto + "LOCKED · lock 3 · 11 sats";
            }
        }

        /// <summary>Feed the true position. dt = sim seconds since the last call.</summary>
        public void Tick(EngineState e, double dt)
        {
            double dist = e.OdometerMiles * 1609.344;
            if (track.Count == 0 || dist - track[track.Count - 1].DistM >= 5 || dist < track[track.Count - 1].DistM)
            {
                if (track.Count > 0 && dist < track[track.Count - 1].DistM) track.Clear();   // odometer reset/jump back
                track.Add((dist, e.Latitude, e.Longitude));
                while (track.Count > 2 && track[0].DistM < dist - TrackKeepMeters) track.RemoveAt(0);
            }

            if (Settings.Mode != GpsFixMode.Auto) return;
            if (dt > Settings.AutoMaxSpellSec)
            {
                // Coarse steps (e.g. a 30-minute stored record): decide the state for this step by chance.
                double r = rng.NextDouble();
                if (r < 0.35 * Settings.AutoNoFixShare) StartSpell(GpsFixMode.NoFix);
                else if (r < 0.35) StartSpell(GpsFixMode.Weak);
                else autoState = GpsFixMode.Locked;
                return;
            }
            autoTimer -= dt;
            if (autoTimer > 0) return;
            if (autoState == GpsFixMode.Locked)
            {
                StartSpell(rng.NextDouble() < Settings.AutoNoFixShare ? GpsFixMode.NoFix : GpsFixMode.Weak);
                autoTimer = Between(Settings.AutoMinSpellSec, Settings.AutoMaxSpellSec);
            }
            else
            {
                autoState = GpsFixMode.Locked;
                autoTimer = Between(Settings.AutoMinGapSec, Settings.AutoMaxGapSec);
            }
        }

        private void StartSpell(GpsFixMode state)
        {
            autoState = state;
            autoStyle = (NoFixStyle)rng.Next(3);
            autoError = Math.Round(Between(100, 2000) / 50) * 50;
        }

        /// <summary>What the tracker puts on the wire for this packet.</summary>
        public GpsReport Report(EngineState e)
        {
            var mode = Effective;
            if (mode == GpsFixMode.NoFix)
            {
                if (!wasNoFix)
                {
                    wasNoFix = true;
                    frozenLat = double.IsNaN(lastFixLat) ? e.Latitude : lastFixLat;
                    frozenLon = double.IsNaN(lastFixLon) ? e.Longitude : lastFixLon;
                }
                double lat, lon;
                switch (EffectiveStyle)
                {
                    case NoFixStyle.Frozen: lat = frozenLat; lon = frozenLon; break;
                    case NoFixStyle.Behind: (lat, lon) = BehindOnTrack(e, EffectiveError); break;
                    default:                (lat, lon) = Offset(e.Latitude, e.Longitude, rng.NextDouble() * 360, EffectiveError * (0.3 + 0.7 * rng.NextDouble())); break;
                }
                return new GpsReport { Latitude = lat, Longitude = lon, Lock = 0, Satellites = rng.Next(0, 3) };
            }

            wasNoFix = false;
            if (mode == GpsFixMode.Weak)
            {
                var (lat, lon) = Offset(e.Latitude, e.Longitude, rng.NextDouble() * 360, 10 * rng.NextDouble());
                lastFixLat = lat; lastFixLon = lon;
                return new GpsReport { Latitude = lat, Longitude = lon, Lock = 2, Satellites = 4 };
            }
            lastFixLat = e.Latitude; lastFixLon = e.Longitude;
            return new GpsReport { Latitude = e.Latitude, Longitude = e.Longitude, Lock = 3, Satellites = e.Satellites };
        }

        /// <summary>The true track point `meters` back from where the truck is now.</summary>
        private (double, double) BehindOnTrack(EngineState e, double meters)
        {
            double target = e.OdometerMiles * 1609.344 - meters;
            if (track.Count == 0) return (e.Latitude, e.Longitude);
            for (int i = track.Count - 1; i >= 0; i--)
                if (track[i].DistM <= target) return (track[i].Lat, track[i].Lon);
            // Not enough history (just started / stood still): step back along the heading instead.
            var first = track[0];
            double missing = Math.Max(0, first.DistM - target);
            return Offset(first.Lat, first.Lon, e.HeadingDeg + 180, missing);
        }

        public static (double, double) Offset(double lat, double lon, double bearingDeg, double meters)
        {
            double rad = bearingDeg * Math.PI / 180.0;
            double dLat = meters * Math.Cos(rad) / 111_320.0;
            double scale = Math.Max(0.05, Math.Cos(lat * Math.PI / 180.0));
            double dLon = meters * Math.Sin(rad) / (111_320.0 * scale);
            return (lat + dLat, lon + dLon);
        }

        private double Between(double a, double b) => a + (b - a) * rng.NextDouble();
    }
}
