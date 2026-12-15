import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/dto/split_config_dto.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan_tolerance.dart';

/// A run plan in the vectors' wire shape, read as the app reads one.
SplitConfigDto? _config(Object? plan) => plan == null
    ? null
    : SplitConfigDto.fromJson({
        'id': 'rp',
        'name': 'Run plan',
        'plan': plan,
        'created_at': '2026-12-14T00:00:00Z',
        'updated_at': '2026-12-14T00:00:00Z',
      });

void main() {
  final vectors = jsonDecode(
    File('../contract/training-plan-tolerance/vectors.json').readAsStringSync(),
  ) as Map<String, dynamic>;

  test('the tolerance is the shared one', () {
    expect(vectors['tolerance'], kTrainingPlanTolerance);
    expect(
      [for (final v in ToleranceVerdict.values) v.wireName]..sort(),
      (vectors['verdicts'] as List).cast<String>().toList()..sort(),
    );
  });

  for (final c in (vectors['cases'] as List).cast<Map<String, dynamic>>()) {
    test('vector: ${c['name']}', () {
      final result = checkTolerance(
        _config(c['plan'])?.plan,
        timerSeconds: (c['timer_seconds'] as num?)?.toDouble(),
        distanceMeters: (c['distance_meters'] as num?)?.toDouble(),
      );
      expect(result.verdict.wireName, c['verdict']);
      expect(result.planned, (c['planned'] as num?)?.toDouble());
      expect(result.actual, (c['actual'] as num?)?.toDouble());
      expect(result.unit?.wireName, c['unit']);
      final ratio = c['ratio'] as num?;
      if (ratio == null) {
        expect(result.ratio, isNull);
      } else {
        expect(result.ratio, closeTo(ratio, 1e-12));
      }
    });
  }

  group('describeTolerance, as the web says it', () {
    test('short', () {
      expect(
        describeTolerance(ToleranceVerdict.tooShort, 0.88),
        "didn't match the plan (12% short)",
      );
      expect(describeTolerance(ToleranceVerdict.tooShort, null), "didn't match the plan");
    });
    test('matched, and longer', () {
      expect(describeTolerance(ToleranceVerdict.inTolerance, 1.0), 'matched the plan');
      expect(describeTolerance(ToleranceVerdict.inTolerance, 0.97), 'matched the plan');
      expect(describeTolerance(ToleranceVerdict.inTolerance, 1.15), 'matched the plan (+15%)');
    });
    test('no check, and marked done', () {
      expect(describeTolerance(ToleranceVerdict.noCheck, null), 'no size to check');
      expect(describeTolerance(null, null), '');
    });
    test('halves round to even, like Python', () {
      expect(describeTolerance(ToleranceVerdict.inTolerance, 1.125), 'matched the plan (+12%)');
    });
  });

  test('an unknown verdict reads as none', () {
    expect(ToleranceVerdict.fromWire('way_too_long'), isNull);
  });
}
