import 'csc_measurement.dart';

/// With no new crank revolution for this long (on the phone's clock), the
/// crank has stopped and the cadence is 0. A sensor notifies about once a
/// second whether or not the crank turned, and 20 rpm (one turn in 3 s) is
/// slower than anyone pedals.
const crankStoppedAfter = Duration(seconds: 3);

/// A turn taking longer than this (by the sensor's own clock) isn't a
/// pedalling rate: the interval spans a stop, so the first turn after it
/// reads 0 rather than a misleadingly slow rpm. Same 20 rpm floor as
/// [crankStoppedAfter].
const _maxSecondsPerTurn = 3.0;

/// Above this a rate is a glitch (e.g. a sensor reset sending the counter
/// backwards, which wraps to a huge jump), not pedalling. The server drops
/// cadences over 250 too.
const _maxPlausibleRpm = 250;

/// A cadence sensor's state after one notification, as kept by the cadence
/// sensor controller.
class CadenceReading {
  /// Whether the sensor sends crank data at all. A speed-only sensor paired
  /// as a cadence sensor never does, so it never gives a cadence.
  final bool hasCrankData;

  /// Rpm over the latest turns, or null before two crank events have been
  /// seen. 0 after a stop until the next real rate.
  final int? rpm;

  /// When (phone clock) the crank counter last moved, or when crank data was
  /// first seen on this connection. With no move for [crankStoppedAfter] the
  /// crank has stopped.
  final DateTime? turnedAt;

  /// The sensor's cumulative crank revolutions (wraps at 65536).
  final int? crankRevolutions;

  const CadenceReading({
    required this.hasCrankData,
    this.rpm,
    this.turnedAt,
    this.crankRevolutions,
  });

  /// The cadence at [now]: 0 once the crank hasn't turned for
  /// [crankStoppedAfter], else [rpm]. Null with no crank data, or before
  /// the first rate on a crank that's still turning.
  int? rpmAt(DateTime now) {
    final turned = turnedAt;
    if (!hasCrankData || turned == null) return null;
    if (now.difference(turned) > crankStoppedAfter) return 0;
    return rpm;
  }
}

/// Turns a stream of CSC Measurements into a pedalling cadence (issue #266):
/// revolutions between two notifications over the time between their crank
/// events. Both counters are uint16 and wrap, so differences are taken
/// modulo 65536. One instance per connection: a reconnect starts afresh.
class CrankCadence {
  int? _revs;
  int? _eventTime;
  int? _rpm;
  DateTime? _turnedAt;

  /// Folds in [m], received at [at] on the phone's clock.
  CadenceReading add(CscMeasurement m, DateTime at) {
    final revs = m.crankRevolutions;
    final eventTime = m.crankEventTime;
    if (revs == null || eventTime == null) {
      return CadenceReading(
        hasCrankData: _revs != null,
        rpm: _rpm,
        turnedAt: _turnedAt,
        crankRevolutions: _revs,
      );
    }

    final prevRevs = _revs;
    final prevTime = _eventTime;
    if (prevRevs == null || prevTime == null) {
      // The first crank data on this connection: a baseline, no rate yet.
      _turnedAt = at;
    } else {
      final turns = (revs - prevRevs) & 0xffff;
      final ticks = (eventTime - prevTime) & 0xffff;
      if (turns > 0 && ticks > 0) {
        final seconds = ticks / 1024;
        final previousTurn = _turnedAt;
        final wasStopped =
            previousTurn != null &&
            at.difference(previousTurn) > crankStoppedAfter;
        final rpm = (turns * 60 / seconds).round();
        if (wasStopped || seconds / turns > _maxSecondsPerTurn) {
          // Restarting after a stop: the interval spans it.
          _rpm = 0;
          _turnedAt = at;
        } else if (rpm <= _maxPlausibleRpm) {
          _rpm = rpm;
          _turnedAt = at;
        }
        // Else a glitch: keep the last rate, take the new counts as the
        // baseline below.
      }
      // turns == 0: the crank hasn't turned since the last event (the
      // sensor repeats its last values). turns > 0 with no time passing is
      // nonsense; either way only the baseline moves.
    }
    _revs = revs;
    _eventTime = eventTime;
    return CadenceReading(
      hasCrankData: true,
      rpm: _rpm,
      turnedAt: _turnedAt,
      crankRevolutions: revs,
    );
  }
}
