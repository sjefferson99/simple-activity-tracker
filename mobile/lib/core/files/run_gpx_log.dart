import 'dart:io';

import 'package:gpx/gpx.dart';

import '../../domain/models/track_point.dart';
import '../../domain/tracking/activity_mode.dart';
import '../../domain/tracking/run_clock.dart';
import '../../domain/tracking/split_plan.dart';

/// Namespace for this app's own per-point GPX extensions (accuracy/speed
/// diagnostics — see [RunGpxLog.addPoint]). A plain, unregistered URI is
/// fine: nothing resolves it, it just has to be unique enough not to clash
/// with a real extension schema. Unknown extensions are ignored by both the
/// `gpx` package's own reader and the server's `gpxpy`-based parser, so
/// adding these never breaks reading a file back.
const String _extensionsNamespaceUri =
    'https://simple-activity-tracker.local/gpx-extensions';
const String _extensionsPrefix = 'sat';

/// The prefix the `gpx` package writes Garmin TrackPointExtension elements
/// with; it must be declared with exactly this name.
const String _garminTrackPointPrefix = 'gpxtpx';

/// Builds a GPX 1.1 track for one run and flushes it to disk incrementally.
///
/// Crash safety: every [flush] serializes the *entire* accumulated track
/// (cheap at run-length point counts) to a temp file, then renames it over
/// the target file. A rename is atomic on the filesystems Android and iOS
/// use, so a crash mid-write never leaves a corrupt or half-written GPX
/// file — the previous flush's file stays valid until the new one lands.
class RunGpxLog {
  final File _targetFile;
  final SplitPlan _splitPlan;
  final ActivityMode _activityMode;

  /// The run's elapsed clock, whose spans are written as `sat:clock_spans`.
  /// Null only for callers with no clock (tests); the extension is then
  /// left out and the server falls back to the fixes' own timestamps.
  final RunClock? _clock;
  final Trk _track = Trk();
  Trkseg? _currentSegment;

  /// Whether any point carries a heart rate or cadence, so the Garmin
  /// namespace is only declared in files that use it (files without either
  /// stay byte-identical).
  bool _hasGarminTrackPoint = false;

  /// Chains flushes so a periodic flush and the final one can never write
  /// the same temp file concurrently and clobber each other's rename.
  Future<void> _pendingFlush = Future.value();

  RunGpxLog(
    this._targetFile,
    this._splitPlan,
    this._activityMode, {
    RunClock? clock,
  }) : _clock = clock {
    _startNewSegment();
  }

  /// Starts a fresh track segment — call on resume after a pause, so the
  /// paused gap isn't rendered as a single continuous segment.
  void startNewSegment() => _startNewSegment();

  void _startNewSegment() {
    final segment = Trkseg();
    _currentSegment = segment;
    _track.trksegs.add(segment);
  }

  void addPoint(TrackPoint point) {
    final heartRate = point.heartRateBpm;
    final cadence = point.cadence;
    final hasGarmin = heartRate != null || cadence != null;
    if (hasGarmin) _hasGarminTrackPoint = true;
    _currentSegment!.trkpts.add(
      Wpt(
        lat: point.latitude,
        lon: point.longitude,
        ele: point.elevationMeters,
        time: point.timestamp,
        // Diagnostic-only extensions (docs/GPS-METRICS-PLAN.md step 1): the
        // values MetricsEngine's acceptance gates actually decide on, which
        // a plain lat/lon/ele/time GPX otherwise has no way to show. Written
        // as strings — the `gpx` package's own extension map round-trips
        // element text as strings on read, not typed values.
        extensions: {
          '$_extensionsPrefix:accuracy': '${point.accuracyMeters}',
          '$_extensionsPrefix:has_accuracy': '${point.hasAccuracy}',
          if (point.speedMps != null)
            '$_extensionsPrefix:speed': '${point.speedMps}',
          '$_extensionsPrefix:has_speed': '${point.hasSpeed}',
          // Mean reading over the second before the fix, for elevation work
          // (issue #184): absent, not a placeholder, with no barometer.
          if (point.pressureHpa != null)
            '$_extensionsPrefix:pressure_hpa': '${point.pressureHpa}',
          // Elevation-tuning diagnostics (docs/BAROMETER-PLAN.md), each
          // absent when unavailable.
          if (point.pressureSdHpa != null)
            '$_extensionsPrefix:pressure_sd': point.pressureSdHpa!
                .toStringAsFixed(4),
          if (point.verticalAccuracyMeters != null)
            '$_extensionsPrefix:vertical_accuracy':
                '${point.verticalAccuracyMeters}',
          if (point.motionRmsMps2 != null)
            '$_extensionsPrefix:motion_rms': point.motionRmsMps2!
                .toStringAsFixed(3),
          if (point.cadenceHz != null)
            '$_extensionsPrefix:cadence_hz': point.cadenceHz!.toStringAsFixed(
              2,
            ),
          // A ride's wheel speed sensor (issue #267): the distance it has
          // credited this activity so far (metres, cumulative) and its speed
          // (m/s). Absent with no sensor in use. The difference between two
          // fixes' wheel distances is what the phone credited between them.
          if (point.wheelDistanceMeters != null)
            '$_extensionsPrefix:wheel_distance': point.wheelDistanceMeters!
                .toStringAsFixed(2),
          if (point.wheelSpeedMps != null)
            '$_extensionsPrefix:wheel_speed': point.wheelSpeedMps!
                .toStringAsFixed(3),
        },
        // Heart rate (issue #243) in the standard Garmin TrackPointExtension
        // that Strava, Garmin Connect and most tools read, rather than a new
        // sat: extension only this app's server would understand. Cadence
        // (issue #253) goes next to it, for the same reason.
        typedExtensions: !hasGarmin
            ? null
            : WptTypedExtensions(
                garmin: GarminWptExtensions(
                  trackPointV1: GarminTrackPointExtensionV1(
                    heartRate: heartRate,
                    cadence: cadence,
                  ),
                ),
              ),
      ),
    );
  }

