import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/tracking/grade_adjusted_pace.dart';

/// Feeds [tracker] a steady track: one fix per [stepM] metres up to
/// [toM], at the height [heightAt] gives for each distance.
void _walk(
  LiveGapTracker tracker, {
  required double fromM,
  required double toM,
  double stepM = 3,
  required double Function(double d) heightAt,
}) {
  for (var d = fromM; d <= toM + 1e-9; d += stepM) {
    tracker.add(d, heightAt(d));
  }
}

void main() {
  group('cost factor', () {
    test('matches the server (contract/gap/)', () {
      // server/tests/test_gap.py checks the same file against its model,
      // so the live tile and the analysis use one model (issue #271).
      final contract =
          jsonDecode(File('../contract/gap/cost-factor.json').readAsStringSync())
              as Map<String, dynamic>;
      expect(contract['gradient_window_m'], gapGradientWindowMeters);
      expect(contract['min_gradient_span_m'], gapMinGradientSpanMeters);
      expect(contract['max_gradient'], gapMaxGradient);
      expect(contract['min_cost_factor'], gapMinCostFactor);
      for (final pair in contract['factors'] as List<dynamic>) {
        final [gradient, factor] = pair as List<dynamic>;
        expect(
          gapCostFactor((gradient as num).toDouble()),
          closeTo((factor as num).toDouble(), 1e-12),
          reason: 'gradient $gradient',
        );
      }
    });

    test('flat ground is 1, climbs cost more, descents earn the floor', () {
      expect(gapCostFactor(0), 1);
      expect(gapCostFactor(0.05), greaterThan(1.2));
      expect(gapCostFactor(-0.1), gapMinCostFactor);
    });
  });

  test('pressure altitude: ~8.4 m per hPa near sea level', () {
    final drop = pressureAltitudeMeters(1012.25) - pressureAltitudeMeters(1013.25);
    expect(drop, closeTo(8.4, 0.2));
    expect(pressureAltitudeMeters(1013.25), closeTo(0, 1e-9));
  });

  group('LiveGapTracker', () {
    test('no barometer: no GAP at all', () {
      final tracker = LiveGapTracker();
      for (var d = 0.0; d < 200; d += 3) {
        tracker.add(d, null);
      }
      expect(tracker.hasAltitude, isFalse);
      expect(
        tracker.snapshot(
          distanceMeters: 200,
          splitStartDistanceMeters: 0,
          currentSplitElapsed: const Duration(seconds: 60),
          movingElapsed: const Duration(seconds: 60),
        ),
        isNull,
      );
    });

    test('no gradient until the window spans 20 m, then the slope', () {
      final tracker = LiveGapTracker();
      _walk(tracker, fromM: 0, toM: 18, heightAt: (d) => d * 0.05);
      expect(tracker.gradient, isNull);
      _walk(tracker, fromM: 21, toM: 60, heightAt: (d) => d * 0.05);
      expect(tracker.gradient, closeTo(0.05, 1e-9));
    });

    test('only the last 40 m count', () {
      final tracker = LiveGapTracker();
      // Steep, then flat for more than the window.
      _walk(tracker, fromM: 0, toM: 100, heightAt: (d) => d * 0.1);
      _walk(tracker, fromM: 103, toM: 160, heightAt: (_) => 10);
      expect(tracker.gradient, closeTo(0, 1e-9));
    });

    test('standing still updates the height, not the slope\'s points', () {
      final tracker = LiveGapTracker();
      _walk(tracker, fromM: 0, toM: 39, heightAt: (_) => 0);
      // Weather moves the barometer while standing at 39 m: the latest
      // reading replaces the last, so it's one point, not dozens.
      for (var i = 0; i < 100; i++) {
        tracker.add(39, 0.3);
      }
      expect(tracker.gradient!.abs(), lessThan(0.02));
    });

    test('barometer noise on the flat stays near flat', () {
      final random = math.Random(271);
      final tracker = LiveGapTracker();
      var worst = 0.0;
      var sumSquares = 0.0;
      var count = 0;
      for (var d = 0.0; d < 3000; d += 3) {
        // ~0.3 m sd per fix, the issue's estimate after 1 s averaging.
        final noise =
            (random.nextDouble() + random.nextDouble() + random.nextDouble() - 1.5) *
            0.6;
        tracker.add(d, 50 + noise);
        if (d > 40) {
          worst = math.max(worst, tracker.gradient!.abs());
          sumSquares += tracker.gradient! * tracker.gradient!;
          count++;
        }
      }
      // A fit over ~14 fixes: ~0.7% sd (the issue's estimate), so ~3-4% GAP
      // near flat, and about 3 sd at worst over a thousand windows.
      expect(math.sqrt(sumSquares / count), lessThan(0.009));
      expect(worst, lessThan(0.025));
      final gap = tracker.snapshot(
        distanceMeters: 2997,
        splitStartDistanceMeters: 0,
        currentSplitElapsed: const Duration(seconds: 1000),
        movingElapsed: const Duration(seconds: 1000),
      )!;
      expect(gap.avgSpeedMps!, closeTo(2.997, 0.03));
    });

    test('a climb makes the split\'s GAP faster than its pace', () {
      final tracker = LiveGapTracker();
      _walk(tracker, fromM: 0, toM: 1000, heightAt: (d) => d * 0.05);
      final gap = tracker.snapshot(
        distanceMeters: 1000,
        splitStartDistanceMeters: 0,
        currentSplitElapsed: const Duration(seconds: 400),
        movingElapsed: const Duration(seconds: 400),
      )!;
      // 2.5 m/s actual; the first 20 m count as flat.
      expect(gap.currentSplitSpeedMps!, greaterThan(2.5 * 1.2));
      expect(
        gap.currentSplitSpeedMps!,
        lessThanOrEqualTo(2.5 * gapCostFactor(0.05)),
      );
      expect(gap.costFactor, closeTo(gapCostFactor(0.05), 1e-9));
    });

    test('splits are graded on their own stretch', () {
      final tracker = LiveGapTracker();
      // 0–500 m flat, 500–1000 m climbing at 5%.
      _walk(
        tracker,
        fromM: 0,
        toM: 1000,
        heightAt: (d) => d <= 500 ? 0 : (d - 500) * 0.05,
      );
      final gap = tracker.snapshot(
        distanceMeters: 1000,
        splitStartDistanceMeters: 500,
        currentSplitElapsed: const Duration(seconds: 200),
        movingElapsed: const Duration(seconds: 400),
        lastSplitDistanceMeters: 500,
        lastSplitDuration: const Duration(seconds: 200),
      )!;
      expect(gap.lastSplitSpeedMps, closeTo(2.5, 1e-3));
      expect(gap.currentSplitSpeedMps!, greaterThan(2.5 * 1.2));
      expect(
        gap.avgSpeedMps,
        closeTo((gap.lastSplitSpeedMps! + gap.currentSplitSpeedMps!) / 2, 1e-9),
      );
    });

    test('a height change while paused is not a slope', () {
      final tracker = LiveGapTracker();
      _walk(tracker, fromM: 0, toM: 60, heightAt: (_) => 0);
      tracker.resetAnchor();
      expect(tracker.gradient, isNull);
      // Resumed 30 m higher (or the weather moved): flat from here.
      _walk(tracker, fromM: 63, toM: 120, heightAt: (_) => 30);
      expect(tracker.gradient, closeTo(0, 1e-9));
    });

    test('a barometer that stops reporting leaves the distance flat', () {
      final tracker = LiveGapTracker();
      _walk(tracker, fromM: 0, toM: 60, heightAt: (d) => d * 0.05);
      for (var d = 63.0; d <= 120; d += 3) {
        tracker.add(d, null);
      }
      expect(tracker.gradient, isNull);
    });

    test('withCurrentSpeed grades the live speed', () {
      const gap = LiveGap(gradient: 0.05);
      expect(gap.withCurrentSpeed(3).currentSpeedMps,
          closeTo(3 * gapCostFactor(0.05), 1e-9));
      expect(const LiveGap().withCurrentSpeed(3).currentSpeedMps, 3);
      expect(gap.withCurrentSpeed(null).currentSpeedMps, isNull);
    });
  });
}
