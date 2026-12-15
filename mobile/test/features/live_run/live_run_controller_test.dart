import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus_platform_interface/package_info_data.dart';
import 'package:package_info_plus_platform_interface/package_info_platform_interface.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:simple_activity_tracker/core/api/dto/server_info_dto.dart';
import 'package:simple_activity_tracker/core/auth/auth_service.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/location/location_permission_state.dart';
import 'package:simple_activity_tracker/core/location/location_sample.dart';
import 'package:simple_activity_tracker/core/location/location_service.dart';
import 'package:simple_activity_tracker/core/sync/live_sharing_store.dart';
import 'package:simple_activity_tracker/core/sync/live_upload_service.dart';
import 'package:simple_activity_tracker/core/sync/sync_service.dart';
import 'package:simple_activity_tracker/core/tracking/activity_mode_controller.dart';
import 'package:simple_activity_tracker/core/tracking/split_plan_controller.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_service.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_store.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan_selection.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan_tolerance.dart';
import 'package:simple_activity_tracker/features/live_run/live_run_controller.dart';
import 'package:simple_activity_tracker/features/live_run/live_run_state.dart';
import 'package:wakelock_plus_platform_interface/messages.g.dart';

import '../../fakes/fake_api_client.dart';
import '../../fakes/fake_barometer_service.dart';
import '../../fakes/fake_motion_service.dart';
import '../../fakes/fake_connectivity_monitor.dart';
import '../../fakes/fake_run_store.dart';

/// `LiveRunController.start()` writes the run's GPX file under the app
/// documents directory (`newRunGpxFile`) — path_provider has no real
/// platform to ask outside a device/emulator, so this points it at a real
/// temp directory instead of a mocked channel.
class _FakePathProviderPlatform extends PathProviderPlatform {
  final String path;

  _FakePathProviderPlatform(this.path);

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

/// stop() reads the app version via package_info_plus (for RunSummary) —
/// same story as path_provider, no real platform to ask outside a
/// device/emulator.
class _FakePackageInfoPlatform extends PackageInfoPlatform {
  @override
  Future<PackageInfoData> getAll({String? baseUrl}) async => PackageInfoData(
    appName: 'Simple Activity Tracker',
    packageName: 'test.simple_activity_tracker',
    version: '0.0.0',
    buildNumber: '1',
    buildSignature: '',
  );
}

/// Stands in for the platform side of `wakelock_plus`'s pigeon channel — its
/// own test helper (`wakelock_plus_platform_interface`'s `test/messages.g.dart`)
/// isn't published to pub.dev, so this mocks the same two channel
/// names/codec `WakelockPlusApi` uses directly. `LiveRunController` toggles
/// this on start/stop; without a handler the plugin throws
/// "Binding has not yet been initialized" outside a real device/emulator.
void _installFakeWakelockPlatform() {
  const codec = WakelockPlusApi.pigeonChannelCodec;
  void mock(String method, Object? Function(Object? call) handle) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockDecodedMessageHandler<Object?>(
          BasicMessageChannel<Object?>(
            'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.$method',
            codec,
          ),
          (Object? message) async => wrapResponse(result: handle(message)),
        );
  }

  mock('toggle', (_) => null);
  mock('isEnabled', (_) => false);
}

/// A [LocationService] whose stream never emits until the test tells it to —
/// stands in for GPS that never gets a first fix (indoors, or #49's
/// Wi-Fi-off hang), so the acquiring timeout can be exercised without a real
/// platform channel.
class _NeverEmittingLocationService implements LocationService {
  final _controller = StreamController<LocationSample>.broadcast();

  @override
  Future<LocationPermissionState> checkPermission() async =>
      LocationPermissionState.granted;

  @override
  Future<LocationPermissionState> requestPermission() async =>
      LocationPermissionState.granted;

  @override
  Stream<LocationSample> get stream => _controller.stream;

  void emit(LocationSample sample) => _controller.add(sample);
}

/// Signed in for LiveUploadService only, without writing a token to secure
/// storage — the run's real SyncService would otherwise see it and try to
/// upload to a real server.
class _SignedInAuthService extends AuthService {
  _SignedInAuthService() : super(apiClient: FakeApiClient());

  @override
  Future<AuthState> currentState() async =>
      const AuthState(serverUrl: 'https://runner.example.com', token: 't');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  _installFakeWakelockPlatform();

  late FakeBarometerService barometer;
  late FakeMotionService motion;
  late Directory tempDir;

  setUp(() {
    barometer = FakeBarometerService();
    motion = FakeMotionService();
  });

