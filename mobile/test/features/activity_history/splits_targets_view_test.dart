import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/features/activity_history/splits_targets_view.dart';

Map<String, dynamic> _split({
  required int index,
  double distanceM = 1000,
  double durationS = 300,
  double? avgSpeedMps = 3.33,
  double? targetSpeedMps,
  String? verdict,
}) => {
  'index': index,
  'distance_m': distanceM,
  'duration_seconds': durationS,
  'avg_speed_mps': avgSpeedMps,
  'target_speed_mps': targetSpeedMps,
  'verdict': verdict,
};

Future<void> _pump(WidgetTester tester, Map<String, dynamic> analysisResult) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: SplitsTargetsView(analysisResult: analysisResult)),
    ),
  );
}

void main() {
  testWidgets('renders nothing when there are no splits', (tester) async {
    await _pump(tester, {'splits': <Map<String, dynamic>>[]});

    expect(find.text('Splits'), findsNothing);
  });

  testWidgets('renders splits with no target column when none have a target', (tester) async {
    await _pump(tester, {
      'split_type': 'distance_km',
      'split_targets_as': null,
      'splits': [_split(index: 1), _split(index: 2)],
    });

    expect(find.text('Splits'), findsOneWidget);
    expect(find.text('#1'), findsOneWidget);
    expect(find.text('#2'), findsOneWidget);
    // No delta text ("on target" / an arrow) should appear without a target.
    expect(find.textContaining('on target'), findsNothing);
  });

  testWidgets('shows a delta for an on-target split', (tester) async {
    await _pump(tester, {
      'split_type': 'distance_km',
      'split_targets_as': 'speed',
      'splits': [
        _split(index: 1, avgSpeedMps: 3.33, targetSpeedMps: 3.33, verdict: 'on_target'),
      ],
    });

    expect(find.textContaining('on target'), findsOneWidget);
  });

  testWidgets('shows a slow-down delta for a too-fast split', (tester) async {
    await _pump(tester, {
      'split_type': 'distance_km',
      'split_targets_as': 'speed',
      'splits': [
        _split(index: 1, avgSpeedMps: 4.0, targetSpeedMps: 3.0, verdict: 'too_fast'),
      ],
    });

    expect(find.textContaining('fast'), findsOneWidget);
  });

  testWidgets('shows a speed-up delta for a too-slow split', (tester) async {
    await _pump(tester, {
      'split_type': 'distance_km',
      'split_targets_as': 'speed',
      'splits': [
        _split(index: 1, avgSpeedMps: 2.0, targetSpeedMps: 3.0, verdict: 'too_slow'),
      ],
    });

    expect(find.textContaining('slow'), findsOneWidget);
  });

  testWidgets('formats pace when split_targets_as is pace', (tester) async {
    await _pump(tester, {
      'split_type': 'distance_km',
      'split_targets_as': 'pace',
      'splits': [
        _split(index: 1, avgSpeedMps: 3.33, targetSpeedMps: 3.33, verdict: 'on_target'),
      ],
    });

    expect(find.textContaining('/km'), findsOneWidget);
  });

  testWidgets('formats miles when split_type is distance_mi', (tester) async {
    await _pump(tester, {
      'split_type': 'distance_mi',
      'split_targets_as': null,
      'splits': [_split(index: 1, distanceM: 1609.344)],
    });

    expect(find.textContaining('mi'), findsWidgets);
  });

  // docs/VERSIONING.md §3.3: a server that reshapes analysis.result must cost
  // a row, never the whole activity screen.
  testWidgets('skips malformed splits instead of crashing', (tester) async {
    await _pump(tester, {
      'split_type': 'distance_km',
      'splits': [
        _split(index: 1),
        {'index': 2, 'distance_m': 1000.0}, // no duration_seconds
        'not an object',
        {'index': 3.0, 'distance_m': 1000, 'duration_seconds': 280, 'avg_speed_mps': 'fast'},
      ],
    });

    expect(tester.takeException(), isNull);
    expect(find.text('#1'), findsOneWidget);
    expect(find.text('#2'), findsNothing);
    expect(find.text('#3'), findsOneWidget);
  });

  testWidgets('a wrongly typed splits field renders nothing, not an error', (tester) async {
    await _pump(tester, {'splits': 'oops', 'split_type': 7});

    expect(tester.takeException(), isNull);
    expect(find.text('Splits'), findsNothing);
  });

  testWidgets('judged on GAP (issue #271), the delta is from the split GAP', (tester) async {
    final gapSplit = _split(index: 1, avgSpeedMps: 3.0, targetSpeedMps: 3.33, verdict: 'on_target')
      ..['gap_speed_mps'] = 3.33;
    await _pump(tester, {
      'split_type': 'distance_km',
      'split_targets_as': 'speed',
      'split_targets_on_gap': true,
      'splits': [gapSplit],
    });

    expect(find.text('Targets judged on grade adjusted pace'), findsOneWidget);
    expect(find.textContaining('on target'), findsOneWidget);
  });

  testWidgets('without split_targets_on_gap, GAP is ignored', (tester) async {
    final gapSplit = _split(index: 1, avgSpeedMps: 3.0, targetSpeedMps: 3.33, verdict: 'too_slow')
      ..['gap_speed_mps'] = 3.33;
    await _pump(tester, {
      'split_type': 'distance_km',
      'split_targets_as': 'speed',
      'splits': [gapSplit],
    });

    expect(find.text('Targets judged on grade adjusted pace'), findsNothing);
    expect(find.textContaining('on target'), findsNothing);
  });

  group('heart rate targets (#301)', () {
    Map<String, dynamic> hrSplit(int index, Map<String, dynamic>? target, String? verdict,
            {double judged = 120, double inRange = 110}) =>
        {
          ..._split(index: index),
          'hr_target': target,
          'hr_verdict': verdict,
          'hr_seconds_judged': judged,
          'hr_seconds_in_range': inRange,
        };

    testWidgets('shows each target with the server verdict and share in range', (tester) async {
      await _pump(tester, {
        'split_type': 'distance_km',
        'splits': [
          hrSplit(1, {'min_bpm': 130, 'max_bpm': 150, 'zone': 2, 'zone_bound': 'in'}, 'on_target'),
          _split(index: 2),
          hrSplit(3, {'min_bpm': null, 'max_bpm': 161, 'zone': 4, 'zone_bound': 'at_most'},
              'too_high', inRange: 30),
          hrSplit(4, {'min_bpm': 120, 'max_bpm': null, 'zone': null, 'zone_bound': null},
              'too_low', inRange: 0),
        ],
      });

      expect(find.byKey(const Key('split-hr-target')), findsNWidgets(3));
      expect(find.text('HR Z2 (130–150) · on target · 92% in range'), findsOneWidget);
      expect(find.text('HR ≤ Z4 (161) · ▼ too high · 25% in range'), findsOneWidget);
      expect(find.text('HR ≥ 120 bpm · ▲ too low · 0% in range'), findsOneWidget);
    });

    testWidgets('no verdict reads as no data', (tester) async {
      await _pump(tester, {
        'splits': [
          hrSplit(1, {'min_bpm': 130, 'max_bpm': 148}, null, judged: 0, inRange: 0),
        ],
      });
      expect(find.text('HR 130–148 bpm · no data'), findsOneWidget);
    });

    testWidgets('a missing, malformed or unknown target is ignored', (tester) async {
      await _pump(tester, {
        'splits': [
          _split(index: 1),
          {..._split(index: 2), 'hr_target': 'Z2', 'hr_verdict': 'on_target'},
          {..._split(index: 3), 'hr_target': {'min_bpm': '130'}},
          {
            ..._split(index: 4),
            'hr_target': {'max_bpm': 150, 'zone': 9, 'zone_bound': 'someday'},
            'hr_verdict': 'sideways',
          },
        ],
      });
      // Only split 4 has usable bpm; its bad zone and verdict degrade.
      expect(find.byKey(const Key('split-hr-target')), findsOneWidget);
      expect(find.text('HR ≤ 150 bpm · no data'), findsOneWidget);
    });
  });
}
