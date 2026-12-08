import 'dart:math' as math;

/// Grade adjusted pace (issues #254, #271): the flat-ground speed that would
/// take the same effort as the actual speed on the actual gradient.
///
/// The model mirrors the server's `server/app/analysis/gap.py`: Minetti et al.
/// (2002)'s energy cost of running against gradient, as a factor of flat
/// ground's, with the downhill benefit capped at [gapMinCostFactor]. GAP
/// speed = actual speed × factor. Both test suites check
/// contract/gap/cost-factor.json, so live and analysed GAP can't drift apart.
/// docs/GAP-PLAN.md has the reasoning.
///
/// What differs live is the gradient. The server takes it from the smoothed
/// elevation profile over a window centred on each step; live, there's no
/// future to centre on, and GPS altitude is too noisy, so [LiveGapTracker]
/// fits the barometer's height over the last [gapGradientWindowMeters] of
/// distance.

/// Distance the gradient is taken over.
const double gapGradientWindowMeters = 40;

/// A window shorter than this (just after Start or a resume) gives no
/// gradient, and the distance counts as flat.
const double gapMinGradientSpanMeters = 20;

/// Minetti's polynomial is only a good fit well inside its measured range.
const double gapMaxGradient = 0.3;

/// The most a descent can make an effort easier than flat ground.
const double gapMinCostFactor = 0.9;

double _energyCost(double g) =>
    155.4 * math.pow(g, 5) -
    30.4 * math.pow(g, 4) -
    43.3 * math.pow(g, 3) +
    46.3 * g * g +
    19.5 * g +
    3.6;

final double _flatCost = _energyCost(0);

/// How much harder (>1) or easier (<1) than flat ground running at
/// [gradient] (rise over run) is, downhill capped at [gapMinCostFactor].
double gapCostFactor(double gradient) {
  final g = gradient.clamp(-gapMaxGradient, gapMaxGradient);
  return math.max(_energyCost(g) / _flatCost, gapMinCostFactor);
}

/// Height in metres for a barometer reading, by the standard atmosphere.
/// Only differences are used, so weather moving the absolute level over an
/// activity doesn't matter.
double pressureAltitudeMeters(double hpa) =>
    44330.0 * (1 - math.pow(hpa / 1013.25, 1 / 5.255));

/// The run's grade adjusted figures at one moment, stamped into LiveMetrics
/// by the live run controller.
class LiveGap {
  /// Rise over run over the last [gapGradientWindowMeters], or null while
  /// there isn't [gapMinGradientSpanMeters] of it.
  final double? gradient;

  /// The split in progress's GAP speed so far, over its elapsed time like
  /// its actual average; null before it has any.
  final double? currentSplitSpeedMps;

  /// The last completed split's GAP speed; null before one completes.
  final double? lastSplitSpeedMps;

  /// GAP over the whole run so far, by moving time like the Avg tile.
  final double? avgSpeedMps;

  /// The live screen's current speed graded at [gradient], stamped in by
  /// the controller; null while paused, or with no current speed.
  final double? currentSpeedMps;

  const LiveGap({
    this.gradient,
    this.currentSplitSpeedMps,
    this.lastSplitSpeedMps,
    this.avgSpeedMps,
    this.currentSpeedMps,
  });

  /// A copy with [currentSpeedMps] set from the actual current speed.
  LiveGap withCurrentSpeed(double? actualSpeedMps) => LiveGap(
    gradient: gradient,
    currentSplitSpeedMps: currentSplitSpeedMps,
    lastSplitSpeedMps: lastSplitSpeedMps,
    avgSpeedMps: avgSpeedMps,
    currentSpeedMps: actualSpeedMps == null ? null : actualSpeedMps * costFactor,
  );

  /// [gapCostFactor] at [gradient], or 1 (flat) without one.
  double get costFactor => gradient == null ? 1 : gapCostFactor(gradient!);
}

/// Builds grade adjusted distance as the run goes, from the barometer.
///
/// Fed after every fix with the run's credited distance so far and that
/// fix's barometric height. Each metre credited counts as
/// [gapCostFactor] metres at the gradient at that moment, so a split's GAP
/// speed is its grade adjusted distance over its time, as on the server.
class LiveGapTracker {
  /// Barometric heights over the last [gapGradientWindowMeters], by credited
  /// distance. One per distance: standing still updates the latest height
  /// rather than piling up points at one place.
  final List<({double d, double h})> _window = [];

