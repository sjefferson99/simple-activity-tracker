import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_controller.dart';
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_service.dart';
import 'package:simple_activity_tracker/core/heart_rate/paired_strap_store.dart';
import 'package:simple_activity_tracker/features/devices/connected_devices_screen.dart';
import 'package:simple_activity_tracker/features/devices/heart_rate_status_button.dart';
import 'package:simple_activity_tracker/features/devices/heart_rate_strap_screen.dart';

import '../../fakes/fake_heart_rate_service.dart';

void main() {
  late FakeHeartRateService service;
  late FakePairedStrapStore store;
  late ProviderContainer container;

  setUp(() {
    service = FakeHeartRateService();
    store = FakePairedStrapStore();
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
      ],
    );
    container.read(heartRateControllerProvider.notifier).retryDelays = const [
      Duration(hours: 1),
    ];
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
      const HeartRateDeviceInfo(id: 'AA:BB', name: 'TICKR 1A2B', rssi: -58),
    );
    await settle(tester);
    expect(find.text('TICKR 1A2B'), findsOneWidget);
    expect(find.text('Signal: strong (-58 dBm)'), findsOneWidget);

    await tester.tap(find.text('TICKR 1A2B'));
    await settle(tester);
    expect(service.scanning, isFalse);
    expect(container.read(heartRateControllerProvider).isConnected, isTrue);
    expect(store.stored!.name, 'TICKR 1A2B');
    expect(
      find.text('Connected · waiting for a reading · battery 80%'),
      findsOneWidget,
    );
    await finish(tester);
  });

  testWidgets('Bluetooth off is explained instead of scanning', (tester) async {
    service.availability = HeartRateAvailability.bluetoothOff;
    await pump(tester, const ConnectedDevicesScreen());
    await tester.tap(find.text('Scan for straps'));
    await settle(tester);
    expect(service.scanning, isFalse);
    expect(find.textContaining('Bluetooth is off'), findsOneWidget);
    await finish(tester);
  });

  group('home screen status button', () {
    testWidgets('nothing paired: the plain sensor icon', (tester) async {
      await pump(tester, const HeartRateStatusButton());
      expect(find.byIcon(Icons.monitor_heart_outlined), findsOneWidget);
      await finish(tester);
    });

    testWidgets('paired but not connected: a grey outline heart', (
      tester,
    ) async {
      store.stored = const PairedStrap(id: 'AA:BB', name: 'TICKR');
      service.connectSucceeds = false;
      await pump(tester, const HeartRateStatusButton());
      expect(find.byIcon(Icons.favorite_border), findsOneWidget);
      expect(find.textContaining('%'), findsNothing);
      await finish(tester);
    });

    testWidgets('connected: a heart with the battery %', (tester) async {
      store.stored = const PairedStrap(id: 'AA:BB', name: 'TICKR');
      service.batteryPercent = 64;
      await pump(tester, const HeartRateStatusButton());
      expect(find.byIcon(Icons.favorite), findsOneWidget);
      expect(find.text('64%'), findsOneWidget);
      await finish(tester);
    });
  });

  testWidgets('strap screen shows live bpm, contact and battery', (
    tester,
  ) async {
    store.stored = const PairedStrap(id: 'AA:BB', name: 'TICKR 1A2B');
    await pump(tester, const HeartRateStrapScreen());
    expect(container.read(heartRateControllerProvider).isConnected, isTrue);
    service.emitReading(147);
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
    store.stored = const PairedStrap(id: 'AA:BB', name: 'TICKR 1A2B');
    await pump(tester, const HeartRateStrapScreen());

    await tester.tap(find.text('Forget this strap'));
    await settle(tester);
    expect(find.text('Forget this strap?'), findsOneWidget);
    await tester.tap(find.text('Forget'));
    await settle(tester);
    expect(container.read(heartRateControllerProvider).strap, isNull);
    expect(store.stored, isNull);
    await finish(tester);
  });
}
