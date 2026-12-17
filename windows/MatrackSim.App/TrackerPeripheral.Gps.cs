using System;
using System.Windows.Media;
using MatrackSim.Core;

namespace MatrackSim.App
{
    // GPS row of the CONNECTION panel: LOCKED / WEAK / NO FIX / AUTO + how wrong the no-fix position is.
    // The model (MatrackSim.Core/GpsModel) feeds fields 6/7/8/15 of every live AND offline-recorded stored
    // packet; the map keeps the true track. A no-fix tracker reports a stale/approximate position, which
    // is what makes the app's track jump backward and snap back on re-lock.
    public sealed partial class TrackerPeripheral
    {
        private GpsFixMode lastGpsEffective = GpsFixMode.Locked;

        /// <summary>Make sure the engine's receiver uses the current Config's settings.</summary>
        private GpsModel GpsRx
        {
            get
            {
                if (engine.Gps == null || !ReferenceEquals(engine.Gps.Settings, Config.Gps))
                    engine.Gps = new GpsModel(Config.Gps);
                return engine.Gps;
            }
        }

        /// <summary>Called every sim tick (Step).</summary>
        private void TickGps(double dt)
        {
            var rx = GpsRx;
            rx.Tick(engine, dt);
            var now = rx.Effective;
            if (now != lastGpsEffective)
            {
                if (now == GpsFixMode.NoFix) Info($"🛰 GPS fix lost — packets now carry lock 0 and a wrong position ({rx.Describe()})");
                else if (lastGpsEffective == GpsFixMode.NoFix) Info($"🛰 GPS fix back ({rx.Describe()}) — position snaps to the true track");
                else Info($"🛰 GPS {rx.Describe()}");
                lastGpsEffective = now;
                RaiseGps();
            }
        }

        public void SetGpsMode(GpsFixMode mode)
        {
            Config.Gps.Mode = mode;
            var rx = GpsRx;
            Info(mode == GpsFixMode.Auto
                ? "🛰 GPS AUTO — random fix losses (frozen / behind / scatter, 100–2000 m) and weak spells"
                : $"🛰 GPS set to {rx.Describe()}");
            lastGpsEffective = rx.Effective;
            RaiseGps();
        }

        private void RaiseGps()
        {
            Raise(nameof(GpsState)); Raise(nameof(GpsBrush));
            Raise(nameof(ActiveGpsLocked)); Raise(nameof(ActiveGpsWeak)); Raise(nameof(ActiveGpsNoFix)); Raise(nameof(ActiveGpsAuto));
            Raise(nameof(GpsStyleIndex)); Raise(nameof(GpsErrorMeters)); Raise(nameof(GpsErrorText));
        }

        public string GpsState => GpsRx.Describe();
        public Brush GpsBrush
        {
            get
            {
                switch (GpsRx.Effective)
                {
                    case GpsFixMode.NoFix: return ThemeBrushes.Red;
                    case GpsFixMode.Weak: return ThemeBrushes.Amber;
                    default: return ThemeBrushes.Green;
                }
            }
        }
        public bool ActiveGpsLocked => Config.Gps.Mode == GpsFixMode.Locked;
        public bool ActiveGpsWeak => Config.Gps.Mode == GpsFixMode.Weak;
        public bool ActiveGpsNoFix => Config.Gps.Mode == GpsFixMode.NoFix;
        public bool ActiveGpsAuto => Config.Gps.Mode == GpsFixMode.Auto;

        /// <summary>0 = Frozen, 1 = Behind, 2 = Scatter (ComboBox index).</summary>
        public int GpsStyleIndex
        {
            get => (int)Config.Gps.Style;
            set
            {
                if ((int)Config.Gps.Style == value) return;
                Config.Gps.Style = (NoFixStyle)value;
                Info($"🛰 no-fix position: {Config.Gps.Style.ToString().ToLowerInvariant()}");
                RaiseGps();
            }
        }

        public double GpsErrorMeters
        {
            get => Config.Gps.ErrorMeters;
            set
            {
                double v = Math.Round(Math.Max(50, Math.Min(5000, value)) / 50) * 50;
                if (Math.Abs(v - Config.Gps.ErrorMeters) < 1) return;
                Config.Gps.ErrorMeters = v;
                Raise(nameof(GpsErrorMeters)); Raise(nameof(GpsErrorText)); Raise(nameof(GpsState));
            }
        }
        public string GpsErrorText => $"{Config.Gps.ErrorMeters:0} m";
    }
}
