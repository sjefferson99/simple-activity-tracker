// The README's phone screenshots (docs/SCREENSHOTS.md). Not part of
// `flutter test`: scripts/mobile-screenshots.sh runs it on an emulator with
// `flutter drive`, against the throwaway screenshot server that
// scripts/screenshots.py seeds.
//
// The app runs for real, but in a sandbox: an in-memory key store and a
// temporary folder stand in for its saved settings and files, so nothing
// the emulator's installed app has saved is read or changed. GPS, the heart
// rate strap and the other sensors are fakes, fed a synthetic run on a
// controlled clock. The history screens show the demo server's activities.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/widgets.dart' show Scrollable;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:simple_activity_tracker/app/app.dart';
import 'package:simple_activity_tracker/core/api/api_client.dart';
import 'package:simple_activity_tracker/core/api/http_api_client.dart';
import 'package:simple_activity_tracker/core/auth/auth_service.dart';
import 'package:simple_activity_tracker/core/ble/paired_sensor_store.dart';
import 'package:simple_activity_tracker/core/cadence/cadence_sensor_controller.dart';
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_controller.dart';
import 'package:simple_activity_tracker/core/location/location_permission_state.dart';
import 'package:simple_activity_tracker/core/location/location_sample.dart';
import 'package:simple_activity_tracker/core/location/location_service.dart';
import 'package:simple_activity_tracker/core/speed/speed_sensor_controller.dart';
import 'package:simple_activity_tracker/core/sync/connectivity.dart';
import 'package:simple_activity_tracker/core/sync/file_run_store.dart';
import 'package:simple_activity_tracker/core/sync/sync_service.dart';
import 'package:simple_activity_tracker/core/tracking/core_paces_controller.dart';
import 'package:simple_activity_tracker/core/tracking/split_plan_controller.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/features/live_run/live_run_controller.dart';
import 'package:simple_activity_tracker/features/devices/sensor_status_button.dart';
import 'package:simple_activity_tracker/features/training_plans/training_plan_screen.dart';

import '../test/fakes/fake_barometer_service.dart';
import '../test/fakes/fake_ble_sensor_service.dart';
import '../test/fakes/fake_motion_service.dart';

/// The throwaway stack, reached through `adb reverse tcp:8099 tcp:8099`.
const _server = String.fromEnvironment(
  'SAT_SCREENSHOT_SERVER',
  defaultValue: 'http://127.0.0.1:8099',
);

/// Comma-separated image names to take; empty takes them all.
const _only = String.fromEnvironment('SAT_SCREENSHOTS');

/// The demo athlete scripts/screenshots.py seeds. A real server has no such
/// account, so signing in fails there and no image is taken.
const _email = 'alex.morgan@screenshots.invalid';
const _password = 'screenshots-demo-password';

/// The images, in the order they're taken.
const shots = [
  'training_plans',
  'training_plan',
  'training_plan_assign',
  'training_plan_editor',
  'training_plan_run',
  'training_plan_finish',
  'run_plan',
  'history',
  'activity',
  'live_run',
  'connected_devices',
];

bool _wanted(String name) => _only.isEmpty || _only.split(',').contains(name);

class _SandboxPathProvider extends PathProviderPlatform {
  _SandboxPathProvider(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getTemporaryPath() async => path;
}

/// Never uploads a finished run, so the training plan run stays off the demo
/// server (and its tick stays queued on the phone): an upload there would
/// spoil the demo data for the next images.
class _NoUploadSyncService extends SyncService {
  _NoUploadSyncService(Ref ref)
    : super(
        apiClient: ref.read(apiClientProvider),
        runStore: ref.read(runStoreProvider),
        authService: ref.read(authServiceProvider),
        connectivity: ref.read(connectivityMonitorProvider),
        periodicRetryInterval: null,
      );

  @override
  void runFinished() {}

  @override
  void onAppResumed() {}
}

/// The one clock the run, the strap and the fake GPS all read.
class _Clock {
  _Clock(this._now);

