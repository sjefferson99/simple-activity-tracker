import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/tracking/heart_rate_zones.dart';

List<double> _pct(int maxHr) =>
    heartRateZoneFloorsBpm(HeartRateZoneScheme.defaults, maxHrBpm: maxHr)!;

/// Issues #245, #248. The shared fixture is the same one the server's
/// tests/test_hr_zone_settings.py checks, so the phone and the web put a
/// reading in the same zone.
void main() {
  group('matches the server (contract/hr-zones/)', () {
    final contract = jsonDecode(
      File('../contract/hr-zones/zones.json').readAsStringSync(),
    ) as Map<String, dynamic>;

    test('constants', () {
      expect(contract['default_floors'], kHeartRateZoneLowerPcts);
      expect(contract['max_hr_range'], [kMaxHeartRateMinBpm, kMaxHeartRateMaxBpm]);
      expect(contract['resting_hr_range'], [kRestingHeartRateMinBpm, kRestingHeartRateMaxBpm]);
      expect(contract['zone_floor_bpm_range'], [kZoneFloorMinBpm, kZoneFloorMaxBpm]);
    });

    for (final raw in contract['cases'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      final name =
          '${c['basis']} ${c['floors']} max ${c['max_hr_bpm']} resting ${c['resting_hr_bpm']}';
      test(name, () {
        final scheme = HeartRateZoneScheme(
          basis: HeartRateZoneBasis.fromWire(c['basis'] as String)!,
          floors: (c['floors'] as List<dynamic>).cast<int>(),
        );
        final floors = heartRateZoneFloorsBpm(
          scheme,
          maxHrBpm: c['max_hr_bpm'] as int?,
          restingHrBpm: c['resting_hr_bpm'] as int?,
        );
        if (c['floors_bpm'] == null) {
          expect(floors, isNull);
          return;
        }
        final expected = (c['floors_bpm'] as List<dynamic>).cast<num>();
        for (var i = 0; i < expected.length; i++) {
          expect(floors![i], closeTo(expected[i], 1e-6), reason: 'floor ${i + 1}');
        }
        expect(heartRateZones(floors!).map((z) => [z.minBpm, z.maxBpm]).toList(), c['zones']);
        for (final reading in c['readings'] as List<dynamic>) {
          final [bpm as num, zone as int] = reading as List<dynamic>;
          expect(heartRateZoneFor(bpm, floors), zone, reason: '$bpm bpm');
        }
      });
    }

    test('validation', () {
      for (final raw in contract['validation'] as List<dynamic>) {
        final v = raw as Map<String, dynamic>;
        final basis = HeartRateZoneBasis.fromWire(v['basis'] as String);
        final floors = v['floors'] as List<dynamic>;
        final whole = floors.whereType<int>().toList();
        final valid =
            basis != null &&
            whole.length == floors.length &&
            heartRateZoneSchemeError(basis, whole) == null;
        expect(valid, v['valid'], reason: '${v['basis']} $floors');
      }
    });
  });

  test('zones in whole bpm do not overlap', () {
    final zones = heartRateZones(_pct(190));
    expect(zones.map((z) => (z.minBpm, z.maxBpm)), [
      (95, 113),
      (114, 132),
      (133, 151),
      (152, 170),
      (171, null),
    ]);
    for (final zone in zones) {
      final top = zone.maxBpm ?? 200;
      for (var bpm = zone.minBpm; bpm <= top; bpm++) {
        expect(heartRateZoneFor(bpm, _pct(190)), zone.number, reason: '$bpm');
      }
    }
  });

  test('range text, including an empty zone', () {
    final zones = heartRateZones(_pct(190));
    expect(zones.first.rangeText, '95–113 bpm');
    expect(zones.last.rangeText, '171+ bpm');
    final squeezed = heartRateZoneFloorsBpm(
      const HeartRateZoneScheme(
        basis: HeartRateZoneBasis.percentHrReserve,
        floors: [1, 2, 3, 4, 5],
      ),
      maxHrBpm: 100,
      restingHrBpm: 99,
    )!;
    expect(heartRateZones(squeezed).first.rangeText, 'none');
  });

  test('reserve without a resting heart rate falls back to % of max', () {
    const scheme = HeartRateZoneScheme(
      basis: HeartRateZoneBasis.percentHrReserve,
      floors: kHeartRateZoneLowerPcts,
    );
    expect(effectiveHeartRateZoneBasis(scheme, null), HeartRateZoneBasis.percentMaxHr);
    expect(heartRateZoneFloorsBpm(scheme, maxHrBpm: 190), _pct(190));
    expect(effectiveHeartRateZoneBasis(scheme, 50), HeartRateZoneBasis.percentHrReserve);
  });

  group('converting floors between bases keeps the same bpm', () {
    const reserve = HeartRateZoneScheme(
      basis: HeartRateZoneBasis.percentHrReserve,
      floors: [50, 60, 70, 80, 90],
    );

    test('reserve to bpm and back', () {
      final bpm = convertHeartRateZoneFloors(
        reserve,
        HeartRateZoneBasis.bpm,
        maxHrBpm: 190,
        restingHrBpm: 50,
      );
      expect(bpm, [120, 134, 148, 162, 176]);
      final back = convertHeartRateZoneFloors(
        HeartRateZoneScheme(basis: HeartRateZoneBasis.bpm, floors: bpm!),
        HeartRateZoneBasis.percentHrReserve,
        maxHrBpm: 190,
        restingHrBpm: 50,
      );
      expect(back, reserve.floors);
    });

    test('% of max to bpm', () {
      expect(
        convertHeartRateZoneFloors(
          HeartRateZoneScheme.defaults,
          HeartRateZoneBasis.bpm,
          maxHrBpm: 200,
        ),
        [100, 120, 140, 160, 180],
      );
    });

    test('impossible without a max or resting heart rate', () {
      expect(
        convertHeartRateZoneFloors(
          HeartRateZoneScheme.defaults,
          HeartRateZoneBasis.bpm,
          maxHrBpm: null,
        ),
        isNull,
      );
      expect(
        convertHeartRateZoneFloors(
          HeartRateZoneScheme.defaults,
          HeartRateZoneBasis.percentHrReserve,
          maxHrBpm: 190,
        ),
        isNull,
      );
    });
  });

  test('schemes compare by value', () {
    expect(
      const HeartRateZoneScheme(
        basis: HeartRateZoneBasis.percentMaxHr,
        floors: [50, 60, 70, 80, 90],
      ).isDefault,
      isTrue,
    );
    expect(
      const HeartRateZoneScheme(
        basis: HeartRateZoneBasis.bpm,
        floors: [50, 60, 70, 80, 90],
      ).isDefault,
      isFalse,
    );
  });

  test('valid max and resting heart rate ranges match the server', () {
    expect(isValidMaxHeartRate(99), isFalse);
    expect(isValidMaxHeartRate(100), isTrue);
    expect(isValidMaxHeartRate(240), isTrue);
    expect(isValidMaxHeartRate(241), isFalse);
    expect(isValidRestingHeartRate(29), isFalse);
    expect(isValidRestingHeartRate(30), isTrue);
    expect(isValidRestingHeartRate(99), isTrue);
    expect(isValidRestingHeartRate(100), isFalse);
  });
}
