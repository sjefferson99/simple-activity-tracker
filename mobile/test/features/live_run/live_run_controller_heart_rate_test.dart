import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gpx/gpx.dart';
import 'package:package_info_plus_platform_interface/package_info_data.dart';
import 'package:package_info_plus_platform_interface/package_info_platform_interface.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:simple_activity_tracker/core/auth/auth_service.dart';
import 'package:simple_activity_tracker/core/cadence/cadence_sensor_controller.dart';
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_controller.dart';
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_zone_controller.dart';
import 'package:simple_activity_tracker/core/ble/paired_sensor_store.dart';
import 'package:simple_activity_tracker/core/location/location_permission_state.dart';
import 'package:simple_activity_tracker/core/location/location_sample.dart';
import 'package:simple_activity_tracker/core/location/location_service.dart';
import 'package:simple_activity_tracker/core/sensors/motion_service.dart';
import 'package:simple_activity_tracker/core/tracking/activity_mode_controller.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/core/sync/file_run_store.dart';
import 'package:simple_activity_tracker/core/sync/sync_service.dart';
import 'package:simple_activity_tracker/features/live_run/live_run_controller.dart';
import 'package:simple_activity_tracker/features/live_run/live_run_state.dart';
import 'package:wakelock_plus_platform_interface/messages.g.dart';

import '../../fakes/fake_api_client.dart';
import '../../fakes/fake_barometer_service.dart';
import '../../fakes/fake_connectivity_monitor.dart';
import '../../fakes/fake_ble_sensor_service.dart';
import '../../fakes/fake_motion_service.dart';
import '../../fakes/fake_run_store.dart';

class _FakePathProviderPlatform extends PathProviderPlatform {
  final String path;

  _FakePathProviderPlatform(this.path);

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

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

class _ManualLocationService implements LocationService {
  final _controller = StreamController<LocationSample>.broadcast();

  @override
  Future<LocationPermissionState> checkPermission() async =>
      LocationPermissionState.granted;

  @override
  Future<LocationPermissionState> requestPermission() async =>
      LocationPermissionState.granted;

  @override
  Stream<LocationSample> get stream => _controller.stream;

