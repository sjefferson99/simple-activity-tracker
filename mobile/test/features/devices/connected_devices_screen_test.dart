import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/ble/ble_sensor_service.dart';
import 'package:simple_activity_tracker/core/ble/paired_sensor_store.dart';
import 'package:simple_activity_tracker/core/cadence/cadence_sensor_controller.dart';
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_controller.dart';
import 'package:simple_activity_tracker/core/speed/speed_sensor_controller.dart';
import 'package:simple_activity_tracker/core/tracking/split_plan_controller.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/features/devices/cadence_sensor_screen.dart';
import 'package:simple_activity_tracker/features/devices/connected_devices_screen.dart';
import 'package:simple_activity_tracker/features/devices/heart_rate_strap_screen.dart';
import 'package:simple_activity_tracker/features/devices/low_battery_banner.dart';
import 'package:simple_activity_tracker/features/devices/sensor_conflict_dialog.dart';
import 'package:simple_activity_tracker/features/devices/sensor_kind.dart';
import 'package:simple_activity_tracker/features/devices/sensor_status_button.dart';
import 'package:simple_activity_tracker/features/devices/speed_sensor_screen.dart';

import '../../fakes/fake_ble_sensor_service.dart';

/// The colour of the one [icon] on screen: for cadence, the only sign of
/// whether a sensor is in use.
Color? _iconColor(WidgetTester tester, IconData icon) =>
    tester.widget<Icon>(find.byIcon(icon)).color;