  ProviderContainer container(
    LocationService locationService, {
    List<Override> extraOverrides = const [],
  }) {
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(
      {},
    );
    tempDir = Directory.systemTemp.createTempSync('live_run_controller_test');
    final dir = tempDir;
    addTearDown(() async {
      // stop() leaves a background refresh reading the run files (issue
      // #227's longest run), and Windows can't delete a file that's still
      // open: give that real I/O a moment to finish.
      for (var attempt = 0; ; attempt++) {
        try {
          dir.deleteSync(recursive: true);
          return;
        } on FileSystemException {
          if (attempt >= 20) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    });
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
    PackageInfoPlatform.instance = _FakePackageInfoPlatform();

    final c = ProviderContainer(
      overrides: [
        locationServiceProvider.overrideWithValue(locationService),
        barometerServiceProvider.overrideWithValue(barometer),
        motionServiceProvider.overrideWithValue(motion),
        ...extraOverrides,
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  // Real (not faked) time, but short — LiveRunController.start() does real
  // dart:io/platform-channel work that fakeAsync's Timer-only clock can't
  // fast-forward through, so the acquiring timeout itself is shrunk via the
  // @visibleForTesting seam instead of faking the clock.
  const testTimeout = Duration(milliseconds: 50);

  /// Runs one fix through a real run and returns the GPX the app wrote.
  /// [beforeFix] is whatever the sensors do ahead of that fix.
  Future<String> recordOneFix(void Function() beforeFix) async {
    final service = _NeverEmittingLocationService();
    final c = container(
      service,
      extraOverrides: [
        syncServiceProvider.overrideWithValue(
          SyncService(
            apiClient: FakeApiClient(),
            runStore: FakeRunStore(),
            authService: AuthService(apiClient: FakeApiClient()),
            connectivity: FakeConnectivityMonitor(),
            periodicRetryInterval: null,
          ),
        ),
      ],
    );
    final controller = c.read(liveRunControllerProvider.notifier)
      ..acquiringTimeout = const Duration(seconds: 30);
    await controller.start();

    beforeFix();
    await pumpEventQueue();
    service.emit(
      LocationSample(
        latitude: 51.5,
        longitude: -0.1,
        accuracyMeters: 5,
        hasAccuracy: true,
        timestamp: DateTime.now(),
      ),
    );
    await pumpEventQueue();
    await controller.stop();

    final gpx = tempDir
        .listSync(recursive: true)
        .whereType<File>()
        .singleWhere((file) => file.path.endsWith('.gpx'));
    return gpx.readAsString();
  }

  group('named paces at start (issue #277)', () {
    const plan = {
      'base': {'kind': 'timeMin', 'value': 1, 'timeSplitDisplayUnit': 'km'},
      'customSplits': [
        {'size': 90, 'pace': 'walk'},
        {'size': 60, 'targetSpeedMps': 3},
      ],
      'targetsAsPace': true,
    };

    Future<ProviderContainer> startWith(Map<String, String> stored) async {
      final c = container(
        _NeverEmittingLocationService(),
        extraOverrides: [
          syncServiceProvider.overrideWithValue(
            SyncService(
              apiClient: FakeApiClient(),
              runStore: FakeRunStore(),
              authService: AuthService(apiClient: FakeApiClient()),
              connectivity: FakeConnectivityMonitor(),
              periodicRetryInterval: null,
            ),
          ),
        ],
      );
      const storage = FlutterSecureStorage();
      for (final MapEntry(:key, :value) in stored.entries) {
        await storage.write(key: key, value: value);
      }
      // The plan loads in the background, as on a real launch.
      c.read(splitPlanControllerProvider);
      await pumpEventQueue();
      final controller = c.read(liveRunControllerProvider.notifier)
        ..acquiringTimeout = const Duration(seconds: 30);
      await controller.start();
      return c;
    }

    test('an unset core pace refuses to start, saying which', () async {
      final c = await startWith({'split_plan': jsonEncode(plan)});
      final state = c.read(liveRunControllerProvider);
      expect(state, isA<LiveRunPlanNotReady>());
      expect((state as LiveRunPlanNotReady).messages, ['Set your Walk pace in Settings']);
    });

    test('a set one starts, with the pace filled in', () async {
      final c = await startWith({
        'split_plan': jsonEncode(plan),
        'core_paces': jsonEncode({'walk': 1.5}),
      });
      expect(c.read(liveRunControllerProvider), isA<LiveRunAcquiring>());
      await c.read(liveRunControllerProvider.notifier).stop();
      final gpx = tempDir
          .listSync(recursive: true)
          .whereType<File>()
          .singleWhere((file) => file.path.endsWith('.gpx'));
      expect(await gpx.readAsString(), contains('90@1.5;60@3'));
    });
  });

  group('a run started from a training plan (issue #312)', () {
    const plan = {
      'base': {'kind': 'timeMin', 'value': 1, 'timeSplitDisplayUnit': 'km'},
      'customSplits': [
        {'size': 60},
        {'size': 90},
      ],
      'targetsAsPace': true,
    };

    TrainingPlanSelection selectionFor(SplitPlan runPlan) => TrainingPlanSelection(
      trainingPlanId: 'tp',
      trainingPlanName: 'C25K',
      attemptId: 'att-1',
      stepId: 'step-1',
      repeat: 2,
      repeats: 3,
      runTitle: 'Week 1, run 2 of 3',
      runPlan: runPlan,
    );

    /// Starts and at once stops a run with [selection] picked, offline so
    /// the tick stays queued. Returns the store and the container.
    Future<(TrainingPlanStore, ProviderContainer)> runWith(
      TrainingPlanSelection selection,
    ) async {
      final store = TrainingPlanStore.inMemory();
      await store.update((s) => s.copyWith(selection: selection));
      final runStore = FakeRunStore();
      final connectivity = FakeConnectivityMonitor(connected: false);
      addTearDown(connectivity.dispose);
      final service = TrainingPlanService(
        apiClient: FakeApiClient(),
        authService: _SignedInAuthService(),
        store: store,
        runStore: runStore,
        connectivity: connectivity,
        periodicInterval: null,
      );
      addTearDown(service.dispose);
      final c = container(
        _NeverEmittingLocationService(),
        extraOverrides: [
          trainingPlanStoreProvider.overrideWithValue(store),
          trainingPlanServiceProvider.overrideWithValue(service),
          syncServiceProvider.overrideWithValue(
            SyncService(
              apiClient: FakeApiClient(),
              runStore: runStore,
              authService: AuthService(apiClient: FakeApiClient()),
              connectivity: connectivity,
              periodicRetryInterval: null,
            ),
          ),
        ],
      );
      await const FlutterSecureStorage().write(key: 'split_plan', value: jsonEncode(plan));
      c.read(splitPlanControllerProvider);
      await pumpEventQueue();
      final controller = c.read(liveRunControllerProvider.notifier)
        ..acquiringTimeout = const Duration(seconds: 30);
      await controller.start();
      await controller.stop();
      return (store, c);
    }

    test('queues its tick, checks it against the run plan, and uses up the selection', () async {
      final (store, c) = await runWith(selectionFor(SplitPlan.fromJson(plan)!));
      final finished = c.read(liveRunControllerProvider) as LiveRunFinished;
      final result = finished.trainingPlan!;
      expect(result.selection.runTitle, 'Week 1, run 2 of 3');
      // Stopped at once: well short of the 150 s planned.
      expect(result.tolerance.verdict, ToleranceVerdict.tooShort);
      expect(result.tolerance.planned, 150);
      final local = await store.read();
      final tick = local.queue.single as PendingTickPut;
      expect((tick.uid, tick.attemptId, tick.stepId, tick.repeat, tick.clientRunId), (
        result.tickUid,
        'att-1',
        'step-1',
        2,
        finished.clientRunId,
      ));
      expect(local.selection, isNull);
    });

    test('not when the run plan was changed after picking the run', () async {
      final (store, c) = await runWith(selectionFor(SplitPlan.defaultPlan));
      final finished = c.read(liveRunControllerProvider) as LiveRunFinished;
      expect(finished.trainingPlan, isNull);
      final local = await store.read();
      expect(local.queue, isEmpty);
      // Stale, so forgotten too.
      expect(local.selection, isNull);
    });
  });

  group('heart rate zone targets at start (issue #249)', () {
    const plan = {
      'base': {'kind': 'timeMin', 'value': 1, 'timeSplitDisplayUnit': 'km'},
      'customSplits': [
        {
          'size': 90,
          'hrTarget': {'zone': 2, 'bound': 'in'},
        },
        {
          'size': 60,
          'targetSpeedMps': 3,
          'hrTarget': {'max_bpm': 162},
        },
      ],
      'targetsAsPace': true,
    };

    Future<ProviderContainer> startWith(Map<String, String> stored) async {
      final c = container(
        _NeverEmittingLocationService(),
        extraOverrides: [
          syncServiceProvider.overrideWithValue(
            SyncService(
              apiClient: FakeApiClient(),
              runStore: FakeRunStore(),
              authService: AuthService(apiClient: FakeApiClient()),
              connectivity: FakeConnectivityMonitor(),
              periodicRetryInterval: null,
            ),
          ),
        ],
      );
      const storage = FlutterSecureStorage();
      for (final MapEntry(:key, :value) in stored.entries) {
        await storage.write(key: key, value: value);
      }
      // Loaded in the background, as by the home screen on a real launch.
      c.read(splitPlanControllerProvider);
      c.read(activityModeControllerProvider);
      await pumpEventQueue();
      final controller = c.read(liveRunControllerProvider.notifier)
        ..acquiringTimeout = const Duration(seconds: 30);
      await controller.start();
      return c;
    }

    test('no max heart rate refuses to start', () async {
      final c = await startWith({'split_plan': jsonEncode(plan)});
      final state = c.read(liveRunControllerProvider);
      expect(state, isA<LiveRunPlanNotReady>());
      expect((state as LiveRunPlanNotReady).messages, [
        'Set your max heart rate in Settings to use zone targets',
      ]);
    });

    test('a ride never waits on the run plan', () async {
      final c = await startWith({'split_plan': jsonEncode(plan), 'activity_mode': 'cycling'});
      expect(c.read(liveRunControllerProvider), isA<LiveRunAcquiring>());
      await c.read(liveRunControllerProvider.notifier).stop();
    });

    test('with one it starts, the zone filled in as bpm in the GPX', () async {
      final c = await startWith({'split_plan': jsonEncode(plan), 'max_hr_set_bpm': '180'});
      expect(c.read(liveRunControllerProvider), isA<LiveRunAcquiring>());
      await c.read(liveRunControllerProvider.notifier).stop();
      final gpx = await tempDir
          .listSync(recursive: true)
          .whereType<File>()
          .singleWhere((file) => file.path.endsWith('.gpx'))
          .readAsString();
      expect(gpx, contains('<sat:split_hr_targets>108-125;-162</sat:split_hr_targets>'));
      expect(gpx, contains('<sat:split_hr_target_zones>z2;</sat:split_hr_target_zones>'));
    });
  });

  test('each fix logs the barometer and motion around it in the GPX', () async {
    final gpx = await recordOneFix(() {
      barometer
        ..emit(1013.0)
        ..emit(1013.5);
      motion
        ..emit(9.0)
        ..emit(11.0);
    });
    expect(gpx, contains('<sat:pressure_hpa>1013.25</sat:pressure_hpa>'));
    expect(gpx, contains('<sat:pressure_sd>0.2500</sat:pressure_sd>'));
    expect(gpx, contains('<sat:motion_rms>1.000</sat:motion_rms>'));
    // Two samples are far too short for a cadence.
    expect(gpx, isNot(contains('cadence_hz')));
  });

  test('a phone with no barometer records the fix without pressure', () async {
    final gpx = await recordOneFix(barometer.failNoSensor);
    expect(gpx, contains('<trkpt'));
    expect(gpx, isNot(contains('pressure_')));
    expect(gpx, isNot(contains('motion_rms')));
  });

  test(
    'LiveRunAcquiring surfaces a timed-out message when no fix arrives in time',
    () async {
      final service = _NeverEmittingLocationService();
      final c = container(service);
      final controller = c.read(liveRunControllerProvider.notifier)
        ..acquiringTimeout = testTimeout;

      await controller.start();
      expect(c.read(liveRunControllerProvider), isA<LiveRunAcquiring>());
      expect(
        (c.read(liveRunControllerProvider) as LiveRunAcquiring).timedOut,
        isFalse,
      );

      await Future<void>.delayed(testTimeout * 3);
      expect(c.read(liveRunControllerProvider), isA<LiveRunAcquiring>());
      expect(
        (c.read(liveRunControllerProvider) as LiveRunAcquiring).timedOut,
        isTrue,
      );

      // Cleanly finish the run before the container/temp dir get torn down
      // — otherwise the still-running acquisition's own teardown (triggered
      // by container.dispose()) races the temp dir deletion, since
      // LiveRunController.build()'s onDispose hook is fire-and-forget by
      // design (see its comment).
      await controller.stop();
    },
  );

  test('a fix arriving before the timeout cancels it', () async {
    final service = _NeverEmittingLocationService();
    final c = container(service);
    final controller = c.read(liveRunControllerProvider.notifier)
      ..acquiringTimeout = testTimeout;

    await controller.start();

    service.emit(
      LocationSample(
        latitude: 0,
        longitude: 0,
        accuracyMeters: 5,
        hasAccuracy: true,
        timestamp: DateTime.now(),
      ),
    );
    await pumpEventQueue();
    expect(c.read(liveRunControllerProvider), isA<LiveRunActive>());

    // Waiting well past the (cancelled) timeout must not retroactively flip
    // back to an acquiring state — a real fix already arrived.
    await Future<void>.delayed(testTimeout * 3);
    expect(c.read(liveRunControllerProvider), isA<LiveRunActive>());

    await controller.stop();
  });

  test('Time (wall clock) advances while no segment is accepted, and freezes on pause', () async {
    final service = _NeverEmittingLocationService();
    final c = container(service);
    final controller = c.read(liveRunControllerProvider.notifier)
      ..acquiringTimeout = const Duration(seconds: 30)
      ..tickInterval = testTimeout;
    LiveRunActive active() =>
        c.read(liveRunControllerProvider) as LiveRunActive;

    await controller.start();
    // Two fixes at the exact same spot: nothing for the engine to accept,
    // so moving time and distance must stay at zero throughout.
    final sample = LocationSample(
      latitude: 51.5,
      longitude: -0.1,
      accuracyMeters: 5,
      hasAccuracy: true,
      timestamp: DateTime.now(),
    );
    service.emit(sample);
    await pumpEventQueue();
    expect(c.read(liveRunControllerProvider), isA<LiveRunActive>());

    await Future<void>.delayed(testTimeout * 4);
    service.emit(sample);
    await pumpEventQueue();

    final ticking = active().metrics;
    expect(ticking.elapsedWallClock, greaterThan(Duration.zero));
    expect(ticking.elapsed, Duration.zero);
    expect(ticking.distanceMeters, 0);

    controller.pause();
    final atPause = active().metrics.elapsedWallClock;
    await Future<void>.delayed(testTimeout * 4);
    expect(active().metrics.elapsedWallClock, atPause);

    controller.resume();
    await Future<void>.delayed(testTimeout * 4);
    expect(active().metrics.elapsedWallClock, greaterThan(atPause));

    await controller.stop();
    final finished = c.read(liveRunControllerProvider) as LiveRunFinished;
    expect(finished.metrics.elapsedWallClock, greaterThan(atPause));
    expect(finished.metrics.elapsed, Duration.zero);
  });

  test('live upload gets the run: points, pause, a new segment, and the finish', () async {
    final service = _NeverEmittingLocationService();
    final api = FakeApiClient()
      ..getServerInfoHandler = ({required baseUrl, required token}) async =>
          const ServerInfoDto(version: '1.4.0', apiLevel: 2, minAppApiLevel: 0);
    final live = LiveUploadService(
      apiClient: api,
      authService: _SignedInAuthService(),
      connectivity: FakeConnectivityMonitor(),
      sharingStore: LiveSharingStore(),
      interval: null,
    );
    addTearDown(live.dispose);
    final c2 = container(
      service,
      extraOverrides: [
        liveUploadServiceProvider.overrideWithValue(live),
        // stop() triggers a real SyncService pass for the saved run, which
        // checks connectivity through a plugin unit tests don't have
        // (MissingPluginException). This test waits long enough after stop()
        // for that pass to get there, so it gets fakes instead.
        syncServiceProvider.overrideWithValue(
          SyncService(
            apiClient: FakeApiClient(),
            runStore: FakeRunStore(),
            authService: AuthService(apiClient: FakeApiClient()),
            connectivity: FakeConnectivityMonitor(),
            periodicRetryInterval: null,
          ),
        ),
      ],
    );
    final controller = c2.read(liveRunControllerProvider.notifier)
      ..acquiringTimeout = const Duration(seconds: 30);

    // Pause/resume/start each kick off their own send; a sendNow() during
    // it joins that pass and only queues another, so wait for both.
    Future<void> settle() async {
      await pumpEventQueue();
      await live.sendNow();
      await live.sendNow();
    }

    LocationSample at(double lat) => LocationSample(
      latitude: lat,
      longitude: -0.1,
      accuracyMeters: 5,
      hasAccuracy: true,
      timestamp: DateTime.now(),
    );

    await controller.start();
    service.emit(at(51.5));
    service.emit(at(51.5001));
    await settle();
    final runId = api.liveStoredPoints.keys.single;
    expect(api.liveStoredPoints[runId], 2);

    controller.pause();
    await settle();
    expect(api.liveStates[runId], 'paused');

    controller.resume();
    service.emit(at(51.5002));
    await settle();
    expect(
      api.livePointCalls.lastWhere((call) => call.points.isNotEmpty).points.single.segment,
      1,
    );

    await controller.stop();
    await settle();
    expect(api.liveStoredPoints[runId], 3);
    expect(api.liveStates[runId], 'finished');
    final finished = c2.read(liveRunControllerProvider) as LiveRunFinished;
    expect(finished.clientRunId, runId);
  });
}