  /// Credited distance and grade adjusted distance after each step, both
  /// cumulative, so any stretch of the run can be looked up.
  final List<double> _distances = [0];
  final List<double> _gapDistances = [0];

  bool _hasAltitude = false;
  double? _gradient;

  /// Whether any fix has had a barometer reading. Without one there's no
  /// GAP at all: GPS altitude is too noisy for a live gradient.
  bool get hasAltitude => _hasAltitude;

  double? get gradient => _gradient;

  /// [distanceMeters] is the run's total credited distance after the fix
  /// (never less than the last call's); [altitudeMeters] is the fix's
  /// barometric height, null without a reading.
  void add(double distanceMeters, double? altitudeMeters) {
    final previous = _distances.last;
    if (distanceMeters < previous) return;
    if (altitudeMeters != null) {
      _hasAltitude = true;
      if (_window.isNotEmpty && _window.last.d == distanceMeters) {
        _window.last = (d: distanceMeters, h: altitudeMeters);
      } else {
        _window.add((d: distanceMeters, h: altitudeMeters));
      }
    }
    _window.removeWhere(
      (s) => s.d < distanceMeters - gapGradientWindowMeters,
    );
    _gradient = _slope();
    final step = distanceMeters - previous;
    if (step > 0) {
      final factor = _gradient == null ? 1.0 : gapCostFactor(_gradient!);
      _distances.add(distanceMeters);
      _gapDistances.add(_gapDistances.last + step * factor);
    }
  }

  /// Call on resume: a height change while paused isn't a slope, so the
  /// gradient starts again from the next fixes.
  void resetAnchor() {
    _window.clear();
    _gradient = null;
  }

  /// Least-squares slope of height against distance over the window, so
  /// every reading in it counts, not just the two ends.
  double? _slope() {
    if (_window.length < 2) return null;
    if (_window.last.d - _window.first.d < gapMinGradientSpanMeters) {
      return null;
    }
    final n = _window.length;
    var meanD = 0.0;
    var meanH = 0.0;
    for (final s in _window) {
      meanD += s.d;
      meanH += s.h;
    }
    meanD /= n;
    meanH /= n;
    var sdd = 0.0;
    var sdh = 0.0;
    for (final s in _window) {
      sdd += (s.d - meanD) * (s.d - meanD);
      sdh += (s.d - meanD) * (s.h - meanH);
    }
    return sdd > 0 ? sdh / sdd : null;
  }

  /// Grade adjusted distance up to credited distance [d].
  double gapDistanceAt(double d) {
    if (d <= 0) return 0;
    if (d >= _distances.last) return _gapDistances.last;
    var lo = 0;
    var hi = _distances.length - 1;
    while (hi - lo > 1) {
      final mid = (lo + hi) >> 1;
      if (_distances[mid] <= d) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    final d0 = _distances[lo];
    final d1 = _distances[hi];
    final g0 = _gapDistances[lo];
    final g1 = _gapDistances[hi];
    return g0 + (d - d0) / (d1 - d0) * (g1 - g0);
  }

  /// The GAP figures for a run whose totals are these, or null without a
  /// barometer. [splitStartDistanceMeters] is where the split in progress
  /// began; the last completed split ended there and covered
  /// [lastSplitDistanceMeters] in [lastSplitDuration].
  LiveGap? snapshot({
    required double distanceMeters,
    required double splitStartDistanceMeters,
    required Duration currentSplitElapsed,
    required Duration movingElapsed,
    double? lastSplitDistanceMeters,
    Duration? lastSplitDuration,
  }) {
    if (!_hasAltitude) return null;
    double? speed(double from, double to, Duration duration) {
      final seconds = duration.inMicroseconds / 1e6;
      if (seconds <= 0) return null;
      return (gapDistanceAt(to) - gapDistanceAt(from)) / seconds;
    }

    return LiveGap(
      gradient: _gradient,
      currentSplitSpeedMps: speed(
        splitStartDistanceMeters,
        distanceMeters,
        currentSplitElapsed,
      ),
      lastSplitSpeedMps:
          lastSplitDistanceMeters == null || lastSplitDuration == null
          ? null
          : speed(
              splitStartDistanceMeters - lastSplitDistanceMeters,
              splitStartDistanceMeters,
              lastSplitDuration,
            ),
      avgSpeedMps: speed(0, distanceMeters, movingElapsed),
    );
  }
}
