import 'activity_mode.dart';
import 'motion_window.dart';

/// Below this shake (m/s², gravity removed) the phone isn't really moving
/// with the body: lying in a bag or at a standstill. Any rhythm found then
/// isn't a cadence.
const double minCadenceMotionRmsMps2 = 0.5;

/// A running footstrike shakes the phone this hard or more (m/s²); walking
/// stays well under it (a pocketed S23: ~6–13 running, ~1–3 walking).
const double runningImpactRmsMps2 = 4.0;

/// Nobody runs at under 120 steps a minute, so a running rhythm slower than
/// this is one leg's full stride (two steps), not a step.
const double minRunningStepHz = 2.0;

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
/// rhythm is usually each step, but a phone in a thigh pocket feels its own
/// leg's footstrike far harder than the other's, so while running the
/// strongest rhythm is the stride: one foot's steps already. That's told
/// apart by running's hard impacts ([runningImpactRmsMps2]) at a rhythm too
/// slow to be running steps ([minRunningStepHz]). Judged by the motion, not
/// the activity mode, so a walk break in a run is still read as steps.
///
/// Null for cycling ([phoneMeasuresCadence]), and when there's no
/// accelerometer, no clear rhythm, or too little shake to trust one, so the
/// fix is written without a cadence rather than with a guess.
int? gpxCadence(MotionFeatures? motion, ActivityMode mode) {
  if (!phoneMeasuresCadence(mode)) return null;
  final hz = motion?.cadenceHz;
  if (motion == null || hz == null) return null;
  if (motion.rmsMps2 < minCadenceMotionRmsMps2) return null;
  final isStride =
      motion.rmsMps2 >= runningImpactRmsMps2 && hz < minRunningStepHz;
  return (isStride ? hz * 60 : hz * 60 / 2).round();
}
