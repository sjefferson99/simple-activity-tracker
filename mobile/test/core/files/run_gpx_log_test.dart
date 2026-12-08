import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gpx/gpx.dart';
import 'package:simple_activity_tracker/core/files/run_gpx_log.dart';
import 'package:simple_activity_tracker/domain/models/track_point.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/run_clock.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart'
    show SplitKind, SplitPreference;

const _defaultSplitPlan = SplitPlan.defaultPlan;

TrackPoint _point(double lat, double lon, DateTime time) => TrackPoint(
  latitude: lat,
  longitude: lon,
  timestamp: time,
  accuracyMeters: 5,
);

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('run_gpx_log_test');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('flush writes a valid GPX file with the accepted points', () async {
    final file = File('${tempDir.path}/run.gpx');
    final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.running);
    final start = DateTime(2026, 1, 1, 9, 0, 0);

    log.addPoint(_point(51.5, -0.1, start));
    log.addPoint(_point(51.51, -0.11, start.add(const Duration(seconds: 10))));
    await log.flush();

    expect(await file.exists(), isTrue);
    final gpx = GpxReader().fromString(await file.readAsString());
    expect(gpx.trks, hasLength(1));
    expect(gpx.trks.first.trksegs, hasLength(1));
    expect(gpx.trks.first.trksegs.first.trkpts, hasLength(2));
    expect(gpx.trks.first.trksegs.first.trkpts.first.lat, 51.5);
  });

  test('startNewSegment begins a new trkseg for the next points', () async {
    final file = File('${tempDir.path}/run.gpx');
    final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.running);
    final start = DateTime(2026, 1, 1, 9, 0, 0);

    log.addPoint(_point(51.5, -0.1, start));
    log.startNewSegment();
    log.addPoint(_point(51.6, -0.2, start.add(const Duration(minutes: 5))));
    await log.finalizeAndFlush();

    final gpx = GpxReader().fromString(await file.readAsString());
    expect(gpx.trks.first.trksegs, hasLength(2));
    expect(gpx.trks.first.trksegs[0].trkpts, hasLength(1));
    expect(gpx.trks.first.trksegs[1].trkpts, hasLength(1));
  });

  test(
    'finalizeAndFlush drops empty segments (e.g. an unused pause gap)',
    () async {
      final file = File('${tempDir.path}/run.gpx');
      final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.running);
      final start = DateTime(2026, 1, 1, 9, 0, 0);

      log.addPoint(_point(51.5, -0.1, start));
      log.startNewSegment(); // never receives a point (e.g. pause then stop)
      await log.finalizeAndFlush();

      final gpx = GpxReader().fromString(await file.readAsString());
      expect(gpx.trks.first.trksegs, hasLength(1));
    },
  );

  test(
    'concurrent flushes do not clobber each other and keep every point',
    () async {
      final file = File('${tempDir.path}/run.gpx');
      final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.running);
      final start = DateTime(2026, 1, 1, 9, 0, 0);

      log.addPoint(_point(51.5, -0.1, start));
      // Kick off a periodic-style flush and immediately finalize, the exact
      // overlap that previously raced on the shared .tmp path.
      final periodic = log.flush();
      log.addPoint(
        _point(51.51, -0.11, start.add(const Duration(seconds: 10))),
      );
      final finalFlush = log.finalizeAndFlush();

      await Future.wait([periodic, finalFlush]);

      final gpx = GpxReader().fromString(await file.readAsString());
      final points = gpx.trks
          .expand((t) => t.trksegs)
          .expand((s) => s.trkpts)
          .toList();
      expect(points, hasLength(2));
    },
  );

  test(
    'addPoint writes accuracy/speed diagnostics as GPX extensions',
    () async {
      final file = File('${tempDir.path}/run.gpx');
      final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.running);
      final start = DateTime(2026, 1, 1, 9, 0, 0);

      log.addPoint(
        TrackPoint(
          latitude: 51.5,
          longitude: -0.1,
          timestamp: start,
          accuracyMeters: 12.5,
          hasAccuracy: true,
          speedMps: 1.7,
          hasSpeed: true,
        ),
      );
      log.addPoint(
        TrackPoint(
          latitude: 51.51,
          longitude: -0.11,
          timestamp: start.add(const Duration(seconds: 1)),
          accuracyMeters: 40,
          hasAccuracy: false,
          hasSpeed: false,
        ),
      );
      await log.flush();

      final gpx = GpxReader().fromString(await file.readAsString());
      final points = gpx.trks.first.trksegs.first.trkpts;
      expect(points, hasLength(2));

      expect(points[0].extensions['sat:accuracy'], '12.5');
      expect(points[0].extensions['sat:has_accuracy'], 'true');
      expect(points[0].extensions['sat:speed'], '1.7');
      expect(points[0].extensions['sat:has_speed'], 'true');

      expect(points[1].extensions['sat:accuracy'], '40.0');
      expect(points[1].extensions['sat:has_accuracy'], 'false');
      expect(points[1].extensions.containsKey('sat:speed'), isFalse);
      expect(points[1].extensions['sat:has_speed'], 'false');
    },
  );

  test(
    'flush writes the split preference as a root-level GPX extension',
    () async {
      final file = File('${tempDir.path}/run.gpx');
      final log = RunGpxLog(
        file,
        const SplitPlan(
          base: SplitPreference(kind: SplitKind.timeMin, value: 5),
        ),
        ActivityMode.running,
      );
      final start = DateTime(2026, 1, 1, 9, 0, 0);

      log.addPoint(_point(51.5, -0.1, start));
      await log.flush();

      final gpx = GpxReader().fromString(await file.readAsString());
      expect(gpx.extensions['sat:split_type'], 'time_min');
      expect(gpx.extensions['sat:split_value'], '5');
    },
  );

  test(
    'a plain rolling plan with no target writes no split_target/split_plan extensions',
    () async {
      final file = File('${tempDir.path}/run.gpx');
      final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.running);
      final start = DateTime(2026, 1, 1, 9, 0, 0);

      log.addPoint(_point(51.5, -0.1, start));
      await log.flush();

      final gpx = GpxReader().fromString(await file.readAsString());
      expect(gpx.extensions.containsKey('sat:split_target'), isFalse);
      expect(gpx.extensions.containsKey('sat:split_plan'), isFalse);
      expect(gpx.extensions['sat:split_targets_as'], 'pace');
    },
  );

  test(
    'a rolling plan with a target writes sat:split_target, not sat:split_plan',
    () async {
      final file = File('${tempDir.path}/run.gpx');
      final log = RunGpxLog(
        file,
        const SplitPlan(
          base: SplitPreference.defaultPreference,
          rollingTargetSpeedMps: 3.0,
          targetsAsPace: false,
        ),
        ActivityMode.running,
      );
      final start = DateTime(2026, 1, 1, 9, 0, 0);

      log.addPoint(_point(51.5, -0.1, start));
      await log.flush();

      final gpx = GpxReader().fromString(await file.readAsString());
      expect(gpx.extensions['sat:split_target'], '3.0');
      expect(gpx.extensions.containsKey('sat:split_plan'), isFalse);
      expect(gpx.extensions['sat:split_targets_as'], 'speed');
    },
  );

  test(
    'a custom plan writes sat:split_plan, not sat:split_target',
    () async {
      final file = File('${tempDir.path}/run.gpx');
      final log = RunGpxLog(
        file,
        const SplitPlan(
          base: SplitPreference.defaultPreference,
          customSplits: [
            PlannedSplit(size: 400, targetSpeedMps: 3.5),
            PlannedSplit(size: 200),
          ],
        ),
        ActivityMode.running,
      );
      final start = DateTime(2026, 1, 1, 9, 0, 0);

      log.addPoint(_point(51.5, -0.1, start));
      await log.flush();

      final gpx = GpxReader().fromString(await file.readAsString());
      expect(gpx.extensions['sat:split_plan'], '400@3.5;200');
      expect(gpx.extensions.containsKey('sat:split_target'), isFalse);
    },
  );

  test(
    'cycling omits every split extension even with a configured split plan (#109)',
    () async {
      final file = File('${tempDir.path}/run.gpx');
      final log = RunGpxLog(
        file,
        const SplitPlan(
          base: SplitPreference(kind: SplitKind.timeMin, value: 1),
          customSplits: [PlannedSplit(size: 400, targetSpeedMps: 3.5)],
        ),
        ActivityMode.cycling,
      );
      final start = DateTime(2026, 1, 1, 9, 0, 0);

      log.addPoint(_point(51.5, -0.1, start));
      await log.flush();

      final gpx = GpxReader().fromString(await file.readAsString());
      expect(gpx.extensions.containsKey('sat:split_type'), isFalse);
      expect(gpx.extensions.containsKey('sat:split_value'), isFalse);
      expect(gpx.extensions.containsKey('sat:split_target'), isFalse);
      expect(gpx.extensions.containsKey('sat:split_plan'), isFalse);
      expect(gpx.extensions.containsKey('sat:split_targets_as'), isFalse);
    },
  );

  test(
    'walking includes split extensions, same as running (issue #129)',
    () async {
      final file = File('${tempDir.path}/run.gpx');
      final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.walking);
      final start = DateTime(2026, 1, 1, 9, 0, 0);

      log.addPoint(_point(51.5, -0.1, start));
      await log.flush();

      final gpx = GpxReader().fromString(await file.readAsString());
      expect(gpx.extensions.containsKey('sat:split_type'), isTrue);
      expect(gpx.extensions.containsKey('sat:split_value'), isTrue);
    },
  );

  test('flush is crash-safe: an interrupted temp write leaves the prior file intact', () async {
    final file = File('${tempDir.path}/run.gpx');
    final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.running);
    final start = DateTime(2026, 1, 1, 9, 0, 0);

    log.addPoint(_point(51.5, -0.1, start));
    await log.flush();
    final firstFlushContent = await file.readAsString();

    // Simulate a crash mid-write by leaving a stray temp file behind â€”
    // the real target file must still be the last successfully flushed one.
    await File('${file.path}.tmp').writeAsString('not valid xml, mid-write');

    expect(await file.readAsString(), firstFlushContent);
  });

  group('sat:clock_spans (issue #161)', () {
    test(
      'records each run of the clock, an unfinished one with no end',
      () async {
        final file = File('${tempDir.path}/run.gpx');
        final start = DateTime.utc(2026, 1, 1, 9);
        final clock = RunClock(startedAt: start)
          ..pause(start.add(const Duration(seconds: 90)))
          ..resume(start.add(const Duration(seconds: 100, milliseconds: 250)));
        final log = RunGpxLog(
          file,
          _defaultSplitPlan,
          ActivityMode.running,
          clock: clock,
        );
        log.addPoint(_point(51.5, -0.1, start.add(const Duration(seconds: 5))));
        await log.flush();

        final gpx = GpxReader().fromString(await file.readAsString());
        expect(
          gpx.extensions['sat:clock_spans'],
          '2026-01-01T09:00:00.000Z/2026-01-01T09:01:30.000Z;'
          '2026-01-01T09:01:40.250Z/',
        );
      },
    );

    test('is left out when there is no clock', () async {
      final file = File('${tempDir.path}/run.gpx');
      final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.running);
      log.addPoint(_point(51.5, -0.1, DateTime.utc(2026, 1, 1, 9)));
      await log.flush();

      expect(await file.readAsString(), isNot(contains('clock_spans')));
    });
  });

  test('heart rate is written as Garmin gpxtpx:hr, only where present (issue #243)', () async {
    final file = File('${tempDir.path}/run.gpx');
    final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.running);
    final start = DateTime.utc(2026, 1, 1, 9);

    log.addPoint(_point(51.5, -0.1, start).withHeartRate(131));
    log.addPoint(_point(51.51, -0.1, start.add(const Duration(seconds: 1))));
    await log.flush();

    final xml = await file.readAsString();
    expect(
      xml,
      contains('xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1"'),
    );
    expect(xml, contains('<gpxtpx:hr>131</gpxtpx:hr>'));
    // The sat: diagnostics are still there alongside it.
    expect(xml, contains('<sat:accuracy>'));

    final points = GpxReader().fromString(xml).trks.single.trksegs.single.trkpts;
    expect(points[0].typedExtensions?.garmin?.trackPointV1?.heartRate, 131);
    expect(points[1].typedExtensions?.garmin?.trackPointV1?.heartRate, isNull);
  });

  test('cadence is written as Garmin gpxtpx:cad, after hr and only where present '
      '(issue #253)', () async {
    final file = File('${tempDir.path}/run.gpx');
    final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.running);
    final start = DateTime.utc(2026, 1, 1, 9);
    TrackPoint at(int s, {int? hr, int? cadence}) => TrackPoint(
      latitude: 51.5 + s * 0.0001,
      longitude: -0.1,
      timestamp: start.add(Duration(seconds: s)),
      accuracyMeters: 5,
      heartRateBpm: hr,
      cadence: cadence,
    );

    log.addPoint(at(0, hr: 131, cadence: 86));
    log.addPoint(at(1, cadence: 87));
    log.addPoint(at(2));
    await log.flush();

    final xml = await file.readAsString();
    expect(
      xml,
      contains('xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1"'),
    );
    expect(
      xml.replaceAll(RegExp(r'\s'), ''),
      contains('<gpxtpx:hr>131</gpxtpx:hr><gpxtpx:cad>86</gpxtpx:cad>'),
    );

    final points = GpxReader().fromString(xml).trks.single.trksegs.single.trkpts;
    expect(
      points.map((p) => p.typedExtensions?.garmin?.trackPointV1?.cadence),
      [86, 87, null],
    );
    expect(points[1].typedExtensions?.garmin?.trackPointV1?.heartRate, isNull);
  });

  test('a file with no heart rate declares no Garmin namespace', () async {
    final file = File('${tempDir.path}/run.gpx');
    final log = RunGpxLog(file, _defaultSplitPlan, ActivityMode.running);
    log.addPoint(_point(51.5, -0.1, DateTime.utc(2026, 1, 1, 9)));
    await log.flush();
    expect(await file.readAsString(), isNot(contains('gpxtpx')));
  });
}
