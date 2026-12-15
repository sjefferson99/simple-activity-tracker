import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/domain/models/current_split_info.dart';
import 'package:simple_activity_tracker/domain/models/live_metrics.dart';
import 'package:simple_activity_tracker/domain/models/split.dart';
import 'package:simple_activity_tracker/domain/tracking/split_audio_cue.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';

CurrentSplitInfo _split({
  int index = 1,
  double? targetSpeedMps,
  int? plannedCount,
}) => CurrentSplitInfo(
  index: index,
  plannedCount: plannedCount,
  sizeKind: SplitSizeKind.distanceMeters,
  size: 1000,
  targetSpeedMps: targetSpeedMps,
);

/// Builds a [LiveMetrics] with just the fields [SplitAudioCueProcessor] and its
/// helpers actually read — everything else is a fixed, otherwise-irrelevant
/// value. [LiveMetrics.currentSplitVerdict] is stamped with the plain
/// verdict, as LiveRunController's tracker would with no hysteresis in play
/// (that's covered by live_split_verdict_test.dart).
LiveMetrics _metrics({
  required CurrentSplitInfo currentSplit,
  Duration currentSplitElapsed = Duration.zero,
  double currentSplitDistanceMeters = 0,
  List<Split> completedSplits = const [],
}) {
  final seconds = currentSplitElapsed.inMilliseconds / 1000;
  return LiveMetrics(
    elapsed: Duration.zero,
    distanceMeters: 0,
    avgSpeedMps: null,
    completedSplits: completedSplits,
    currentSplitElapsed: currentSplitElapsed,
    currentSplitDistanceMeters: currentSplitDistanceMeters,
    currentSplit: currentSplit,
    currentSplitVerdict: splitVerdict(
      avgSpeedMps: seconds <= 0 ? null : currentSplitDistanceMeters / seconds,
      targetSpeedMps: currentSplit.targetSpeedMps,
      elapsedInSplit: currentSplitElapsed,
    ),
  );
}

/// Feeds [ticks] in turn to a new processor, returning each tick's cue.
List<SplitAudioCue?> _cues(List<LiveMetrics> ticks) {
  final processor = SplitAudioCueProcessor();
  return [for (final tick in ticks) processor.next(tick)];
}

/// The cue for [current] after [previous] (no cue announced before it).
SplitAudioCue? _cue(LiveMetrics previous, LiveMetrics current) =>
    _cues([previous, current]).last;

