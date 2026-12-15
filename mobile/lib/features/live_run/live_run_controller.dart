import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:meta/meta.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:uuid/uuid.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../core/audio/split_audio_announcer.dart';
import '../../core/audio/split_audio_service.dart';
import '../../core/audio/split_audio_settings_controller.dart';
import '../../core/files/run_export_service.dart';
import '../../core/files/run_file_paths.dart';
import '../../core/files/run_gpx_log.dart';
import '../../core/cadence/cadence_sensor_controller.dart';
import '../../core/heart_rate/heart_rate_controller.dart';
import '../../core/heart_rate/heart_rate_zone_controller.dart';
import '../../core/location/geolocator_location_service.dart';
import '../../core/location/location_permission_state.dart';
import '../../core/location/location_sample.dart';
import '../../core/location/location_service.dart';
import '../../core/sensors/barometer_service.dart';
import '../../core/sensors/motion_service.dart';
import '../../core/sensors/sensors_plus_barometer_service.dart';
import '../../core/sensors/sensors_plus_motion_service.dart';
import '../../core/speed/speed_sensor_controller.dart';
import '../../core/sync/file_run_store.dart';
import '../../core/sync/live_upload_service.dart';
import '../../core/sync/sync_service.dart';
import '../../core/tracking/activity_mode_controller.dart';
import '../../core/tracking/core_paces_controller.dart';
import '../../core/tracking/longest_run_controller.dart';
import '../../core/tracking/split_plan_controller.dart';
import '../../core/training_plans/training_plan_selection_controller.dart';
import '../../core/training_plans/training_plan_service.dart';
import '../../core/units/units.dart' show DistanceUnit, SpeedUnit;
import '../../domain/models/current_split_info.dart';
import '../../domain/models/live_metrics.dart';
import '../../domain/models/run_record.dart';
import '../../domain/models/run_summary.dart';
import '../../domain/models/sync_status.dart';
import '../../domain/models/track_point.dart';
import '../../domain/models/wheel_sample.dart';
import '../../domain/tracking/activity_mode.dart';
import '../../domain/tracking/grade_adjusted_pace.dart';
import '../../domain/tracking/metrics_engine.dart';
import '../../domain/tracking/calibrated_display_speed.dart';
import '../../domain/tracking/motion_window.dart';
import '../../domain/tracking/pressure_window.dart';
import '../../domain/tracking/gpx_cadence.dart';
import '../../domain/tracking/heart_rate_zones.dart';
import '../../domain/tracking/run_clock.dart';
import '../../domain/tracking/run_phase.dart';
import '../../domain/tracking/live_hr_verdict.dart';
import '../../domain/tracking/live_split_verdict.dart';
import '../../domain/tracking/split_audio_cue.dart';
import '../../domain/tracking/split_audio_settings.dart';
import '../../domain/tracking/split_plan.dart';
import '../../domain/tracking/split_preference.dart' show SplitKind;
import '../../domain/training_plans/training_plan_selection.dart';
import '../../domain/training_plans/training_plan_tolerance.dart';
import 'live_run_state.dart';

const _gpxFlushInterval = Duration(seconds: 5);

/// How long to wait for a first GPS fix before LiveRunAcquiring surfaces a
/// message instead of spinning silently forever (#49) — GPS may never get a
/// fix at all (indoors, hardware issue, or a Wi-Fi-off provider stall).
const _acquiringTimeout = Duration(seconds: 20);

String get _sourcePlatform {
  if (Platform.isAndroid) return 'android';
  if (Platform.isIOS) return 'ios';
  return 'unknown';
}

final locationServiceProvider = Provider<LocationService>((ref) {
  return GeolocatorLocationService();
});

final barometerServiceProvider = Provider<BarometerService>((ref) {
  return SensorsPlusBarometerService();
});

final motionServiceProvider = Provider<MotionService>((ref) {
  return SensorsPlusMotionService();
});

final liveRunControllerProvider =
    NotifierProvider<LiveRunController, LiveRunState>(LiveRunController.new);

class LiveRunController extends Notifier<LiveRunState> {
  /// Overridable only by tests, which need a much shorter wait than the real
  /// 20s to exercise the acquiring-timeout path without a slow test run.
  @visibleForTesting
  Duration acquiringTimeout = _acquiringTimeout;

  /// How often the Time tile is refreshed while tracking, independent of
  /// GPS fixes. Overridable only by tests.
  @visibleForTesting
  Duration tickInterval = const Duration(seconds: 1);

  /// The phone clock: run start/stop, fix arrival, sensor lookups. Replaced
  /// only by tests, which share one controlled clock with the sensor
  /// controllers and fake GPS so timestamps can't tie (issue #304).
  @visibleForTesting
  DateTime Function() wallClock = DateTime.now;

