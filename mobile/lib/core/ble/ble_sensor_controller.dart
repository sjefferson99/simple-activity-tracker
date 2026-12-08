import 'dart:async';
import 'dart:math' show min;

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:meta/meta.dart';

import 'ble_sensor_service.dart';
import 'paired_sensor_store.dart';

/// At or below this battery % a sensor is flagged as low, so it gets
/// replaced before it dies mid-ride. Coin cells report coarsely and can drop
/// fast near the end.
const lowSensorBatteryPercent = 20;

enum SensorConnection {
  /// No sensor paired.
  none,
  disconnected,
  connecting,
  connected,
}

/// One paired sensor's link: whether it's connected, and its latest decoded
/// reading ([R]) and battery level.
class SensorLinkState<R> {
  final SensorConnection connection;
  final R? latest;
  final DateTime? latestAt;
  final int? batteryPercent;

  const SensorLinkState({
    this.connection = SensorConnection.disconnected,
    this.latest,
    this.latestAt,
    this.batteryPercent,
  });

  bool get isConnected => connection == SensorConnection.connected;

  /// The latest reading while connected, or null.
  R? get connectedReading => isConnected ? latest : null;

  SensorLinkState<R> withValues({
    SensorConnection? connection,
    R? latest,
    DateTime? latestAt,
    int? batteryPercent,
  }) => SensorLinkState<R>(
    connection: connection ?? this.connection,
    latest: latest ?? this.latest,
    latestAt: latestAt ?? this.latestAt,
    batteryPercent: batteryPercent ?? this.batteryPercent,
  );
}

/// Every paired sensor of one kind (heart rate straps, cadence sensors), and
/// which one is in use.
///
/// The app connects to every paired sensor it can. The one in use is the
/// one the user chose, else the only one connected. With two or more
/// connected (two bikes' sensors in range, a friend's strap) the user is
/// asked which ([needsChoice]); until then a sensor already in use stays in
/// use, so a ride never loses its data to the question.
class BleSensorState<R> {
  final List<PairedSensor> paired;
  final Map<String, SensorLinkState<R>> links;

  /// The sensor whose readings are shown and recorded, or null. Always a
  /// connected one.
  final String? inUseId;

  /// Sensors put aside when the user chose another: not connected to until
  /// they're picked, or until none of this kind has been connected for a
  /// while (see [BleSensorController.forgetChoiceAfter]).
  final Set<String> setAside;

  /// The connected sensors to choose between: two or more, else empty.
  final List<String> conflict;

  /// The user put off choosing between exactly these.
  final bool conflictDismissed;

  const BleSensorState({
    this.paired = const [],
    this.links = const {},
    this.inUseId,
    this.setAside = const {},
    this.conflict = const [],
    this.conflictDismissed = false,
  });

  bool get hasPaired => paired.isNotEmpty;

  PairedSensor? sensorById(String id) {
    for (final sensor in paired) {
      if (sensor.id == id) return sensor;
    }
    return null;
  }

  PairedSensor? get inUse => inUseId == null ? null : sensorById(inUseId!);

  SensorLinkState<R> linkOf(String id) => links[id] ?? SensorLinkState<R>();

  SensorLinkState<R>? get inUseLink => inUseId == null ? null : links[inUseId];

  /// Whether a sensor is in use (and so connected).
  bool get isConnected => inUseLink?.isConnected ?? false;

  /// Paired, but none in use: what the subtle "not connected" hint at the
  /// start of an activity keys off.
  bool get isPairedButNotConnected => hasPaired && !isConnected;

  /// The in-use sensor's latest reading, or null.
  R? get connectedReading => inUseLink?.connectedReading;

  DateTime? get latestAt => inUseLink?.latestAt;

  int? get batteryPercent => inUseLink?.batteryPercent;

  /// The kind's overall status: the in-use sensor's, else whether any is
  /// being connected to.
  SensorConnection get connection {
    if (!hasPaired) return SensorConnection.none;
    if (isConnected) return SensorConnection.connected;
    final connecting = paired.any(
      (s) =>
          !setAside.contains(s.id) &&
          links[s.id]?.connection == SensorConnection.connecting,
    );
    return connecting
        ? SensorConnection.connecting
        : SensorConnection.disconnected;
  }

  /// Two or more are connected and the user hasn't put off choosing.
  bool get needsChoice => conflict.isNotEmpty && !conflictDismissed;

