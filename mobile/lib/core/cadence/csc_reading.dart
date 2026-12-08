import '../speed/wheel_speed.dart';
import 'crank_cadence.dart';
import 'csc_measurement.dart';

/// A Cycling Speed and Cadence sensor's state after one notification: the
/// crank half (cadence, issue #266) and the wheel half (speed, issue #267).
/// Both the cadence and the speed sensor controllers keep these, so a combo
/// sensor paired as either feeds both features.
class CscReading {
  final CadenceReading crank;
  final WheelReading wheel;

  const CscReading({required this.crank, required this.wheel});

  bool get hasCrankData => crank.hasCrankData;

  bool get hasWheelData => wheel.hasWheelData;

  /// The pedalling cadence at [now] (see [CadenceReading.rpmAt]).
  int? rpmAt(DateTime now) => crank.rpmAt(now);
}

/// Decodes one connection's CSC Measurements into [CscReading]s. A new one
/// per connection: neither counter's baseline survives a drop.
class CscDecoder {
  final _crank = CrankCadence();
  final _wheel = WheelSpeed();

  CscReading add(CscMeasurement m, DateTime at) =>
      CscReading(crank: _crank.add(m, at), wheel: _wheel.add(m, at));

  /// [notifications] parsed and decoded, skipping malformed ones.
  static Stream<CscReading> decode(
    Stream<List<int>> notifications,
    DateTime Function() now,
  ) {
    final decoder = CscDecoder();
    return notifications
        .map(parseCscMeasurement)
        .where((m) => m != null)
        .map((m) => decoder.add(m!, now()));
  }
}
