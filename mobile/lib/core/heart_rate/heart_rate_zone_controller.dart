import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../domain/tracking/heart_rate_zones.dart';
import '../api/api_client.dart';
import '../api/api_exception.dart';
import '../api/dto/user_settings_dto.dart';
import '../auth/auth_state_controller.dart';
import '../version/api_compat.dart';

// Keys from #245 kept as they were, so an upgrade keeps the max HR setting.
const _setKey = 'max_hr_set_bpm';
const _observedKey = 'max_hr_observed_bpm';
const _pendingKey = 'max_hr_pending';
const _restingKey = 'resting_hr_bpm';
const _restingPendingKey = 'resting_hr_pending';
const _zonesKey = 'hr_zones';
const _zonesPendingKey = 'hr_zones_pending';

/// Max heart rate, resting heart rate and the zone scheme (issues #245,
/// #248), as last known on this phone.
class HeartRateZoneSettings {
  /// The max HR the user set. Null means "use the highest recorded".
  final int? setBpm;

  /// The highest heart rate held in the past year, from the server. Null when
  /// signed out, on a server too old to say, or with no heart rate recorded.
  final int? observedBpm;

  /// The resting HR the user set, for zones on heart rate reserve.
  final int? restingBpm;

  /// How the zones are set; [HeartRateZoneScheme.defaults] unless changed.
  final HeartRateZoneScheme scheme;

  /// Each changed on this phone and not on a server yet. Kept apart so that
  /// only what changed here is sent, never overwriting a change made on the
  /// web to something else.
  final bool maxPending;
  final bool restingPending;
  final bool zonesPending;

  /// Signed in to a server older than API level 6: everything stays on this
  /// phone and there's no recorded max.
  final bool serverUnsupported;

  /// Signed in to a server older than API level 9 (but at least 6): max HR
  /// syncs, resting HR and zones stay on this phone.
  final bool zonesServerUnsupported;

  const HeartRateZoneSettings({
    this.setBpm,
    this.observedBpm,
    this.restingBpm,
    this.scheme = HeartRateZoneScheme.defaults,
    this.maxPending = false,
    this.restingPending = false,
    this.zonesPending = false,
    this.serverUnsupported = false,
    this.zonesServerUnsupported = false,
  });

  /// The max HR zones are worked out from, if any.
  int? get effectiveBpm => setBpm ?? observedBpm;

  /// Something changed here hasn't reached a server yet.
  bool get pendingSync => maxPending || restingPending || zonesPending;

  /// Each zone's starting bpm, or null for no zones (a % basis and no max).
  List<double>? get floorsBpm =>
      heartRateZoneFloorsBpm(scheme, maxHrBpm: effectiveBpm, restingHrBpm: restingBpm);

  /// The basis the zones are actually worked out on.
  HeartRateZoneBasis get basis => effectiveHeartRateZoneBasis(scheme, restingBpm);

  /// Set on heart rate reserve, but there's no resting HR: % of max for now.
  bool get reserveFallback => basis != scheme.basis;

  HeartRateZoneSettings copyWith({
    int? Function()? setBpm,
    int? Function()? observedBpm,
    int? Function()? restingBpm,
    HeartRateZoneScheme? scheme,
    bool? maxPending,
    bool? restingPending,
    bool? zonesPending,
    bool? serverUnsupported,
    bool? zonesServerUnsupported,
  }) => HeartRateZoneSettings(
    setBpm: setBpm != null ? setBpm() : this.setBpm,
    observedBpm: observedBpm != null ? observedBpm() : this.observedBpm,
    restingBpm: restingBpm != null ? restingBpm() : this.restingBpm,
    scheme: scheme ?? this.scheme,
    maxPending: maxPending ?? this.maxPending,
    restingPending: restingPending ?? this.restingPending,
    zonesPending: zonesPending ?? this.zonesPending,
    serverUnsupported: serverUnsupported ?? this.serverUnsupported,
    zonesServerUnsupported: zonesServerUnsupported ?? this.zonesServerUnsupported,
  );
}

/// Local persistence for [HeartRateZoneController]. Plain Dart aside from the
/// storage plugin, like LiveSharingStore.
class HeartRateZoneStore {
  final FlutterSecureStorage _storage;

  HeartRateZoneStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  Future<HeartRateZoneSettings> read() async => HeartRateZoneSettings(
    setBpm: int.tryParse(await _storage.read(key: _setKey) ?? ''),
    observedBpm: int.tryParse(await _storage.read(key: _observedKey) ?? ''),
    restingBpm: int.tryParse(await _storage.read(key: _restingKey) ?? ''),
    scheme: _decodeScheme(await _storage.read(key: _zonesKey)) ?? HeartRateZoneScheme.defaults,
    maxPending: await _storage.read(key: _pendingKey) == 'true',
    restingPending: await _storage.read(key: _restingPendingKey) == 'true',
    zonesPending: await _storage.read(key: _zonesPendingKey) == 'true',
  );

  /// The server-support flags aren't kept: they're re-learnt on every
  /// refresh.
  Future<void> write(HeartRateZoneSettings settings) async {
    await _writeInt(_setKey, settings.setBpm);
    await _writeInt(_observedKey, settings.observedBpm);
    await _writeInt(_restingKey, settings.restingBpm);
    if (settings.scheme.isDefault) {
      await _storage.delete(key: _zonesKey);
    } else {
      await _storage.write(
        key: _zonesKey,
        value: jsonEncode({'basis': settings.scheme.basis.wire, 'floors': settings.scheme.floors}),
      );
    }
    await _storage.write(key: _pendingKey, value: '${settings.maxPending}');
    await _storage.write(key: _restingPendingKey, value: '${settings.restingPending}');
    await _storage.write(key: _zonesPendingKey, value: '${settings.zonesPending}');
  }

  Future<void> _writeInt(String key, int? value) =>
      value == null ? _storage.delete(key: key) : _storage.write(key: key, value: '$value');

  static HeartRateZoneScheme? _decodeScheme(String? text) {
    if (text == null) return null;
    try {
      final json = jsonDecode(text);
      return json is Map<String, dynamic> ? readHeartRateZoneScheme(json) : null;
    } on FormatException {
      return null;
    }
  }
}

final heartRateZoneStoreProvider = Provider<HeartRateZoneStore>((ref) => HeartRateZoneStore());

final heartRateZoneControllerProvider =
    NotifierProvider<HeartRateZoneController, HeartRateZoneSettings>(HeartRateZoneController.new);

/// Max HR, resting HR and zones (issues #245, #248), synced with the server's
/// `/me/settings` the same way as the live-sharing setting: a change is kept
/// on the phone first, then sent; offline it waits and is sent on the next
/// [refresh]. The server's value wins on a refresh unless a change from this
/// phone is still waiting. Max HR syncs from API level 6, resting HR and
/// zones from level 9; against an older server, or signed out, they're the
/// phone's alone.
///
/// Synchronous state (loaded in the background at startup), so the live run
/// screen can read the zone with no await.
class HeartRateZoneController extends Notifier<HeartRateZoneSettings> {
  HeartRateZoneStore get _store => ref.read(heartRateZoneStoreProvider);

  bool _userHasChanged = false;
  final Completer<void> _loaded = Completer<void>();

  @override
  HeartRateZoneSettings build() {
    unawaited(_load());
    return const HeartRateZoneSettings();
  }

  /// Completes once the stored settings are read (not the server refresh),
  /// so run start never checks a plan's zone targets against the empty
  /// default (issue #249).
  Future<void> ensureLoaded() => _loaded.future;

  /// Runs unawaited from [build], so nothing may escape it: unreadable
  /// storage just leaves the defaults (no max HR, so no zones).
  Future<void> _load() async {
    try {
      final stored = await _store.read();
      if (!_userHasChanged) state = stored;
    } on Object {
      // Keep the defaults.
    } finally {
      if (!_loaded.isCompleted) _loaded.complete();
    }
    await refresh();
  }

