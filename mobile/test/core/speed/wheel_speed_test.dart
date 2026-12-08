import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/cadence/csc_measurement.dart';
import 'package:simple_activity_tracker/core/cadence/csc_reading.dart';
import 'package:simple_activity_tracker/core/speed/wheel_speed.dart';

CscMeasurement _wheel(int revs, int eventTime) =>
    CscMeasurement(wheelRevolutions: revs, wheelEventTime: eventTime);

void main() {
  final t0 = DateTime(2026, 12, 8, 9);
  DateTime at(double seconds) =>
      t0.add(Duration(milliseconds: (seconds * 1000).round()));
  const circumference = 2.105;

  test('the first reading is only a baseline: no turns, no rate', () {
    final wheel = WheelSpeed();
    final r = wheel.add(_wheel(5000, 100), t0);
    expect(r.hasWheelData, isTrue);
    expect(r.revolutions, 0);
    expect(r.turnsPerSecond, isNull);
    expect(r.speedMpsAt(t0, circumference), isNull);
  });

  test('turns over the time between wheel events, times the circumference', () {
    final wheel = WheelSpeed();
    wheel.add(_wheel(100, 0), at(0));
    // 4 turns in 1 s on a 2.105 m wheel: 8.42 m/s.
    final r = wheel.add(_wheel(104, 1024), at(1));
    expect(r.revolutions, 4);
    expect(r.turnsPerSecond, 4);
    expect(r.speedMpsAt(at(1), circumference), closeTo(8.42, 1e-9));
    // 3 more in 0.75 s: 4 a second still, 7 counted in all.
    final r2 = wheel.add(_wheel(107, 1024 + 768), at(2));
    expect(r2.revolutions, 7);
    expect(r2.turnsPerSecond, 4);
  });

  test('the turn count wraps at 2^32 and the event time at 65536', () {
    final wheel = WheelSpeed();
    wheel.add(_wheel(0xffffffff, 65000), at(0));
    // 2 turns (0xffffffff -> 1) in 1024 ticks (65000 -> 488).
    final r = wheel.add(_wheel(1, 488), at(1));
    expect(r.revolutions, 2);
    expect(r.turnsPerSecond, 2);
  });

  test('a still wheel keeps its rate for 3 s, then reads 0', () {
    final wheel = WheelSpeed();
    wheel.add(_wheel(0, 0), at(0));
    wheel.add(_wheel(4, 1024), at(1));
    final r = wheel.add(_wheel(4, 1024), at(2));
    expect(r.speedMpsAt(at(3.9), circumference), closeTo(8.42, 1e-9));
    expect(r.speedMpsAt(at(4.1), circumference), 0);
    expect(r.revolutions, 4);
  });

  test('rolling again after a stop reads 0 first, but the turns count', () {
    final wheel = WheelSpeed();
    wheel.add(_wheel(0, 0), at(0));
    wheel.add(_wheel(4, 1024), at(1));
    // 10 s later, one turn: the event interval spans the stop.
    final r = wheel.add(_wheel(5, 11 * 1024), at(11));
    expect(r.turnsPerSecond, 0);
    expect(r.revolutions, 5);
    final r2 = wheel.add(_wheel(8, 12 * 1024), at(12));
    expect(r2.turnsPerSecond, 3);
  });

  test('a counter jump too big for the time passed (a sensor reset) is not '
      'counted, and the count carries on from the new value', () {
    final wheel = WheelSpeed();
    wheel.add(_wheel(1000, 0), at(0));
    wheel.add(_wheel(1004, 1024), at(1));
    // Reset to 0: wraps to ~4 billion turns.
    final glitch = wheel.add(_wheel(0, 2048), at(2));
    expect(glitch.revolutions, 4);
    expect(glitch.turnsPerSecond, 4);
    final r = wheel.add(_wheel(4, 3072), at(3));
    expect(r.revolutions, 8);
  });

  test('a sensor with no wheel data never gives a speed', () {
    final wheel = WheelSpeed();
    const crankOnly = CscMeasurement(crankRevolutions: 1, crankEventTime: 1);
    final r = wheel.add(crankOnly, t0);
    expect(r.hasWheelData, isFalse);
    expect(r.speedMpsAt(t0, circumference), isNull);
  });

  test('each connection has its own link id', () {
    expect(WheelSpeed().link, isNot(WheelSpeed().link));
  });

  test('a combo sensor decodes into both halves', () {
    final decoder = CscDecoder();
    decoder.add(
      const CscMeasurement(
        wheelRevolutions: 0,
        wheelEventTime: 0,
        crankRevolutions: 0,
        crankEventTime: 0,
      ),
      at(0),
    );
    final r = decoder.add(
      const CscMeasurement(
        wheelRevolutions: 3,
        wheelEventTime: 1024,
        crankRevolutions: 1,
        crankEventTime: 768,
      ),
      at(1),
    );
    expect(r.hasWheelData, isTrue);
    expect(r.hasCrankData, isTrue);
    expect(r.wheel.revolutions, 3);
    expect(r.rpmAt(at(1)), 80);
  });

  test('every preset circumference is unique, so a size names one preset', () {
    final sizes = [for (final p in wheelSizePresets) p.circumferenceMm];
    expect(sizes.toSet(), hasLength(sizes.length));
    expect(wheelSizeLabel(2224), '2224 mm (700×42c)');
  });

  test('wheel size labels name a common size', () {
    expect(wheelSizeLabel(2105), '2105 mm (700×25c)');
    expect(wheelSizeLabel(2111), '2111 mm');
  });
}
