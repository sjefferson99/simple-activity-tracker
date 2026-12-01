import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:meta/meta.dart';

import '../../core/heart_rate/heart_rate_controller.dart';
import '../../core/heart_rate/heart_rate_service.dart';

class StrapScanState {
  final bool scanning;

  /// Straps seen so far, strongest signal first.
  final List<HeartRateDeviceInfo> found;

  /// Why scanning couldn't start, if it couldn't.
  final HeartRateAvailability? problem;

  /// Set when the scan itself failed after starting.
  final bool failed;

  /// A scan ran to completion and saw nothing.
  final bool finishedEmpty;

  const StrapScanState({
    this.scanning = false,
    this.found = const [],
    this.problem,
    this.failed = false,
    this.finishedEmpty = false,
  });
}

/// Scans for heart rate straps while the Connected devices screen is open.
/// Auto-disposed with the screen, which also stops any scan in progress.
final strapScanControllerProvider =
    NotifierProvider.autoDispose<StrapScanController, StrapScanState>(
      StrapScanController.new,
    );

class StrapScanController extends Notifier<StrapScanState> {
  /// Long enough for a strap that's just been put on to start advertising;
  /// scanning drains the battery, so it doesn't run indefinitely.
  @visibleForTesting
  Duration scanDuration = const Duration(seconds: 30);

  StreamSubscription<HeartRateDeviceInfo>? _scan;
  Timer? _stopTimer;

  @override
  StrapScanState build() {
    ref.onDispose(_cancel);
    return const StrapScanState();
  }

  Future<void> start() async {
    if (state.scanning) return;
    final availability = await ref
        .read(heartRateControllerProvider.notifier)
        .requestAvailability();
    if (!ref.mounted) return;
    if (availability != HeartRateAvailability.ready) {
      state = StrapScanState(problem: availability);
      return;
    }
    final seen = <String, HeartRateDeviceInfo>{};
    state = const StrapScanState(scanning: true);
    _scan = ref
        .read(heartRateServiceProvider)
        .scan()
        .listen(
          (device) {
            seen[device.id] = device;
            final sorted = seen.values.toList()
              ..sort((a, b) => (b.rssi ?? -999).compareTo(a.rssi ?? -999));
            state = StrapScanState(scanning: true, found: sorted);
          },
          onError: (Object _) {
            _cancel();
            state = StrapScanState(found: state.found, failed: true);
          },
        );
    _stopTimer = Timer(scanDuration, stop);
  }

  void stop() {
    if (!state.scanning) return;
    _cancel();
    if (!ref.mounted) return;
    state = StrapScanState(
      found: state.found,
      finishedEmpty: state.found.isEmpty,
    );
  }

  void _cancel() {
    _stopTimer?.cancel();
    _stopTimer = null;
    unawaited(_scan?.cancel());
    _scan = null;
  }
}