  StreamSubscription<LocationSample>? _subscription;
  /// Replaced at each start() to pick up the run's activity mode.
  CalibratedDisplaySpeed _displaySpeed =
      CalibratedDisplaySpeed.forMode(ActivityMode.running);
  StreamSubscription<double>? _barometerSubscription;
  final PressureWindow _pressureWindow = PressureWindow();

  // Grade adjusted pace from the barometer (issue #271), runs and walks
  // only. Null for cycling, or before a run.
  LiveGapTracker? _gapTracker;
  StreamSubscription<double>? _motionSubscription;
  final MotionWindow _motionWindow = MotionWindow();
  MetricsEngine? _metricsEngine;
  RunClock? _runClock;
  RunGpxLog? _gpxLog;
  Timer? _flushTimer;
  Timer? _acquiringTimeoutTimer;
  Timer? _tickTimer;
  File? _currentGpxFile;
  final RunExportService _exportService = RunExportService();

  String? _clientRunId;
  DateTime? _startedAt;
  ActivityMode? _activityMode;
  SplitPlan? _splitPlan;

  /// The training plan run this activity is for (issue #312), taken from
  /// the selection at start() when its run plan is still the one set.
  TrainingPlanSelection? _trainingRun;
  String? _cachedAppVersion;

  // Split audio cues (issue #125): the previous tick's metrics, diffed
  // against the current tick's inside _emitActive to detect a split-change
  // or verdict-change transition. Reset to null at the start of every run so
  // a cue can never fire comparing across two different runs.
  LiveMetrics? _previousMetricsForAudio;
  // The split time at which the current split's last verdict cue fired, so
  // an off-target verdict can repeat every minute (issue #201). Cleared on
  // every split change and run start/stop.
  Duration? _lastVerdictCueElapsed;
  SplitAudioSettings? _audioSettings;

  // The split in progress's live verdict, with hysteresis (issue #154) —
  // stamped onto every LiveMetrics this controller hands out, so the Split
  // tile and the audio cues share one verdict. Reset with the audio state.
  final _splitVerdictTracker = LiveSplitVerdictTracker();

  // Heart rate split targets (issue #249): the strap's recent readings, for
  // the smoothed heart rate a target is judged on, and that target's verdict
  // with its grace period and hysteresis. Combined with the pace verdict
  // into the one verdict the Split tile and cues share. Reset with it.
  final _hrWindow = HeartRateMedianWindow();
  final _hrVerdictTracker = LiveHrVerdictTracker();

  // Bumped every time a run starts. stop() closes over the token for the
  // run it's finishing, so a slow export that resolves after the user has
  // already started (and possibly finished) another run can tell it no
  // longer owns `state` and must not touch it — `state is LiveRunFinished`
  // alone isn't enough, since the *next* run reaching Finished first would
  // otherwise look like a valid target for the *previous* run's result.
  int _runToken = 0;

  @override
  LiveRunState build() {
    // onDispose cannot await, so the final flush here is best-effort: the
    // synchronous part (stopping the stream and timer) always completes,
    // but the last few seconds of track may be lost if the provider is torn
    // down mid-run. Stopping via the UI goes through stop(), which awaits
    // properly — this path only covers app teardown.
    ref.onDispose(() {
      unawaited(_disposeRun());
    });
    return const LiveRunIdle();
  }

  RunPhase? get _phase => switch (state) {
    LiveRunActive(:final phase) => phase,
    _ => null,
  };