  DateTime _now;

  DateTime now() => _now;

  void tick() => _now = _now.add(const Duration(seconds: 1));
}

class _ScriptedGps implements LocationService {
  final _fixes = StreamController<LocationSample>.broadcast();

  @override
  Future<LocationPermissionState> checkPermission() async =>
      LocationPermissionState.granted;

  @override
  Future<LocationPermissionState> requestPermission() async =>
      LocationPermissionState.granted;

  @override
  Stream<LocationSample> get stream => _fixes.stream;

  void emit(LocationSample sample) => _fixes.add(sample);
}

/// A gently wobbly loop round Hyde Park, the same shape scripts/screenshots.py
/// uses for its demo runs, as (latitude, longitude, elevation, metres along)
/// points. Spaced by distance, so a steady pace along it reads as steady.
final List<(double, double, double, double)> _loop = () {
  const lat0 = 51.5091, lon0 = -0.1652, east = 560.0, north = 190.0;
  const metresPerDegree = 111320.0;
  final out = <(double, double, double, double)>[];
  double? lastX, lastY;
  var along = 0.0;
  for (var i = 0; i <= 720; i++) {
    final theta = 2 * math.pi * i / 720;
    final wobble =
        1 + 0.07 * math.sin(3 * theta) + 0.04 * math.cos(5 * theta + 1);
    final x = east * wobble * math.cos(theta);
    final y = north * wobble * math.sin(theta);
    if (lastX != null) {
      along += math.sqrt(math.pow(x - lastX, 2) + math.pow(y - lastY!, 2));
    }
    lastX = x;
    lastY = y;
    out.add((
      lat0 + y / metresPerDegree,
      lon0 + x / (metresPerDegree * math.cos(lat0 * math.pi / 180)),
      24 + 4 * (math.sin(theta) + 0.35 * math.sin(3 * theta + 0.6)),
      along,
    ));
  }
  return out;
}();

/// (latitude, longitude, elevation) [along] metres round the loop.
(double, double, double) _loopPoint(double along) {
  final lap = _loop.last.$4;
  final at = along % lap;
  var i = 1;
  while (_loop[i].$4 < at) {
    i++;
  }
  final (lat0, lon0, ele0, d0) = _loop[i - 1];
  final (lat1, lon1, ele1, d1) = _loop[i];
  final f = d1 > d0 ? (at - d0) / (d1 - d0) : 0.0;
  return (
    lat0 + (lat1 - lat0) * f,
    lon0 + (lon1 - lon0) * f,
    ele0 + (ele1 - ele0) * f,
  );
}

Future<void> _pumpUntilFound(WidgetTester tester, Finder finder) async {
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (finder.evaluate().isEmpty) {
    if (DateTime.now().isAfter(deadline)) {
      throw TestFailure('Timed out waiting for $finder');
    }
    await tester.pump(const Duration(milliseconds: 200));
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // The app's own folder in shared storage (no permission needed), where
  // scripts/mobile-screenshots.sh pulls the images from with adb. Handing
  // them to the driver instead drops a headless emulator's adb connection.
  late Directory out;

  Future<void> take(WidgetTester tester, String name) async {
    if (!_wanted(name)) return;
    // Let page transitions, fonts and images finish.
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final png = await binding.takeScreenshot(name);
    // Kept out of the driver's end-of-test report: see [out].
    binding.reportData = null;
    File('${out.path}/$name.png').writeAsBytesSync(png);
  }

  testWidgets('README screenshots', (tester) async {
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({
      'server_url': _server,
      'max_hr_set_bpm': '188',
      // Off, so the run never appears on the demo server as a live one.
      'live_upload_enabled': 'false',
    });
    final shared = await PathProviderPlatform.instance.getExternalStoragePath();
    if (shared == null) {
      throw TestFailure(
        'No shared storage folder for the images on this device.',
      );
    }
    out = Directory('$shared/screenshots')..createSync(recursive: true);
    PathProviderPlatform.instance = _SandboxPathProvider(
      Directory.systemTemp.createTempSync('sat_screenshots').path,
    );
    final auth = AuthService(apiClient: HttpApiClient());
    await auth.signIn(
      email: _email,
      password: _password,
      deviceName: 'Pixel 8',
    );

    final gps = _ScriptedGps();
    final strap = FakeBleSensorService();
    final clock = _Clock(DateTime.now().toUtc());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          locationServiceProvider.overrideWithValue(gps),
          barometerServiceProvider.overrideWithValue(FakeBarometerService()),
          motionServiceProvider.overrideWithValue(FakeMotionService()),
          heartRateServiceProvider.overrideWithValue(strap),
          pairedStrapStoreProvider.overrideWithValue(
            FakePairedSensorStore([
              const PairedSensor(id: 'AA:BB', name: 'HRM Pro'),
            ]),
          ),
          cadenceSensorServiceProvider.overrideWithValue(
            FakeBleSensorService(),
          ),
          pairedCadenceSensorStoreProvider.overrideWithValue(
            FakePairedSensorStore(),
          ),
          speedSensorServiceProvider.overrideWithValue(FakeBleSensorService()),
          pairedSpeedSensorStoreProvider.overrideWithValue(
            FakePairedSensorStore(),
          ),
          syncServiceProvider.overrideWith((ref) {
            final service = _NoUploadSyncService(ref);
            ref.onDispose(service.dispose);
            return service;
          }),
        ],
        child: const SimpleActivityTrackerApp(),
      ),
    );
    await binding.convertFlutterSurfaceToImage();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(SimpleActivityTrackerApp)),
    );
    container.read(liveRunControllerProvider.notifier).wallClock = clock.now;
    container.read(heartRateControllerProvider.notifier).now = clock.now;

    // The demo server's training plans: Couch to 5K part way through week 4,
    // and 10K base not started.
    if (shots.where((s) => s.startsWith('training_plan')).any(_wanted)) {
      await _pumpUntilFound(tester, find.text('Training plans'));
      await tester.tap(find.text('Training plans'));
      await _pumpUntilFound(tester, find.text('Couch to 5K'));
      await take(tester, 'training_plans');

      await tester.tap(find.text('10K base'));
      await _pumpUntilFound(tester, find.text('Start training plan'));
      await tester.tap(find.byTooltip('Show menu'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await _pumpUntilFound(tester, find.text('Save'));
      await tester.pumpAndSettle();
      await take(tester, 'training_plan_editor');
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();

      // Weeks 3 to 5: the done week, the run that didn't match, the next run.
      await tester.tap(find.text('Couch to 5K'));
      await _pumpUntilFound(tester, find.textContaining('Start next run'));
      await tester.pumpAndSettle();
      // The plan screen's list, not the home screen's under it.
      final planList = find
          .descendant(
            of: find.byType(TrainingPlanScreen),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.text('Week 3'),
        300,
        scrollable: planList,
      );
      await Scrollable.ensureVisible(tester.element(find.text('Week 3')));
      await tester.pumpAndSettle();
      await take(tester, 'training_plan');

      if (_wanted('training_plan_assign')) {
        await tester.tap(find.text('Next'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Assign an activity'));
        await _pumpUntilFound(tester, find.textContaining('Count an activity'));
        await take(tester, 'training_plan_assign');
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
      }

      // Ready on the home screen, then a run a little short of the plan.
      await tester.scrollUntilVisible(
        find.textContaining('Start next run'),
        -300,
        scrollable: planList,
      );
      await tester.tap(find.textContaining('Start next run'));
      await _pumpUntilFound(tester, find.textContaining('Training plan: '));
      await take(tester, 'training_plan_run');

      if (_wanted('training_plan_finish')) {
        // Alex's Walk and Slow run paces, which the plan's splits use. Run
        // start reads only the paces kept on the phone, none in a sandbox.
        await container.read(corePacesControllerProvider.notifier).refresh();
        await tester.pump(const Duration(seconds: 5));
        await tester.tap(find.text('Start'));
        await tester.pump(const Duration(milliseconds: 500));
        // 28 minutes of the plan's 31.5: a walk, then running with walks.
        var along = 0.0;
        for (var second = 0; second < 28 * 60; second++) {
          clock.tick();
          final running = second >= 300 && (second - 300) % 450 < 300;
          final speed = running ? 2.6 : 1.5;
          strap.emitHeartRate(running ? 148 : 118);
          final (lat, lon, ele) = _loopPoint(along);
          gps.emit(
            LocationSample(
              latitude: lat,
              longitude: lon,
              elevationMeters: ele,
              accuracyMeters: 4,
              hasAccuracy: true,
              speedMps: speed,
              hasSpeed: true,
              timestamp: clock.now(),
            ),
          );
          along += speed;
          await Future<void>.delayed(Duration.zero);
          if (second % 20 == 0) await tester.pump();
        }
        await tester.longPress(find.text('Stop'));
        await _pumpUntilFound(tester, find.text('Count'));
        await take(tester, 'training_plan_finish');
        await tester.tap(find.text('Home'));
        await tester.pumpAndSettle();
      }
    }

    // The demo server's Steady 5K plan: every km at 5:30/km.
    await container
        .read(splitPlanControllerProvider.notifier)
        .select(
          const SplitPlan(
            base: SplitPreference(kind: SplitKind.distanceKm, value: 1),
            rollingTargetSpeedMps: 1000 / 330,
          ),
        );
    await tester.pump(const Duration(seconds: 1));

    if (_wanted('run_plan')) {
      await tester.tap(find.textContaining('Run plan:'));
      await tester.pumpAndSettle();
      await take(tester, 'run_plan');
      await tester.pageBack();
      await tester.pumpAndSettle();
    }

    if (_wanted('history') || _wanted('activity')) {
      await tester.tap(find.byTooltip('Activity history'));
      final intervals = find.text('Intervals');
      await _pumpUntilFound(tester, intervals);
      await take(tester, 'history');
      if (_wanted('activity')) {
        await tester.tap(intervals.first);
        await _pumpUntilFound(tester, find.textContaining('Splits'));
        await take(tester, 'activity');
        await tester.pageBack();
        await tester.pumpAndSettle();
      }
      await tester.pageBack();
      await tester.pumpAndSettle();
    }

    if (_wanted('live_run') || _wanted('connected_devices')) {
      await tester.tap(find.text('Start'));
      await tester.pump(const Duration(milliseconds: 500));
      // 2.6 km at about 5:30/km, a fix and a heart rate reading a second,
      // so the third split is under way with two finished.
      var along = 0.0;
      for (var second = 0; along < 2600; second++) {
        clock.tick();
        final speed = 1000 / 330 * (1 + 0.006 * math.sin(second / 40));
        final bpm =
            (152 - 50 * math.exp(-second / 60) + 3 * math.sin(second / 90))
                .round();
        strap.emitHeartRate(bpm);
        final (lat, lon, ele) = _loopPoint(along);
        gps.emit(
          LocationSample(
            latitude: lat,
            longitude: lon,
            elevationMeters: ele,
            accuracyMeters: 4,
            hasAccuracy: true,
            speedMps: speed,
            hasSpeed: true,
            timestamp: clock.now(),
          ),
        );
        along += speed;
        await Future<void>.delayed(Duration.zero);
        if (second % 20 == 0) await tester.pump();
      }
      await tester.pump(const Duration(seconds: 1));
      await take(tester, 'live_run');
    }

    // Mid-run too, so the strap shows a live reading.
    if (_wanted('connected_devices')) {
      await tester.tap(find.byType(SensorStatusButton));
      await _pumpUntilFound(tester, find.text('Connected devices'));
      await take(tester, 'connected_devices');
    }
  });
}
