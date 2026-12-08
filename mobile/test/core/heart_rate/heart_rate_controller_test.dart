import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/ble/ble_sensor_controller.dart';
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_controller.dart';
import 'package:simple_activity_tracker/core/ble/ble_sensor_service.dart';
import 'package:simple_activity_tracker/core/ble/paired_sensor_store.dart';

import '../../fakes/fake_ble_sensor_service.dart';

const _tickr = BleDeviceInfo(id: 'AA:BB', name: 'TICKR 1A2B');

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

  ProviderContainer makeContainer() {
    final c = ProviderContainer(
      overrides: [
        heartRateServiceProvider.overrideWithValue(service),
        pairedStrapStoreProvider.overrideWithValue(store),
      ],
    );
    final controller = c.read(heartRateControllerProvider.notifier);
    controller.retryDelays = const [Duration(milliseconds: 20)];
    return c;
  }

  HeartRateState read() => container.read(heartRateControllerProvider);
  HeartRateController notifier() =>
      container.read(heartRateControllerProvider.notifier);

  setUp(() {
    service = FakeBleSensorService();
    store = FakePairedSensorStore();
  });

  tearDown(() => container.dispose());

  test('nothing paired: stays at none and never connects', () async {
    container = makeContainer();
    await _settle();
    expect(read().connection, SensorConnection.none);
    expect(service.connectCalls, isEmpty);
  });

  test('a remembered strap reconnects at launch', () async {
    store.stored = const [PairedSensor(id: 'AA:BB', name: 'TICKR 1A2B')];
    container = makeContainer();
    await _settle();
    expect(read().connection, SensorConnection.connected);
    expect(read().inUse!.name, 'TICKR 1A2B');
    expect(read().batteryPercent, 80);
    expect(service.connectCalls, ['AA:BB']);
  });

  test('at launch without Bluetooth permission it waits, unprompted', () async {
    store.stored = const [PairedSensor(id: 'AA:BB', name: 'TICKR 1A2B')];
    service.availability = BleAvailability.permissionDenied;
    container = makeContainer();
    await _settle();
    expect(read().connection, SensorConnection.disconnected);
    expect(service.connectCalls, isEmpty);
    expect(service.requestAvailabilityCalls, 0);
  });

  test('pair remembers the strap and connects', () async {
    container = makeContainer();
    await _settle();
    await notifier().add(_tickr);
    await _settle();
    expect(store.stored.single.id, 'AA:BB');
    expect(read().isConnected, isTrue);
  });

  test('readings update bpm, which goes stale after 5 s', () async {
    container = makeContainer();
    var now = DateTime.utc(2026, 12, 1, 8);
    notifier().now = () => now;
    await notifier().add(_tickr);
    await _settle();

    service.emitHeartRate(142);
    await _settle();
    expect(read().bpmAt(now), 142);
    expect(read().connectedReading!.skinContact, isTrue);

    now = now.add(const Duration(seconds: 5));
    expect(read().bpmAt(now), 142);
    now = now.add(const Duration(seconds: 1));
    expect(read().bpmAt(now), isNull);
  });

  test('a dropped connection clears the reading and reconnects', () async {
    container = makeContainer();
    await notifier().add(_tickr);
    await _settle();
    service.emitHeartRate(150);
    await _settle();

    service.connectSucceeds = false;
    service.dropConnection();
    await _settle();
    expect(read().isConnected, isFalse);
    expect(read().connectedReading, isNull);
    expect(read().bpmAt(DateTime.now()), isNull);

    // Retries until the strap is back.
    service.connectSucceeds = true;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await _settle();
    expect(read().isConnected, isTrue);
    expect(service.connectCalls.length, greaterThanOrEqualTo(3));
  });

  test('reconnectNow skips the backoff wait', () async {
    container = makeContainer();
    notifier().retryDelays = const [Duration(hours: 1)];
    service.connectSucceeds = false;
    await notifier().add(_tickr);
    await _settle();
    expect(read().connection, SensorConnection.disconnected);
    final attempts = service.connectCalls.length;

    service.connectSucceeds = true;
    notifier().reconnectNow();
    await _settle();
    expect(read().isConnected, isTrue);
    expect(service.connectCalls.length, attempts + 1);
  });

  test('forget disconnects, clears storage and stops reconnecting', () async {
    container = makeContainer();
    await notifier().add(_tickr);
    await _settle();

    await notifier().forget('AA:BB');
    await _settle();
    expect(read().connection, SensorConnection.none);
    expect(read().hasPaired, isFalse);
    expect(store.stored, isEmpty);
    expect(service.disconnectCalls, contains('AA:BB'));

    final attempts = service.connectCalls.length;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(service.connectCalls.length, attempts);
  });

  test('adding another strap keeps both and uses the new one, setting the '
      'old one aside', () async {
    container = makeContainer();
    await notifier().add(_tickr);
    await _settle();
    await notifier().add(
      const BleDeviceInfo(id: 'CC:DD', name: 'Polar H10'),
    );
    await _settle();
    expect(service.disconnectCalls, contains('AA:BB'));
    expect(read().inUse!.id, 'CC:DD');
    expect(read().isConnected, isTrue);
    expect(store.stored.map((s) => s.id), ['AA:BB', 'CC:DD']);
    expect(read().setAside, {'AA:BB'});
  });

  test('isPairedButNotConnected drives the start-of-activity hint', () async {
    container = makeContainer();
    await _settle();
    expect(read().isPairedButNotConnected, isFalse);
    service.connectSucceeds = false;
    notifier().retryDelays = const [Duration(hours: 1)];
    await notifier().add(_tickr);
    await _settle();
    expect(read().isPairedButNotConnected, isTrue);
  });

  test('a failed subscribe disconnects before retrying', () async {
    container = makeContainer();
    service.subscribeFails = true;
    await notifier().add(_tickr);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await _settle();
    expect(service.disconnectCalls, contains('AA:BB'));
    // The retry succeeded.
    expect(read().isConnected, isTrue);
    expect(service.connectCalls.length, 2);
  });

  test('a drop while subscribing is not reported as connected', () async {
    container = makeContainer();
    notifier().retryDelays = const [Duration(hours: 1)];
    service.dropDuringSubscribe = true;
    await notifier().add(_tickr);
    await _settle();
    expect(read().isConnected, isFalse);
    expect(read().connection, SensorConnection.disconnected);
    expect(service.disconnectCalls, contains('AA:BB'));

    // And it recovers on the next attempt.
    notifier().reconnectNow();
    await _settle();
    expect(read().isConnected, isTrue);
  });
}