void main() {
  const target = 3.0; // m/s
  // Past both the on-screen verdict grace and the audio grace.
  const pastGrace = Duration(seconds: 40);

  /// Split 1 at [elapsed], its average [factor] × the target.
  LiveMetrics at(Duration elapsed, double factor, {int index = 1}) => _metrics(
    currentSplit: _split(index: index, targetSpeedMps: target),
    currentSplitElapsed: elapsed,
    currentSplitDistanceMeters: elapsed.inMilliseconds / 1000 * target * factor,
  );

  Duration secs(int s) => Duration(seconds: s);

  group('SplitAudioCueProcessor', () {
    test('returns null with no previous metrics (first sample of a run)', () {
      final current = _metrics(currentSplit: _split());
      expect(SplitAudioCueProcessor().next(current), isNull);
    });

    test('returns null when nothing changed and nothing is off target', () {
      final processor = SplitAudioCueProcessor()
        ..next(at(pastGrace, 1))
        ..next(at(pastGrace + secs(1), 1));
      expect(processor.next(at(pastGrace + secs(2), 1)), isNull);
    });

    test(
      'split index incrementing produces splitChanged, carrying the new '
      'split (not the just-finished one\'s average, which the cue no '
      'longer needs — issue #125 follow-up removed the end-of-split '
      'summary in favour of announcing the new split\'s target)',
      () {
        final previous = _metrics(currentSplit: _split(index: 1));
        final current = _metrics(
          currentSplit: _split(index: 2, targetSpeedMps: target),
          completedSplits: [
            const Split(index: 1, duration: pastGrace, avgSpeedMps: 3.2, distanceMeters: 1000),
          ],
        );

        final cue = _cue(previous, current);
        expect(cue, isNotNull);
        expect(cue!.kind, SplitAudioCueKind.splitChanged);
        expect(cue.split.index, 2);
        expect(cue.split.targetSpeedMps, target);
        expect(cue.avgSpeedMps, isNull);
        expect(cue.rolledOntoRollingSplits, isFalse);
      },
    );

    group('rolledOntoRollingSplits', () {
      test(
        'true on the exact tick a custom plan\'s splits are exhausted',
        () {
          // A 2-split custom plan (plannedCount: 2): index 2 -> 3 is the
          // roll-on tick (3 == plannedCount + 1).
          final previous = _metrics(
            currentSplit: _split(index: 2, plannedCount: 2),
          );
          final current = _metrics(
            currentSplit: _split(index: 3, plannedCount: 2),
            completedSplits: [
              const Split(index: 1, duration: pastGrace, avgSpeedMps: 3.0, distanceMeters: 1000),
              const Split(index: 2, duration: pastGrace, avgSpeedMps: 3.0, distanceMeters: 1000),
            ],
          );

          expect(_cue(previous, current)!.rolledOntoRollingSplits, isTrue);
        },
      );

      test('false for an ordinary split boundary within a custom plan', () {
        final previous = _metrics(
          currentSplit: _split(index: 1, plannedCount: 3),
        );
        final current = _metrics(
          currentSplit: _split(index: 2, plannedCount: 3),
          completedSplits: [
            const Split(index: 1, duration: pastGrace, avgSpeedMps: 3.0, distanceMeters: 1000),
          ],
        );

        expect(_cue(previous, current)!.rolledOntoRollingSplits, isFalse);
      });

      test('false for a rolling plan (no plannedCount at all)', () {
        final previous = _metrics(currentSplit: _split(index: 1));
        final current = _metrics(
          currentSplit: _split(index: 2),
          completedSplits: [
            const Split(index: 1, duration: pastGrace, avgSpeedMps: 3.0, distanceMeters: 1000),
          ],
        );

        expect(_cue(previous, current)!.rolledOntoRollingSplits, isFalse);
      });

      test(
        'false for a later boundary after already rolling on (only the exact tick counts)',
        () {
          final previous = _metrics(
            currentSplit: _split(index: 3, plannedCount: 2),
          );
          final current = _metrics(
            currentSplit: _split(index: 4, plannedCount: 2),
            completedSplits: [
              const Split(index: 1, duration: pastGrace, avgSpeedMps: 3.0, distanceMeters: 1000),
              const Split(index: 2, duration: pastGrace, avgSpeedMps: 3.0, distanceMeters: 1000),
              const Split(index: 3, duration: pastGrace, avgSpeedMps: 3.0, distanceMeters: 1000),
            ],
          );

          expect(_cue(previous, current)!.rolledOntoRollingSplits, isFalse);
        },
      );
    });

    test(
      'a split index increment wins over a same-tick verdict change (D2)',
      () {
        // previous: split 1, too fast. current: split 2, no verdict data
        // yet — even if it had one, splitChanged must be what's returned.
        final previous = at(pastGrace, 1.2);
        final current = _metrics(
          currentSplit: _split(index: 2, targetSpeedMps: target),
          completedSplits: [
            const Split(
              index: 1,
              duration: pastGrace,
              avgSpeedMps: 3.6,
              distanceMeters: 1000,
              targetSpeedMps: target,
            ),
          ],
        );

        expect(_cue(previous, current)!.kind, SplitAudioCueKind.splitChanged);
      },
    );

    test('a verdict change inside the audio grace is silent (the tile still shows it)', () {
      const early = Duration(seconds: 15);
      final previous = at(early, 1);
      final current = at(early + secs(1), 1.5);
      expect(previous.currentSplitVerdict, SplitVerdict.onTarget);
      expect(current.currentSplitVerdict, SplitVerdict.tooFast);
      expect(_cue(previous, current), isNull);
    });

    test('crossing the audio grace announces the verdict already in force', () {
      // Already too fast (and showing red) before the audio grace — nothing
      // has been announced for this split yet, so it is news now.
      final previous = at(splitVerdictAudioGrace - secs(1), 1.2);
      expect(previous.currentSplitVerdict, SplitVerdict.tooFast);

      final cue = _cue(previous, at(splitVerdictAudioGrace, 1.2));
      expect(cue!.kind, SplitAudioCueKind.verdict);
      expect(cue.verdict, SplitVerdict.tooFast);
    });

    // Each transition: the first verdict is announced on crossing the audio
    // grace, the second once the minimum gap has passed.
    for (final (fromFactor, from, toFactor, to) in [
      (1.2, SplitVerdict.tooFast, 1.0, SplitVerdict.onTarget),
      (0.8, SplitVerdict.tooSlow, 1.0, SplitVerdict.onTarget),
      (1.0, SplitVerdict.onTarget, 1.5, SplitVerdict.tooFast),
      (1.0, SplitVerdict.onTarget, 0.5, SplitVerdict.tooSlow),
      (1.5, SplitVerdict.tooFast, 0.5, SplitVerdict.tooSlow),
    ]) {
      test('${from.name} -> ${to.name} produces a verdict(${to.name}) cue', () {
        final announced = splitVerdictAudioGrace;
        final changed = announced + splitVerdictMinCueGap;
        final cues = _cues([
          at(announced - secs(1), fromFactor),
          at(announced, fromFactor),
          at(changed, toFactor),
        ]);
        expect(cues[1]!.verdict, from);
        expect(cues[2]!.kind, SplitAudioCueKind.verdict);
        expect(cues[2]!.verdict, to);
      });
    }

    test('a verdict clearing to null (e.g. re-anchor) is silent, not a cue', () {
      // Moving time reset to zero (as a re-anchor/pause would do) — no speed
      // yet, so splitVerdict returns null again.
      expect(_cue(at(pastGrace, 1.5), at(Duration.zero, 1.5)), isNull);
    });

    test('the same verdict sustained across many ticks produces no cue after the first', () {
      final cues = _cues([
        for (var s = 29; s < 60; s++) at(secs(s), 1.5),
      ]);
      expect(cues.whereType<SplitAudioCue>().map((c) => c.verdict), [SplitVerdict.tooFast]);
    });
  });

  group('SplitAudioCueProcessor minimum gap between verdict cues (issue #316)', () {
    final first = splitVerdictAudioGrace;
    final gapEnds = first + splitVerdictMinCueGap;

    test('a change inside the gap is silent', () {
      final cues = _cues([
        at(first - secs(1), 1.2),
        at(first, 1.2),
        at(first + secs(5), 1.0),
        at(gapEnds - secs(1), 1.0),
      ]);
      expect(cues[1]!.verdict, SplitVerdict.tooFast);
      expect(cues.sublist(2), [null, null]);
    });

    test('a change inside the gap that still holds is announced when it ends', () {
      final cues = _cues([
        at(first - secs(1), 1.2),
        at(first, 1.2),
        at(first + secs(5), 1.0),
        at(gapEnds, 1.0),
      ]);
      expect(cues[3]!.verdict, SplitVerdict.onTarget);
    });

    test('a flip and back inside the gap makes no sound at all', () {
      // Too fast, back on target, too fast again: the last announced was
      // too fast, so nothing is news when the gap ends.
      final cues = _cues([
        at(first - secs(1), 1.2),
        at(first, 1.2),
        at(first + secs(2), 1.0),
        at(first + secs(10), 1.2),
        at(gapEnds, 1.2),
        at(gapEnds + secs(1), 1.2),
      ]);
      expect(cues[1]!.verdict, SplitVerdict.tooFast);
      expect(cues.sublist(2), everyElement(isNull));
    });

    test('a new split starts afresh: its first verdict is not held by the last split', () {
      final processor = SplitAudioCueProcessor()
        ..next(at(first - secs(1), 1.2))
        ..next(at(first, 1.2));
      expect(processor.next(at(Duration.zero, 1.2, index: 2))!.kind, SplitAudioCueKind.splitChanged);
      processor.next(at(first - secs(1), 1.2, index: 2));
      expect(processor.next(at(first, 1.2, index: 2))!.verdict, SplitVerdict.tooFast);
    });
  });

  group('SplitAudioCueProcessor repeats (issue #201)', () {
    final lastCue = splitVerdictAudioGrace;
    final due = lastCue + splitVerdictRepeatInterval;
    final justBefore = due - secs(1);

    for (final (factor, verdict) in [
      (1.2, SplitVerdict.tooFast),
      (0.8, SplitVerdict.tooSlow),
    ]) {
      SplitAudioCueProcessor announced() => SplitAudioCueProcessor()
        ..next(at(lastCue - secs(1), factor))
        ..next(at(lastCue, factor));

      test('$verdict repeats once the interval has passed since the last cue', () {
        final processor = announced()..next(at(justBefore, factor));
        final cue = processor.next(at(due, factor));
        expect(cue!.kind, SplitAudioCueKind.verdict);
        expect(cue.verdict, verdict);
        expect(cue.avgSpeedMps, closeTo(target * factor, 1e-9));
      });

      test('$verdict does not repeat before the interval', () {
        expect(announced().next(at(justBefore, factor)), isNull);
      });
    }

    test('back on target is never repeated', () {
      final processor = SplitAudioCueProcessor()
        ..next(at(lastCue - secs(1), 1.0))
        ..next(at(lastCue, 1.0));
      expect(processor.next(at(due, 1.0)), isNull);
    });
  });

  group('SplitAudioCueProcessor observe and reset', () {
    test('observe records a tick without a cue, and the next tick compares with it', () {
      final processor = SplitAudioCueProcessor()..observe(at(pastGrace, 1.2));
      expect(processor.next(at(Duration.zero, 1.2, index: 2))!.kind, SplitAudioCueKind.splitChanged);
    });

    test('reset forgets the previous tick and what was announced', () {
      final processor = SplitAudioCueProcessor()
        ..next(at(pastGrace - secs(1), 1.2))
        ..next(at(pastGrace, 1.2))
        ..reset();
      expect(processor.next(at(pastGrace + secs(1), 1.2)), isNull);
      expect(processor.next(at(pastGrace + secs(2), 1.2))!.verdict, SplitVerdict.tooFast);
    });
  });
}