void main() {
  late FakeBleSensorService service;
  late FakePairedSensorStore store;
  late FakeBleSensorService crank;
  late FakePairedSensorStore crankStore;
  late FakeBleSensorService wheel;
  late FakePairedSensorStore wheelStore;
  late ProviderContainer container;

  setUp(() {
    // The start hint reads the run plan (issue #249): each test starts with
    // none stored.
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    service = FakeBleSensorService();
    store = FakePairedSensorStore();
    crank = FakeBleSensorService();
    crankStore = FakePairedSensorStore();
    wheel = FakeBleSensorService();
    wheelStore = FakePairedSensorStore();
  });

  /// Several frames, so the controller's chain of async steps (load, check,
  /// connect, subscribe, read battery) can complete.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.pump();
    }
  }

  Future<void> pump(WidgetTester tester, Widget child) async {
    container = ProviderContainer(
      overrides: [
        heartRateServiceProvider.overrideWithValue(service),
        pairedStrapStoreProvider.overrideWithValue(store),
        cadenceSensorServiceProvider.overrideWithValue(crank),
        pairedCadenceSensorStoreProvider.overrideWithValue(crankStore),
        speedSensorServiceProvider.overrideWithValue(wheel),
        pairedSpeedSensorStoreProvider.overrideWithValue(wheelStore),
      ],
    );
    container.read(heartRateControllerProvider.notifier).retryDelays = const [
      Duration(hours: 1),
    ];
    container.read(cadenceSensorControllerProvider.notifier).retryDelays =
        const [Duration(hours: 1)];
    container.read(speedSensorControllerProvider.notifier).retryDelays =
        const [Duration(hours: 1)];
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(home: Scaffold(body: child)),
      ),
    );
    await settle(tester);
  }

  /// Tears down inside the test body: the controller's battery and retry
  /// timers must be cancelled before the framework's pending-timer check.
  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    container.dispose();
    await tester.pump();
  }

  testWidgets('scan lists straps and tapping one pairs and connects', (
    tester,
  ) async {
    await pump(tester, const ConnectedDevicesScreen());
    expect(find.text('No strap paired yet.'), findsOneWidget);

    await tester.tap(find.text('Scan for straps'));
    await settle(tester);
    expect(service.scanning, isTrue);
    expect(find.text('Stop scanning'), findsOneWidget);

    service.scanResults.add(
      const BleDeviceInfo(id: 'AA:BB', name: 'TICKR 1A2B', rssi: -58),
    );
    await settle(tester);
    expect(find.text('TICKR 1A2B'), findsOneWidget);
    expect(find.text('Signal: strong (-58 dBm)'), findsOneWidget);

    await tester.tap(find.text('TICKR 1A2B'));
    await settle(tester);
    expect(service.scanning, isFalse);
    expect(container.read(heartRateControllerProvider).isConnected, isTrue);
    expect(store.stored.single.name, 'TICKR 1A2B');
    expect(
      find.text('In use · waiting for a reading · battery 80%'),
      findsOneWidget,
    );
    await finish(tester);
  });

  testWidgets('Bluetooth off is explained instead of scanning', (tester) async {
    service.availability = BleAvailability.bluetoothOff;
    await pump(tester, const ConnectedDevicesScreen());
    await tester.tap(find.text('Scan for straps'));
    await settle(tester);
    expect(service.scanning, isFalse);
    expect(find.textContaining('Bluetooth is off'), findsOneWidget);
    await finish(tester);
  });

  group('home screen status button', () {
    testWidgets('nothing paired: the plain sensor icon', (tester) async {
      await pump(tester, const SensorStatusButton());
      expect(find.byIcon(Icons.monitor_heart_outlined), findsOneWidget);
      await finish(tester);
    });

    testWidgets('paired but not connected: a grey outline heart', (
      tester,
    ) async {
      store.stored = const [PairedSensor(id: 'AA:BB', name: 'TICKR')];
      service.connectSucceeds = false;
      await pump(tester, const SensorStatusButton());
      expect(find.byIcon(Icons.favorite_border), findsOneWidget);
      expect(find.textContaining('%'), findsNothing);
      await finish(tester);
    });

    testWidgets('connected: a heart with the battery %', (tester) async {
      store.stored = const [PairedSensor(id: 'AA:BB', name: 'TICKR')];
      service.batteryPercent = 64;
      await pump(tester, const SensorStatusButton());
      expect(find.byIcon(Icons.favorite), findsOneWidget);
      expect(find.text('64%'), findsOneWidget);
      await finish(tester);
    });
  });

  testWidgets('strap screen shows live bpm, contact and battery', (
    tester,
  ) async {
    store.stored = const [PairedSensor(id: 'AA:BB', name: 'TICKR 1A2B')];
    await pump(tester, const HeartRateStrapScreen(sensorId: 'AA:BB'));
    expect(container.read(heartRateControllerProvider).isConnected, isTrue);
    service.emitHeartRate(147);
    await settle(tester);

    expect(find.text('147'), findsOneWidget);
    expect(find.text('Yes'), findsOneWidget); // skin contact
    expect(find.text('80%'), findsOneWidget);
    expect(find.text('strong (-60 dBm)'), findsOneWidget);
    expect(find.text('Forget this strap'), findsOneWidget);
    expect(find.text('Reconnect now'), findsNothing);
    await finish(tester);
  });

  testWidgets('forgetting from the strap screen asks first', (tester) async {
    store.stored = const [PairedSensor(id: 'AA:BB', name: 'TICKR 1A2B')];
    await pump(tester, const HeartRateStrapScreen(sensorId: 'AA:BB'));

    await tester.tap(find.text('Forget this strap'));
    await settle(tester);
    expect(find.text('Forget this strap?'), findsOneWidget);
    await tester.tap(find.text('Forget'));
    await settle(tester);
    expect(container.read(heartRateControllerProvider).hasPaired, isFalse);
    expect(store.stored, isEmpty);
    await finish(tester);
  });

  group('cadence sensor (issue #266)', () {
    const rpmSensor = PairedSensor(id: 'CC:DD', name: 'RPM Cadence');

    testWidgets('its own section scans for cadence sensors and pairs one', (
      tester,
    ) async {
      // Tall enough for both sections without scrolling.
      tester.view.physicalSize = const Size(800, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pump(tester, const ConnectedDevicesScreen());
      // Cadence, then speed.
      expect(find.text('No sensor paired yet.'), findsNWidgets(2));

      await tester.tap(find.text('Scan for sensors').first);
      await settle(tester);
      expect(crank.scanning, isTrue);
      expect(wheel.scanning, isFalse);
      expect(crank.scannedFor, '1816');
      expect(service.scanning, isFalse);

      crank.scanResults.add(
        const BleDeviceInfo(id: 'CC:DD', name: 'RPM Cadence', rssi: -70),
      );
      await settle(tester);
      await tester.tap(find.text('RPM Cadence'));
      await settle(tester);
      expect(crank.scanning, isFalse);
      expect(
        container.read(cadenceSensorControllerProvider).isConnected,
        isTrue,
      );
      expect(crankStore.stored.single.name, 'RPM Cadence');
      // The strap's section is untouched.
      expect(store.stored, isEmpty);
      expect(find.text('No strap paired yet.'), findsOneWidget);
      await finish(tester);
    });

    testWidgets('the sensor screen shows live rpm and battery', (tester) async {
      crankStore.stored = const [rpmSensor];
      crank.batteryPercent = 55;
      await pump(tester, const CadenceSensorScreen(sensorId: 'CC:DD'));
      crank.emitCrank(10, 0);
      await settle(tester);
      crank.emitCrank(11, 512); // one turn in half a second
      await settle(tester);

      expect(find.text('120'), findsOneWidget);
      expect(find.text('55%'), findsOneWidget);
      expect(find.text("11 (the sensor's own count)"), findsOneWidget);
      expect(find.text('Forget this sensor'), findsOneWidget);
      await finish(tester);
    });

    testWidgets('both paired: both icons, no battery % (no room)', (
      tester,
    ) async {
      store.stored = const [PairedSensor(id: 'AA:BB', name: 'TICKR')];
      crankStore.stored = const [rpmSensor];
      await pump(tester, const SensorStatusButton());
      expect(find.byIcon(Icons.favorite), findsOneWidget);
      expect(_iconColor(tester, Icons.autorenew), Colors.blue);
      expect(find.textContaining('%'), findsNothing);
      await finish(tester);
    });

    testWidgets('only the cadence sensor paired: its icon and battery %', (
      tester,
    ) async {
      crankStore.stored = const [rpmSensor];
      crank.connectSucceeds = false;
      await pump(tester, const SensorStatusButton());
      expect(find.byIcon(Icons.autorenew), findsOneWidget);
      expect(_iconColor(tester, Icons.autorenew), isNot(Colors.blue));
      expect(find.byIcon(Icons.monitor_heart_outlined), findsNothing);
      await finish(tester);
    });

    testWidgets('the start hint mentions the cadence sensor on rides only', (
      tester,
    ) async {
      crankStore.stored = const [rpmSensor];
      crank.connectSucceeds = false;
      await pump(
        tester,
        const SensorsNotConnectedHint(
          fontSize: 12,
          activityMode: ActivityMode.cycling,
        ),
      );
      expect(find.text('Cadence sensor not connected'), findsOneWidget);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: Scaffold(
              body: SensorsNotConnectedHint(
                fontSize: 12,
                activityMode: ActivityMode.running,
              ),
            ),
          ),
        ),
      );
      expect(find.textContaining('not connected'), findsNothing);
      await finish(tester);
    });

    testWidgets(
      'a run plan with heart rate targets names a missing strap, paired or not (issue #249)',
      (tester) async {
        const hint = SensorsNotConnectedHint(fontSize: 12, activityMode: ActivityMode.running);
        await pump(tester, hint);
        expect(find.textContaining('not connected'), findsNothing);

        await container
            .read(splitPlanControllerProvider.notifier)
            .select(
              const SplitPlan(
                base: SplitPreference.defaultPreference,
                rollingHrTarget: HrTarget.zone(2),
              ),
            );
        await settle(tester);
        expect(
          find.text('Heart rate strap not connected: heart rate targets need it'),
          findsOneWidget,
        );
        await finish(tester);
      },
    );
  });

  group('several sensors of a kind (issue #266)', () {
    const road = PairedSensor(id: 'CC:DD', name: 'Road bike');
    const commuter = PairedSensor(id: 'EE:FF', name: 'Commuter');

    testWidgets('two connected: the question shows the live rpm of each, '
        'and tapping one uses it', (tester) async {
      crankStore.stored = const [road, commuter];
      await pump(tester, const SensorConflictDialog(kind: SensorKind.cadence));
      expect(find.text('Which cadence sensor?'), findsOneWidget);
      expect(find.text('Road bike'), findsOneWidget);
      expect(find.text('Commuter'), findsOneWidget);

      crank.emitCrank(10, 0, id: 'EE:FF');
      await settle(tester);
      crank.emitCrank(12, 1024, id: 'EE:FF'); // 120 rpm
      await settle(tester);
      expect(find.text('120 rpm'), findsOneWidget);
      expect(find.text('--'), findsOneWidget); // the still crank

      await tester.tap(find.text('Commuter'));
      await settle(tester);
      final state = container.read(cadenceSensorControllerProvider);
      expect(state.inUseId, 'EE:FF');
      expect(state.setAside, {'CC:DD'});
      expect(state.needsChoice, isFalse);
      await finish(tester);
    });

    testWidgets('the list shows every paired sensor and which is in use', (
      tester,
    ) async {
      crankStore.stored = const [road, commuter];
      crank.unreachable.add('EE:FF');
      tester.view.physicalSize = const Size(800, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await pump(tester, const ConnectedDevicesScreen());
      expect(find.text('Road bike'), findsOneWidget);
      expect(find.text('Commuter'), findsOneWidget);
      expect(
        find.text('In use · waiting for a reading · battery 80%'),
        findsOneWidget,
      );
      expect(find.text('Add another sensor'), findsOneWidget);
      await finish(tester);
    });

    testWidgets('a sensor can be renamed from its screen', (tester) async {
      crankStore.stored = const [road];
      await pump(tester, const CadenceSensorScreen(sensorId: 'CC:DD'));
      await tester.tap(find.byTooltip('Rename'));
      await settle(tester);
      await tester.enterText(find.byType(TextField), 'Gravel bike');
      await tester.tap(find.text('Save'));
      await settle(tester);
      expect(find.text('Gravel bike'), findsOneWidget);
      expect(crankStore.stored.single.name, 'Gravel bike');
      await finish(tester);
    });

    testWidgets('a set-aside sensor offers "Use this sensor"', (tester) async {
      crankStore.stored = const [road, commuter];
      await pump(tester, const CadenceSensorScreen(sensorId: 'CC:DD'));
      container.read(cadenceSensorControllerProvider.notifier).use('EE:FF');
      await settle(tester);
      expect(
        find.text('Not in use: you chose another sensor.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Use this sensor'));
      await settle(tester);
      expect(container.read(cadenceSensorControllerProvider).inUseId, 'CC:DD');
      await finish(tester);
    });
  });

  group('low battery (issue #266)', () {
    testWidgets('the home-screen banner warns, links to the sensor, and OK '
        'hides it until the battery drops further', (tester) async {
      crankStore.stored = const [
        PairedSensor(id: 'CC:DD', name: 'Road bike', batteryPercent: 15),
      ];
      // Too flat to connect: the remembered reading still warns.
      crank.connectSucceeds = false;
      await pump(tester, const LowSensorBatteryBanner());
      expect(find.text('Cadence sensor battery low: 15%'), findsOneWidget);
      expect(find.textContaining('Road bike'), findsOneWidget);

      await tester.tap(find.text('OK'));
      await settle(tester);
      expect(find.textContaining('battery low'), findsNothing);
      await finish(tester);
    });

    testWidgets('the status button shows a battery alert', (tester) async {
      store.stored = const [PairedSensor(id: 'AA:BB', name: 'TICKR')];
      service.batteryPercent = 12;
      await pump(tester, const SensorStatusButton());
      expect(find.byIcon(Icons.battery_alert), findsOneWidget);
      await finish(tester);
    });

    testWidgets('no alert with a healthy battery', (tester) async {
      store.stored = const [PairedSensor(id: 'AA:BB', name: 'TICKR')];
      await pump(
        tester,
        const Column(
          children: [SensorStatusButton(), LowSensorBatteryBanner()],
        ),
      );
      expect(find.byIcon(Icons.battery_alert), findsNothing);
      expect(find.textContaining('battery low'), findsNothing);
      await finish(tester);
    });

    testWidgets('the sensor screen says to replace it', (tester) async {
      crankStore.stored = const [PairedSensor(id: 'CC:DD', name: 'Road bike')];
      crank.batteryPercent = 18;
      await pump(tester, const CadenceSensorScreen(sensorId: 'CC:DD'));
      expect(find.text('18%: low, replace the battery soon'), findsOneWidget);
      await finish(tester);
    });
  });

  testWidgets('a forgotten sensor is no longer offered from the last scan', (
    tester,
  ) async {
    await pump(tester, const ConnectedDevicesScreen());
    await tester.tap(find.text('Scan for straps'));
    await settle(tester);
    service.scanResults.add(
      const BleDeviceInfo(id: 'AA:BB', name: 'TICKR 1A2B', rssi: -58),
    );
    await settle(tester);
    await tester.tap(find.text('TICKR 1A2B'));
    await settle(tester);

    await container.read(heartRateControllerProvider.notifier).forget('AA:BB');
    await settle(tester);
    expect(find.text('TICKR 1A2B'), findsNothing);
    expect(find.text('Add'), findsNothing);
    expect(find.text('No strap paired yet.'), findsOneWidget);
    await finish(tester);
  });

  testWidgets('forgetting from the sensor screen goes back to the list', (
    tester,
  ) async {
    crankStore.stored = const [PairedSensor(id: 'CC:DD', name: 'Road bike')];
    await pump(
      tester,
      Builder(
        builder: (context) => TextButton(
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => const CadenceSensorScreen(sensorId: 'CC:DD'),
            ),
          ),
          child: const Text('open'),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Forget this sensor'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Forget'));
    await tester.pumpAndSettle();
    expect(find.byType(CadenceSensorScreen), findsNothing);
    expect(find.text('open'), findsOneWidget);
    await finish(tester);
  });

  group('speed sensor (issue #267)', () {
    const speedSensor = PairedSensor(id: 'SP:EE', name: 'RPM Speed');

    testWidgets('its own section scans and pairs; a sensor already paired as '
        'the cadence sensor is not offered again', (tester) async {
      tester.view.physicalSize = const Size(800, 4000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      crankStore.stored = const [
        PairedSensor(id: 'CO:MB', name: 'Combo'),
      ];
      await pump(tester, const ConnectedDevicesScreen());
      expect(find.text('Speed sensor'), findsOneWidget);

      await tester.tap(find.text('Scan for sensors'));
      await settle(tester);
      expect(wheel.scanning, isTrue);
      expect(wheel.scannedFor, '1816');
      expect(crank.scanning, isFalse);

      wheel.scanResults
        ..add(const BleDeviceInfo(id: 'CO:MB', name: 'Combo', rssi: -60))
        ..add(const BleDeviceInfo(id: 'SP:EE', name: 'RPM Speed', rssi: -70));
      await settle(tester);
      expect(find.text('Paired as cadence sensor'), findsOneWidget);
      await tester.tap(find.text('Paired as cadence sensor'));
      await settle(tester);
      expect(wheelStore.stored, isEmpty);

      await tester.tap(find.text('RPM Speed'));
      await settle(tester);
      expect(container.read(speedSensorControllerProvider).isConnected, isTrue);
      expect(wheelStore.stored.single.id, 'SP:EE');
      await finish(tester);
    });

    testWidgets('the sensor screen shows live speed for its wheel size, which '
        'can be changed', (tester) async {
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      wheelStore.stored = const [speedSensor];
      await pump(tester, const SpeedSensorScreen(sensorId: 'SP:EE'));
      wheel.emitWheel(100, 0);
      await settle(tester);
      // 4 turns in a second on the default 2105 mm wheel: 30.3 km/h.
      wheel.emitWheel(104, 1024);
      await settle(tester);
      expect(find.text('30.3'), findsOneWidget);
      expect(find.text('2105 mm (700×25c)'), findsOneWidget);
      expect(find.text('4 since it connected'), findsOneWidget);

      await tester.tap(find.text('Wheel size'));
      await settle(tester);
      await tester.enterText(find.byKey(const Key('wheel-size-mm')), '100');
      await tester.tap(find.text('Save'));
      await settle(tester);
      expect(find.text('Enter 800 to 3000 mm'), findsOneWidget);

      await tester.tap(find.text('29×2.2'));
      await settle(tester);
      await tester.tap(find.text('Save'));
      await settle(tester);
      expect(wheelStore.stored.single.wheelCircumferenceMm, 2298);
      expect(find.text('2298 mm (29×2.2)'), findsOneWidget);
      // 4 turns a second of 2.298 m: 33.1 km/h.
      expect(find.text('33.1'), findsOneWidget);
      await finish(tester);
    });

    testWidgets('a combo cadence sensor shows its speed and wheel size too', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      crankStore.stored = const [PairedSensor(id: 'CC:DD', name: 'Combo')];
      await pump(tester, const CadenceSensorScreen(sensorId: 'CC:DD'));
      crank.emitWheelAndCrank(0, 0, 10, 0);
      await settle(tester);
      crank.emitWheelAndCrank(4, 1024, 12, 1024);
      await settle(tester);
      expect(find.text('120'), findsOneWidget);
      expect(find.text('30.3 km/h'), findsOneWidget);
      expect(find.text('Wheel size'), findsOneWidget);
      await finish(tester);
    });

    testWidgets('the start hint names every ride sensor not connected', (
      tester,
    ) async {
      crankStore.stored = const [PairedSensor(id: 'CC:DD', name: 'Cadence')];
      wheelStore.stored = const [speedSensor];
      crank.connectSucceeds = false;
      wheel.connectSucceeds = false;
      await pump(
        tester,
        const SensorsNotConnectedHint(
          fontSize: 12,
          activityMode: ActivityMode.cycling,
        ),
      );
      expect(
        find.text('Cadence sensor and speed sensor not connected'),
        findsOneWidget,
      );
      await finish(tester);

      await pump(
        tester,
        const SensorsNotConnectedHint(
          fontSize: 12,
          activityMode: ActivityMode.running,
        ),
      );
      expect(find.textContaining('not connected'), findsNothing);
      await finish(tester);
    });
  });

  testWidgets("each section's help is folded behind an info button", (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pump(tester, const ConnectedDevicesScreen());
    expect(find.textContaining('Wahoo TICKR'), findsNothing);
    expect(find.byIcon(Icons.info_outline), findsNWidgets(3));

    await tester.tap(find.byTooltip('About heart rate straps'));
    await tester.pump();
    expect(find.textContaining('Wahoo TICKR'), findsOneWidget);
    // Only that section opens.
    expect(find.textContaining('Wahoo RPM Speed'), findsNothing);

    await tester.tap(find.byTooltip('Hide help'));
    await tester.pump();
    expect(find.textContaining('Wahoo TICKR'), findsNothing);
    await finish(tester);
  });
}
