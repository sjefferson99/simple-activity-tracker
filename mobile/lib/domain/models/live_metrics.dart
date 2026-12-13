import '../tracking/grade_adjusted_pace.dart';
import '../tracking/live_hr_verdict.dart' show SplitVerdictReason;
import '../tracking/split_target.dart';
import 'current_split_info.dart';
import 'split.dart';

/// The heart rate tile's input, stamped into [LiveMetrics] by the live run
/// controller (issue #243). Present only while a strap is connected, which
/// is exactly when the tile shows; [bpm] is null while connected but with no
/// recent reading (the tile then reads "--").
class LiveHeartRate {
  final int? bpm;

  /// 0 (below zone 1) to 5 for [bpm] (issue #245); null with no reading or
  /// no max heart rate to work zones out from.
  final int? zone;

  const LiveHeartRate({this.bpm, this.zone});
}

/// The cadence tile's input on rides (issue #266), stamped in like
/// [LiveHeartRate]. Present only while a cadence sensor is connected; [rpm]
/// is null while connected but with no rate yet (the tile reads "--"), and 0
/// once the crank stops.
class LiveCadence {
  final int? rpm;

  const LiveCadence({this.rpm});
}

/// Snapshot of a run's metrics at a point in time. Produced by
/// [MetricsEngine] from accepted track points and pause history.
class LiveMetrics {
  /// **Moving** time: only advances while GPS segments are being accepted.
  /// Feeds [avgSpeedMps] and the server's `moving_seconds`. Not what the
  /// "Time" tile shows — that's [elapsedWallClock].
  final Duration elapsed;

  /// Wall-clock time since Start minus explicit pauses (see `RunClock`):
  /// the "Time" tile, and the clock every split is timed on (issue #161).
  /// Keeps counting when no fix is accepted, or none arrives at all, because
  /// the controller advances the engine's clock on every UI tick.
  final Duration elapsedWallClock;

  final double distanceMeters;
  final double? avgSpeedMps;
  final List<Split> completedSplits;

  /// Elapsed time ([elapsedWallClock]'s clock, not moving time) and
  /// distance covered within the split still in progress (i.e. since the
  /// last completed split boundary).
  final Duration currentSplitElapsed;
  final double currentSplitDistanceMeters;

  /// The split currently in progress: its index, size, and target (issue
  /// #99). Never null once a run has a [MetricsEngine] — even
  /// [LiveMetrics.zero] carries split 1 of whatever plan the engine was
  /// constructed with as its default.
  final CurrentSplitInfo currentSplit;

  /// Highest accepted instantaneous/segment speed seen so far this run. Null
  /// until at least one segment has been accepted, so "no data yet" isn't
  /// confused with "stationary". Unaffected by pause/resume, same as
  /// [distanceMeters].
  final double? maxSpeedMps;

  /// Cumulative climb from GPS altitude, smoothed and dead-banded by
  /// `ElevationAccumulator` — the same algorithm the server's analysis uses,
  /// so this matches its `elevation.gain_m` for the same fixes. Kept across
  /// pause/resume, same as [distanceMeters]; a height change while paused
  /// isn't counted.
  final double elevationGainMeters;

  /// The split in progress's live on/off-target verdict, with hysteresis
  /// (issue #154; see LiveSplitVerdictTracker). Stamped in by the
  /// controller, not [MetricsEngine], because it depends on the previous
  /// tick's verdict. Null with no target, within the grace period, or
  /// wherever no tracker ran (e.g. a reopened run).
  final SplitVerdict? currentSplitVerdict;

  /// What decided [currentSplitVerdict] (issue #249 D2): the pace target, or
  /// the heart rate target. Null with no verdict.
  final SplitVerdictReason? currentSplitVerdictReason;

  /// The smoothed heart rate the split's heart rate target is judged on
  /// (issue #249 D5), for the spoken reason. Null without a reading, or
  /// wherever no tracker ran.
  final double? currentSplitHrBpm;

  /// Null when no heart rate strap is connected. Stamped in by the
  /// controller, not [MetricsEngine], like [currentSplitVerdict].
  final LiveHeartRate? heartRate;

  /// Null except on a ride with a cadence sensor connected. Stamped in by
  /// the controller like [heartRate].
  final LiveCadence? cadence;

  /// Grade adjusted pace figures (issue #271), stamped in by the controller
  /// from the barometer. Null with no barometer, and for cycling.
  final LiveGap? gap;

  const LiveMetrics({
    required this.elapsed,
    required this.distanceMeters,
    required this.avgSpeedMps,
    required this.completedSplits,
    required this.currentSplitElapsed,
    required this.currentSplitDistanceMeters,
    required this.currentSplit,
    this.maxSpeedMps,
    this.elevationGainMeters = 0,
    this.elapsedWallClock = Duration.zero,
    this.currentSplitVerdict,
    this.currentSplitVerdictReason,
    this.currentSplitHrBpm,
    this.heartRate,
    this.cadence,
    this.gap,
  });

