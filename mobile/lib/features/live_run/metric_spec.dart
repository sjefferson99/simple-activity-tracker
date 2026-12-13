import '../../core/units/units.dart';
import '../../domain/models/current_split_info.dart';
import '../../domain/models/live_metrics.dart';
import '../../domain/tracking/activity_mode.dart';
import '../../domain/tracking/hr_target.dart';
import '../../domain/tracking/live_hr_verdict.dart';
import '../../domain/tracking/live_split_verdict.dart';
import '../../domain/tracking/split_target.dart';

/// Describes one metric tile: how to label it and how to derive its display
/// string from the current run state. The Phase 1 layout below is a fixed
/// list; a future customizable display just swaps in a different
/// (persisted) list of specs — the tile grid itself doesn't need to change.
class MetricSpec {
  final String id;

  /// Most tiles have a fixed label regardless of the speed/pace toggle;
  /// [_currentSplitSpec] is the exception ("Split pace" only makes sense in
  /// a pace-flavored [SpeedUnit] — it reads "Split speed" otherwise), so
  /// every spec's label is a function of [SpeedUnit] even though most ignore
  /// the argument.
  final String Function(SpeedUnit unit) label;

  /// One or two plain sentences on what the number actually measures — shown
  /// on tapping the tile. Worth spelling out for anything ambiguous (Time is
  /// wall clock, Avg is over moving time).
  final String description;

  final String Function(
    LiveMetrics metrics,
    double? currentSpeedMps,
    SpeedUnit unit,
  )
  valueOf;

  /// A second line of text under [valueOf]'s value (issue #99) — the split's
  /// size/target and, once a verdict is available, the delta text. Null for
  /// every tile except the split tiles.
  final String? Function(LiveMetrics metrics, SpeedUnit unit)? detail;

  /// Whether this tile's split is on/off its target, driving the tile's
  /// background tint (issue #99) — null when there is no target (or no
  /// tile-level notion of a target at all, i.e. every non-split tile).
  final SplitVerdict? Function(LiveMetrics metrics)? verdict;

  /// Whether the tile is shown at all for these metrics. Null means always.
  /// The heart rate tile uses it to appear only while a strap is connected.
  final bool Function(LiveMetrics metrics)? visibleWhen;

  /// The heart rate zone (0–5) tinting the tile in that zone's colour
  /// (issue #245). Null for no tint, and for every other tile.
  final int? Function(LiveMetrics metrics)? heartRateZone;

  const MetricSpec({
    required this.id,
    required this.label,
    required this.description,
    required this.valueOf,
    this.detail,
    this.verdict,
    this.visibleWhen,
    this.heartRateZone,
  });

  bool isVisible(LiveMetrics metrics) => visibleWhen?.call(metrics) ?? true;
}

String Function(SpeedUnit unit) _staticLabel(String text) =>
    (_) => text;

final MetricSpec _avgSpeedSpec = MetricSpec(
  id: 'avg_speed',
  label: _staticLabel('Avg'),
  description:
      'Average pace or speed over moving time only — time spent stationary '
      'or without usable GPS is excluded.',
  valueOf: (metrics, currentSpeedMps, unit) =>
      formatSpeedOrPace(metrics.avgSpeedMps, unit),
);

/// Wall-clock since Start (minus pauses), not moving time — a tile that
/// froze whenever GPS was weak or the user stood still read as a broken app.
/// Avg pace deliberately stays on moving time (Strava's "moving pace").
final MetricSpec _elapsedSpec = MetricSpec(
  id: 'elapsed',
  label: _staticLabel('Time'),
  description:
      'Time since you pressed Start, not counting pauses. Keeps counting '
      'while you are stationary or have no GPS fix.',
  valueOf: (metrics, currentSpeedMps, unit) =>
      formatDuration(metrics.elapsedWallClock),
);