  /// Serializes the current track to a temp file and atomically renames it
  /// over the target file. Concurrent calls are queued rather than run in
  /// parallel, so they cannot race on the shared temp path.
  Future<void> flush() {
    final result = _pendingFlush.then((_) => _writeSnapshot());
    // The chain itself must stay un-failed, otherwise one bad write would
    // make every later flush inherit that error. Callers still see it.
    _pendingFlush = result.catchError((_) {});
    return result;
  }

  Future<void> _writeSnapshot() async {
    final base = _splitPlan.base;
    final clockSpans = _clock == null
        ? null
        : formatClockSpans(_clock.activeSpans);
    final gpx = Gpx()
      ..creator = 'Simple Activity Tracker'
      ..trks = [_track]
      ..extensions = {
        // Split-plan data is running-only (issue #99 D8) — a plan configured
        // while running must not leak into a cycling activity's GPX just
        // because the setting is a single global/persisted value (#109).
        if (_activityMode.supportsSplits) ...{
          '$_extensionsPrefix:split_type': base.gpxSplitType,
          '$_extensionsPrefix:split_value': '${base.value}',
          // Additional, server-ignored-for-now extensions (issue #99 §4.2) —
          // the phone's own split targets, written alongside the unchanged
          // split_type/split_value above so the server's existing analysis
          // and the web UI's re-slice control keep working exactly as today.
          if (!_splitPlan.isCustom && _splitPlan.rollingTargetSpeedMps != null)
            '$_extensionsPrefix:split_target':
                '${_splitPlan.rollingTargetSpeedMps}',
          if (_splitPlan.gpxPlanValue != null)
            '$_extensionsPrefix:split_plan': _splitPlan.gpxPlanValue!,
          '$_extensionsPrefix:split_targets_as': _splitPlan.targetsAsPace
              ? 'pace'
              : 'speed',
          // How each target is judged (issue #226), only when one isn't
          // exact — a new extension, so sat:split_plan's format is unchanged
          // and older servers simply judge every target exactly.
          '$_extensionsPrefix:split_target_modes':
              ?_splitPlan.gpxTargetModesValue,
          // Judge the targets on grade adjusted pace (issues #254, #271),
          // only when set; older servers ignore it and judge actual pace.
          '$_extensionsPrefix:split_targets_on_gap':
              ?_splitPlan.gpxTargetsOnGapValue,
          // Heart rate targets (issue #249): the bpm each split was judged
          // on, and for display the zone a target was entered as. Only when
          // a split has one; older servers ignore both and judge pace only.
          '$_extensionsPrefix:split_hr_targets': ?_splitPlan.gpxHrTargetsValue,
          '$_extensionsPrefix:split_hr_target_zones':
              ?_splitPlan.gpxHrTargetZonesValue,
        },
        // When the run's clock ran (issue #161): splits are timed on this
        // clock — since Start, stopped only by Pause — and the fixes alone
        // can't say when Start, a pause, a resume or Stop happened.
        '$_extensionsPrefix:clock_spans': ?clockSpans,
      };
    final xml = GpxWriter().asString(
      gpx,
      pretty: true,
      compatibility: GpxCompatibilityMode.gpx11,
      namespaces: {
        _extensionsPrefix: _extensionsNamespaceUri,
        if (_hasGarminTrackPoint)
          _garminTrackPointPrefix: GpxNamespaces.garminTrackPointExtension,
      },
    );

    final tempFile = File('${_targetFile.path}.tmp');
    await tempFile.writeAsString(xml, flush: true);
    await tempFile.rename(_targetFile.path);
  }

  /// Drops any track segments that never received a point (e.g. a
  /// pause/resume with no motion in between) before the final flush.
  Future<void> finalizeAndFlush() async {
    _track.trksegs.removeWhere((segment) => segment.trkpts.isEmpty);
    await flush();
  }
}

/// `sat:clock_spans`: each span as `start/end` in ISO 8601 UTC, joined by
/// `;`, in order. A span still running when the file was written (a crash,
/// or a flush mid-run) has an empty end (`start/`). Never change this
/// format: the server parses it (docs/VERSIONING.md §5).
String formatClockSpans(List<(DateTime, DateTime?)> spans) => [
  for (final (start, end) in spans)
    '${start.toUtc().toIso8601String()}/${end?.toUtc().toIso8601String() ?? ''}',
].join(';');
