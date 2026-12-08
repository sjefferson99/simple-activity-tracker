import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/ble/paired_sensor_store.dart';

void main() {
  test('a wheel size round-trips with the pairing, and survives a rename and '
      'a battery reading (issue #267)', () {
    const sensor = PairedSensor(
      id: 'SP:EE',
      name: 'RPM Speed',
      wheelCircumferenceMm: 2136,
    );
    final back = PairedSensor.fromJson(sensor.toJson())!;
    expect(back.wheelCircumferenceMm, 2136);
    expect(back.renamed('Road bike').wheelCircumferenceMm, 2136);
    expect(back.withBattery(50).wheelCircumferenceMm, 2136);
  });

  test('a pairing stored before wheel sizes existed has none', () {
    final sensor = PairedSensor.fromJson({'id': 'CC:DD', 'name': 'Cadence'})!;
    expect(sensor.wheelCircumferenceMm, isNull);
    expect(sensor.toJson().containsKey('wheel_mm'), isFalse);
  });

  test('a nonsense stored wheel size is ignored', () {
    final sensor = PairedSensor.fromJson({
      'id': 'CC:DD',
      'name': 'Cadence',
      'wheel_mm': 'big',
    })!;
    expect(sensor.wheelCircumferenceMm, isNull);
  });
}