  Future<void> start() async {
    // Issue #277 (P4): a run plan naming a pace that isn't set or defined
    // doesn't start. Awaits the stored paces, so a cold start isn't judged
    // against the empty default.
    await ref.read(corePacesControllerProvider.notifier).ensureLoaded();
    final corePaces = ref.read(corePacesControllerProvider).paces;
    // Issue #249 (D3): likewise a plan with zone targets and no zones.
    await ref.read(heartRateZoneControllerProvider.notifier).ensureLoaded();
    final zoneFloors = ref.read(heartRateZoneControllerProvider).floorsBpm;
    final requestedPlan = ref.read(splitPlanControllerProvider);
    // Only an activity with splits uses the plan (issue #99 D8), so a ride
    // never waits on a run plan's paces or zones.
    final usesPlan = ref.read(activityModeControllerProvider).supportsSplits;
    final notReady = [
      if (usesPlan) ...requestedPlan.missingPaces(corePaces),
      if (usesPlan) ...requestedPlan.missingHrZones(zoneFloors),
    ];
    if (notReady.isNotEmpty) {
      state = LiveRunPlanNotReady(notReady);
      return;
    }
    // A run picked on a training plan (issue #312, §4.2) counts toward it
    // only while its run plan is still the one set.
    final selected = usesPlan
        ? await ref.read(trainingPlanSelectionProvider.notifier).current()
        : null;
    final trainingRun = selected != null && selected.appliesTo(requestedPlan)
        ? selected
        : null;

    final service = ref.read(locationServiceProvider);
    final permission = await service.requestPermission();

    switch (permission) {
      case LocationPermissionState.serviceDisabled:
        state = const LiveRunServiceDisabled();
        return;
      case LocationPermissionState.denied:
        state = const LiveRunPermissionDenied(forever: false);
        return;
      case LocationPermissionState.deniedForever:
        state = const LiveRunPermissionDenied(forever: true);
        return;
      case LocationPermissionState.granted:
        break;
    }

    // Tear down any run still in flight before allocating a new one. start()
    // is re-entrant — state stays LiveRunIdle across every await below, so a
    // double-tapped Start (or startNewRun() without a stop()) gets this far
    // twice. Each resource has to go, not just the subscription: a stacked
    // listener double-counts every fix (service.stream opens a fresh platform
    // stream per access rather than sharing one), an orphaned flush timer
    // keeps firing into whatever run is current for the app's lifetime, and a
    // dropped RunGpxLog loses its unflushed tail and never finalizes.
    await _disposeRun();
    _runToken++;

    _clientRunId = const Uuid().v4();
    _startedAt = wallClock().toUtc();
    _trainingRun = trainingRun;
    // Used up by this run, or stale (the run plan changed since): either
    // way the next run isn't for it.
    if (selected != null) {
      unawaited(ref.read(trainingPlanSelectionProvider.notifier).clear());
    }
    _runClock = RunClock(startedAt: _startedAt!);

    // Fixed for the run's duration — read once here, not from a live
    // `ref.watch`, so switching the home screen toggle mid-run (which the UI
    // already disables, but this is the actual guarantee) can't change which
    // plausibility thresholds an in-progress run is judged against. The same
    // captured value is reused at stop() for the RunRecord/RunSummary, since
    // the toggle may have moved on by then.
    _activityMode = ref.read(activityModeControllerProvider);
    _displaySpeed = CalibratedDisplaySpeed.forMode(_activityMode!);
    // Named paces and zone targets filled in with today's values: the run
    // (live verdicts, GPX, upload) uses numbers only.
    _splitPlan = requestedPlan
        .withPacesFilled(corePaces)
        .withHrZonesFilled(zoneFloors);
    // Fixed for the run's duration, same rationale as _activityMode/
    // _splitPlan above — a mid-run settings change on the Splits screen
    // (already possible while paused) can't retroactively change what an
    // in-progress run announces. Unlike _activityMode/_splitPlan, this
    // specifically awaits the controller's load first (ensureLoaded) rather
    // than a bare ref.read — a stale-default race here means "silently no
    // audio for the whole run" rather than a merely-outdated-but-reasonable
    // fallback, and was a real on-device bug on a cold app launch's first
    // Start tap (see SplitAudioSettingsController's own doc).
    await ref.read(splitAudioSettingsControllerProvider.notifier).ensureLoaded();
    _audioSettings = ref.read(splitAudioSettingsControllerProvider);
    _previousMetricsForAudio = null;
    _lastVerdictCueElapsed = null;
    _splitVerdictTracker.reset();
    _hrWindow.reset();
    _hrVerdictTracker.reset();
    // Shares _runClock, so splits are timed on exactly the clock the Time
    // tile shows and pause() stops (issue #161).
    _metricsEngine = MetricsEngine(
      mode: _activityMode!,
      splitPlan: _splitPlan!,
      clock: _runClock,
    );
    _gapTracker = _activityMode == ActivityMode.cycling
        ? null
        : LiveGapTracker();
    // After _metricsEngine so the cue can read its freshly-constructed
    // initial split-1 state — see _playActivityStartedCue's own doc.
    _playActivityStartedCue();
    // A paired strap that isn't connected gets an immediate attempt rather
    // than waiting out its reconnect backoff: the user has probably just put
    // it on.
    ref.read(heartRateControllerProvider.notifier).reconnectNow();
    // Likewise a cadence or speed sensor, on rides (issues #266, #267): the
    // crank or wheel has probably just woken it.
    if (_activityMode == ActivityMode.cycling) {
      ref.read(cadenceSensorControllerProvider.notifier).reconnectNow();
      ref.read(speedSensorControllerProvider.notifier).reconnectNow();
    }
    // Live upload (issue #130): a separate, best-effort stream of the same
    // points the GPX gets. It follows the Live upload setting on its own and
    // does nothing on a server too old for it.
    ref
        .read(liveUploadServiceProvider)
        .startRun(
          clientRunId: _clientRunId!,
          activityMode: _activityMode!,
          startedAt: _startedAt!,
          splitPlan: _splitPlan!,
        );
    _currentGpxFile = await newRunGpxFile(wallClock());
    _gpxLog = RunGpxLog(
      _currentGpxFile!,
      _splitPlan!,
      _activityMode!,
      clock: _runClock,
    );
    // A periodic flush that fails is not fatal: every flush rewrites the
    // whole track, so the next one recovers whatever this one missed.
    // Swallow it here rather than letting it surface as an unhandled error.
    _flushTimer = Timer.periodic(
      _gpxFlushInterval,
      (_) => _gpxLog?.flush().catchError((_) {}),
    );

    await WakelockPlus.enable();

    state = const LiveRunAcquiring();
    _acquiringTimeoutTimer = Timer(acquiringTimeout, _onAcquiringTimeout);
    _listenToSensors();
    _subscription = service.stream.listen(_onSample);
    // The Time tile must keep counting when no fix is accepted — or none
    // arrives at all — so it can't ride on the sample stream alone.
    _tickTimer = Timer.periodic(tickInterval, (_) => _onTick());
  }

