import 'activity_mode.dart';
import 'motion_window.dart';

/// Below this shake (m/s², gravity removed) the phone isn't really moving
/// with the body: lying in a bag or at a standstill. Any rhythm found then
/// isn't a cadence.
const double minCadenceMotionRmsMps2 = 0.5;

/// A rhythm slower than this (84 steps a minute) is never a step when moving
/// on foot, so it's one leg's full stride (two steps), however the phone is
/// carried.
const double minStepHz = 1.4;

/// Nobody runs at under 120 steps a minute, so a running rhythm slower than
/// this is one leg's stride, not a step.
const double minRunningStepHz = 2.0;

/// GPS speed (m/s, 7.2 km/h) at or above which the user is running, not
/// walking. Speed, not shake, tells the two apart: a pocketed phone walking
/// shakes as hard (~5 m/s²) as a handheld one running.
const double runningSpeedMps = 2.0;

/// Whether the phone's own accelerometer can give a cadence in [mode]. On
/// foot each step jolts the whole body, phone included. On a bike a pocketed
/// or mounted phone can't tell a pedal turn from each leg's stroke or road
/// buzz, so cycling cadence needs a crank or shoe sensor instead.
bool phoneMeasuresCadence(ActivityMode mode) => switch (mode) {
  ActivityMode.running || ActivityMode.walking => true,
  ActivityMode.cycling => false,
};

/// The cadence to write as the standard Garmin `gpxtpx:cad` (issue #253), in
/// Garmin's and Strava's unit for running and walking: one foot's steps per
/// minute (half the step rate), which Strava doubles to show steps per minute.
///
/// [motion] is the accelerometer around the fix ([MotionWindow.at]). Its
/// rhythm is usually each step, but a phone in a thigh pocket (and sometimes
/// one in the hand) feels its own leg's footstrike harder than the other's,
/// so the strongest rhythm can be the stride: one foot's steps already.
/// That's a rhythm too slow to be any step ([minStepHz]), or one too slow to
/// be a running step ([minRunningStepHz]) at running speed
/// ([runningSpeedMps], from the fix's [speedMps]). Judged by the fix, not the
/// activity mode, so a walk break in a run is still read as steps.
///
/// Cycling takes [crankRpm] from a Bluetooth cadence sensor instead (issue
/// #266): pedal revolutions per minute, 0 while coasting, null with no
/// sensor connected. The phone's own rhythm is never used on a bike
/// ([phoneMeasuresCadence]).
///
/// Null when there's no accelerometer, no clear rhythm, or too little shake
/// to trust one, so the fix is written without a cadence rather than with a
/// guess.
int? gpxCadence(
  MotionFeatures? motion,
  ActivityMode mode, {
  double? speedMps,
  int? crankRpm,
}) {
  if (!phoneMeasuresCadence(mode)) return crankRpm;
  final hz = motion?.cadenceHz;
  if (motion == null || hz == null) return null;
  if (motion.rmsMps2 < minCadenceMotionRmsMps2) return null;
  final running = speedMps != null && speedMps >= runningSpeedMps;
  final isStride = hz < minStepHz || (running && hz < minRunningStepHz);
  return (isStride ? hz * 60 : hz * 60 / 2).round();
}