final MetricSpec _distanceSpec = MetricSpec(
  id: 'distance',
  label: _staticLabel('Distance'),
  description:
      'Distance from accepted GPS fixes. Fixes with poor accuracy, '
      'implausible jumps, or stationary jitter are not counted.',
  // Both km and miles are always shown, stacked, regardless of the run's
  // distance unit — runners commonly use both at the same time (issue #94).
  valueOf: (metrics, currentSpeedMps, unit) =>
      '${formatDistanceKm(metrics.distanceMeters)} km\n'
      '${formatDistanceMi(metrics.distanceMeters)} mi',
);

/// The current split's average speed so far, over the split's elapsed time
/// (the Time tile's clock, issue #161) — null at the split's very start. This is the figure both the tile's
/// value and its target verdict are judged on (issue #99): never
/// instantaneous/chip speed, which is too noisy to color a tile with.
double? _currentSplitAvgSpeedMps(LiveMetrics metrics) {
  final elapsedSeconds = metrics.currentSplitElapsed.inMilliseconds / 1000;
  return elapsedSeconds <= 0
      ? null
      : metrics.currentSplitDistanceMeters / elapsedSeconds;
}

String _formatSplitSize(CurrentSplitInfo split, SpeedUnit unit) =>
    switch (split.sizeKind) {
      SplitSizeKind.distanceMeters =>
        formatSplitSizeMeters(split.size, unit.distanceUnit),
      SplitSizeKind.durationSeconds => formatSplitSizeSeconds(split.size),
    };

final MetricSpec _currentSplitSpec = MetricSpec(
  id: 'current_split',
  label: (unit) => unit.isPace ? 'Split pace' : 'Split speed',
  description:
      'Pace or speed over the current split so far, timed on the same clock '
      'as Time: only Pause stops it. Resets '
      'at each split boundary. When the split has a target, the tile turns '
      'green when you are within 1.3% of it (about 4 s/km at 5:00/km) and '
      'red otherwise, with an arrow showing which way to adjust. When the '
      'plan judges targets on grade adjusted pace, this shows the split\'s '
      'grade adjusted pace instead (marked GAP). A heart rate target is '
      'judged on your heart rate over the last 10 seconds, from a minute '
      'into the target; when your heart rate is out of range it decides '
      'the colour, otherwise the pace target does.',
  // Judged on grade adjusted pace (issue #271), the figure shown is the
  // one the colour and delta are about.
  valueOf: (metrics, currentSpeedMps, unit) =>
      formatSpeedOrPace(judgedCurrentSplitSpeedMps(metrics), unit),
  detail: (metrics, unit) {
    final split = metrics.currentSplit;
    final sizeText = _formatSplitSize(split, unit);
    final countText = split.plannedCount != null
        ? '${split.index}/${split.plannedCount}'
        : '${split.index}';
    final header =
        'Split $countText · $sizeText${judgesOnGap(metrics) ? ' · GAP' : ''}';
    final target = split.targetSpeedMps;
    final hrTarget = split.hrTarget;
    if (target == null && hrTarget == null) return header;

    // Heart rate decided the verdict (issue #249 D2): say what it read.
    final byHr = metrics.currentSplitVerdictReason == SplitVerdictReason.heartRate;
    final bpm = metrics.currentSplitHrBpm?.round();
    final hrDelta = switch (metrics.currentSplitVerdict) {
      _ when !byHr => null,
      SplitVerdict.onTarget || null => 'on target',
      SplitVerdict.tooFast => bpm == null ? 'HR high' : 'HR $bpm high',
      SplitVerdict.tooSlow => bpm == null ? 'HR low' : 'HR $bpm low',
    };
    final hrText = hrTarget == null ? null : 'HR ${hrTargetLabel(hrTarget)}';
    if (target == null) {
      return hrDelta == null ? '$header @ $hrText' : '$header @ $hrText\n$hrDelta';
    }

    // The target itself stays on screen even once a delta is available —
    // otherwise the one number you're aiming for disappears the moment you
    // start moving, leaving only "how far off" with no "off from what"
    // (found on-device: the header read "1.0 km/h slow" alone, with no way
    // to see the 5.0 km/h target that judgement was made against).
    final targetText =
        '${targetBoundSymbol(split.targetMode, unit)}'
        '${formatTargetForEditing(target, unit)}'
        '${hrText == null ? '' : ' · $hrText'}';
    if (hrDelta != null) return '$header @ $targetText\n$hrDelta';
    final avg = judgedCurrentSplitSpeedMps(metrics);
    if (avg == null) return '$header @ $targetText';
    // While hysteresis holds the split on target (issue #154), say so rather
    // than showing a correction arrow under a green number. The reverse
    // can't disagree: the live verdict only ever holds *on* target.
    final delta = metrics.currentSplitVerdict == SplitVerdict.onTarget
        ? 'on target'
        : formatTargetDelta(avg, target, unit, split.targetMode);
    return '$header @ $targetText\n$delta';
  },
  // The controller's live verdict, with hysteresis (issue #154), so the
  // tile and the audio cues never disagree.
  verdict: (metrics) => metrics.currentSplitVerdict,
);

