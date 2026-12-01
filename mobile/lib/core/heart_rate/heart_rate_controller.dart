import 'dart:async';
import 'dart:math' show min;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:meta/meta.dart';

import 'heart_rate_measurement.dart';
import 'heart_rate_service.dart';
import 'paired_strap_store.dart';
import 'universal_ble_heart_rate_service.dart';

/// A reading older than this no longer counts as the current heart rate: the
/// strap sends about one a second, so a gap this long means it has lost skin
/// contact or is about to drop the connection.
const heartRateStaleAfter = Duration(seconds: 5);

enum StrapConnection {
  /// No strap paired.
  none,
  disconnected,
  connecting,
  connected,
}

class HeartRateState {
  final PairedStrap? strap;
  final StrapConnection connection;
  final HeartRateMeasurement? latest;
  final DateTime? latestAt;
  final int? batteryPercent;

  const HeartRateState({
    this.strap,
    this.connection = StrapConnection.none,
    this.latest,
    this.latestAt,
    this.batteryPercent,
  });

  bool get isConnected => connection == StrapConnection.connected;

  /// Paired, but not connected: what the subtle "strap not connected" hint
  /// at the start of an activity keys off.
  bool get isPairedButNotConnected => strap != null && !isConnected;

  /// The current bpm, or null when not connected or the last reading is
  /// older than [heartRateStaleAfter].
  int? bpmAt(DateTime now) {
    final reading = latest;
    final at = latestAt;
    if (!isConnected || reading == null || at == null) return null;
    return now.difference(at) <= heartRateStaleAfter ? reading.bpm : null;
  }

  HeartRateState _with({
    StrapConnection? connection,
    HeartRateMeasurement? latest,
    DateTime? latestAt,
    int? batteryPercent,
  }) => HeartRateState(
    strap: strap,
    connection: connection ?? this.connection,
    latest: latest ?? this.latest,
    latestAt: latestAt ?? this.latestAt,
    batteryPercent: batteryPercent ?? this.batteryPercent,
  );
}

final heartRateServiceProvider = Provider<HeartRateService>(
  (ref) => UniversalBleHeartRateService(),
);

final heartRateControllerProvider =
    NotifierProvider<HeartRateController, HeartRateState>(
      HeartRateController.new,
    );

/// Owns the paired heart rate strap: remembers it, connects to it, keeps
/// reconnecting with a backoff when it drops (strap taken off, out of range,
/// Bluetooth toggled), and holds the latest reading and battery level.
///
/// Reconnects quietly: a strap dropping out mid-activity only makes the
/// heart rate tile disappear, never an alert (issue #243).
class HeartRateController extends Notifier<HeartRateState> {
  @visibleForTesting
  Duration connectTimeout = const Duration(seconds: 20);

  /// Waits between failed connection attempts; the last repeats.
  @visibleForTesting
  List<Duration> retryDelays = const [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(seconds: 60),
  ];

  @visibleForTesting
  Duration batteryPollInterval = const Duration(minutes: 5);

  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// Bumped by pair/forget/dispose. Async work started under an older
  /// session sees the mismatch and stops instead of touching [state].
  int _session = 0;
  int? _loopSession;
  int _attempt = 0;

  /// Bumped whenever the link to the strap is lost, so a connection still
  /// being set up (subscribing) can tell it dropped part-way.
  int _linkId = 0;
  bool _disposed = false;

  Timer? _retryTimer;
  Completer<void>? _retryWait;
  Timer? _batteryTimer;
  StreamSubscription<HeartRateMeasurement>? _measurements;
  StreamSubscription<bool>? _connectionChanges;

  HeartRateService get _service => ref.read(heartRateServiceProvider);

  @override
  HeartRateState build() {
    ref.onDispose(() {
      _disposed = true;
      _session++;
      _wakeRetry();
      _teardownLink();
    });
    unawaited(_load());
    return const HeartRateState();
  }

  Future<void> _load() async {
    final PairedStrap? strap;
    try {
      strap = await ref.read(pairedStrapStoreProvider).load();
    } catch (_) {
      return;
    }
    // A pair() made while this was loading wins.
    if (strap == null || _disposed || state.strap != null) return;
    state = HeartRateState(
      strap: strap,
      connection: StrapConnection.disconnected,
    );
    // Never prompt for Bluetooth permission at launch: reconnect only if it
    // was already granted (it was, if a strap got paired).
    if (await _service.checkAvailability() == HeartRateAvailability.ready) {
      unawaited(_connectLoop());
    }
  }

  /// Asks for Bluetooth permission if needed and reports availability.
  Future<HeartRateAvailability> requestAvailability() =>
      _service.requestAvailability();

