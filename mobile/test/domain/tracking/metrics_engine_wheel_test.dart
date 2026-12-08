import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/models/track_point.dart';
import 'package:simple_activity_tracker/domain/models/wheel_sample.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/metrics_engine.dart';

// A wheel speed sensor on a ride (issue #267): the wheel gives distance
// while it reports, GPS covers whatever it doesn't.

final _t0 = DateTime(2026, 12, 8, 9);

DateTime _at(double seconds) =>
    _t0.add(Duration(milliseconds: (seconds * 1000).round()));

/// A 2 m wheel turning 4 times a second: 8 m/s.
WheelSample _wheel(double t, {int? revolutions, int link = 1}) => WheelSample(
  at: _at(t),
  link: link,
  revolutions: revolutions ?? (t * 4).round(),
  circumferenceMeters: 2,
  speedMps: 8,
);

/// A GPS fix [meters] along the equator, arriving at its own timestamp. No
/// chip speed, so the position-based stationary fallback applies.
TrackPoint _fix(double t, double meters) => TrackPoint(
  latitude: 0,
  longitude: meters / 111195,
  timestamp: _at(t),
  accuracyMeters: 5,
);

MetricsEngine _ride() => MetricsEngine(mode: ActivityMode.cycling);

void main() {
  test('the wheel alone gives distance, moving time and max speed', () {
    final engine = _ride();
    for (var t = 0; t <= 10; t++) {
      engine.addWheel(_wheel(t.toDouble()));
    }
    final m = engine.metrics;
    expect(m.distanceMeters, closeTo(80, 1e-9));
    expect(m.elapsed, const Duration(seconds: 10));
    expect(m.avgSpeedMps, closeTo(8, 1e-9));
    expect(m.maxSpeedMps, 8);
    expect(engine.wheelDistanceMeters, closeTo(80, 1e-9));
  });

  test('the first reading only starts the count', () {
    final engine = _ride();
    engine.addWheel(_wheel(0, revolutions: 5000));
    expect(engine.metrics.distanceMeters, 0);
    engine.addWheel(_wheel(1, revolutions: 5004));
    expect(engine.metrics.distanceMeters, closeTo(8, 1e-9));
  });

  test('feeding the same reading twice counts it once', () {
    final engine = _ride();
    engine.addWheel(_wheel(0));
    engine.addWheel(_wheel(1));
    engine.addWheel(_wheel(1));
    expect(engine.metrics.distanceMeters, closeTo(8, 1e-9));
  });

  test('while the wheel reports, GPS distance is not credited as well', () {
    final engine = _ride();
    // GPS says 10 m/s, the wheel 8 m/s: the wheel wins.
    for (var t = 0; t <= 10; t++) {
      engine.addWheel(_wheel(t.toDouble()));
      engine.addPoint(_fix(t + 0.5, 10 * (t + 0.5)));
    }
    expect(engine.metrics.distanceMeters, closeTo(80, 0.01));
  });

  test('when the sensor drops out, GPS takes over from its last reading', () {
    final engine = _ride();
    for (var t = 0; t <= 30; t++) {
      if (t <= 10) engine.addWheel(_wheel(t.toDouble()));
      engine.addPoint(_fix(t + 0.5, 10 * (t + 0.5)));
    }
    // Wheel 0-10 s (80 m), then GPS from 10 s to the last fix at 30.5 s,
    // including the 5 s it waited to be sure the wheel had gone.
    expect(engine.metrics.distanceMeters, closeTo(80 + 205, 0.01));
    expect(engine.wheelDistanceMeters, closeTo(80, 1e-9));
  });

  test('a wheel back after GPS took over starts counting again, without '
      'crediting the stretch GPS already did', () {
    final engine = _ride();
    for (var t = 0; t <= 30; t++) {
      // Silent from 5 to 20 s, though still turning: its count jumps.
      if (t <= 5 || t >= 20) engine.addWheel(_wheel(t.toDouble()));
      engine.addPoint(_fix(t + 0.5, 10 * (t + 0.5)));
    }
    // Wheel 0-5 s (40 m), GPS 5-20 s (150 m), wheel 20-30 s (80 m).
    expect(engine.metrics.distanceMeters, closeTo(270, 0.01));
    expect(engine.wheelDistanceMeters, closeTo(120, 1e-9));
  });

  test('a new connection starts the count again', () {
    final engine = _ride();
    for (var t = 0; t <= 3; t++) {
      engine.addWheel(_wheel(t.toDouble()));
    }
    for (var t = 4; t <= 6; t++) {
      engine.addWheel(_wheel(t.toDouble(), revolutions: (t - 4) * 4, link: 2));
    }
    expect(engine.metrics.distanceMeters, closeTo(24 + 16, 1e-9));
  });

  test('an impossible jump in the count is not credited', () {
    final engine = _ride();
    engine.addWheel(_wheel(0, revolutions: 0));
    engine.addWheel(_wheel(1, revolutions: 4));
    // 2000 m in a second.
    engine.addWheel(_wheel(2, revolutions: 1004));
    engine.addWheel(_wheel(3, revolutions: 1008));
    expect(engine.metrics.distanceMeters, closeTo(16, 1e-9));
  });

  test('a still wheel credits no distance or moving time, and keeps GPS '
      'drift out', () {
    final engine = _ride();
    for (var t = 0; t <= 10; t++) {
      engine.addWheel(_wheel(t.toDouble(), revolutions: 0));
      // GPS wandering 3 m a fix while stopped.
      engine.addPoint(_fix(t + 0.5, t.isEven ? 0 : 3));
    }
    expect(engine.metrics.distanceMeters, 0);
    expect(engine.metrics.elapsed, Duration.zero);
  });

  test('a pause starts the count again', () {
    final engine = _ride();
    engine.addWheel(_wheel(0));
    engine.addWheel(_wheel(1));
    engine.addWheel(_wheel(2));
    engine.resetSegmentAnchor();
    // Turned 32 more times while paused (wheeling the bike): not counted.
    engine.addWheel(_wheel(10));
    engine.addWheel(_wheel(11));
    expect(engine.metrics.distanceMeters, closeTo(24, 1e-9));
  });

  test('GPS held for a wheel that went quiet is credited on the next tick', () {
    final engine = _ride();
    for (var t = 0; t <= 2; t++) {
      engine.addWheel(_wheel(t.toDouble()));
      engine.addPoint(_fix(t + 0.5, 10 * (t + 0.5)));
    }
    engine.addPoint(_fix(3.5, 35));
    expect(engine.metrics.distanceMeters, closeTo(16, 0.01));
    // 2-2.5 s and 2.5-3.5 s were held for the wheel.
    engine.advanceTo(_at(10));
    expect(engine.metrics.distanceMeters, closeTo(16 + 15, 0.01));
  });

  test('fixes are judged by when they arrived, on the wheel\'s clock', () {
    final engine = _ride();
    // The GPS clock runs 30 s behind the phone's: by fix timestamps alone
    // the wheel would look silent.
    for (var t = 0; t <= 10; t++) {
      engine.addWheel(_wheel(t.toDouble()));
      final fix = _fix(t - 30 + 0.5, 10 * (t + 0.5));
      engine.addPoint(fix, receivedAt: _at(t + 0.5));
    }
    expect(engine.metrics.distanceMeters, closeTo(80, 0.01));
  });

  test('readings under a millisecond apart still give a finite average', () {
    final engine = _ride();
    engine.addWheel(_wheel(0, revolutions: 0));
    engine.addWheel(
      WheelSample(
        at: _at(0).add(const Duration(microseconds: 300)),
        link: 1,
        revolutions: 1,
        circumferenceMeters: 2,
      ),
    );
    expect(engine.metrics.distanceMeters, 2);
    expect(engine.metrics.avgSpeedMps!.isFinite, isTrue);
  });
}
