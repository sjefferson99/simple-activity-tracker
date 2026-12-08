import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/ble/ble_sensor_controller.dart';
import 'package:simple_activity_tracker/core/ble/ble_sensor_service.dart';
import 'package:simple_activity_tracker/core/ble/paired_sensor_store.dart';
import 'package:simple_activity_tracker/core/cadence/cadence_sensor_controller.dart';
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_controller.dart';

import '../../fakes/fake_ble_sensor_service.dart';

/// Lets the controller's unawaited async work (load, connect loop) settle.
Future<void> _settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late FakeBleSensorService service;
  late FakePairedSensorStore store;
  late ProviderContainer container;
  late DateTime clock;

  CadenceSensorState read() => container.read(cadenceSensorControllerProvider);
  CadenceSensorController notifier() =>
      container.read(cadenceSensorControllerProvider.notifier);

  /// Builds the controller, which loads [store] and connects to whatever
  /// it holds.
  Future<void> start({Duration retry = const Duration(hours: 1)}) async {
    container = ProviderContainer(
      overrides: [
        cadenceSensorServiceProvider.overrideWithValue(service),
        pairedCadenceSensorStoreProvider.overrideWithValue(store),
      ],
    );
    addTearDown(container.dispose);
    notifier()
      ..retryDelays = [retry]
      ..now = () => clock;
    await _settle();
  }

  setUp(() {
    service = FakeBleSensorService();
    store = FakePairedSensorStore();
    clock = DateTime(2026, 12, 8, 9);
  });

  test(
    'scans for and subscribes to the Cycling Speed and Cadence service',
    () async {
      await start();
      final scan = notifier().scan().listen((_) {});
      addTearDown(scan.cancel);
      expect(service.scannedFor, '1816');

      await notifier().add(
        const BleDeviceInfo(id: 'CC:DD', name: 'RPM Cadence'),
      );
      await _settle();
      expect(read().connection, SensorConnection.connected);
      expect(service.subscribedTo, ('1816', '2a5b'));
      expect(store.stored.single.name, 'RPM Cadence');
    },
  );

  test('crank events become rpm; 0 once the crank stops; nothing once the '
      'sensor drops', () async {
    store.stored = const [PairedSensor(id: 'CC:DD', name: 'RPM Cadence')];
    await start();
    expect(read().isConnected, isTrue);

    service.emitCrank(40, 1000);
    await _settle();
    expect(read().rpmAt(clock), isNull); // baseline only

    clock = clock.add(const Duration(seconds: 1));
    service.emitCrank(41, 1000 + 683); // one turn in ~0.667 s: 90 rpm
    await _settle();
    expect(read().rpmAt(clock), 90);

    expect(read().rpmAt(clock.add(const Duration(seconds: 4))), 0);

    service.connectSucceeds = false;
    service.dropConnection();
    await _settle();
    expect(read().isConnected, isFalse);
    expect(read().rpmAt(clock), isNull);
  });

  test('a reconnect starts the counters afresh', () async {
    store.stored = const [PairedSensor(id: 'CC:DD', name: 'RPM Cadence')];
    await start(retry: const Duration(milliseconds: 1));
    service.emitCrank(40, 1000);
    clock = clock.add(const Duration(seconds: 1));
    service.emitCrank(42, 2024);
    await _settle();
    expect(read().rpmAt(clock), 120);

    service.dropConnection();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await _settle();
    expect(read().isConnected, isTrue);
    // The first reading after reconnecting is a new baseline, so a big jump
    // in the counts while disconnected isn't taken as a rate.
    clock = clock.add(const Duration(seconds: 1));
    service.emitCrank(90, 3048);
    await _settle();
    expect(read().rpmAt(clock), isNull);
  });

  test('the strap and the cadence sensor are remembered separately', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final strapStore =
        c.read(pairedStrapStoreProvider) as SecureStoragePairedSensorStore;
    final cadenceStore = c.read(
      pairedCadenceSensorStoreProvider,
    ) as SecureStoragePairedSensorStore;
    expect(cadenceStore.key, isNot(strapStore.key));
    expect(cadenceStore.legacyIdKey, isNot(strapStore.legacyIdKey));
  });
}