  LiveMetrics copyWith({Duration? elapsedWallClock}) => LiveMetrics(
    elapsed: elapsed,
    elapsedWallClock: elapsedWallClock ?? this.elapsedWallClock,
    distanceMeters: distanceMeters,
    avgSpeedMps: avgSpeedMps,
    completedSplits: completedSplits,
    currentSplitElapsed: currentSplitElapsed,
    currentSplitDistanceMeters: currentSplitDistanceMeters,
    currentSplit: currentSplit,
    maxSpeedMps: maxSpeedMps,
    elevationGainMeters: elevationGainMeters,
    currentSplitVerdict: currentSplitVerdict,
    currentSplitVerdictReason: currentSplitVerdictReason,
    currentSplitHrBpm: currentSplitHrBpm,
    heartRate: heartRate,
    cadence: cadence,
    gap: gap,
  );

  /// A copy with [currentSplitVerdict] (and its [reason] and the judged
  /// [hrBpm]) replaced, null included, which [copyWith]'s `??` style can't
  /// express.
  LiveMetrics withCurrentSplitVerdict(
    SplitVerdict? verdict, {
    SplitVerdictReason? reason,
    double? hrBpm,
  }) => LiveMetrics(
    elapsed: elapsed,
    elapsedWallClock: elapsedWallClock,
    distanceMeters: distanceMeters,
    avgSpeedMps: avgSpeedMps,
    completedSplits: completedSplits,
    currentSplitElapsed: currentSplitElapsed,
    currentSplitDistanceMeters: currentSplitDistanceMeters,
    currentSplit: currentSplit,
    maxSpeedMps: maxSpeedMps,
    elevationGainMeters: elevationGainMeters,
    currentSplitVerdict: verdict,
    currentSplitVerdictReason: verdict == null ? null : reason,
    currentSplitHrBpm: hrBpm,
    heartRate: heartRate,
    cadence: cadence,
    gap: gap,
  );

  /// A copy with [heartRate] replaced (null included).
  LiveMetrics withHeartRate(LiveHeartRate? heartRate) => LiveMetrics(
    elapsed: elapsed,
    elapsedWallClock: elapsedWallClock,
    distanceMeters: distanceMeters,
    avgSpeedMps: avgSpeedMps,
    completedSplits: completedSplits,
    currentSplitElapsed: currentSplitElapsed,
    currentSplitDistanceMeters: currentSplitDistanceMeters,
    currentSplit: currentSplit,
    maxSpeedMps: maxSpeedMps,
    elevationGainMeters: elevationGainMeters,
    currentSplitVerdict: currentSplitVerdict,
    currentSplitVerdictReason: currentSplitVerdictReason,
    currentSplitHrBpm: currentSplitHrBpm,
    heartRate: heartRate,
    cadence: cadence,
    gap: gap,
  );

  /// A copy with [cadence] replaced (null included).
  LiveMetrics withCadence(LiveCadence? cadence) => LiveMetrics(
    elapsed: elapsed,
    elapsedWallClock: elapsedWallClock,
    distanceMeters: distanceMeters,
    avgSpeedMps: avgSpeedMps,
    completedSplits: completedSplits,
    currentSplitElapsed: currentSplitElapsed,
    currentSplitDistanceMeters: currentSplitDistanceMeters,
    currentSplit: currentSplit,
    maxSpeedMps: maxSpeedMps,
    elevationGainMeters: elevationGainMeters,
    currentSplitVerdict: currentSplitVerdict,
    currentSplitVerdictReason: currentSplitVerdictReason,
    currentSplitHrBpm: currentSplitHrBpm,
    heartRate: heartRate,
    cadence: cadence,
    gap: gap,
  );

  /// A copy with [gap] replaced (null included).
  LiveMetrics withGap(LiveGap? gap) => LiveMetrics(
    elapsed: elapsed,
    elapsedWallClock: elapsedWallClock,
    distanceMeters: distanceMeters,
    avgSpeedMps: avgSpeedMps,
    completedSplits: completedSplits,
    currentSplitElapsed: currentSplitElapsed,
    currentSplitDistanceMeters: currentSplitDistanceMeters,
    currentSplit: currentSplit,
    maxSpeedMps: maxSpeedMps,
    elevationGainMeters: elevationGainMeters,
    currentSplitVerdict: currentSplitVerdict,
    currentSplitVerdictReason: currentSplitVerdictReason,
    currentSplitHrBpm: currentSplitHrBpm,
    heartRate: heartRate,
    cadence: cadence,
    gap: gap,
  );

  static const zero = LiveMetrics(
    elapsed: Duration.zero,
    distanceMeters: 0,
    avgSpeedMps: null,
    completedSplits: [],
    currentSplitElapsed: Duration.zero,
    currentSplitDistanceMeters: 0,
    currentSplit: CurrentSplitInfo(
      index: 1,
      plannedCount: null,
      sizeKind: SplitSizeKind.distanceMeters,
      size: 1000,
      targetSpeedMps: null,
    ),
    maxSpeedMps: null,
    elevationGainMeters: 0,
  );

  Split? get lastCompletedSplit =>
      completedSplits.isEmpty ? null : completedSplits.last;
}