  /// Best-effort, like the GPX diagnostics they feed: a phone without one of
  /// these sensors (its stream errors at once) records exactly as before.
  void _listenToSensors() {
    _pressureWindow.reset();
    _motionWindow.reset();
    _motionSubscription = ref
        .read(motionServiceProvider)
        .accelerationMagnitude
        .listen(
          (magnitude) => _motionWindow.add(magnitude, wallClock()),
          onError: (Object _) {},
          cancelOnError: true,
        );
    _barometerSubscription = ref
        .read(barometerServiceProvider)
        .pressureHpa
        .listen(
          (hpa) => _pressureWindow.add(hpa, wallClock()),
          onError: (Object _) {},
          cancelOnError: true,
        );
  }

  void _onTick() {
    // Nothing to refresh while acquiring (no tiles yet) or paused (the clock
    // is frozen, so a re-emit would be a no-op).
    if (_phase != RunPhase.tracking) return;
    final current = state as LiveRunActive;
    // The wheel's distance and speed don't wait for a fix (issue #267).
    final now = wallClock();
    final wheel = _feedWheel(now);
    _emitActive(
      RunPhase.tracking,
      speedMps: wheel?.speedMpsAt(now) ?? current.speedMps,
      accuracyMeters: current.accuracyMeters,
    );
  }

  /// Passes the ride's wheel speed sensor's latest reading to the engine
  /// (issue #267) and returns where it came from, or null on foot or with no
  /// speed sensor sending wheel data. Its turns are cumulative, so readings
  /// taken only on fixes and ticks lose nothing between them.
  WheelSource? _feedWheel(DateTime now) {
    if (_activityMode != ActivityMode.cycling) return null;
    final source = wheelSourceOf(
      ref.read(speedSensorControllerProvider),
      ref.read(cadenceSensorControllerProvider),
    );
    if (source == null) return null;
    _metricsEngine?.addWheel(
      WheelSample(
        at: source.at,
        link: source.reading.link,
        revolutions: source.reading.revolutions,
        circumferenceMeters: source.circumferenceMeters,
        speedMps: source.speedMpsAt(source.at),
      ),
    );
    return source;
  }

  void _onAcquiringTimeout() {
    // The subscription may have delivered a fix in the same event-loop turn
    // the timer fires, or the run may already have been stopped/cancelled —
    // only touch state if it's still genuinely waiting.
    if (state is! LiveRunAcquiring) return;
    state = const LiveRunAcquiring(timedOut: true);
  }

  void pause() {
    if (_phase != RunPhase.tracking) return;
    _displaySpeed.reset();
    _runClock?.pause(wallClock().toUtc());
    _emitActive(RunPhase.paused, speedMps: null, accuracyMeters: null);
    ref.read(liveUploadServiceProvider).pause();
  }

  void resume() {
    if (_phase != RunPhase.paused) return;
    _displaySpeed.reset();
    _runClock?.resume(wallClock().toUtc());
    _metricsEngine?.resetSegmentAnchor();
    _gapTracker?.resetAnchor();
    _gpxLog?.startNewSegment();
    ref.read(liveUploadServiceProvider).resume();
    _emitActive(RunPhase.tracking, speedMps: null, accuracyMeters: null);
  }

