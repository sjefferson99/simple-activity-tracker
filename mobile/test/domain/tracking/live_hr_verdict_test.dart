import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/models/current_split_info.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';
import 'package:simple_activity_tracker/domain/tracking/live_hr_verdict.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';

const _z2 = HrTarget.range(minBpm: 108, maxBpm: 125);

CurrentSplitInfo _split(int index, HrTarget? hrTarget) => CurrentSplitInfo(
  index: index,
  plannedCount: null,
  sizeKind: SplitSizeKind.distanceMeters,
  size: 1000,
  targetSpeedMps: null,
  hrTarget: hrTarget,
);

CurrentSplitInfo _timed(int index, HrTarget? hrTarget, int seconds) => CurrentSplitInfo(
  index: index,
  plannedCount: null,
  sizeKind: SplitSizeKind.durationSeconds,
  size: seconds.toDouble(),
  targetSpeedMps: null,
  hrTarget: hrTarget,
);

Duration _s(int seconds) => Duration(seconds: seconds);

void main() {
  group('HeartRateMedianWindow', () {
    final t0 = DateTime(2026, 12, 12, 9);
    DateTime at(int seconds) => t0.add(_s(seconds));

    test('needs three readings, then gives their median', () {
      final window = HeartRateMedianWindow()
        ..add(120, at(0))
        ..add(180, at(1));
      expect(window.medianAt(at(1)), isNull);
      window.add(122, at(2));
      // A single spike never reaches the median.
      expect(window.medianAt(at(2)), 122);
      window.add(124, at(3));
      expect(window.medianAt(at(3)), 123);
    });

    test('only the last 10 s count', () {
      final window = HeartRateMedianWindow();
      for (var i = 0; i <= 10; i++) {
        window.add(100, at(i));
      }
      for (var i = 11; i <= 21; i++) {
        window.add(150, at(i));
      }
      expect(window.medianAt(at(21)), 150);
    });

    test('the same reading passed again on a tick is not counted twice', () {
      final window = HeartRateMedianWindow()
        ..add(120, at(0))
        ..add(120, at(0))
        ..add(120, at(0));
      expect(window.medianAt(at(0)), isNull);
    });

    test('a reading older than 5 s is no heart rate (D8)', () {
      final window = HeartRateMedianWindow()
        ..add(120, at(0))
        ..add(121, at(1))
        ..add(122, at(2));
      expect(window.medianAt(at(7)), 121);
      expect(window.medianAt(at(8)), isNull);
    });
  });

  group('hrVerdict', () {
    test('above, below and within the range', () {
      expect(hrVerdict(126, _z2), HrVerdict.tooHigh);
      expect(hrVerdict(107, _z2), HrVerdict.tooLow);
      expect(hrVerdict(108, _z2), HrVerdict.onTarget);
      expect(hrVerdict(125, _z2), HrVerdict.onTarget);
    });

    test('a ceiling is never too low, a floor never too high', () {
      expect(hrVerdict(60, const HrTarget.range(maxBpm: 162)), HrVerdict.onTarget);
      expect(hrVerdict(200, const HrTarget.range(minBpm: 120)), HrVerdict.onTarget);
    });

    test('no verdict without a reading or bpm', () {
      expect(hrVerdict(null, _z2), isNull);
      expect(hrVerdict(120, null), isNull);
      expect(hrVerdict(120, const HrTarget.zone(2)), isNull);
    });
  });

  group('liveHrVerdict hysteresis (D5)', () {
    test('on target stays until more than 2 bpm out', () {
      expect(liveHrVerdict(127, _z2, previous: HrVerdict.onTarget), HrVerdict.onTarget);
      expect(liveHrVerdict(127.5, _z2, previous: HrVerdict.onTarget), HrVerdict.tooHigh);
      expect(liveHrVerdict(106, _z2, previous: HrVerdict.onTarget), HrVerdict.onTarget);
      expect(liveHrVerdict(105, _z2, previous: HrVerdict.onTarget), HrVerdict.tooLow);
    });

    test('off target re-enters at the plain edge', () {
      expect(liveHrVerdict(126, _z2, previous: HrVerdict.tooHigh), HrVerdict.tooHigh);
      expect(liveHrVerdict(125, _z2, previous: HrVerdict.tooHigh), HrVerdict.onTarget);
      expect(liveHrVerdict(126, _z2, previous: null), HrVerdict.tooHigh);
    });
  });

  group('LiveHrVerdictTracker', () {
    test('no verdict for the first 60 s of the run (D6)', () {
      final tracker = LiveHrVerdictTracker();
      expect(tracker.update(split: _split(1, _z2), elapsed: _s(0), medianBpm: 140), isNull);
      expect(tracker.update(split: _split(1, _z2), elapsed: _s(59), medianBpm: 140), isNull);
      expect(
        tracker.update(split: _split(1, _z2), elapsed: _s(60), medianBpm: 140),
        HrVerdict.tooHigh,
      );
    });

    test('a changed target restarts the grace; the same target carries on', () {
      final tracker = LiveHrVerdictTracker();
      tracker.update(split: _split(1, _z2), elapsed: _s(0), medianBpm: 120);
      expect(
        tracker.update(split: _split(1, _z2), elapsed: _s(300), medianBpm: 120),
        HrVerdict.onTarget,
      );
      // A rolling Z2 run: split 2 has the same target, so no new grace, and
      // the hysteresis carries over (126.5 is within 2 bpm of the top).
      expect(
        tracker.update(split: _split(2, _z2), elapsed: _s(301), medianBpm: 126.5),
        HrVerdict.onTarget,
      );
      // Split 3 changes target: no verdict for 60 s.
      const z4 = HrTarget.range(minBpm: 144, maxBpm: 161);
      expect(tracker.update(split: _split(3, z4), elapsed: _s(600), medianBpm: 126), isNull);
      expect(tracker.update(split: _split(3, z4), elapsed: _s(659), medianBpm: 126), isNull);
      expect(
        tracker.update(split: _split(3, z4), elapsed: _s(660), medianBpm: 126),
        HrVerdict.tooLow,
      );
    });

    test('a split without a heart rate target between two Z2 splits restarts the grace', () {
      final tracker = LiveHrVerdictTracker();
      tracker.update(split: _split(1, _z2), elapsed: _s(0), medianBpm: 120);
      tracker.update(split: _split(2, null), elapsed: _s(300), medianBpm: 120);
      expect(tracker.update(split: _split(3, _z2), elapsed: _s(400), medianBpm: 130), isNull);
    });

    test('a dropped strap gives no verdict, and no hysteresis on return', () {
      final tracker = LiveHrVerdictTracker();
      tracker.update(split: _split(1, _z2), elapsed: _s(0), medianBpm: 120);
      tracker.update(split: _split(1, _z2), elapsed: _s(100), medianBpm: 120);
      expect(tracker.update(split: _split(1, _z2), elapsed: _s(101), medianBpm: null), isNull);
      expect(
        tracker.update(split: _split(1, _z2), elapsed: _s(102), medianBpm: 127),
        HrVerdict.tooHigh,
      );
    });

    test('a target that changes within a split starts the grace again', () {
      final tracker = LiveHrVerdictTracker();
      tracker.update(split: _split(1, null), elapsed: _s(0), medianBpm: 130);
      expect(tracker.update(split: _split(1, _z2), elapsed: _s(100), medianBpm: 130), isNull);
      expect(tracker.update(split: _split(1, _z2), elapsed: _s(159), medianBpm: 130), isNull);
      expect(
        tracker.update(split: _split(1, _z2), elapsed: _s(160), medianBpm: 130),
        HrVerdict.tooHigh,
      );
    });

    test('reset starts the grace again', () {
      final tracker = LiveHrVerdictTracker();
      tracker.update(split: _split(1, _z2), elapsed: _s(0), medianBpm: 120);
      tracker.update(split: _split(1, _z2), elapsed: _s(100), medianBpm: 120);
      tracker.reset();
      expect(tracker.update(split: _split(1, _z2), elapsed: _s(0), medianBpm: 130), isNull);
    });

    // Issue #320: grace only where heart rate lag could give a wrong verdict.
    group('per-bound grace', () {
      const recovery = HrTarget.range(maxBpm: 138); // at or below Z3
      const interval = HrTarget.range(maxBpm: 155); // at or below Z4

      test('a cap that went up is judged at once: an overshoot is real', () {
        final tracker = LiveHrVerdictTracker();
        tracker.update(split: _timed(1, recovery, 60), elapsed: _s(0), medianBpm: 120);
        expect(
          tracker.update(split: _timed(2, interval, 60), elapsed: _s(60), medianBpm: 158),
          HrVerdict.tooHigh,
        );
        expect(
          tracker.update(split: _timed(2, interval, 60), elapsed: _s(61), medianBpm: 150),
          HrVerdict.onTarget,
        );
      });

      test('a cap that came down waits for half a short time split', () {
        final tracker = LiveHrVerdictTracker();
        tracker.update(split: _timed(1, interval, 60), elapsed: _s(0), medianBpm: 150);
        expect(
          tracker.update(split: _timed(2, recovery, 60), elapsed: _s(60), medianBpm: 150),
          isNull,
        );
        expect(
          tracker.update(split: _timed(2, recovery, 60), elapsed: _s(89), medianBpm: 142),
          isNull,
        );
        expect(
          tracker.update(split: _timed(2, recovery, 60), elapsed: _s(90), medianBpm: 142),
          HrVerdict.tooHigh,
        );
      });

      test('the grace ends once heart rate is inside the tightened bound', () {
        final tracker = LiveHrVerdictTracker();
        tracker.update(split: _split(1, interval), elapsed: _s(0), medianBpm: 150);
        expect(tracker.update(split: _split(2, recovery), elapsed: _s(300), medianBpm: 145), isNull);
        expect(
          tracker.update(split: _split(2, recovery), elapsed: _s(310), medianBpm: 137),
          HrVerdict.onTarget,
        );
        // Judged from now on, with the hysteresis: 140 is within 2 bpm.
        expect(
          tracker.update(split: _split(2, recovery), elapsed: _s(315), medianBpm: 140),
          HrVerdict.onTarget,
        );
        expect(
          tracker.update(split: _split(2, recovery), elapsed: _s(320), medianBpm: 141),
          HrVerdict.tooHigh,
        );
      });

      test('a floor that went up holds back only "too low"', () {
        const z4 = HrTarget.range(minBpm: 144, maxBpm: 161);
        final tracker = LiveHrVerdictTracker();
        tracker.update(split: _split(1, _z2), elapsed: _s(0), medianBpm: 120);
        expect(tracker.update(split: _split(2, z4), elapsed: _s(300), medianBpm: 130), isNull);
        expect(
          tracker.update(split: _split(2, z4), elapsed: _s(310), medianBpm: 165),
          HrVerdict.tooHigh,
        );
      });

      test('a cap added after a floor-only target has the grace', () {
        const atLeast = HrTarget.range(minBpm: 120);
        final tracker = LiveHrVerdictTracker();
        tracker.update(split: _split(1, atLeast), elapsed: _s(0), medianBpm: 150);
        expect(tracker.update(split: _split(2, _z2), elapsed: _s(300), medianBpm: 150), isNull);
        // The floor came down, so "too low" is judged at once.
        expect(
          tracker.update(split: _split(2, _z2), elapsed: _s(301), medianBpm: 100),
          HrVerdict.tooLow,
        );
      });
    });
  });

  group('hrTargetGraceFor (D6)', () {
    test('a distance split gets the full grace', () {
      expect(hrTargetGraceFor(_split(1, _z2)), hrTargetGrace);
    });

    test('a time split gets at most half its length', () {
      expect(hrTargetGraceFor(_timed(1, _z2, 60)), _s(30));
      expect(hrTargetGraceFor(_timed(1, _z2, 90)), _s(45));
      expect(hrTargetGraceFor(_timed(1, _z2, 600)), hrTargetGrace);
    });
  });

  group('combinedSplitVerdict (D2)', () {
    test('heart rate off target wins whatever pace says', () {
      for (final pace in [null, ...SplitVerdict.values]) {
        expect(combinedSplitVerdict(pace, HrVerdict.tooHigh), (
          SplitVerdict.tooFast,
          SplitVerdictReason.heartRate,
        ));
        expect(combinedSplitVerdict(pace, HrVerdict.tooLow), (
          SplitVerdict.tooSlow,
          SplitVerdictReason.heartRate,
        ));
      }
    });

    test('otherwise pace decides', () {
      for (final hr in [null, HrVerdict.onTarget]) {
        for (final pace in SplitVerdict.values) {
          expect(combinedSplitVerdict(pace, hr), (pace, SplitVerdictReason.pace));
        }
      }
    });

    test('heart rate on target decides only without a pace verdict', () {
      expect(combinedSplitVerdict(null, HrVerdict.onTarget), (
        SplitVerdict.onTarget,
        SplitVerdictReason.heartRate,
      ));
      expect(combinedSplitVerdict(null, null), isNull);
    });
  });
}
