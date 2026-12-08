import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/ble/ble_sensor_controller.dart';
import 'package:simple_activity_tracker/core/ble/paired_sensor_store.dart';
import 'package:simple_activity_tracker/core/cadence/crank_cadence.dart';
import 'package:simple_activity_tracker/core/cadence/csc_reading.dart';
import 'package:simple_activity_tracker/core/speed/speed_sensor_controller.dart';
import 'package:simple_activity_tracker/core/speed/wheel_speed.dart';

final _now = DateTime(2026, 12, 8, 9);

/// One kind's state with [reading] from its only sensor, in use.
BleSensorState<CscReading> _using(CscReading reading, {int? wheelMm}) =>
    BleSensorState<CscReading>(
      paired: [
        PairedSensor(id: 'S', name: 'Sensor', wheelCircumferenceMm: wheelMm),
      ],
      links: {
        'S': SensorLinkState<CscReading>(
          connection: SensorConnection.connected,
          latest: reading,
          latestAt: _now,
        ),
      },
      inUseId: 'S',
    );

const _none = BleSensorState<CscReading>();

CscReading _reading({int? wheelTurns, int? rpm}) => CscReading(
  crank: CadenceReading(
    hasCrankData: rpm != null,
    rpm: rpm,
    turnedAt: rpm == null ? null : _now,
  ),
  wheel: WheelReading(
    hasWheelData: wheelTurns != null,
    link: 1,
    revolutions: wheelTurns ?? 0,
    turnsPerSecond: wheelTurns == null ? null : 4,
    turnedAt: wheelTurns == null ? null : _now,
  ),
);

void main() {
  group('wheelSourceOf', () {
    test('the speed sensor in use, with its own wheel size', () {
      final source = wheelSourceOf(
        _using(_reading(wheelTurns: 10), wheelMm: 2224),
        _none,
      )!;
      expect(source.circumferenceMeters, 2.224);
      expect(source.speedMpsAt(_now), closeTo(4 * 2.224, 1e-9));
    });

    test('else a combo sensor paired as the cadence sensor', () {
      final source = wheelSourceOf(
        _none,
        _using(_reading(wheelTurns: 10, rpm: 90)),
      );
      expect(source, isNotNull);
    });

    test('not a wheel that has never turned on this connection (a combo '
        'sensor with no wheel magnet), so GPS keeps the distance', () {
      expect(
        wheelSourceOf(_none, _using(_reading(wheelTurns: 0, rpm: 90))),
        isNull,
      );
      expect(wheelSourceOf(_using(_reading(wheelTurns: 0)), _none), isNull);
    });

    test('not a cadence-only sensor', () {
      expect(wheelSourceOf(_none, _using(_reading(rpm: 90))), isNull);
    });
  });

  group('crankCadenceOf', () {
    test('the cadence sensor in use', () {
      expect(crankCadenceOf(_using(_reading(rpm: 90)), _none, _now)!.rpm, 90);
    });

    test('else a combo sensor paired as the speed sensor', () {
      expect(
        crankCadenceOf(
          _none,
          _using(_reading(wheelTurns: 4, rpm: 85)),
          _now,
        )!.rpm,
        85,
      );
    });

    test('a speed-only sensor paired as the cadence sensor defers to a '
        'combo speed sensor', () {
      expect(
        crankCadenceOf(
          _using(_reading(wheelTurns: 4)),
          _using(_reading(wheelTurns: 4, rpm: 85)),
          _now,
        )!.rpm,
        85,
      );
    });

    test('nothing with no crank data anywhere', () {
      expect(
        crankCadenceOf(_none, _using(_reading(wheelTurns: 4)), _now),
        isNull,
      );
    });
  });
}