  Future<void> stop() async {
    // Stop ends the clock's last span — idempotent if already paused, which
    // keeps the pause instant as the end. Before the metrics snapshot so the
    // summary and the GPX's sat:clock_spans agree on when the run ended.
    _runClock?.pause(wallClock().toUtc());
    final metrics = _currentMetrics();
    final gpxFile = _currentGpxFile;
    final clientRunId = _clientRunId;
    final startedAt = _startedAt;
    final activityMode = _activityMode;
    final distanceUnit =
        _splitPlan?.base.effectiveDistanceUnit ?? DistanceUnit.km;
    final prefersPace = _splitPlan?.targetsAsPace ?? true;
    final trainingRun = _trainingRun;
    _trainingRun = null;
    final finishedRunToken = _runToken;
    await _disposeRun();

    // Sidecar write happens before the state switch (docs/WEB-PLAN.md §6.3)
    // — it's a small local JSON write, not a network call, so this doesn't
    // delay the summary screen the way waiting on SyncService would.
    if (gpxFile != null &&
        clientRunId != null &&
        startedAt != null &&
        activityMode != null) {
      final summary = RunSummary.fromMetrics(
        clientRunId: clientRunId,
        startedAt: startedAt,
        endedAt: wallClock().toUtc(),
        activityMode: activityMode,
        metrics: metrics,
        sourcePlatform: _sourcePlatform,
        sourceAppVersion: await _appVersion(),
      );
      await ref
          .read(runStoreProvider)
          .save(
            RunRecord(
              clientRunId: clientRunId,
              gpxPath: gpxFile.path,
              activityMode: activityMode,
              summary: summary,
              syncStatus: const SyncStatusPending(),
            ),
          );
    }
    // Counted toward the training plan whatever the verdict (T8): the
    // finish screen asks about a short run and takes it back on "Don't
    // count". The tick waits for the run's upload to name its activity.
    TrainingPlanRunResult? trainingPlanResult;
    if (trainingRun != null && clientRunId != null) {
      final tolerance = checkTolerance(
        trainingRun.runPlan,
        // The timer splits run on (pauses left out), as the server checks
        // it: not moving time, which a walk break would cut short.
        timerSeconds: metrics.elapsedWallClock.inMilliseconds / 1000,
        distanceMeters: metrics.distanceMeters,
      );
      // Never lets a failure here stop the finish screen showing: the run
      // is saved, and can still be counted from the training plan.
      try {
        final tickUid = await ref
            .read(trainingPlanServiceProvider)
            .tick(
              trainingPlanId: trainingRun.trainingPlanId,
              attemptId: trainingRun.attemptId,
              stepId: trainingRun.stepId,
              repeat: trainingRun.repeat,
              clientRunId: clientRunId,
              completedAt: wallClock().toUtc(),
              tolerance: ToleranceVerdictInfo(tolerance.verdict, tolerance.ratio),
            );
        trainingPlanResult = TrainingPlanRunResult(
          selection: trainingRun,
          tickUid: tickUid,
          tolerance: tolerance,
          clientRunId: clientRunId,
        );
      } on Object {
        trainingPlanResult = null;
      }
    }
    _clientRunId = null;
    _startedAt = null;
    _runClock = null;
    _activityMode = null;
    _splitPlan = null;
    _gapTracker = null;
    _audioSettings = null;
    _previousMetricsForAudio = null;
    _lastVerdictCueElapsed = null;
    _splitVerdictTracker.reset();
    _hrWindow.reset();
    _hrVerdictTracker.reset();

    state = LiveRunFinished(
      metrics: metrics,
      activityMode: activityMode ?? ActivityMode.running,
      distanceUnit: distanceUnit,
      prefersPace: prefersPace,
      clientRunId: clientRunId,
      trainingPlan: trainingPlanResult,
    );
    // Fire-and-forget — a slow or failed upload must never delay the
    // summary screen, which is already showing by this point.
    ref.read(syncServiceProvider).runFinished();
    unawaited(ref.read(liveUploadServiceProvider).finishRun(metrics));
    // Issue #227: the run just saved may be the new longest for the warning.
    unawaited(ref.read(longestRunControllerProvider.notifier).refresh());

    // Export after the state switch, not before — a slow or failed copy
    // must never delay showing the run summary. exportedTo starts null and
    // fills in once the copy lands. `state is LiveRunFinished` alone isn't
    // enough of a guard: if the user starts and finishes another run before
    // this export resolves, that run's state is *also* LiveRunFinished, and
    // this run's stale result would be misattributed to it. The token check
    // catches that — it only fires if _runToken hasn't moved on since.
    if (gpxFile != null) {
      final exportedTo = await _exportService.exportToPublicStorage(gpxFile);
      if (exportedTo != null &&
          _runToken == finishedRunToken &&
          state is LiveRunFinished) {
        state = (state as LiveRunFinished).copyWith(exportedTo: exportedTo);
      }
    }
  }

  Future<void> startNewRun() async {
    state = const LiveRunIdle();
    await start();
  }

  /// Returns to the idle/home screen from [LiveRunFinished] without starting
  /// a new run — unlike [startNewRun], which immediately begins GPS
  /// acquisition. All of a finished run's resources (subscription, GPX log,
  /// wakelock) are already torn down by [stop] before that state is reached,
  /// so this is just a state reset, not cleanup. Lets the user change the
  /// activity mode before their next run, which the home screen only offers
  /// outside an active/finished run.
  void goToIdle() {
    if (state is! LiveRunFinished) return;
    state = const LiveRunIdle();
  }

