import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/gpx_cadence.dart';

void main() {
  test('running and walking write one foot: half the steps per minute', () {
    // 2.87 steps a second = 172 spm, written as 86.
    const motion = (rmsMps2: 6.0, cadenceHz: 2.87);
    expect(gpxCadence(motion, ActivityMode.running), 86);
    expect(gpxCadence(motion, ActivityMode.walking), 86);
  });

  // Real fixes from a pocketed S23 run that ended in a walk (7 Dec 2026),
  // whose run cadence Strava put at ~150-160 spm: while running the
  // detector finds one leg's stride, while walking each step.
  test('a pocketed phone running: the rhythm is a stride, one foot already', () {
    expect(gpxCadence((rmsMps2: 8.4, cadenceHz: 1.25), ActivityMode.running), 75);
    expect(gpxCadence((rmsMps2: 5.7, cadenceHz: 1.18), ActivityMode.running), 71);
  });

  test('walking, even mid-run, is read as steps', () {
    expect(gpxCadence((rmsMps2: 1.2, cadenceHz: 1.83), ActivityMode.running), 55);
    expect(gpxCadence((rmsMps2: 3.2, cadenceHz: 2.03), ActivityMode.running), 61);
    expect(gpxCadence((rmsMps2: 1.4, cadenceHz: 1.81), ActivityMode.walking), 54);
  });

  test('cycling writes no cadence: the phone cannot measure pedal turns', () {
    expect(phoneMeasuresCadence(ActivityMode.cycling), isFalse);
    expect(
      gpxCadence((rmsMps2: 6.0, cadenceHz: 1.5), ActivityMode.cycling),
      isNull,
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