/// How much of the current split is left — a countdown of remaining time
/// (time-kind split) or remaining distance and an estimated time (distance-
/// kind split, estimated from this split's own average pace so far). Added
/// after real on-device testing showed there was no way to tell how far
/// into (or how much was left of) a split without doing mental maths
/// against the elapsed-so-far/target size shown elsewhere on screen.
final MetricSpec _remainingSpec = MetricSpec(
  id: 'split_remaining',
  label: _staticLabel('Remaining'),
  description:
      'How much of the current split is left. For a distance split, the '
      'time is estimated from this split\'s own average pace so far, so it '
      'settles in as the split gets underway and may jump early on.',
  valueOf: (metrics, currentSpeedMps, unit) {
    final split = metrics.currentSplit;
    switch (split.sizeKind) {
      case SplitSizeKind.durationSeconds:
        final remaining =
            Duration(milliseconds: (split.size * 1000).round()) -
            metrics.currentSplitElapsed;
        return formatCountdown(remaining);
      case SplitSizeKind.distanceMeters:
        final remainingMeters = split.size - metrics.currentSplitDistanceMeters;
        if (remainingMeters <= 0) {
          return '${formatSplitSizeMeters(0, unit.distanceUnit)}\n--:--';
        }
        final distanceText = formatSplitSizeMeters(
          remainingMeters,
          unit.distanceUnit,
        );
        final avgSpeed = _currentSplitAvgSpeedMps(metrics);
        if (avgSpeed == null || avgSpeed <= 0) {
          return '$distanceText\n--:--';
        }
        final etaSeconds = remainingMeters / avgSpeed;
        return '$distanceText\n${formatCountdown(Duration(milliseconds: (etaSeconds * 1000).round()))}';
    }
  },
);

final MetricSpec _lastSplitSpec = MetricSpec(
  id: 'last_split',
  label: (unit) => unit.isPace ? 'Last split pace' : 'Last split speed',
  description:
      'Average pace or speed for the most recently completed split. For a '
      'time-based split preference every split has the same fixed duration, '
      // #78: showing that duration told the user nothing new — pace/speed
      // is the number that actually varies split-to-split there.
      'so pace/speed (not duration) is what actually varies split-to-split. '
      'When the split had a target, green/red shows whether it was met.',
  valueOf: (metrics, currentSpeedMps, unit) {
    final last = metrics.lastCompletedSplit;
    if (last == null) return formatSpeedOrPace(null, unit);
    // Split.index is already 1-based (see MetricsEngine).
    final gap = judgesOnGap(metrics) ? ' GAP' : '';
    return '#${last.index}  '
        '${formatSpeedOrPace(_lastSplitJudgedSpeedMps(metrics), unit)}$gap';
  },
  detail: (metrics, unit) {
    final last = metrics.lastCompletedSplit;
    final target = last?.targetSpeedMps;
    final speed = _lastSplitJudgedSpeedMps(metrics);
    if (last == null || target == null || speed == null) return null;
    return formatTargetDelta(speed, target, unit, last.targetMode);
  },
  verdict: (metrics) {
    final last = metrics.lastCompletedSplit;
    if (last == null) return null;
    // splitVerdict still applies its grace threshold against the split's
    // own duration — for any split long enough to be worth targeting in
    // practice this always passes, since a completed split's average is
    // already its final, settled figure (unlike the in-progress split
    // tile, whose grace exists because its average is still noisy this
    // early). A custom plan could in principle define a split shorter than
    // the grace period, in which case it simply shows no verdict, the same
    // as it would have while in progress.
    return splitVerdict(
      avgSpeedMps: _lastSplitJudgedSpeedMps(metrics),
      targetSpeedMps: last.targetSpeedMps,
      elapsedInSplit: last.duration,
      mode: last.targetMode,
    );
  },
);