  /// Sends waiting changes, then reloads the server's settings and recorded
  /// max. Never throws: offline, the last known values stay.
  Future<void> refresh() async {
    try {
      final auth = await ref.read(authStateControllerProvider.future);
      if (!auth.isSignedIn || !auth.hasServerUrl) return;
      final api = ref.read(apiClientProvider);
      final info = await api.getServerInfo(baseUrl: auth.serverUrl!, token: auth.token!);
      if (info.apiLevel < ApiLevels.userSettings) {
        state = state.copyWith(
          observedBpm: () => null,
          serverUnsupported: true,
          zonesServerUnsupported: true,
        );
        await _store.write(state);
        return;
      }
      final zonesSupported = info.apiLevel >= ApiLevels.heartRateZoneSettings;
      final sent = state;
      final patch = UserSettingsPatchDto(
        hasMaxHr: sent.maxPending,
        maxHrBpm: sent.setBpm,
        hasRestingHr: zonesSupported && sent.restingPending,
        restingHrBpm: sent.restingBpm,
        hasZones: zonesSupported && sent.zonesPending,
        hrZones: sent.scheme,
      );
      if (!patch.isEmpty) {
        try {
          await api.patchMySettings(baseUrl: auth.serverUrl!, token: auth.token!, patch: patch);
        } on ApiRejectedException {
          // Can never succeed as-is: the server's own values win below.
        }
      }
      final server = await api.getMySettings(baseUrl: auth.serverUrl!, token: auth.token!);
      // A change made while this was in flight stays waiting for next time.
      final now = state;
      final maxChanged = now.setBpm != sent.setBpm;
      final restingChanged = now.restingBpm != sent.restingBpm;
      final zonesChanged = now.scheme != sent.scheme;
      state = HeartRateZoneSettings(
        setBpm: maxChanged ? now.setBpm : server.maxHrBpm,
        observedBpm: server.observedMaxHrBpm,
        maxPending: maxChanged,
        // An older server can't hold these: they stay as set here, still
        // waiting for one that can.
        restingBpm: !zonesSupported || restingChanged ? now.restingBpm : server.restingHrBpm,
        restingPending: zonesSupported ? restingChanged : now.restingPending,
        scheme: !zonesSupported || zonesChanged
            ? now.scheme
            : server.hrZones ?? HeartRateZoneScheme.defaults,
        zonesPending: zonesSupported ? zonesChanged : now.zonesPending,
        zonesServerUnsupported: !zonesSupported,
      );
      await _store.write(state);
    } on ApiException {
      // Offline or unreachable: keep what we have.
    } on Object {
      // Unreadable auth or settings storage: the same, rather than an
      // uncaught error from the startup load. Tried again on the next refresh.
    }
  }

  /// Sets (or, with null, clears) the max heart rate. Throws [ArgumentError]
  /// for a value outside [kMaxHeartRateMinBpm]–[kMaxHeartRateMaxBpm].
  Future<void> setMaxHeartRate(int? bpm) async {
    if (bpm != null && !isValidMaxHeartRate(bpm)) {
      throw ArgumentError.value(bpm, 'bpm', 'outside $kMaxHeartRateMinBpm–$kMaxHeartRateMaxBpm');
    }
    // Pending even when signed out or on an older server, so it reaches the
    // server once there's one that can take it.
    await _change(state.copyWith(setBpm: () => bpm, maxPending: true));
  }

  /// Sets (or, with null, clears) the resting heart rate. Throws
  /// [ArgumentError] outside [kRestingHeartRateMinBpm]–[kRestingHeartRateMaxBpm].
  Future<void> setRestingHeartRate(int? bpm) async {
    if (bpm != null && !isValidRestingHeartRate(bpm)) {
      throw ArgumentError.value(
        bpm,
        'bpm',
        'outside $kRestingHeartRateMinBpm–$kRestingHeartRateMaxBpm',
      );
    }
    await _change(state.copyWith(restingBpm: () => bpm, restingPending: true));
  }

  /// Sets the zones; [HeartRateZoneScheme.defaults] resets them. Throws
  /// [ArgumentError] for a scheme that doesn't validate.
  Future<void> setZones(HeartRateZoneScheme scheme) async {
    final error = heartRateZoneSchemeError(scheme.basis, scheme.floors);
    if (error != null) throw ArgumentError.value(scheme, 'scheme', error);
    await _change(
      state.copyWith(
        scheme: HeartRateZoneScheme(basis: scheme.basis, floors: List.unmodifiable(scheme.floors)),
        zonesPending: true,
      ),
    );
  }

  Future<void> _change(HeartRateZoneSettings next) async {
    _userHasChanged = true;
    state = next;
    await _store.write(state);
    await refresh();
  }
}
