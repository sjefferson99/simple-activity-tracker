// Replays real captured GPX files (with sat:pressure_hpa) through the live
// grade adjusted pace path (issue #271): MetricsEngine for distance, then
// LiveGapTracker on each fix's barometric height, exactly as
// LiveRunController feeds them. Prints, per file, the live gradient's spread
// and the activity's and each 1 km split's GAP against actual pace, so the
// live figures can be checked for noise and compared with the server's
// analysis of the same file.
//
// Usage (from mobile/): dart run tool/replay_gap.dart [--json] <path.gpx>...
// --json prints one JSON line per file instead (for comparing with the
// server's figures).
//
// ignore_for_file: avoid_print — a CLI diagnostic tool's whole job is to
// print its findings.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:simple_activity_tracker/domain/models/live_metrics.dart';
import 'package:simple_activity_tracker/domain/models/track_point.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/grade_adjusted_pace.dart';
import 'package:simple_activity_tracker/domain/tracking/metrics_engine.dart';

void main(List<String> args) {
  final asJson = args.contains('--json');
  final paths = args.where((a) => !a.startsWith('--')).toList();
  if (paths.isEmpty) {
    stderr.writeln('Usage: dart run tool/replay_gap.dart [--json] <path.gpx>...');
    exit(1);
  }
  for (final path in paths) {
    _replay(path, asJson: asJson);
  }
}

void _replay(String path, {required bool asJson}) {
  final xml = File(path).readAsStringSync();
  final engine = MetricsEngine(mode: ActivityMode.running);
  final tracker = LiveGapTracker();
  final gradients = <double>[];
  late LiveMetrics metrics;
  LiveGap? gap;
  final splitGaps = <double?>[];

  var segmentIndex = 0;
  for (final segment in _segments(xml)) {
    if (segmentIndex++ > 0) {
      engine.resetSegmentAnchor();
      tracker.resetAnchor();
    }
    for (final point in segment) {
      engine.addPoint(point);
      final hpa = point.pressureHpa;
      metrics = engine.metrics;
      tracker.add(
        metrics.distanceMeters,
        hpa == null ? null : pressureAltitudeMeters(hpa),
      );
      final g = tracker.gradient;
      if (g != null) gradients.add(g);
      final last = metrics.lastCompletedSplit;
      gap = tracker.snapshot(
        distanceMeters: metrics.distanceMeters,
        splitStartDistanceMeters:
            metrics.distanceMeters - metrics.currentSplitDistanceMeters,
        currentSplitElapsed: metrics.currentSplitElapsed,
        movingElapsed: metrics.elapsed,
        lastSplitDistanceMeters: last?.distanceMeters,
        lastSplitDuration: last?.duration,
      );
      // Record each split's GAP the moment it completes.
      while (splitGaps.length < metrics.completedSplits.length) {
        splitGaps.add(gap?.lastSplitSpeedMps);
      }
    }
  }

  final name = path.split(RegExp(r'[\\/]')).last;
  if (gap == null) {
    print('$name: no barometer readings');
    return;
  }
  final sd = math.sqrt(
    gradients.map((g) => g * g).reduce((a, b) => a + b) / gradients.length,
  );
  double share(double over) =>
      gradients.where((g) => g.abs() > over).length / gradients.length;
  final avg = metrics.avgSpeedMps;
  final avgGap = gap.avgSpeedMps;

  if (asJson) {
    print(
      jsonEncode({
        'file': name,
        'distance_m': metrics.distanceMeters,
        'avg_speed_mps': avg,
        'avg_gap_speed_mps': avgGap,
        'gradient_rms': sd,
        'splits': [
          for (final (i, s) in metrics.completedSplits.indexed)
            {'avg_speed_mps': s.avgSpeedMps, 'gap_speed_mps': splitGaps[i]},
        ],
      }),
    );
    return;
  }

  String pace(double? mps) {
    if (mps == null || mps <= 0) return '--:--';
    final s = (1000 / mps).round();
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  print(
    '$name: ${(metrics.distanceMeters / 1000).toStringAsFixed(2)} km, '
    'pace ${pace(avg)} GAP ${pace(avgGap)} '
    '(${((avgGap! / avg! - 1) * 100).toStringAsFixed(1)}%), '
    'gradient rms ${(sd * 100).toStringAsFixed(2)}%, '
    '>2% ${(share(0.02) * 100).toStringAsFixed(0)}% of fixes, '
    '>5% ${(share(0.05) * 100).toStringAsFixed(1)}%',
  );
  for (final (i, s) in metrics.completedSplits.indexed) {
    final g = splitGaps[i];
    print(
      '  split ${s.index}: pace ${pace(s.avgSpeedMps)} GAP ${pace(g)}'
      '${g == null ? '' : ' (${((g / s.avgSpeedMps - 1) * 100).toStringAsFixed(1)}%)'}',
    );
  }
}

String? _tag(String xml, String tag) =>
    RegExp('<$tag>(.*?)</$tag>').firstMatch(xml)?.group(1);

Iterable<List<TrackPoint>> _segments(String xml) sync* {
  final segmentPattern = RegExp(r'<trkseg>(.*?)</trkseg>', dotAll: true);
  final pointPattern = RegExp(
    r'<trkpt lat="([^"]+)" lon="([^"]+)">(.*?)</trkpt>',
    dotAll: true,
  );
  for (final segment in segmentPattern.allMatches(xml)) {
    yield [
      for (final m in pointPattern.allMatches(segment.group(1)!))
        TrackPoint(
          latitude: double.parse(m.group(1)!),
          longitude: double.parse(m.group(2)!),
          elevationMeters: double.tryParse(_tag(m.group(3)!, 'ele') ?? ''),
          timestamp: DateTime.parse(_tag(m.group(3)!, 'time')!),
          accuracyMeters:
              double.tryParse(_tag(m.group(3)!, 'sat:accuracy') ?? '') ?? 9999,
          hasAccuracy: _tag(m.group(3)!, 'sat:has_accuracy') == 'true',
          speedMps: double.tryParse(_tag(m.group(3)!, 'sat:speed') ?? ''),
          hasSpeed: _tag(m.group(3)!, 'sat:has_speed') == 'true',
          pressureHpa: double.tryParse(
            _tag(m.group(3)!, 'sat:pressure_hpa') ?? '',
          ),
        ),
    ];
  }
}