/// The last completed split's speed as its target is judged: grade adjusted
/// when [judgesOnGap] (issue #271), else its actual average.
double? _lastSplitJudgedSpeedMps(LiveMetrics metrics) {
  final last = metrics.lastCompletedSplit;
  if (last == null) return null;
  return judgesOnGap(metrics)
      ? metrics.gap!.lastSplitSpeedMps
      : last.avgSpeedMps;
}

/// Grade adjusted pace right now (issue #271): the current pace or speed
/// times the cost of the gradient over the last 40 m, from the barometer.
/// Only on a phone with one: GPS altitude is too noisy for a live gradient.
final MetricSpec _gapSpec = MetricSpec(
  id: 'grade_adjusted_pace',
  label: (unit) => unit.isPace ? 'GAP' : 'GAP speed',
  description:
      'Grade adjusted pace: the pace on flat ground that would take the '
      'same effort as your current pace on the current slope, so a climb '
      'reads faster and a descent a little slower; underneath, the slope '
      'and the grade adjusted pace for the whole activity. The slope comes from '
      'the barometer over the last 40 m. Descents earn at most a 10% '
      'credit. Shown only on phones with a barometer.',
  valueOf: (metrics, currentSpeedMps, unit) =>
      formatSpeedOrPace(metrics.gap?.currentSpeedMps, unit),
  detail: (metrics, unit) {
    final gap = metrics.gap;
    final gradient = gap?.gradient;
    final String grade;
    if (gradient == null) {
      grade = 'Grade --';
    } else {
      final percent = gradient * 100;
      final sign = percent >= 0.05 ? '+' : (percent <= -0.05 ? '−' : '');
      grade = 'Grade $sign${percent.abs().toStringAsFixed(1)}%';
    }
    final avg = gap?.avgSpeedMps;
    return avg == null ? grade : '$grade · avg ${formatSpeedOrPace(avg, unit)}';
  },
  visibleWhen: (metrics) => metrics.gap != null,
);

/// Cycling has no notion of a 1km "split pace" the way running does — swapped
/// for max speed instead. Follows the same speed unit (km/h vs mph) as every
/// other tile, driven by the run's split preference (issue #94) rather than
/// a manual toggle — cycling mode hides pace entirely (see LiveRunScreen),
/// so [unit] is always a speed-flavored member here, never a pace one.
final MetricSpec _maxSpeedSpec = MetricSpec(
  id: 'max_speed',
  label: _staticLabel('Max speed'),
  description: 'Fastest speed between two accepted GPS fixes this ride.',
  valueOf: (metrics, currentSpeedMps, unit) {
    final maxSpeedMps = metrics.maxSpeedMps;
    if (maxSpeedMps == null) return '--.-';
    return unit.distanceUnit == DistanceUnit.mi
        ? '${formatMph(maxSpeedMps)} mph'
        : '${formatKmh(maxSpeedMps)} km/h';
  },
);

final MetricSpec _elevationGainSpec = MetricSpec(
  id: 'elevation_gain',
  label: (unit) => unit.distanceUnit == DistanceUnit.mi
      ? 'Elevation gain (ft)'
      : 'Elevation gain (m)',
  description:
      'Total climb from GPS altitude, smoothed so GPS jitter isn\'t counted '
      'as climbing — the same calculation the server uses after upload.',
  valueOf: (metrics, currentSpeedMps, unit) =>
      unit.distanceUnit == DistanceUnit.mi
      ? formatFeet(metrics.elevationGainMeters)
      : formatMeters(metrics.elevationGainMeters),
);