  Future<void> _disposeRun() async {
    // Cancel the timers first and synchronously, so no new flush/timeout can
    // fire after teardown begins (matters on the un-awaited onDispose path).
    _flushTimer?.cancel();
    _flushTimer = null;
    _acquiringTimeoutTimer?.cancel();
    _acquiringTimeoutTimer = null;
    _tickTimer?.cancel();
    _tickTimer = null;
    await _subscription?.cancel();
    _subscription = null;
    await _barometerSubscription?.cancel();
    _barometerSubscription = null;
    await _motionSubscription?.cancel();
    _motionSubscription = null;

    // The wakelock must be released even if the final write fails, or the
    // screen stays forced on for the rest of the app's life.
    try {
      await _gpxLog?.finalizeAndFlush();
    } finally {
      _gpxLog = null;
      _currentGpxFile = null;
      await WakelockPlus.disable();
    }
  }

  void _onSample(LocationSample sample) {
    if (_phase == RunPhase.paused) return;

    // The first fix has arrived — the acquiring timeout no longer applies,
    // whether or not it already fired.
    _acquiringTimeoutTimer?.cancel();
    _acquiringTimeoutTimer = null;

    final now = wallClock();
    final pressure = _pressureWindow.at(now);
    final motion = _motionWindow.at(now);
    // Before the fix, so the fix's wheel distance includes the wheel's
    // latest turns.
    final wheel = _feedWheel(now);
    final wheelSpeed = wheel?.speedMpsAt(now);
    final point = TrackPoint.fromSample(
      sample,
      pressureHpa: pressure?.hpa,
      pressureSdHpa: pressure?.sdHpa,
      motionRmsMps2: motion?.rmsMps2,
      cadenceHz: motion?.cadenceHz,
      cadence: gpxCadence(
        motion,
        _activityMode!,
        speedMps: sample.hasSpeed ? sample.speedMps : null,
        crankRpm: crankCadenceOf(
          ref.read(cadenceSensorControllerProvider),
          ref.read(speedSensorControllerProvider),
          now,
        )?.rpm,
      ),
      heartRateBpm: ref.read(heartRateControllerProvider).bpmAt(now),
      wheelDistanceMeters: wheel == null
          ? null
          : _metricsEngine?.wheelDistanceMeters,
      wheelSpeedMps: wheelSpeed,
    );

    // The engine discards low-accuracy fixes so they can't inflate distance,
    // but the GPX deliberately keeps every fix — the file is the raw track,
    // and filtering is a display/metrics concern a viewer can redo itself.
    _metricsEngine?.addPoint(point, receivedAt: now);
    final engine = _metricsEngine;
    final hpa = point.pressureHpa;
    if (engine != null) {
      _gapTracker?.add(
        engine.metrics.distanceMeters,
        hpa == null ? null : pressureAltitudeMeters(hpa),
      );
    }
    _gpxLog?.addPoint(point);
    ref.read(liveUploadServiceProvider).addPoint(point);

    // Display-only (issue #153): smoothed chip speed, rescaled over the last
    // 60 s to agree with position-derived distance, falling back to a 6 s
    // path window during warm-up and on fixes without a chip speed — see
    // CalibratedDisplaySpeed's doc. The engine's own distance/average/split
    // math is unaffected.
    final displaySpeed = _displaySpeed.addPoint(point);

    _emitActive(
      RunPhase.tracking,
      // A wheel speed sensor's speed, while there is one, is the readout
      // (issue #267): it's what Distance and Avg follow.
      speedMps: wheelSpeed ?? displaySpeed,
      accuracyMeters: sample.accuracyMeters,
    );
  }

  /// `1.0.0+1` — matches pubspec's version+build format, and the shape the
  /// server expects for RunSummary.source.app_version (docs/WEB-PLAN.md
  /// §5.3). Cached: it can't change while the app is running.
  Future<String> _appVersion() async {
    final cached = _cachedAppVersion;
    if (cached != null) return cached;
    final info = await PackageInfo.fromPlatform();
    final version = '${info.version}+${info.buildNumber}';
    _cachedAppVersion = version;
    return version;
  }

  /// The engine's metrics with its elapsed clock moved on to now (closing a
  /// time split on the clock even with no fix) and the live split verdict
  /// stamped in: pace and heart rate combined (issue #249 D2).
  LiveMetrics _currentMetrics() {
    final engine = _metricsEngine;
    final now = wallClock();
    engine?.advanceTo(now.toUtc());
    final timed = _withGap(engine?.metrics ?? LiveMetrics.zero);
    final pace = _splitVerdictTracker.update(timed);
    final hrBpm = _smoothedHeartRate(now);
    final hr = _hrVerdictTracker.update(
      split: timed.currentSplit,
      elapsed: timed.elapsedWallClock,
      medianBpm: hrBpm,
    );
    final combined = combinedSplitVerdict(pace, hr);
    return timed.withCurrentSplitVerdict(
      combined?.$1,
      reason: combined?.$2,
      hrBpm: hrBpm,
    );
  }

