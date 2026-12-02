import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../domain/tracking/heart_rate_zones.dart';
import '../api/api_client.dart';
import '../api/api_exception.dart';
import '../auth/auth_state_controller.dart';
import '../version/api_compat.dart';

const _setKey = 'max_hr_set_bpm';
const _observedKey = 'max_hr_observed_bpm';
const _pendingKey = 'max_hr_pending';

/// Max heart rate, for heart rate zones (issue #245), as last known on this
/// phone.
class MaxHeartRateSettings {
  /// What the user set. Null means "use the highest recorded".
  final int? setBpm;

  /// The highest heart rate held in the past year, from the server. Null when
  /// signed out, on a server too old to say, or with no heart rate recorded.
  final int? observedBpm;

  /// [setBpm] was changed on this phone and hasn't reached a server yet.
  final bool pendingSync;

  /// Signed in to a server older than API level 6: the setting stays on
  /// this phone and there's no recorded max.
  final bool serverUnsupported;

  const MaxHeartRateSettings({
    this.setBpm,
    this.observedBpm,
    this.pendingSync = false,
    this.serverUnsupported = false,
  });

  /// What zones are worked out from, or null for no zones.
  int? get effectiveBpm => setBpm ?? observedBpm;

  MaxHeartRateSettings copyWith({
    int? Function()? setBpm,
    int? Function()? observedBpm,
    bool? pendingSync,
    bool? serverUnsupported,
  }) => MaxHeartRateSettings(
    setBpm: setBpm != null ? setBpm() : this.setBpm,
    observedBpm: observedBpm != null ? observedBpm() : this.observedBpm,
    pendingSync: pendingSync ?? this.pendingSync,
    serverUnsupported: serverUnsupported ?? this.serverUnsupported,
  );
}

/// Local persistence for [MaxHeartRateController]. Plain Dart aside from the
/// storage plugin, like LiveSharingStore.
class MaxHeartRateStore {
  final FlutterSecureStorage _storage;

  MaxHeartRateStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  Future<MaxHeartRateSettings> read() async => MaxHeartRateSettings(
    setBpm: int.tryParse(await _storage.read(key: _setKey) ?? ''),
    observedBpm: int.tryParse(await _storage.read(key: _observedKey) ?? ''),
    pendingSync: await _storage.read(key: _pendingKey) == 'true',
  );

  /// [MaxHeartRateSettings.serverUnsupported] isn't kept: it's re-learnt on
  /// every refresh.
  Future<void> write(MaxHeartRateSettings settings) async {
    await _writeInt(_setKey, settings.setBpm);
    await _writeInt(_observedKey, settings.observedBpm);
    await _storage.write(key: _pendingKey, value: '${settings.pendingSync}');
  }

  Future<void> _writeInt(String key, int? value) =>
      value == null ? _storage.delete(key: key) : _storage.write(key: key, value: '$value');
}

final maxHeartRateStoreProvider = Provider<MaxHeartRateStore>((ref) => MaxHeartRateStore());

final maxHeartRateControllerProvider =
    NotifierProvider<MaxHeartRateController, MaxHeartRateSettings>(MaxHeartRateController.new);

/// The max heart rate setting (issue #245), synced with the server's
/// `/me/settings` from API level 6 the same way as the live-sharing setting:
/// a change is kept on the phone first, then sent; offline it waits and is
/// sent on the next [refresh]. The server's value wins on a refresh unless a
/// change from this phone is still waiting. Against an older server, or
/// signed out, the setting is the phone's alone.
///
/// Synchronous state (loaded in the background at startup), so the live run
/// screen can read the zone with no await.
class MaxHeartRateController extends Notifier<MaxHeartRateSettings> {
  MaxHeartRateStore get _store => ref.read(maxHeartRateStoreProvider);

  bool _userHasChanged = false;

  @override
  MaxHeartRateSettings build() {
    unawaited(_load());
    return const MaxHeartRateSettings();
  }

  /// Runs unawaited from [build], so nothing may escape it: unreadable
  /// storage just leaves the defaults (no max HR, so no zones).
  Future<void> _load() async {
    try {
      final stored = await _store.read();
      if (!_userHasChanged) state = stored;
    } on Object {
      // Keep the defaults.
    }
    await refresh();
  }

  /// Sends a waiting change, then reloads the server's setting and recorded
  /// max. Never throws: offline, the last known values stay.
  Future<void> refresh() async {
    try {
      final auth = await ref.read(authStateControllerProvider.future);
      if (!auth.isSignedIn || !auth.hasServerUrl) return;
      final api = ref.read(apiClientProvider);
      final info = await api.getServerInfo(baseUrl: auth.serverUrl!, token: auth.token!);
      if (info.apiLevel < ApiLevels.userSettings) {
        state = state.copyWith(observedBpm: () => null, serverUnsupported: true);
        await _store.write(state);
        return;
      }
      var sent = state;
      if (sent.pendingSync) {
        try {
          await api.patchMyMaxHeartRate(
            baseUrl: auth.serverUrl!,
            token: auth.token!,
            maxHrBpm: sent.setBpm,
          );
        } on ApiRejectedException {
          // Can never succeed as-is: the server's own value wins below.
        }
      }
      final server = await api.getMySettings(baseUrl: auth.serverUrl!, token: auth.token!);
      // A change made while this was in flight stays waiting for next time.
      final changedMeanwhile = state.setBpm != sent.setBpm;
      state = MaxHeartRateSettings(
        setBpm: changedMeanwhile ? state.setBpm : server.maxHrBpm,
        observedBpm: server.observedMaxHrBpm,
        pendingSync: changedMeanwhile,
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
    _userHasChanged = true;
    // Pending even when signed out or on an older server, so it reaches the
    // server once there's one that can take it.
    state = state.copyWith(setBpm: () => bpm, pendingSync: true);
    await _store.write(state);
    await refresh();
  }
}
