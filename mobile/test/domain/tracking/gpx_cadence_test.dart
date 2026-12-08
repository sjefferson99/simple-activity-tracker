import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/gpx_cadence.dart';

void main() {
  test('running and walking write one foot: half the steps per minute', () {
    // 2.87 steps a second = 172 spm, written as 86.
    const motion = (rmsMps2: 6.0, cadenceHz: 2.87);
    expect(gpxCadence(motion, ActivityMode.running, speedMps: 2.8), 86);
    expect(gpxCadence(motion, ActivityMode.walking, speedMps: 2.8), 86);
  });

  // The rest are real S23 fixes, checked against a Galaxy Watch's cadence
  // (one foot's steps a minute): a pocketed run ending in a walk (7 Dec
  // 2026), a pocketed run with walk breaks (5 Dec) and a handheld interval
  // run (8 Dec). The detector finds each step, or one leg's stride.
  test('a pocketed phone running: the rhythm is a stride, one foot already', () {
    expect(
      gpxCadence((rmsMps2: 8.4, cadenceHz: 1.25), ActivityMode.running),
      75,
    );
    expect(
      gpxCadence((rmsMps2: 5.7, cadenceHz: 1.18), ActivityMode.running),
      71,
    );
  });

  test('a rhythm too slow for any step is a stride, however gently shaken', () {
    // Handheld slow running (watch 72) and a pocketed walk (watch 62).
    expect(
      gpxCadence(
        (rmsMps2: 3.92, cadenceHz: 1.17),
        ActivityMode.running,
        speedMps: 1.56,
      ),
      70,
    );
    expect(
      gpxCadence(
        (rmsMps2: 2.65, cadenceHz: 1.03),
        ActivityMode.running,
        speedMps: 1.38,
      ),
      62,
    );
  });

  test('at running speed a rhythm under 2 Hz is a stride', () {
    // Handheld fast interval (watch 85).
    expect(
      gpxCadence(
        (rmsMps2: 5.48, cadenceHz: 1.41),
        ActivityMode.running,
        speedMps: 2.77,
      ),
      85,
    );
  });

  test('walking, even mid-run, is read as steps', () {
    expect(
      gpxCadence(
        (rmsMps2: 1.2, cadenceHz: 1.83),
        ActivityMode.running,
        speedMps: 1.4,
      ),
      55,
    );
    expect(
      gpxCadence(
        (rmsMps2: 3.2, cadenceHz: 2.03),
        ActivityMode.running,
        speedMps: 1.5,
      ),
      61,
    );
    expect(
      gpxCadence(
        (rmsMps2: 1.4, cadenceHz: 1.81),
        ActivityMode.walking,
        speedMps: 1.3,
      ),
      54,
    );
  });

  test('a pocketed walk shakes like a run but is still steps (by speed)', () {
    // Watch 59: shake alone would have doubled this to 119.
    expect(
      gpxCadence(
        (rmsMps2: 4.55, cadenceHz: 1.98),
        ActivityMode.running,
        speedMps: 1.49,
      ),
      59,
    );
  });

  test('no GPS speed: only a rhythm too slow for a step counts as a stride', () {
    expect(
      gpxCadence((rmsMps2: 6.0, cadenceHz: 1.8), ActivityMode.running),
      54,
    );
    expect(
      gpxCadence((rmsMps2: 6.0, cadenceHz: 1.3), ActivityMode.running),
      78,
    );
  });

  test('cycling writes no cadence: the phone cannot measure pedal turns', () {
    expect(phoneMeasuresCadence(ActivityMode.cycling), isFalse);
    expect(
      gpxCadence((rmsMps2: 6.0, cadenceHz: 1.5), ActivityMode.cycling),
      isNull,
    );
  });

  test('cycling writes the cadence sensor rpm instead (issue #266)', () {
    const motion = (rmsMps2: 6.0, cadenceHz: 1.5);
    expect(gpxCadence(motion, ActivityMode.cycling, crankRpm: 88), 88);
    expect(gpxCadence(null, ActivityMode.cycling, crankRpm: 0), 0);
    // On foot the sensor is ignored: the phone's own rhythm wins.
    expect(
      gpxCadence(motion, ActivityMode.running, speedMps: 1.4, crankRpm: 88),
      45,
    );
  });

  test('no accelerometer, no rhythm or too little shake: no cadence', () {
    expect(gpxCadence(null, ActivityMode.running), isNull);
    expect(
      gpxCadence((rmsMps2: 6.0, cadenceHz: null), ActivityMode.running),
      isNull,
    );
    expect(
      gpxCadence((rmsMps2: 0.49, cadenceHz: 3.0), ActivityMode.running),
      isNull,
    );
    expect(gpxCadence((rmsMps2: 0.5, cadenceHz: 3.0), ActivityMode.running), 90);
  });
}
