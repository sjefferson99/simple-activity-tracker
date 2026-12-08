import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:meta/meta.dart';

import '../../core/ble/ble_sensor_controller.dart';
import '../../core/ble/ble_sensor_service.dart';
import '../../core/cadence/cadence_sensor_controller.dart';
import '../../core/heart_rate/heart_rate_controller.dart';
import '../../core/speed/speed_sensor_controller.dart';
import 'sensor_kind.dart';

class SensorScanState {
  final bool scanning;

  /// Sensors seen so far, strongest signal first.
  final List<BleDeviceInfo> found;

  /// Why scanning couldn't start, if it couldn't.
  final BleAvailability? problem;

  /// Set when the scan itself failed after starting.
  final bool failed;

  /// A scan ran to completion and saw nothing.
  final bool finishedEmpty;

  const SensorScanState({
    this.scanning = false,
    this.found = const [],
    this.problem,
    this.failed = false,
    this.finishedEmpty = false,
  });
}

/// Scans for one kind of sensor while the Connected devices screen is open.
/// Auto-disposed with the screen, which also stops any scan in progress.
final sensorScanControllerProvider = NotifierProvider.autoDispose
    .family<SensorScanController, SensorScanState, SensorKind>(
      SensorScanController.new,
    );

/// The paired sensors' ids, joined: changes exactly when one is added or
/// forgotten.
ProviderListenable<String> _pairedIds(SensorKind kind) => switch (kind) {
  SensorKind.heartRate => heartRateControllerProvider.select(_ids),
  SensorKind.cadence => cadenceSensorControllerProvider.select(_ids),
  SensorKind.speed => speedSensorControllerProvider.select(_ids),
};

String _ids(BleSensorState<Object?> state) =>
    state.paired.map((s) => s.id).join(',');

class SensorScanController extends Notifier<SensorScanState> {
  final SensorKind kind;

  SensorScanController(this.kind);

  /// Long enough for a sensor that's just been woken to start advertising;
  /// scanning drains the battery, so it doesn't run indefinitely.
  @visibleForTesting
  Duration scanDuration = const Duration(seconds: 30);

  StreamSubscription<BleDeviceInfo>? _scan;
  Timer? _stopTimer;

  @override
  SensorScanState build() {
    ref.onDispose(_cancel);
    // A sensor added or forgotten makes the last scan's list stale (a
    // forgotten sensor would still be offered): clear it, so what's listed
    // always matches what a fresh scan would show against the pairings.
    ref.listen(_pairedIds(kind), (_, _) {
      if (!state.scanning) state = const SensorScanState();
    });
    return const SensorScanState();
  }

  Future<void> start() async {
    if (state.scanning) return;
    final sensors = kind.controller(ref);
    final availability = await sensors.requestAvailability();
    if (!ref.mounted) return;
    if (availability != BleAvailability.ready) {
      state = SensorScanState(problem: availability);
      return;
    }
    final seen = <String, BleDeviceInfo>{};
    state = const SensorScanState(scanning: true);
    _scan = sensors.scan().listen(
      (device) {
        seen[device.id] = device;
        final sorted = seen.values.toList()
          ..sort((a, b) => (b.rssi ?? -999).compareTo(a.rssi ?? -999));
        state = SensorScanState(scanning: true, found: sorted);
      },
      onError: (Object _) {
        _cancel();
        state = SensorScanState(found: state.found, failed: true);
      },
    );
    _stopTimer = Timer(scanDuration, stop);
  }

  void stop() {
    if (!state.scanning) return;
    _cancel();
    if (!ref.mounted) return;
    state = SensorScanState(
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