  /// The strap's heart rate over the last 10 s (issue #249 D5), or null
  /// with no strap or no recent reading (D8).
  double? _smoothedHeartRate(DateTime now) {
    final heartRate = ref.read(heartRateControllerProvider);
    final reading = heartRate.connectedReading;
    final at = heartRate.latestAt;
    if (reading != null && at != null) _hrWindow.add(reading.bpm, at);
    return _hrWindow.medianAt(now);
  }

  /// [metrics] with the grade adjusted figures stamped in (issue #271), so
  /// the verdict below can be judged on them.
  LiveMetrics _withGap(LiveMetrics metrics) {
    final tracker = _gapTracker;
    if (tracker == null) return metrics;
    final last = metrics.lastCompletedSplit;
    return metrics.withGap(
      tracker.snapshot(
        distanceMeters: metrics.distanceMeters,
        splitStartDistanceMeters:
            metrics.distanceMeters - metrics.currentSplitDistanceMeters,
        currentSplitElapsed: metrics.currentSplitElapsed,
        movingElapsed: metrics.elapsed,
        lastSplitDistanceMeters: last?.distanceMeters,
        lastSplitDuration: last?.duration,
      ),
    );
  }

  void _emitActive(
    RunPhase phase, {
    required double? speedMps,
    required double? accuracyMeters,
  }) {
    final previousAccuracy = state is LiveRunActive
        ? (state as LiveRunActive).accuracyMeters
        : 0.0;

    final timed = _currentMetrics()
        .withHeartRate(_liveHeartRate())
        .withCadence(_liveCadence());
    // The GAP tile's live figure (issue #271): the big readout's current
    // speed, graded.
    final metrics = timed.withGap(timed.gap?.withCurrentSpeed(speedMps));
    state = LiveRunActive(
      phase: phase,
      speedMps: speedMps,
      accuracyMeters: accuracyMeters ?? previousAccuracy,
      metrics: metrics,
      // Fixed for the run's whole duration (see start()); _activityMode is
      // only ever null before a run has started, at which point nothing
      // reaches LiveRunActive.
      activityMode: _activityMode ?? ActivityMode.running,
      distanceUnit: _splitPlan?.base.effectiveDistanceUnit ?? DistanceUnit.km,
      prefersPace: _splitPlan?.targetsAsPace ?? true,
    );
    ref.read(liveUploadServiceProvider).updateMetrics(metrics, currentSpeedMps: speedMps);

    // Only while genuinely tracking (not paused/acquiring) — matches the
    // fact that _onSample already returns early on pause and _onTick only
    // fires during RunPhase.tracking, but stated explicitly here too since
    // this method is the shared path for both and a future third caller
    // must not accidentally start firing cues during a pause.
    if (phase == RunPhase.tracking) {
      _processAudioCue(metrics);
    }
    _previousMetricsForAudio = metrics;
  }

  /// The heart rate tile's input: null (tile hidden) unless a strap is
  /// connected. Only on the live screen: stop() builds the finished run's
  /// metrics without it, so the summary never shows a heart rate tile.
  LiveHeartRate? _liveHeartRate() {
    final heartRate = ref.read(heartRateControllerProvider);
    if (!heartRate.isConnected) return null;
    final bpm = heartRate.bpmAt(wallClock());
    // Issues #245, #248: the zone, from the user's zones, once there are
    // any (a % basis needs a max HR, set or recorded).
    final floors = ref.read(heartRateZoneControllerProvider).floorsBpm;
    return LiveHeartRate(
      bpm: bpm,
      zone: bpm != null && floors != null ? heartRateZoneFor(bpm, floors) : null,
    );
  }

  /// The cadence tile's input (issue #266): null (tile hidden) except on a
  /// ride with a cadence sensor connected, or a combo speed sensor sending
  /// crank data (issue #267). Live screen only, like [_liveHeartRate].
  LiveCadence? _liveCadence() {
    if (_activityMode != ActivityMode.cycling) return null;
    final cadence = crankCadenceOf(
      ref.read(cadenceSensorControllerProvider),
      ref.read(speedSensorControllerProvider),
      wallClock(),
    );
    return cadence == null ? null : LiveCadence(rpm: cadence.rpm);
  }