  /// Paired sensors whose last battery reading was low (see
  /// [lowSensorBatteryPercent]), connected or not.
  List<PairedSensor> get lowBattery => [
    for (final sensor in paired)
      if (isLowBattery(sensor.batteryPercent)) sensor,
  ];
}

/// Whether [percent] is low enough to warn about.
bool isLowBattery(int? percent) =>
    percent != null && percent <= lowSensorBatteryPercent;

/// Owns the paired Bluetooth sensors of one kind: remembers them, connects
/// to each, keeps reconnecting with a backoff when one drops (taken off, out
/// of range, Bluetooth toggled, asleep), works out which is in use, and
/// holds their latest readings and battery levels.
///
/// Reconnects quietly: a sensor dropping out mid-activity only makes its
/// tile disappear, never an alert (issue #243).
///
/// Subclasses say which service and characteristic to subscribe to, where
/// the pairings are remembered, and how notifications decode into readings.
abstract class BleSensorController<R> extends Notifier<BleSensorState<R>> {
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

  /// Once no sensor of this kind has been connected for this long (the ride
  /// is over, the bike swapped), the user's choice and the sensors set
  /// aside by it are forgotten, so the next one to connect is used.
  @visibleForTesting
  Duration forgetChoiceAfter = const Duration(minutes: 10);

  /// The clock readings are stamped with. Replaced only by tests; read by
  /// subclasses' [decode] too, so not `@visibleForTesting`.
  DateTime Function() now = DateTime.now;

  /// The BLE stack this sensor kind talks through.
  BleSensorService get service;

  /// Where the pairings are remembered.
  PairedSensorStore get store;

  /// The service scanned for and subscribed to, e.g. '180d'.
  String get serviceUuid;

  /// The measurement characteristic notified within [serviceUuid].
  String get measurementUuid;

  /// Turns one connection's raw notifications into readings. Called once per
  /// connection, so it can keep state across notifications (e.g. the
  /// previous crank count) that resets with each new link.
  Stream<R> decode(Stream<List<int>> notifications);

  bool _disposed = false;
  List<PairedSensor> _paired = [];
  final Map<String, _Link<R>> _links = {};
  final Map<String, SensorLinkState<R>> _linkStates = {};
  String? _chosenId;
  String? _inUseId;
  final Set<String> _setAside = {};
  Set<String> _dismissed = const {};
  Timer? _forgetChoiceTimer;

  @override
  BleSensorState<R> build() {
    ref.onDispose(() {
      _disposed = true;
      _forgetChoiceTimer?.cancel();
      for (final link in _links.values) {
        link.close(disconnect: false);
      }
      _links.clear();
    });
    unawaited(_load());
    return BleSensorState<R>();
  }

  Future<void> _load() async {
    final List<PairedSensor> stored;
    try {
      stored = await store.load();
    } catch (_) {
      return;
    }
    if (_disposed || stored.isEmpty) return;
    // Anything added while this was loading stays, after the stored ones.
    final added = _paired.where((s) => !stored.any((t) => t.id == s.id));
    _paired = [...stored, ...added];
    _publish();
    // Never prompt for Bluetooth permission at launch: reconnect only if it
    // was already granted (it was, if a sensor got paired).
    if (await service.checkAvailability() != BleAvailability.ready) return;
    if (_disposed) return;
    for (final sensor in stored) {
      _startLink(sensor.id);
    }
  }

  /// Asks for Bluetooth permission if needed and reports availability.
  Future<BleAvailability> requestAvailability() =>
      service.requestAvailability();

  /// Devices advertising this sensor kind's service.
  Stream<BleDeviceInfo> scan() => service.scan(serviceUuid: serviceUuid);

  /// Adds [device] to the paired sensors (keeping the others) and uses it:
  /// it's the one in the user's hand.
  Future<void> add(BleDeviceInfo device) async {
    if (!_isPaired(device.id)) {
      _paired = [..._paired, PairedSensor(id: device.id, name: device.name)];
      await _save();
    }
    use(device.id);
  }

  /// Uses [id] from now on: the user picked it, from the "which sensor?"
  /// question or the Connected devices screen. Any other connected sensor
  /// of this kind is disconnected and set aside.
  void use(String id) {
    if (_disposed || !_isPaired(id)) return;
    _chosenId = id;
    _setAside.remove(id);
    for (final other in _paired) {
      if (other.id != id && _linkStates[other.id]?.isConnected == true) {
        _setAside.add(other.id);
        _closeLink(other.id);
      }
    }
    _startLink(id);
    _links[id]?.nudge();
    _publish();
  }

