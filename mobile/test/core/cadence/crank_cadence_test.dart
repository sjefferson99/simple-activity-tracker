import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/cadence/crank_cadence.dart';
import 'package:simple_activity_tracker/core/cadence/csc_measurement.dart';

CscMeasurement _crank(int revs, int eventTime) =>
    CscMeasurement(crankRevolutions: revs, crankEventTime: eventTime);

void main() {
  final t0 = DateTime(2026, 12, 8, 9);
  DateTime at(double seconds) =>
      t0.add(Duration(milliseconds: (seconds * 1000).round()));

  test('the first reading is only a baseline: no rate yet', () {
    final cadence = CrankCadence();
    final r = cadence.add(_crank(100, 5000), t0);
    expect(r.hasCrankData, isTrue);
    expect(r.rpm, isNull);
    expect(r.rpmAt(t0), isNull);
    expect(r.crankRevolutions, 100);
  });

  test('turns over the time between crank events', () {
    final cadence = CrankCadence();
    cadence.add(_crank(100, 0), at(0));
    // 1.5 turns a second: 90 rpm.
    expect(cadence.add(_crank(103, 2048), at(2)).rpm, 90);
    // One turn in 0.75 s (768/1024): 80 rpm.
    expect(cadence.add(_crank(104, 2816), at(3)).rpm, 80);
  });

  test('both counters wrap at 65536', () {
    final cadence = CrankCadence();
    cadence.add(_crank(65535, 65000), at(0));
    // 2 turns (65535 -> 1) in 1024 ticks (65000 -> 488): 120 rpm.
    expect(cadence.add(_crank(1, 488), at(1)).rpm, 120);
  });

  test('a repeated event (no new turn) keeps the rate until the crank has '
      'been still for 3 s, then reads 0', () {
    final cadence = CrankCadence();
    cadence.add(_crank(0, 0), at(0));
    cadence.add(_crank(2, 1024), at(1));
    final r = cadence.add(_crank(2, 1024), at(2));
    expect(r.rpm, 120);
    expect(r.rpmAt(at(3.9)), 120);
    expect(r.rpmAt(at(4.1)), 0);
  });

  test('no notification at all for 3 s also reads 0', () {
    final cadence = CrankCadence();
    cadence.add(_crank(0, 0), at(0));
    final r = cadence.add(_crank(2, 1024), at(1));
    expect(r.rpmAt(at(10)), 0);
  });

  test('a still crank from the start reads 0 after 3 s', () {
    final cadence = CrankCadence();
    final r = cadence.add(_crank(7, 300), at(0));
    expect(r.rpmAt(at(1)), isNull);
    expect(r.rpmAt(at(3.5)), 0);
  });

  test('the first turn after a stop reads 0, not a slow rate spanning the '
      'stop; the next gives the real rate', () {
    final cadence = CrankCadence();
    cadence.add(_crank(0, 0), at(0));
    cadence.add(_crank(2, 1024), at(1));
    // Coasting 20 s, then one turn.
    final first = cadence.add(_crank(3, 1024 * 21), at(21));
    expect(first.rpm, 0);
    expect(first.rpmAt(at(21)), 0);
    final next = cadence.add(_crank(4, 1024 * 22), at(22));
    expect(next.rpm, 60);
  });

  test('a stop longer than the 64 s event clock still reads 0 on restart', () {
    final cadence = CrankCadence();
    cadence.add(_crank(0, 0), at(0));
    cadence.add(_crank(2, 1024), at(1));
    // 65 s later on the phone; the sensor's event clock has wrapped, so its
    // own interval looks like one second.
    final r = cadence.add(_crank(3, (1024 * 66) & 0xffff), at(66));
    expect(r.rpm, 0);
  });

  test('a sensor reset (counter going backwards) is ignored as a glitch', () {
    final cadence = CrankCadence();
    cadence.add(_crank(500, 0), at(0));
    cadence.add(_crank(502, 1024), at(1));
    // Reset to 0: wraps to a jump of ~65000 turns in a second.
    final glitch = cadence.add(_crank(0, 2048), at(2));
    expect(glitch.rpm, 120);
    // The new counts became the baseline.
    expect(cadence.add(_crank(2, 3072), at(3)).rpm, 120);
  });

  test('a speed-only sensor never gives a cadence', () {
    final cadence = CrankCadence();
    const wheel = CscMeasurement(wheelRevolutions: 10, wheelEventTime: 100);
    final r = cadence.add(wheel, t0);
    expect(r.hasCrankData, isFalse);
    expect(r.rpmAt(at(10)), isNull);
  });
}
