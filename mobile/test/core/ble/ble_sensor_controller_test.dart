import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/ble/ble_sensor_service.dart';
import 'package:simple_activity_tracker/core/ble/ble_sensor_controller.dart';
import 'package:simple_activity_tracker/core/ble/paired_sensor_store.dart';
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_controller.dart';

import '../../fakes/fake_ble_sensor_service.dart';

/// Lets the controller's unawaited async work (load, connect loops) settle.
Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

const _mine = PairedSensor(id: 'AA', name: 'Mine');
const _spare = PairedSensor(id: 'BB', name: 'Spare');

/// Several sensors of one kind (issue #266): pairing more than one, using
/// whichever connects and asking when two do. Exercised through the heart
/// rate controller; the cadence controller shares all of it.
void main() {
  late FakeBleSensorService service;
  late FakePairedSensorStore store;
  late ProviderContainer container;

  HeartRateState read() => container.read(heartRateControllerProvider);
  HeartRateController notifier() =>
      container.read(heartRateControllerProvider.notifier);

  Future<void> start({
    List<PairedSensor> paired = const [_mine, _spare],
    Duration forgetChoiceAfter = const Duration(hours: 1),
  }) async {
    store.stored = paired;
    container = ProviderContainer(
      overrides: [
        heartRateServiceProvider.overrideWithValue(service),
        pairedStrapStoreProvider.overrideWithValue(store),
      ],
    );
    addTearDown(container.dispose);
    notifier()
      ..retryDelays = const [Duration(milliseconds: 5)]
      ..forgetChoiceAfter = forgetChoiceAfter;
    await _settle();
  }

  setUp(() {
    service = FakeBleSensorService();
    store = FakePairedSensorStore();
  });

  test('of two paired, the only one in range is used: no question', () async {
    service.unreachable.add('BB');
    await start();
    expect(read().inUseId, 'AA');
    expect(read().needsChoice, isFalse);
    // Still trying the other.
    expect(service.connectCalls.where((id) => id == 'BB'), isNotEmpty);
  });

  test('two connecting: the first carries on while the user is asked, and '
      'the choice sets the other aside', () async {
    await start();
    expect(read().conflict, ['AA', 'BB']);
    expect(read().needsChoice, isTrue);
    expect(read().inUseId, 'AA');

    notifier().use('BB');
    await _settle();
    expect(read().inUseId, 'BB');
    expect(read().needsChoice, isFalse);
    expect(read().setAside, {'AA'});
    expect(service.disconnectCalls, contains('AA'));
    expect(service.connected, {'BB'});
  });

  test('a set-aside sensor is not reconnected', () async {
    await start();
    notifier().use('BB');
    await _settle();
    final attempts = service.connectCalls.where((id) => id == 'AA').length;
    notifier().reconnectNow();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await _settle();
    expect(service.connectCalls.where((id) => id == 'AA').length, attempts);
  });

  test('a second one connecting later is asked about, but the one in use '
      'keeps recording meanwhile', () async {
    service.unreachable.add('BB');
    await start();
    service.emitHeartRate(130, id: 'AA');
    await _settle();
    expect(read().bpmAt(DateTime.now()), 130);

    service.unreachable.clear();
    notifier().reconnectNow();
    await _settle();
    expect(read().needsChoice, isTrue);
    expect(read().inUseId, 'AA');
    expect(read().bpmAt(DateTime.now()), 130);
  });

  test('"decide later" stops asking about the same pair', () async {
    await start();
    notifier().dismissConflict();
    expect(read().needsChoice, isFalse);
    expect(read().conflict, ['AA', 'BB']);
  });

  test(
    '"decide later" lasts until one drops: reconnecting asks again',
    () async {
      await start();
      notifier().dismissConflict();
      service.unreachable.add('BB');
      service.dropConnection(id: 'BB');
      await _settle();
      expect(read().conflict, isEmpty);
      // Back in range: the 5 ms retry reconnects it.
      service.unreachable.clear();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await _settle();
      expect(read().conflict, ['AA', 'BB']);
      expect(read().needsChoice, isTrue);
    },
  );

  test('the choice is forgotten once nothing has been connected for a '
      'while, so the other bike\'s sensor is used next time', () async {
    await start(forgetChoiceAfter: const Duration(milliseconds: 40));
    notifier().use('AA');
    await _settle();
    expect(read().setAside, {'BB'});

    // Ride over: my sensor goes to sleep.
    service.unreachable.add('AA');
    service.dropConnection(id: 'AA');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await _settle();
    expect(read().setAside, isEmpty);
    expect(read().inUseId, 'BB');
    expect(read().needsChoice, isFalse);
  });

  test(
    'the choice is kept while the sensor in use is only briefly gone',
    () async {
      await start(forgetChoiceAfter: const Duration(hours: 1));
      notifier().use('AA');
      await _settle();
      service.dropConnection(id: 'AA');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await _settle();
      // Reconnected; the spare was never taken up.
      expect(read().inUseId, 'AA');
      expect(read().setAside, {'BB'});
    },
  );

  test('rename keeps the sensor and remembers the name', () async {
    await start(paired: const [_mine]);
    await notifier().rename('AA', '  Road bike  ');
    expect(read().sensorById('AA')!.name, 'Road bike');
    expect(store.stored.single.name, 'Road bike');
    await notifier().rename('AA', '   ');
    expect(read().sensorById('AA')!.name, 'Road bike');
  });

  test('forgetting the one in use leaves the other in use', () async {
    await start();
    notifier().use('AA');
    await _settle();
    await notifier().forget('AA');
    // The spare was set aside by the choice; forgetting its rival doesn't
    // bring it back until the choice is forgotten.
    expect(read().paired.map((s) => s.id), ['BB']);
    expect(read().inUseId, isNull);
    notifier().use('BB');
    await _settle();
    expect(read().inUseId, 'BB');
  });

  test('adding a sensor already paired just uses it', () async {
    await start();
    await notifier().add(const BleDeviceInfo(id: 'AA', name: 'TICKR'));
    await _settle();
    expect(read().paired, hasLength(2));
    expect(read().sensorById('AA')!.name, 'Mine');
    expect(read().inUseId, 'AA');
  });

  group('SecureStoragePairedSensorStore', () {
    late Map<String, String> data;
    const store = SecureStoragePairedSensorStore(
      key: 'hr_straps',
      legacyIdKey: 'hr_strap_id',
      legacyNameKey: 'hr_strap_name',
    );

    setUp(() {
      data = {};
      FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(
        data,
      );
    });

    test(
      'moves the one strap an older version remembered into the list',
      () async {
        data['hr_strap_id'] = 'AA:BB';
        data['hr_strap_name'] = 'TICKR 1A2B';
        final loaded = await store.load();
        expect(loaded.single.id, 'AA:BB');
        expect(loaded.single.name, 'TICKR 1A2B');
        expect(data.containsKey('hr_strap_id'), isFalse);
        expect(jsonDecode(data['hr_straps']!), [
          {'id': 'AA:BB', 'name': 'TICKR 1A2B'},
        ]);
      },
    );

    test('round-trips a list, skipping malformed entries', () async {
      await store.save(const [_mine, _spare]);
      expect((await store.load()).map((s) => s.name), ['Mine', 'Spare']);
      data['hr_straps'] = '[{"id": "AA", "name": "A"}, {"name": "no id"}, 3]';
      expect((await store.load()).map((s) => s.id), ['AA']);
      data['hr_straps'] = 'not json';
      expect(await store.load(), isEmpty);
    });

    test('nothing stored: an empty list', () async {
      expect(await store.load(), isEmpty);
    });
  });

  group('low battery', () {
    test('the last reading is remembered with the pairing, so a sensor too '
        'flat to connect is still flagged', () async {
      service.batteryPercent = 15;
      await start(paired: const [_mine]);
      expect(read().batteryPercent, 15);
      expect(store.stored.single.batteryPercent, 15);
      expect(read().lowBattery.map((s) => s.id), ['AA']);

      service.unreachable.add('AA');
      service.dropConnection(id: 'AA');
      await _settle();
      expect(read().isConnected, isFalse);
      expect(read().lowBattery.map((s) => s.id), ['AA']);
    });

    test('a new battery clears it', () async {
      await start(
        paired: const [
          PairedSensor(id: 'AA', name: 'Mine', batteryPercent: 10),
        ],
      );
      expect(read().lowBattery, isEmpty); // service reports 80
      expect(store.stored.single.batteryPercent, 80);
    });

    test('20% is low, 21% is not', () {
      expect(isLowBattery(20), isTrue);
      expect(isLowBattery(21), isFalse);
      expect(isLowBattery(null), isFalse);
    });
  });

  test('the store keeps the last battery reading', () async {
    final data = <String, String>{};
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(
      data,
    );
    const s = SecureStoragePairedSensorStore(key: 'k');
    await s.save(const [PairedSensor(id: 'AA', name: 'A', batteryPercent: 12)]);
    expect((await s.load()).single.batteryPercent, 12);
    data['k'] = '[{"id": "AA", "name": "A", "battery": 900}]';
    expect((await s.load()).single.batteryPercent, isNull);
  });
}