  /// A beep and/or target announcement the moment Start is tapped (issue
  /// #125 follow-up) — fires immediately, independent of GPS/acquiring
  /// state, so the user can confirm their audio/volume/routing works
  /// *before* relying on it during the run, and so split 1's target is
  /// announced the same way every later split's is. Replaces an earlier
  /// "Starting activity" phrase (2026-09-21): the same content
  /// [detectSplitAudioCue] would build for a mid-run split boundary, built
  /// here from [_splitPlan] directly rather than [_metricsEngine.metrics] —
  /// that starts at [LiveMetrics.zero], whose `currentSplit` is a fixed
  /// placeholder (no target) until the first GPS point is actually added,
  /// which may not happen for a while, or at all indoors with no GPS (see
  /// the real bug this was added after) — reading it here would announce
  /// "no target" even when split 1 genuinely has one. There is no separate
  /// master toggle (removed 2026-09-21) — the beep plays if either beep
  /// sub-toggle is on ([SplitAudioSettings.anyBeepEnabled]), the TTS speaks
  /// if either speech sub-toggle is on ([SplitAudioSettings.anySpeechEnabled]),
  /// independently. Only for a mode that supports splits (cycling has no
  /// split concept — D3).
  void _playActivityStartedCue() {
    final settings = _audioSettings;
    if (settings == null || !settings.anyEnabled) return;
    if (_activityMode?.supportsSplits != true) return;

    final audio = ref.read(splitAudioServiceProvider);
    if (settings.anyBeepEnabled) unawaited(audio.playActivityStarted());
    if (settings.anySpeechEnabled) {
      final split = _firstSplitInfo(_splitPlan!);
      unawaited(audio.speak(targetAnnouncement(split, _announcementUnit)));
    }
  }

  /// Split 1's [CurrentSplitInfo] as [plan] defines it — the same shape
  /// [MetricsEngine] would eventually stamp into [LiveMetrics.currentSplit]
  /// once a GPS point arrives, computed directly from the plan instead for
  /// the immediate start-of-activity cue (see [_playActivityStartedCue]).
  static CurrentSplitInfo _firstSplitInfo(SplitPlan plan) => CurrentSplitInfo(
    index: 1,
    plannedCount: plan.plannedCount,
    sizeKind: plan.base.kind == SplitKind.timeMin
        ? SplitSizeKind.durationSeconds
        : SplitSizeKind.distanceMeters,
    size: plan.sizeOf(0),
    targetSpeedMps: plan.targetOf(0),
    targetMode: plan.targetModeOf(0),
    targetsOnGap: plan.targetsOnGap,
    hrTarget: plan.hrTargetOf(0),
  );

  /// Detects and plays a split audio cue (issue #125) for this tick, if any
  /// — see domain/tracking/split_audio_cue.dart for the transition logic
  /// this is built on. No-ops entirely for cycling (no split concept there,
  /// same visibility boundary as the split tiles — see
  /// ActivityMode.supportsSplits) or with every audio toggle off.
  void _processAudioCue(LiveMetrics metrics) {
    final settings = _audioSettings;
    if (settings == null || !settings.anyEnabled) return;
    if (_activityMode?.supportsSplits != true) return;

    final cue = detectSplitAudioCue(
      previous: _previousMetricsForAudio,
      current: metrics,
      lastVerdictCueElapsed: _lastVerdictCueElapsed,
    );
    if (cue == null) return;
    _lastVerdictCueElapsed = cue.kind == SplitAudioCueKind.verdict
        ? metrics.currentSplitElapsed
        : null;

    final audio = ref.read(splitAudioServiceProvider);
    switch (cue.kind) {
      case SplitAudioCueKind.splitChanged:
        if (settings.beepOnSplitChange) unawaited(audio.playSplitChanged());
        if (settings.announceSplitTarget) {
          final phrase = splitStartAnnouncement(cue, _announcementUnit);
          if (phrase != null) unawaited(audio.speak(phrase));
        }
      case SplitAudioCueKind.verdict:
        if (settings.beepOnVerdictChange) {
          unawaited(audio.playVerdict(cue.verdict!));
        }
        if (settings.announceVerdictCorrection) {
          final phrase = splitVerdictAnnouncement(cue, _announcementUnit);
          if (phrase != null) unawaited(audio.speak(phrase));
        }
    }
  }

  /// The unit spoken announcements use pace vs speed in — the run's
  /// pace-or-speed preference (same source as the split tiles' target
  /// display), not whatever the live screen's speed/pace toggle happens to
  /// be showing at this instant. That toggle is purely local UI state the
  /// controller doesn't know about (see `_SpeedUnitNotifier` in
  /// live_run_screen.dart) — using it here would make spoken audio follow a
  /// tap on an unrelated tile, which reads as arbitrary rather than a
  /// deliberate setting.
  SpeedUnit get _announcementUnit {
    final distanceUnit = _splitPlan?.base.effectiveDistanceUnit ?? DistanceUnit.km;
    final speedFirst = SpeedUnit.initialFor(distanceUnit);
    return (_splitPlan?.targetsAsPace ?? true) ? speedFirst.toggled : speedFirst;
  }
}