  /// Remembers [device] as the strap to use, replacing any other, and
  /// connects to it.
  Future<void> pair(HeartRateDeviceInfo device) async {
    final previous = state.strap;
    _startNewSession();
    if (previous != null) await _service.disconnect(previous.id);
    final strap = PairedStrap(id: device.id, name: device.name);
    state = HeartRateState(
      strap: strap,
      connection: StrapConnection.disconnected,
    );
    try {
      await ref.read(pairedStrapStoreProvider).save(strap);
    } catch (_) {
      // Still usable for this session; it just won't be remembered.
    }
    unawaited(_connectLoop());
  }

  /// Disconnects and forgets the strap.
  Future<void> forget() async {
    final previous = state.strap;
    _startNewSession();
    state = const HeartRateState();
    if (previous != null) await _service.disconnect(previous.id);
    try {
      await ref.read(pairedStrapStoreProvider).clear();
    } catch (_) {
      // Nothing more to do.
    }
  }

  /// Tries to connect straight away instead of waiting out the backoff, e.g.
  /// when an activity starts or the user taps Reconnect.
  void reconnectNow() {
    if (state.strap == null || state.isConnected) return;
    _attempt = 0;
    if (_loopSession == _session) {
      _wakeRetry();
    } else {
      unawaited(_connectLoop());
    }
  }

  Future<int?> readRssi() async {
    final strap = state.strap;
    if (strap == null || !state.isConnected) return null;
    return _service.readRssi(strap.id);
  }

  void _startNewSession() {
    _session++;
    _attempt = 0;
    _wakeRetry();
    _teardownLink();
  }

  Future<void> _connectLoop() async {
    final session = _session;
    if (_loopSession == session) return;
    _loopSession = session;
    try {
      while (!_disposed && session == _session) {
        final strap = state.strap;
        if (strap == null || state.isConnected) return;
        state = state._with(connection: StrapConnection.connecting);
        try {
          await _service.connect(strap.id, timeout: connectTimeout);
          if (session != _session) {
            await _service.disconnect(strap.id);
            return;
          }
          await _startLink(strap, session);
          _attempt = 0;
          return;
        } catch (_) {
          if (session != _session) return;
          _teardownLink();
          // Connected but then failed to subscribe (or dropped while
          // subscribing): close the platform's link before retrying, or a
          // half-open connection lingers and blocks the next attempt.
          await _service.disconnect(strap.id);
          if (session != _session) return;
          state = state._with(connection: StrapConnection.disconnected);
        }
        final delay = retryDelays[min(_attempt, retryDelays.length - 1)];
        _attempt++;
        await _sleep(delay);
      }
    } finally {
      if (_loopSession == session) _loopSession = null;
    }
  }

  Future<void> _startLink(PairedStrap strap, int session) async {
    final link = ++_linkId;
    bool stillLinked() => session == _session && link == _linkId;
    _connectionChanges = _service.connectionChanges(strap.id).listen((
      connected,
    ) {
      if (!connected && stillLinked()) _onDisconnected();
    });
    final readings = await _service.subscribeHeartRate(strap.id);
    if (session != _session) return;
    // Dropped while subscribing: fail so the connect loop cleans up and
    // retries, rather than reporting a dead link as connected.
    if (!stillLinked()) {
      throw StateError('strap disconnected while subscribing');
    }
    _measurements = readings.listen((reading) {
      if (!stillLinked()) return;
      state = state._with(latest: reading, latestAt: now());
    });
    state = state._with(connection: StrapConnection.connected);
    unawaited(_refreshBattery(strap, session));
    _batteryTimer = Timer.periodic(
      batteryPollInterval,
      (_) => _refreshBattery(strap, session),
    );
  }

  Future<void> _refreshBattery(PairedStrap strap, int session) async {
    final percent = await _service.readBatteryPercent(strap.id);
    if (percent == null || session != _session || !state.isConnected) return;
    state = state._with(batteryPercent: percent);
  }

  void _onDisconnected() {
    _linkId++;
    // Still setting up: _startLink sees the new link id and fails, so the
    // connect loop retries.
    if (!state.isConnected) return;
    _teardownLink();
    final strap = state.strap;
    // The last reading goes too, so nothing stale can be shown or recorded.
    state = HeartRateState(
      strap: strap,
      connection: StrapConnection.disconnected,
      batteryPercent: state.batteryPercent,
    );
    unawaited(_connectLoop());
  }

  void _teardownLink() {
    _batteryTimer?.cancel();
    _batteryTimer = null;
    unawaited(_measurements?.cancel());
    _measurements = null;
    unawaited(_connectionChanges?.cancel());
    _connectionChanges = null;
  }

  Future<void> _sleep(Duration delay) {
    final wait = Completer<void>();
    _retryWait = wait;
    _retryTimer = Timer(delay, () {
      if (!wait.isCompleted) wait.complete();
    });
    return wait.future;
  }

  void _wakeRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
    final wait = _retryWait;
    _retryWait = null;
    if (wait != null && !wait.isCompleted) wait.complete();
  }
}
