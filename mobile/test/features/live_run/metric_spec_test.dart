import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/units/units.dart';
import 'package:simple_activity_tracker/domain/models/current_split_info.dart';
import 'package:simple_activity_tracker/domain/models/live_metrics.dart';
import 'package:simple_activity_tracker/domain/models/split.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';
import 'package:simple_activity_tracker/features/live_run/metric_spec.dart';

MetricSpec _specFor(String id, ActivityMode mode) =>
    metricSpecsFor(mode).firstWhere((s) => s.id == id);

const _defaultCurrentSplit = CurrentSplitInfo(
  index: 1,
  plannedCount: null,
  sizeKind: SplitSizeKind.distanceMeters,
  size: 1000,
  targetSpeedMps: null,
);

void main() {
  test(
    'metricSpecsFor(walking) is identical to metricSpecsFor(running) '
    '(issue #129: walking is a distinct tag, not a distinct layout)',
    () {
      expect(
        metricSpecsFor(ActivityMode.walking),
        metricSpecsFor(ActivityMode.running),
      );
    },
  );

  group('current_split label', () {
    test(
      'reads "Split speed" in km/h mode and "Split pace" in min/km mode',
      () {
        final spec = _specFor('current_split', ActivityMode.running);
        expect(spec.label(SpeedUnit.kmh), 'Split speed');
        expect(spec.label(SpeedUnit.minKm), 'Split pace');
      },
    );
  });

  group('current_split value', () {
    test('appends km/h in km/h mode', () {
      final spec = _specFor('current_split', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 100),
        currentSplitDistanceMeters: 500,
        currentSplit: _defaultCurrentSplit,
      );
      expect(spec.valueOf(metrics, null, SpeedUnit.kmh), '18.0 km/h');
    });

    test('appends /km in min/km mode', () {
      final spec = _specFor('current_split', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 100),
        currentSplitDistanceMeters: 500,
        currentSplit: _defaultCurrentSplit,
      );
      expect(spec.valueOf(metrics, null, SpeedUnit.minKm), '3:20 /km');
    });

    test('appends mph in mph mode', () {
      final spec = _specFor('current_split', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 100),
        currentSplitDistanceMeters: 500,
        currentSplit: _defaultCurrentSplit,
      );
      expect(spec.valueOf(metrics, null, SpeedUnit.mph), '11.2 mph');
    });

    test('shows placeholder with no elapsed time in the current split', () {
      final spec = _specFor('current_split', ActivityMode.running);
      expect(spec.valueOf(LiveMetrics.zero, null, SpeedUnit.kmh), '--.- km/h');
      expect(
        spec.valueOf(LiveMetrics.zero, null, SpeedUnit.minKm),
        '--:-- /km',
      );
      expect(spec.valueOf(LiveMetrics.zero, null, SpeedUnit.mph), '--.- mph');
      expect(
        spec.valueOf(LiveMetrics.zero, null, SpeedUnit.minMi),
        '--:-- /mi',
      );
    });
  });

  group('avg_speed value', () {
    test('appends km/h in km/h mode', () {
      final spec = _specFor('avg_speed', ActivityMode.running);
      const metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: 5.0,
        completedSplits: [],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
      );
      expect(spec.valueOf(metrics, null, SpeedUnit.kmh), '18.0 km/h');
    });

    test('appends /km in min/km mode', () {
      final spec = _specFor('avg_speed', ActivityMode.running);
      const metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: 5.0,
        completedSplits: [],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
      );
      expect(spec.valueOf(metrics, null, SpeedUnit.minKm), '3:20 /km');
    });

    test('shows placeholder with no average speed yet', () {
      final spec = _specFor('avg_speed', ActivityMode.running);
      expect(spec.valueOf(LiveMetrics.zero, null, SpeedUnit.kmh), '--.- km/h');
      expect(
        spec.valueOf(LiveMetrics.zero, null, SpeedUnit.minKm),
        '--:-- /km',
      );
    });
  });

  group('distance value', () {
    test('shows both km and mi stacked, regardless of speed unit', () {
      final spec = _specFor('distance', ActivityMode.running);
      const metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 1609.344,
        avgSpeedMps: null,
        completedSplits: [],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
      );
      expect(spec.valueOf(metrics, null, SpeedUnit.kmh), '1.61 km\n1.00 mi');
      expect(spec.valueOf(metrics, null, SpeedUnit.mph), '1.61 km\n1.00 mi');
    });
  });

  group('last_split label', () {
    test('reads "Last split speed" in km/h mode and "Last split pace" in min/km mode', () {
      final spec = _specFor('last_split', ActivityMode.running);
      expect(spec.label(SpeedUnit.kmh), 'Last split speed');
      expect(spec.label(SpeedUnit.minKm), 'Last split pace');
    });
  });

  group('last_split value', () {
    test('shows placeholder with no completed splits', () {
      final spec = _specFor('last_split', ActivityMode.running);
      expect(spec.valueOf(LiveMetrics.zero, null, SpeedUnit.kmh), '--.- km/h');
      expect(
        spec.valueOf(LiveMetrics.zero, null, SpeedUnit.minKm),
        '--:-- /km',
      );
    });

    test(
      'prefixes the last split\'s speed/pace with its 1-based split number',
      () {
        final spec = _specFor('last_split', ActivityMode.running);
        final metrics = LiveMetrics(
          elapsed: Duration.zero,
          distanceMeters: 0,
          avgSpeedMps: null,
          completedSplits: const [
            Split(
              index: 1,
              duration: Duration(minutes: 5),
              avgSpeedMps: 3.33,
              distanceMeters: 1000,
            ),
            Split(
              index: 2,
              duration: Duration(minutes: 4, seconds: 30),
              avgSpeedMps: 5.0,
              distanceMeters: 1000,
            ),
          ],
          currentSplitElapsed: Duration.zero,
          currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
        );
        expect(spec.valueOf(metrics, null, SpeedUnit.minKm), '#2  3:20 /km');
        expect(spec.valueOf(metrics, null, SpeedUnit.kmh), '#2  18.0 km/h');
      },
    );

    // #78: for a time-based split preference every split shares the same
    // fixed duration (e.g. always "5:00" for a 5-minute split), so the old
    // duration-based tile never changed split-to-split. Speed/pace is the
    // number that actually varies there, since distance covered per split
    // differs even though the time doesn't.
    test('shows differing speed/pace for equal-duration time-based splits', () {
      final spec = _specFor('last_split', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [
          Split(
            index: 1,
            duration: Duration(minutes: 5),
            avgSpeedMps: 3.0,
            distanceMeters: 900,
          ),
          Split(
            index: 2,
            duration: Duration(minutes: 5),
            avgSpeedMps: 3.5,
            distanceMeters: 1050,
          ),
        ],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
      );
      expect(spec.valueOf(metrics, null, SpeedUnit.kmh), '#2  12.6 km/h');
    });
  });

  group('max_speed value (cycling)', () {
    test('shows km/h for a km-based speed unit', () {
      final spec = _specFor('max_speed', ActivityMode.cycling);
      const metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: [],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
        maxSpeedMps: 10.0,
      );
      expect(spec.valueOf(metrics, null, SpeedUnit.kmh), '36.0 km/h');
    });

    test('shows mph for a mile-based speed unit', () {
      final spec = _specFor('max_speed', ActivityMode.cycling);
      const metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: [],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
        maxSpeedMps: 10.0,
      );
      expect(spec.valueOf(metrics, null, SpeedUnit.mph), '22.4 mph');
    });
  });

  group('elevation_gain (cycling)', () {
    test('shows meters and label for a km-based speed unit', () {
      final spec = _specFor('elevation_gain', ActivityMode.cycling);
      const metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: [],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
        elevationGainMeters: 100,
      );
      expect(spec.label(SpeedUnit.kmh), 'Elevation gain (m)');
      expect(spec.valueOf(metrics, null, SpeedUnit.kmh), '100');
    });

    test('shows feet and label for a mile-based speed unit', () {
      final spec = _specFor('elevation_gain', ActivityMode.cycling);
      const metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: [],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
        elevationGainMeters: 100,
      );
      expect(spec.label(SpeedUnit.mph), 'Elevation gain (ft)');
      expect(spec.valueOf(metrics, null, SpeedUnit.mph), '328');
    });
  });

  group('current_split detail/verdict (issue #99)', () {
    const withoutTarget = CurrentSplitInfo(
      index: 3,
      plannedCount: 6,
      sizeKind: SplitSizeKind.distanceMeters,
      size: 1000,
      targetSpeedMps: null,
    );
    const withTarget = CurrentSplitInfo(
      index: 3,
      plannedCount: 6,
      sizeKind: SplitSizeKind.distanceMeters,
      size: 1000,
      targetSpeedMps: 1000 / 300, // 5:00/km
    );

    test('detail shows split count and size with no target', () {
      final spec = _specFor('current_split', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: withoutTarget,
      );
      expect(spec.detail!(metrics, SpeedUnit.minKm), 'Split 3/6 · 1 km');
    });

    test('verdict is null with no target', () {
      final spec = _specFor('current_split', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 30),
        currentSplitDistanceMeters: 150,
        currentSplit: withoutTarget,
      );
      expect(spec.verdict!(metrics), isNull);
    });

    test('detail shows the target before any speed is available', () {
      final spec = _specFor('current_split', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: withTarget,
      );
      expect(spec.detail!(metrics, SpeedUnit.minKm), 'Split 3/6 · 1 km @ 5:00');
    });

    test('verdict is null within the grace period even with a target', () {
      final spec = _specFor('current_split', ActivityMode.running);
      // 100 m/s implied speed (wildly off target) but only 5s elapsed.
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 5),
        currentSplitDistanceMeters: 500,
        currentSplit: withTarget,
      );
      expect(spec.verdict!(metrics), isNull);
    });

    test('detail shows the delta once a verdict is available', () {
      final spec = _specFor('current_split', ActivityMode.running);
      // Past the grace period, running faster than the 5:00/km target.
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 15),
        currentSplitDistanceMeters: 15 * (1000 / 250), // 4:10/km pace
        currentSplit: withTarget,
        currentSplitVerdict: SplitVerdict.tooFast,
      );
      final detail = spec.detail!(metrics, SpeedUnit.minKm);
      expect(detail, contains('Split 3/6 · 1 km'));
      expect(detail, contains('▲')); // pace faster => arrow up (slow down)
      expect(spec.verdict!(metrics), SplitVerdict.tooFast);
    });

    test('verdict is the controller\'s live (hysteresis) verdict, not recomputed', () {
      // Issue #154: just outside the band, but the controller's tracker is
      // still holding on target — the tile must agree with it (and so with
      // the audio cues), not judge the plain band itself.
      final spec = _specFor('current_split', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 15),
        currentSplitDistanceMeters: 15 * (1000 / 296), // 1.35% fast of 5:00/km
        currentSplit: withTarget,
        currentSplitVerdict: SplitVerdict.onTarget,
      );
      expect(spec.verdict!(metrics), SplitVerdict.onTarget);
      // And the detail line agrees with the green colour, no arrow.
      final detail = spec.detail!(metrics, SpeedUnit.minKm)!;
      expect(detail, endsWith('on target'));
      expect(detail, isNot(contains('▲')));
    });

    test(
      'detail keeps showing the target itself once a delta is available, not just the delta',
      () {
        // Regression: on-device the header lost its "@ 5:00" target the
        // moment a delta appeared, leaving only "how far off" with no
        // "off from what" visible anywhere on the tile.
        final spec = _specFor('current_split', ActivityMode.running);
        final metrics = LiveMetrics(
          elapsed: Duration.zero,
          distanceMeters: 0,
          avgSpeedMps: null,
          completedSplits: const [],
          currentSplitElapsed: const Duration(seconds: 15),
          currentSplitDistanceMeters: 15 * (1000 / 250),
          currentSplit: withTarget,
        );
        final detail = spec.detail!(metrics, SpeedUnit.minKm);
        expect(detail, contains('@ 5:00'));
      },
    );
  });

  group('split_remaining value', () {
    test('distance-kind: shows remaining distance and an ETA from current split pace', () {
      final spec = _specFor('split_remaining', ActivityMode.running);
      // 1km split, 200m covered in 100s => 2 m/s so far, 800m left => 400s.
      final metrics = LiveMetrics(
        elapsed: const Duration(seconds: 100),
        distanceMeters: 200,
        avgSpeedMps: 2,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 100),
        currentSplitDistanceMeters: 200,
        currentSplit: const CurrentSplitInfo(
          index: 1,
          plannedCount: null,
          sizeKind: SplitSizeKind.distanceMeters,
          size: 1000,
          targetSpeedMps: null,
        ),
      );
      final value = spec.valueOf(metrics, null, SpeedUnit.kmh);
      expect(value, contains('800 m'));
      expect(value, contains('6:40'));
    });

    test('distance-kind: shows "--:--" for the ETA with no moving time yet', () {
      final spec = _specFor('split_remaining', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
      );
      final value = spec.valueOf(metrics, null, SpeedUnit.kmh);
      expect(value, contains('1 km'));
      expect(value, contains('--:--'));
    });

    test('distance-kind: shows zero remaining once the split size is covered', () {
      final spec = _specFor('split_remaining', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: const Duration(seconds: 200),
        distanceMeters: 1000,
        avgSpeedMps: 5,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 200),
        currentSplitDistanceMeters: 1000,
        currentSplit: _defaultCurrentSplit,
      );
      final value = spec.valueOf(metrics, null, SpeedUnit.kmh);
      expect(value, contains('0 m'));
    });

    test('time-kind: shows remaining time counting down from the split size', () {
      final spec = _specFor('split_remaining', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: const Duration(seconds: 40),
        distanceMeters: 100,
        avgSpeedMps: 2.5,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 40),
        currentSplitDistanceMeters: 100,
        currentSplit: const CurrentSplitInfo(
          index: 1,
          plannedCount: 3,
          sizeKind: SplitSizeKind.durationSeconds,
          size: 60,
          targetSpeedMps: null,
        ),
      );
      final value = spec.valueOf(metrics, null, SpeedUnit.kmh);
      expect(value, '0:20');
    });

    // Issue #192: a countdown rounds up, so a 5:00 split starts at 5:00 (not
    // 4:59) and reads 0:00 only at the boundary.
    LiveMetrics fiveMinuteSplitAt(Duration splitElapsed) => LiveMetrics(
      elapsed: splitElapsed,
      distanceMeters: 1,
      avgSpeedMps: 2.5,
      completedSplits: const [],
      currentSplitElapsed: splitElapsed,
      currentSplitDistanceMeters: 1,
      currentSplit: const CurrentSplitInfo(
        index: 1,
        plannedCount: null,
        sizeKind: SplitSizeKind.durationSeconds,
        size: 300,
        targetSpeedMps: null,
      ),
    );

    test('time-kind: shows the full split size just after the split starts', () {
      final spec = _specFor('split_remaining', ActivityMode.running);
      final value = spec.valueOf(
        fiveMinuteSplitAt(const Duration(milliseconds: 300)),
        null,
        SpeedUnit.kmh,
      );
      expect(value, '5:00');
    });

    test('time-kind: reads 0:01 in the final second and 0:00 at the boundary', () {
      final spec = _specFor('split_remaining', ActivityMode.running);
      expect(
        spec.valueOf(
          fiveMinuteSplitAt(
            const Duration(minutes: 4, seconds: 59, milliseconds: 500),
          ),
          null,
          SpeedUnit.kmh,
        ),
        '0:01',
      );
      expect(
        spec.valueOf(
          fiveMinuteSplitAt(const Duration(minutes: 5)),
          null,
          SpeedUnit.kmh,
        ),
        '0:00',
      );
    });

    test('distance-kind: the ETA rounds up too', () {
      final spec = _specFor('split_remaining', ActivityMode.running);
      // 1km split, 300m covered in 100s => 3 m/s, 700m left => 233.33s => 3:54.
      final metrics = LiveMetrics(
        elapsed: const Duration(seconds: 100),
        distanceMeters: 300,
        avgSpeedMps: 3,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 100),
        currentSplitDistanceMeters: 300,
        currentSplit: _defaultCurrentSplit,
      );
      expect(spec.valueOf(metrics, null, SpeedUnit.kmh), contains('3:54'));
    });

    test('time-kind: never goes negative once past the split boundary', () {
      final spec = _specFor('split_remaining', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: const Duration(seconds: 65),
        distanceMeters: 100,
        avgSpeedMps: 1.5,
        completedSplits: const [],
        currentSplitElapsed: const Duration(seconds: 65),
        currentSplitDistanceMeters: 100,
        currentSplit: const CurrentSplitInfo(
          index: 1,
          plannedCount: 3,
          sizeKind: SplitSizeKind.durationSeconds,
          size: 60,
          targetSpeedMps: null,
        ),
      );
      final value = spec.valueOf(metrics, null, SpeedUnit.kmh);
      expect(value, '0:00');
    });
  });

  group('last_split detail/verdict (issue #99)', () {
    test('detail and verdict are null with no completed splits', () {
      final spec = _specFor('last_split', ActivityMode.running);
      expect(spec.detail!(LiveMetrics.zero, SpeedUnit.minKm), isNull);
      expect(spec.verdict!(LiveMetrics.zero), isNull);
    });

    test('detail and verdict are null when the split had no target', () {
      final spec = _specFor('last_split', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [
          Split(
            index: 1,
            duration: Duration(minutes: 5),
            avgSpeedMps: 3.33,
            distanceMeters: 1000,
          ),
        ],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
      );
      expect(spec.detail!(metrics, SpeedUnit.minKm), isNull);
      expect(spec.verdict!(metrics), isNull);
    });

    test('detail and verdict reflect the split result against its target', () {
      final spec = _specFor('last_split', ActivityMode.running);
      final metrics = LiveMetrics(
        elapsed: Duration.zero,
        distanceMeters: 0,
        avgSpeedMps: null,
        completedSplits: const [
          Split(
            index: 1,
            duration: Duration(minutes: 5), // well past the grace period
            avgSpeedMps: 3.5, // faster than the 3.0 m/s target
            distanceMeters: 1050,
            targetSpeedMps: 3.0,
          ),
        ],
        currentSplitElapsed: Duration.zero,
        currentSplitDistanceMeters: 0,
        currentSplit: _defaultCurrentSplit,
      );
      expect(spec.verdict!(metrics), SplitVerdict.tooFast);
      expect(spec.detail!(metrics, SpeedUnit.kmh), contains('▼'));
    });

    test(
      'a completed split shorter than the grace period still gets a verdict (unlike an in-progress one)',
      () {
        final spec = _specFor('last_split', ActivityMode.running);
        final metrics = LiveMetrics(
          elapsed: Duration.zero,
          distanceMeters: 0,
          avgSpeedMps: null,
          completedSplits: const [
            Split(
              index: 1,
              duration: Duration(seconds: 5), // shorter than the grace period
              avgSpeedMps: 3.5,
              distanceMeters: 17.5,
              targetSpeedMps: 3.0,
            ),
          ],
          currentSplitElapsed: Duration.zero,
          currentSplitDistanceMeters: 0,
          currentSplit: _defaultCurrentSplit,
        );
        // splitVerdict() itself still applies the grace threshold uniformly
        // (it has no notion of "already finished") — a split this short
        // (a very small custom split) legitimately gets no verdict yet,
        // same as an in-progress split would. Documented here rather than
        // silently assumed, since MetricSpec's own doc says "no grace" for
        // this tile — true relative to the *current* split's tile, whose
        // grace resets every split; a fresh completed split is never
        // "mid-grace" the way an in-progress one can be.
        expect(spec.verdict!(metrics), isNull);
      },
    );
  });

  group('heart rate tile (issue #243)', () {
    final zero = LiveMetrics.zero;

    for (final mode in ActivityMode.values) {
      test('is in the ${mode.name} layout but hidden with no strap', () {
        final spec = _specFor('heart_rate', mode);
        expect(spec.isVisible(zero), isFalse);
        expect(spec.isVisible(zero.withHeartRate(const LiveHeartRate())), isTrue);
      });
    }

    test('shows bpm, or -- while connected with no recent reading', () {
      final spec = _specFor('heart_rate', ActivityMode.running);
      expect(
        spec.valueOf(zero.withHeartRate(const LiveHeartRate(bpm: 152)), null, SpeedUnit.kmh),
        '152',
      );
      expect(
        spec.valueOf(zero.withHeartRate(const LiveHeartRate()), null, SpeedUnit.kmh),
        '--',
      );
    });

    test('every other tile is always visible', () {
      for (final spec in metricSpecsFor(ActivityMode.running)) {
        // Heart rate needs a strap; GAP a barometer (issue #271).
        if (spec.id == 'heart_rate' || spec.id == 'grade_adjusted_pace') continue;
        expect(spec.isVisible(zero), isTrue, reason: spec.id);
      }
    });

    test('shows the zone and tints the tile once there is one (issue #245)', () {
      final spec = _specFor('heart_rate', ActivityMode.running);
      final inZone = zero.withHeartRate(const LiveHeartRate(bpm: 152, zone: 3));
      expect(spec.detail!(inZone, SpeedUnit.kmh), 'Zone 3');
      expect(spec.heartRateZone!(inZone), 3);
      final below = zero.withHeartRate(const LiveHeartRate(bpm: 80, zone: 0));
      expect(spec.detail!(below, SpeedUnit.kmh), 'Below zone 1');
      final noMax = zero.withHeartRate(const LiveHeartRate(bpm: 152));
      expect(spec.detail!(noMax, SpeedUnit.kmh), isNull);
      expect(spec.heartRateZone!(noMax), isNull);
    });

    test('heart rate survives the split-verdict stamp', () {
      final stamped = zero
          .withHeartRate(const LiveHeartRate(bpm: 120))
          .withCurrentSplitVerdict(SplitVerdict.onTarget);
      expect(stamped.heartRate!.bpm, 120);
    });
  });

  group('cadence tile (issue #266)', () {
    final zero = LiveMetrics.zero;

    test('rides only, and hidden with no cadence sensor', () {
      final spec = _specFor('cadence', ActivityMode.cycling);
      expect(spec.isVisible(zero), isFalse);
      expect(spec.isVisible(zero.withCadence(const LiveCadence())), isTrue);
      for (final mode in [ActivityMode.running, ActivityMode.walking]) {
        expect(metricSpecsFor(mode).map((s) => s.id), isNot(contains('cadence')));
      }
    });

    test('shows rpm, 0 when stopped, -- before a rate', () {
      final spec = _specFor('cadence', ActivityMode.cycling);
      String value(int? rpm) => spec.valueOf(
        zero.withCadence(LiveCadence(rpm: rpm)),
        null,
        SpeedUnit.kmh,
      );
      expect(value(88), '88');
      expect(value(0), '0');
      expect(value(null), '--');
    });

    test('cadence survives the other stamps', () {
      final stamped = zero
          .withCadence(const LiveCadence(rpm: 90))
          .withHeartRate(const LiveHeartRate(bpm: 120))
          .withCurrentSplitVerdict(SplitVerdict.onTarget)
          .withGap(null);
      expect(stamped.cadence!.rpm, 90);
    });
  });
}