  /// Puts off choosing between the sensors now connected: the one in use
  /// (if any) carries on, and the question isn't asked again until another
  /// sensor connects or one drops.
  void dismissConflict() {
    _dismissed = state.conflict.toSet();
    _publish();
  }

  /// Gives the sensor a name of the user's own, e.g. "Road bike crank".
  Future<void> rename(String id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    _paired = [for (final s in _paired) s.id == id ? s.renamed(trimmed) : s];
    _publish();
    await _save();
  }

  /// Sets the circumference of the wheel sensor [id] is on, in mm (issue
  /// #267). The caller checks the range.
  Future<void> setWheelCircumference(String id, int mm) async {
    if (!_isPaired(id)) return;
    _paired = [
      for (final s in _paired) s.id == id ? s.withWheelCircumference(mm) : s,
    ];
    _publish();
    await _save();
  }

  /// Disconnects and forgets one sensor.
  Future<void> forget(String id) async {
    _closeLink(id);
    _linkStates.remove(id);
    _setAside.remove(id);
    if (_chosenId == id) _chosenId = null;
    _paired = [
      for (final s in _paired)
        if (s.id != id) s,
    ];
    _publish();
    await _save();
  }

  /// Tries to connect to every paired sensor not set aside straight away,
  /// instead of waiting out the backoff, e.g. when an activity starts.
  void reconnectNow() {
    for (final sensor in _paired) {
      if (_setAside.contains(sensor.id)) continue;
      _startLink(sensor.id);
      _links[sensor.id]?.nudge();
    }
  }

  Future<int?> readRssi(String id) async {
    if (state.linkOf(id).isConnected != true) return null;
    return service.readRssi(id);
  }

  bool _isPaired(String id) => _paired.any((s) => s.id == id);

  Future<void> _save() async {
    try {
      await store.save(_paired);
    } catch (_) {
      // Still usable for this session; it just won't be remembered.
    }
  }

  void _startLink(String id) {
    if (_disposed || _links.containsKey(id) || _setAside.contains(id)) return;
    final link = _Link<R>(this, id);
    _links[id] = link;
    link.start();
  }

  void _closeLink(String id) {
    _links.remove(id)?.close(disconnect: true);
    final previous = _linkStates[id];
    if (previous != null) {
      _linkStates[id] = SensorLinkState<R>(
        batteryPercent: previous.batteryPercent,
      );
    }
  }

  void _updateLink(String id, SensorLinkState<R> link) {
    if (_disposed) return;
    _linkStates[id] = link;
    _rememberBattery(id, link.batteryPercent);
    _publish();
  }

  /// Keeps each sensor's latest battery reading with its pairing, so a low
  /// one is still flagged once it's disconnected (or too flat to connect).
  void _rememberBattery(String id, int? percent) {
    if (percent == null) return;
    final i = _paired.indexWhere((s) => s.id == id);
    if (i < 0 || _paired[i].batteryPercent == percent) return;
    _paired = [..._paired]..[i] = _paired[i].withBattery(percent);
    unawaited(_save());
  }

  void _publish() {
    if (_disposed) return;
    final candidates = [
      for (final s in _paired)
        if (!_setAside.contains(s.id) && _linkStates[s.id]?.isConnected == true)
          s.id,
    ];
    final String? inUse;
    if (_chosenId != null && candidates.contains(_chosenId)) {
      inUse = _chosenId;
    } else if (_inUseId != null && candidates.contains(_inUseId)) {
      inUse = _inUseId;
    } else if (candidates.length == 1) {
      inUse = candidates.single;
    } else {
      inUse = null;
    }
    _inUseId = inUse;
    final conflict = candidates.length >= 2 ? candidates : const <String>[];
    // "Decide later" lasts only while the same sensors stay connected: once
    // the question goes away (one dropped), it's asked again next time.
    if (conflict.isEmpty) _dismissed = const {};
    state = BleSensorState<R>(
      paired: List.unmodifiable(_paired),
      links: Map.unmodifiable(_linkStates),
      inUseId: inUse,
      setAside: Set.unmodifiable(_setAside),
      conflict: List.unmodifiable(conflict),
      conflictDismissed:
          conflict.isNotEmpty && setEquals(conflict.toSet(), _dismissed),
    );
    _scheduleForgetChoice(anyConnected: candidates.isNotEmpty);
  }

  void _scheduleForgetChoice({required bool anyConnected}) {
    final hasChoice = _chosenId != null || _setAside.isNotEmpty;
    if (anyConnected || !hasChoice) {
      _forgetChoiceTimer?.cancel();
      _forgetChoiceTimer = null;
      return;
    }
    _forgetChoiceTimer ??= Timer(forgetChoiceAfter, _forgetChoice);
  }