/// Only while a strap is connected (issue #243): with no strap, or once one
/// drops out mid-activity, the tile simply isn't there.
final MetricSpec _heartRateSpec = MetricSpec(
  id: 'heart_rate',
  label: _staticLabel('Heart rate (bpm)'),
  description:
      'Beats per minute from your Bluetooth heart rate strap. Shows "--" '
      'while the strap is connected but not reading, e.g. if it has lost '
      'skin contact. Once you have heart rate zones (set in Settings; zones '
      'on % of max heart rate use the highest recorded in the past year '
      'until you set a max) it also shows your zone, 1 to 5, in its colour.',
  valueOf: (metrics, currentSpeedMps, unit) =>
      metrics.heartRate?.bpm?.toString() ?? '--',
  // Issues #245, #248: the zone under the bpm, once there are zones.
  detail: (metrics, unit) => switch (metrics.heartRate?.zone) {
    null => null,
    0 => 'Below zone 1',
    final zone => 'Zone $zone',
  },
  visibleWhen: (metrics) => metrics.heartRate != null,
  heartRateZone: (metrics) => metrics.heartRate?.zone,
);

/// Rides only, while a cadence sensor is connected (issue #266), the same
/// way the heart rate tile follows its strap.
final MetricSpec _cadenceSpec = MetricSpec(
  id: 'cadence',
  label: _staticLabel('Cadence (rpm)'),
  description:
      'Pedal revolutions per minute from your Bluetooth cadence sensor. '
      'Reads 0 when you stop pedalling, and "--" while the sensor is '
      'connected but hasn\'t sent a rate yet.',
  valueOf: (metrics, currentSpeedMps, unit) =>
      metrics.cadence?.rpm?.toString() ?? '--',
  visibleWhen: (metrics) => metrics.cadence != null,
);

/// The Phase 1 static layout, used for [ActivityMode.running]. `avg_speed`,
/// `elapsed`, `distance` are shared with [_cyclingMetricSpecs] — only the two
/// pace-oriented split tiles differ.
final List<MetricSpec> _runningMetricSpecs = [
  _avgSpeedSpec,
  _elapsedSpec,
  _distanceSpec,
  _remainingSpec,
  _currentSplitSpec,
  _lastSplitSpec,
  _gapSpec,
  _heartRateSpec,
];

/// [ActivityMode.cycling] swaps the two split-pace tiles (which cycling mode
/// hides the whole speed/pace toggle for — pace isn't a cycling concept)
/// for max speed and elevation gain.
final List<MetricSpec> _cyclingMetricSpecs = [
  _avgSpeedSpec,
  _elapsedSpec,
  _distanceSpec,
  _maxSpeedSpec,
  _elevationGainSpec,
  _heartRateSpec,
  _cadenceSpec,
];

/// Kept for callers that haven't migrated to [metricSpecsFor] yet — equal to
/// the running-mode layout, which was the only layout before cycling mode
/// got its own tiles.
final List<MetricSpec> defaultMetricSpecs = _runningMetricSpecs;

List<MetricSpec> metricSpecsFor(ActivityMode mode) => switch (mode) {
  // Walking is tagged separately from running (issue #129) but shares its
  // tile layout — pace is just as relevant on foot whether walking or
  // running.
  ActivityMode.running || ActivityMode.walking => _runningMetricSpecs,
  ActivityMode.cycling => _cyclingMetricSpecs,
};

/// The tiles actually shown for [metrics]: [metricSpecsFor] minus any whose
/// [MetricSpec.visibleWhen] says no (the heart rate tile with no strap, the
/// cadence tile with no cadence sensor).
List<MetricSpec> visibleMetricSpecs(ActivityMode mode, LiveMetrics metrics) => [
  for (final spec in metricSpecsFor(mode))
    if (spec.isVisible(metrics)) spec,
];
