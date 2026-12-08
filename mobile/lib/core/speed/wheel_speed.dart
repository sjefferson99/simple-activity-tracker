import '../cadence/csc_measurement.dart';

/// The default wheel circumference: a 700×25c road tyre (issue #267).
const defaultWheelCircumferenceMm = 2105;

/// The wheel circumferences the app accepts, in mm: a 12" kid's bike to a
/// 29" fat bike, with room either side.
const minWheelCircumferenceMm = 800;
const maxWheelCircumferenceMm = 3000;

/// With no new wheel revolution for this long (on the phone's clock), the
/// wheel has stopped and the speed is 0. At 2.1 m a turn, that's under
/// 2.5 km/h: walking the bike, not riding it.
const wheelStoppedAfter = Duration(seconds: 3);

/// A turn taking longer than this (by the sensor's own clock) spans a stop,
/// so it reads 0 rather than a misleadingly slow speed. Same floor as
/// [wheelStoppedAfter].
const _maxSecondsPerTurn = 3.0;

/// Above this many turns a second a rate is a glitch, not riding: about
/// 230 km/h on a 2.1 m wheel. Also the cap on how many turns can be counted
/// per second of phone time, which catches a sensor reset sending the
/// counter backwards (it wraps to a huge jump).
const _maxTurnsPerSecond = 30;

/// A speed sensor's state after one notification, kept by whichever sensor
/// controller decoded it (issue #267). Circumference-free: the phone applies
/// the paired sensor's wheel size ([speedMpsAt]).
class WheelReading {
  /// Whether the sensor sends wheel data at all. A cadence-only sensor never
  /// does.
  final bool hasWheelData;

  /// Wheel turns counted on this connection, starting at 0 when its first
  /// wheel data arrived. Never goes backwards and never wraps, unlike the
  /// sensor's own counter, and skips glitches.
  final int revolutions;

  /// Turns per second over the latest turns, or null before two wheel events
  /// have been seen. 0 after a stop until the next real rate.
  final double? turnsPerSecond;

  /// When (phone clock) a turn was last counted, or when wheel data was
  /// first seen on this connection.
  final DateTime? turnedAt;

  /// Which connection [revolutions] counts from: a new one starts again at
  /// 0, so counts from two links can't be subtracted.
  final int link;

  const WheelReading({
    required this.hasWheelData,
    required this.link,
    this.revolutions = 0,
    this.turnsPerSecond,
    this.turnedAt,
  });

  /// The speed at [now] in m/s for a wheel of [circumferenceMeters]: 0 once
  /// the wheel hasn't turned for [wheelStoppedAfter]. Null with no wheel
  /// data, or before the first rate on a wheel that's still turning.
  double? speedMpsAt(DateTime now, double circumferenceMeters) {
    final turned = turnedAt;
    if (!hasWheelData || turned == null) return null;
    if (now.difference(turned) > wheelStoppedAfter) return 0;
    final rate = turnsPerSecond;
    return rate == null ? null : rate * circumferenceMeters;
  }
}

/// Turns a stream of CSC Measurements into wheel turns and a turn rate
/// (issue #267): turns between two notifications over the time between their
/// wheel events (1/1024 s). The sensor's turn count is a uint32 and its event
/// time a uint16, both wrapping, so differences are taken modulo their size.
/// One instance per connection.
class WheelSpeed {
  static int _links = 0;

  /// Unique to this connection, for [WheelReading.link].
  final int link = ++_links;

  int? _revs;
  int? _eventTime;
  DateTime? _seenAt;
  int _total = 0;
  double? _rate;
  DateTime? _turnedAt;