  void _forgetChoice() {
    _forgetChoiceTimer = null;
    if (_disposed) return;
    _chosenId = null;
    final revived = _setAside.toList();
    _setAside.clear();
    for (final id in revived) {
      _startLink(id);
    }
    _publish();
  }
}

/// The connection to one paired sensor: connects, subscribes, reconnects
/// with a backoff, and reports its state to the controller. Closed for good
/// when the sensor is forgotten or set aside; a new one is made to resume.
class _Link<R> {
  final BleSensorController<R> owner;
  final String id;

  _Link(this.owner, this.id);

  bool _closed = false;
  bool _looping = false;
  int _attempt = 0;

  /// Bumped whenever the link is lost, so a connection still being set up
  /// (subscribing) can tell it dropped part-way.
  int _linkId = 0;

  Timer? _retryTimer;
  Completer<void>? _retryWait;
  Timer? _batteryTimer;
  StreamSubscription<R>? _measurements;
  StreamSubscription<bool>? _connectionChanges;

  BleSensorService get _service => owner.service;

  SensorLinkState<R> get _state =>
      owner._linkStates[id] ?? SensorLinkState<R>();

  set _state(SensorLinkState<R> value) {
    if (_closed) return;
    owner._updateLink(id, value);
  }

  void start() => unawaited(_loop());

  /// Tries again now rather than waiting out the backoff.
  void nudge() {
    if (_closed || _state.isConnected) return;
    _attempt = 0;
    if (_looping) {
      _wakeRetry();
    } else {
      unawaited(_loop());
    }
  }

  void close({required bool disconnect}) {
    _closed = true;
    _wakeRetry();
    _teardown();
    if (disconnect) unawaited(_service.disconnect(id));
  }

  Future<void> _loop() async {
    if (_looping) return;
    _looping = true;
    try {
      while (!_closed) {
        if (_state.isConnected) return;
        _state = _state.withValues(connection: SensorConnection.connecting);
        try {
          await _service.connect(id, timeout: owner.connectTimeout);
          if (_closed) {
            await _service.disconnect(id);
            return;
          }
          await _subscribe();
          _attempt = 0;
          return;
        } catch (_) {
          if (_closed) return;
          _teardown();
          // Connected but then failed to subscribe (or dropped while
          // subscribing): close the platform's link before retrying, or a
          // half-open connection lingers and blocks the next attempt.
          await _service.disconnect(id);
          if (_closed) return;
          _state = _state.withValues(connection: SensorConnection.disconnected);
        }
        final delays = owner.retryDelays;
        final delay = delays[min(_attempt, delays.length - 1)];
        _attempt++;
        await _sleep(delay);
      }
    } finally {
      _looping = false;
    }
  }

  Future<void> _subscribe() async {
    final link = ++_linkId;
    bool stillLinked() => !_closed && link == _linkId;
    _connectionChanges = _service.connectionChanges(id).listen((connected) {
      if (!connected && stillLinked()) _onDisconnected();
    });
    final notifications = await _service.subscribe(
      id,
      serviceUuid: owner.serviceUuid,
      characteristicUuid: owner.measurementUuid,
    );
    if (_closed) return;
    // Dropped while subscribing: fail so the loop cleans up and retries,
    // rather than reporting a dead link as connected.
    if (!stillLinked()) {
      throw StateError('sensor disconnected while subscribing');
    }
    _measurements = owner.decode(notifications).listen((reading) {
      if (!stillLinked()) return;
      _state = _state.withValues(latest: reading, latestAt: owner.now());
    });
    _state = _state.withValues(connection: SensorConnection.connected);
    unawaited(_refreshBattery());
    _batteryTimer = Timer.periodic(
      owner.batteryPollInterval,
      (_) => _refreshBattery(),
    );
  }

  Future<void> _refreshBattery() async {
    final percent = await _service.readBatteryPercent(id);
    if (percent == null || _closed || !_state.isConnected) return;
    _state = _state.withValues(batteryPercent: percent);
  }

  void _onDisconnected() {
    _linkId++;
    // Still setting up: _subscribe sees the new link id and fails, so the
    // loop retries.
    if (!_state.isConnected) return;
    _teardown();
    // The last reading goes too, so nothing stale can be shown or recorded.
    _state = SensorLinkState<R>(batteryPercent: _state.batteryPercent);
    unawaited(_loop());
  }

  void _teardown() {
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