  void emit(int i) => _controller.add(
    LocationSample(
      latitude: 51.5 + i * 0.0001,
      longitude: -0.1,
      accuracyMeters: 5,
      hasAccuracy: true,
      timestamp: DateTime.now().toUtc(),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  _installFakeWakelockPlatform();

  late FakeBleSensorService strap;
  late FakeBleSensorService crank;
  late _ManualLocationService gps;
  late FakeMotionService motion;
  late MotionService motionService;

  ProviderContainer container({
    PairedSensor? paired,
    PairedSensor? pairedCadence,
    Map<String, String> storage = const {},
  }) {
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(
      {...storage},
    );
    final tempDir = Directory.systemTemp.createTempSync('live_run_hr_test');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
    PackageInfoPlatform.instance = _FakePackageInfoPlatform();

    final c = ProviderContainer(
      overrides: [
        locationServiceProvider.overrideWithValue(gps),
        barometerServiceProvider.overrideWithValue(FakeBarometerService()),
        motionServiceProvider.overrideWithValue(motionService),
        heartRateServiceProvider.overrideWithValue(strap),
        pairedStrapStoreProvider.overrideWithValue(
          FakePairedSensorStore([?paired]),
        ),
        cadenceSensorServiceProvider.overrideWithValue(crank),
        pairedCadenceSensorStoreProvider.overrideWithValue(
          FakePairedSensorStore([?pairedCadence]),
        ),
        // stop() starts a sync pass, which needs the connectivity plugin
        // unit tests don't have.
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
    addTearDown(c.dispose);
    // Instantiate it now so a paired strap connects before the run starts.
    c.read(heartRateControllerProvider);
    c.read(cadenceSensorControllerProvider);
    return c;
  }

  setUp(() {
    strap = FakeBleSensorService();
    crank = FakeBleSensorService();
    gps = _ManualLocationService();
    motion = FakeMotionService();
    motionService = motion;
  });

  test('with a max heart rate, the live metrics carry the zone (issue #245)', () async {
    final c = container(
      paired: const PairedSensor(id: 'AA:BB', name: 'TICKR'),
      storage: {'max_hr_set_bpm': '200'},
    );
    c.read(heartRateZoneControllerProvider);
    await pumpEventQueue();
    expect(c.read(heartRateZoneControllerProvider).effectiveBpm, 200);

    final controller = c.read(liveRunControllerProvider.notifier);
    await controller.start();
    strap.emitHeartRate(165);
    await pumpEventQueue();
    gps.emit(0);
    await pumpEventQueue();

    final active = c.read(liveRunControllerProvider) as LiveRunActive;
    expect(active.metrics.heartRate!.bpm, 165);
    expect(active.metrics.heartRate!.zone, 4); // 160-179 of 200
    await controller.stop();
  });

  test('without a max heart rate there is no zone', () async {
    final c = container(paired: const PairedSensor(id: 'AA:BB', name: 'TICKR'));
    await pumpEventQueue();
    final controller = c.read(liveRunControllerProvider.notifier);
    await controller.start();
    strap.emitHeartRate(165);
    await pumpEventQueue();
    gps.emit(0);
    await pumpEventQueue();

    final active = c.read(liveRunControllerProvider) as LiveRunActive;
    expect(active.metrics.heartRate!.bpm, 165);
    expect(active.metrics.heartRate!.zone, isNull);
    await controller.stop();
  });

  test('no strap: no heart rate in metrics or the GPX', () async {
    final c = container();
    await pumpEventQueue();
    final controller = c.read(liveRunControllerProvider.notifier);
    await controller.start();
    gps.emit(0);
    await pumpEventQueue();

    final active = c.read(liveRunControllerProvider) as LiveRunActive;
    expect(active.metrics.heartRate, isNull);

    await controller.stop();
    final record = (await c.read(runStoreProvider).listAll()).single;
    final xml = File(record.gpxPath).readAsStringSync();
    expect(xml, isNot(contains('gpxtpx')));
  });

  test('a connected strap: bpm in the live metrics and in every point of the '
      'GPX, but not in the finished summary', () async {
    final c = container(
      paired: const PairedSensor(id: 'AA:BB', name: 'TICKR'),
    );
    await pumpEventQueue();
    expect(c.read(heartRateControllerProvider).isConnected, isTrue);

    final controller = c.read(liveRunControllerProvider.notifier);
    await controller.start();
    strap.emitHeartRate(138);
    await pumpEventQueue();
    gps.emit(0);
    await pumpEventQueue();
    strap.emitHeartRate(141);
    await pumpEventQueue();
    gps.emit(1);
    await pumpEventQueue();

    final active = c.read(liveRunControllerProvider) as LiveRunActive;
    expect(active.metrics.heartRate, isNotNull);
    expect(active.metrics.heartRate!.bpm, 141);

    await controller.stop();
    final finished = c.read(liveRunControllerProvider) as LiveRunFinished;
    expect(finished.metrics.heartRate, isNull);

    final record = (await c.read(runStoreProvider).listAll()).single;
    final gpx = GpxReader().fromString(File(record.gpxPath).readAsStringSync());
    final points = gpx.trks.single.trksegs.single.trkpts;
    expect(
      points.map((p) => p.typedExtensions?.garmin?.trackPointV1?.heartRate),
      [138, 141],
    );
  });

  test(
    'the strap dropping mid-run hides the tile and stops recording HR',
    () async {
      final c = container(
        paired: const PairedSensor(id: 'AA:BB', name: 'TICKR'),
      );
      await pumpEventQueue();
      c.read(heartRateControllerProvider.notifier).retryDelays = const [
        Duration(hours: 1),
      ];

      final controller = c.read(liveRunControllerProvider.notifier);
      await controller.start();
      strap.emitHeartRate(150);
      await pumpEventQueue();
      gps.emit(0);
      await pumpEventQueue();

      strap.connectSucceeds = false;
      strap.dropConnection();
      await pumpEventQueue();
      gps.emit(1);
      await pumpEventQueue();

      final active = c.read(liveRunControllerProvider) as LiveRunActive;
      expect(active.metrics.heartRate, isNull);

      await controller.stop();
      final record = (await c.read(runStoreProvider).listAll()).single;
      final gpx = GpxReader().fromString(
        File(record.gpxPath).readAsStringSync(),
      );
      expect(
        gpx.trks.single.trksegs.single.trkpts.map(
          (p) => p.typedExtensions?.garmin?.trackPointV1?.heartRate,
        ),
        [150, null],
      );
    },
  );

  // Cadence (issue #253): the accelerometer feeds gpxtpx:cad only when it
  // finds a clear rhythm. The detector itself is tested in
  // motion_window_test.dart and the conversion in gpx_cadence_test.dart.
  test('motion without a clear rhythm writes no cadence', () async {
    final c = container();
    await pumpEventQueue();
    final controller = c.read(liveRunControllerProvider.notifier);
    await controller.start();
    motion
      ..emit(9.0)
      ..emit(11.0);
    await pumpEventQueue();
    gps.emit(0);
    await pumpEventQueue();
    await controller.stop();

    final record = (await c.read(runStoreProvider).listAll()).single;
    final xml = File(record.gpxPath).readAsStringSync();
    expect(xml, contains('<trkpt'));
    expect(xml, isNot(contains('gpxtpx')));
  });

  // Integration build: main logs motion diagnostics on rides too (#184), so
  // a ride listens; gpxCadence still records no cadence on one.
  test('a run and a ride both listen to the accelerometer', () async {
    final c = container();
    await pumpEventQueue();
    final controller = c.read(liveRunControllerProvider.notifier);
    await controller.start();
    expect(motion.hasListener, isTrue);
    await controller.stop();
    expect(motion.hasListener, isFalse);

    await c
        .read(activityModeControllerProvider.notifier)
        .select(ActivityMode.cycling);
    await controller.start();
    expect(motion.hasListener, isTrue);
    await controller.stop();
  });

  // Cycling cadence from a Bluetooth sensor (issue #266).
  group('cadence sensor', () {
    const sensor = PairedSensor(id: 'CC:DD', name: 'RPM Cadence');

    Future<ProviderContainer> ride() async {
      final c = container(pairedCadence: sensor);
      await c
          .read(activityModeControllerProvider.notifier)
          .select(ActivityMode.cycling);
      await pumpEventQueue();
      expect(c.read(cadenceSensorControllerProvider).isConnected, isTrue);
      return c;
    }

    test('a ride records the crank rpm as gpxtpx:cad and shows the tile, '
        'not in the finished summary', () async {
      final c = await ride();
      final controller = c.read(liveRunControllerProvider.notifier);
      await controller.start();
      crank.emitCrank(10, 0);
      await pumpEventQueue();
      gps.emit(0);
      await pumpEventQueue();
      // Two turns in one second: 120 rpm.
      crank.emitCrank(12, 1024);
      await pumpEventQueue();
      gps.emit(1);
      await pumpEventQueue();

      final active = c.read(liveRunControllerProvider) as LiveRunActive;
      expect(active.metrics.cadence, isNotNull);
      expect(active.metrics.cadence!.rpm, 120);

      await controller.stop();
      final finished = c.read(liveRunControllerProvider) as LiveRunFinished;
      expect(finished.metrics.cadence, isNull);

      final record = (await c.read(runStoreProvider).listAll()).single;
      final gpx = GpxReader().fromString(
        File(record.gpxPath).readAsStringSync(),
      );
      // The first fix has only the baseline: no rate yet.
      expect(
        gpx.trks.single.trksegs.single.trkpts.map(
          (p) => p.typedExtensions?.garmin?.trackPointV1?.cadence,
        ),
        [null, 120],
      );
    });

    test('a ride with no sensor connected has no cadence tile', () async {
      final c = container();
      await c
          .read(activityModeControllerProvider.notifier)
          .select(ActivityMode.cycling);
      await pumpEventQueue();
      final controller = c.read(liveRunControllerProvider.notifier);
      await controller.start();
      gps.emit(0);
      await pumpEventQueue();
      final active = c.read(liveRunControllerProvider) as LiveRunActive;
      expect(active.metrics.cadence, isNull);
      await controller.stop();
    });

    test('a run ignores a connected cadence sensor', () async {
      final c = container(pairedCadence: sensor);
      await pumpEventQueue();
      expect(c.read(cadenceSensorControllerProvider).isConnected, isTrue);
      final controller = c.read(liveRunControllerProvider.notifier);
      await controller.start();
      crank.emitCrank(10, 0);
      crank.emitCrank(12, 1024);
      await pumpEventQueue();
      gps.emit(0);
      await pumpEventQueue();

      final active = c.read(liveRunControllerProvider) as LiveRunActive;
      expect(active.metrics.cadence, isNull);
      await controller.stop();
      final record = (await c.read(runStoreProvider).listAll()).single;
      expect(File(record.gpxPath).readAsStringSync(), isNot(contains('gpxtpx:cad')));
    });

    test('a ride start nudges a disconnected sensor to reconnect', () async {
      crank.connectSucceeds = false;
      final c = container(pairedCadence: sensor);
      c.read(cadenceSensorControllerProvider.notifier).retryDelays = const [
        Duration(hours: 1),
      ];
      await c
          .read(activityModeControllerProvider.notifier)
          .select(ActivityMode.cycling);
      await pumpEventQueue();
      expect(crank.connectCalls, hasLength(1));

      crank.connectSucceeds = true;
      final controller = c.read(liveRunControllerProvider.notifier);
      await controller.start();
      await pumpEventQueue();
      expect(crank.connectCalls, hasLength(2));
      expect(c.read(cadenceSensorControllerProvider).isConnected, isTrue);
      await controller.stop();
    });
  });

  test('a phone with no accelerometer still records the run', () async {
    motionService = _NoAccelerometer();
    final c = container();
    await pumpEventQueue();
    final controller = c.read(liveRunControllerProvider.notifier);
    await controller.start();
    await pumpEventQueue();
    gps.emit(0);
    await pumpEventQueue();
    expect(c.read(liveRunControllerProvider), isA<LiveRunActive>());
    await controller.stop();

    final record = (await c.read(runStoreProvider).listAll()).single;
    expect(File(record.gpxPath).readAsStringSync(), contains('<trkpt'));
  });
}

class _NoAccelerometer implements MotionService {
  @override
  Stream<double> get accelerationMagnitude =>
      Stream.error(StateError('No accelerometer'));
}