  /// Folds in [m], received at [at] on the phone's clock.
  WheelReading add(CscMeasurement m, DateTime at) {
    final revs = m.wheelRevolutions;
    final eventTime = m.wheelEventTime;
    if (revs == null || eventTime == null) return _reading();

    final prevRevs = _revs;
    final prevTime = _eventTime;
    final prevSeen = _seenAt;
    if (prevRevs == null || prevTime == null || prevSeen == null) {
      // The first wheel data on this connection: a baseline, no rate yet.
      _turnedAt = at;
    } else {
      final turns = (revs - prevRevs) & 0xffffffff;
      final ticks = (eventTime - prevTime) & 0xffff;
      final phoneSeconds = at.difference(prevSeen).inMicroseconds / 1e6;
      // Notifications can arrive bunched, so allow at least a second.
      final maxTurns =
          _maxTurnsPerSecond * (phoneSeconds < 1 ? 1 : phoneSeconds);
      if (turns > 0 && turns <= maxTurns) {
        _total += turns;
        final previousTurn = _turnedAt;
        final wasStopped =
            previousTurn != null &&
            at.difference(previousTurn) > wheelStoppedAfter;
        if (ticks > 0) {
          final seconds = ticks / 1024;
          final rate = turns / seconds;
          if (wasStopped || seconds / turns > _maxSecondsPerTurn) {
            // Rolling again after a stop: the interval spans it.
            _rate = 0;
          } else if (rate <= _maxTurnsPerSecond) {
            _rate = rate;
          }
          // Else a glitch in the event time: the turns still count, the
          // last rate stands.
        }
        _turnedAt = at;
      }
      // turns == 0: the wheel hasn't turned since the last event (the
      // sensor repeats its last values). Too many turns for the time that
      // passed is a glitch (e.g. a sensor reset): not counted, and the new
      // count becomes the baseline below.
    }
    _revs = revs;
    _eventTime = eventTime;
    _seenAt = at;
    return _reading();
  }

  WheelReading _reading() => WheelReading(
    hasWheelData: _revs != null,
    link: link,
    revolutions: _total,
    turnsPerSecond: _rate,
    turnedAt: _turnedAt,
  );
}

/// A wheel size, as offered when setting one.
class WheelSizePreset {
  /// The rim size it's listed under, e.g. "700c / 29\"".
  final String rim;
  final String label;
  final int circumferenceMm;

  const WheelSizePreset(this.rim, this.label, this.circumferenceMm);
}

const _rim700 = '700c / 29"';
const _rim650b = '650b / 27.5"';
const _rim26 = '26"';

/// Common tyre sizes and their usual circumferences in mm, grouped by rim:
/// mostly the table bike computers ship with, the rest (700×50c, 650b×38,
/// 650b×47) worked out the same way from the rim and tyre width. A tyre's
/// real circumference varies with its make, width and pressure, so
/// measuring one roll-out is more accurate. 26" is not 650b: a smaller rim
/// (559 mm against 584 mm), about 4% less per turn. Circumferences are
/// unique, so a stored size names its preset.
const wheelSizePresets = [
  WheelSizePreset(_rim700, '700×18c', 2070),
  WheelSizePreset(_rim700, '700×20c', 2086),
  WheelSizePreset(_rim700, '700×23c', 2096),
  WheelSizePreset(_rim700, '700×25c', 2105),
  WheelSizePreset(_rim700, '700×28c', 2136),
  WheelSizePreset(_rim700, '700×30c', 2146),
  WheelSizePreset(_rim700, '700×32c', 2155),
  WheelSizePreset(_rim700, '700×35c', 2168),
  WheelSizePreset(_rim700, '700×38c', 2180),
  WheelSizePreset(_rim700, '700×40c', 2200),
  WheelSizePreset(_rim700, '700×42c', 2224),
  WheelSizePreset(_rim700, '700×45c', 2242),
  WheelSizePreset(_rim700, '700×47c', 2268),
  WheelSizePreset(_rim700, '700×50c', 2277),
  WheelSizePreset(_rim700, '29×2.1', 2288),
  WheelSizePreset(_rim700, '29×2.2', 2298),
  WheelSizePreset(_rim700, '29×2.3', 2326),
  WheelSizePreset(_rim650b, '650b×38', 2072),
  WheelSizePreset(_rim650b, '650b×47', 2130),
  WheelSizePreset(_rim650b, '27.5×2.1', 2148),
  WheelSizePreset(_rim650b, '27.5×2.25', 2182),
  WheelSizePreset(_rim26, '26×1.0', 1913),
  WheelSizePreset(_rim26, '26×1.25', 1953),
  WheelSizePreset(_rim26, '26×1.5', 2010),
  WheelSizePreset(_rim26, '26×1.75', 2023),
  WheelSizePreset(_rim26, '26×1.95', 2050),
  WheelSizePreset(_rim26, '26×2.1', 2068),
  WheelSizePreset(_rim26, '26×2.35', 2083),
];

/// The preset named for [mm], or null for a size of the user's own.
WheelSizePreset? wheelSizePresetFor(int mm) {
  for (final preset in wheelSizePresets) {
    if (preset.circumferenceMm == mm) return preset;
  }
  return null;
}

/// "2105 mm (700×25c)", or "2110 mm" for a size of the user's own.
String wheelSizeLabel(int mm) => switch (wheelSizePresetFor(mm)) {
  final preset? => '$mm mm (${preset.label})',
  null => '$mm mm',
};
