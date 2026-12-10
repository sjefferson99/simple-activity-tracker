import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../domain/tracking/run_paces.dart';
import '../api/api_client.dart';
import '../api/api_exception.dart';
import '../api/dto/user_settings_dto.dart';
import '../auth/auth_state_controller.dart';
import '../version/api_compat.dart';

const _pacesKey = 'core_paces';
const _pendingKey = 'core_paces_pending';

/// The core paces (issue #277) as last known on this phone.
class CorePaceSettings {
  final CorePaces paces;

  /// Changed on this phone and not on a server yet.
  final bool pending;

  /// Signed in to a server older than API level 11: the paces stay on this
  /// phone, and run plans saved there lose their pace names.
  final bool serverUnsupported;

  const CorePaceSettings({
    this.paces = CorePaces.none,
    this.pending = false,
    this.serverUnsupported = false,
  });

  CorePaceSettings copyWith({CorePaces? paces, bool? pending, bool? serverUnsupported}) =>
      CorePaceSettings(
        paces: paces ?? this.paces,
        pending: pending ?? this.pending,
        serverUnsupported: serverUnsupported ?? this.serverUnsupported,
      );
}

/// Local persistence for [CorePacesController].
class CorePacesStore {
  final FlutterSecureStorage _storage;

  CorePacesStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  Future<CorePaceSettings> read() async {
    final text = await _storage.read(key: _pacesKey);
    var paces = CorePaces.none;
    if (text != null) {
      try {
        paces = CorePaces.fromJson(jsonDecode(text));
      } on FormatException {
        // Unreadable: none set.
      }
    }
    return CorePaceSettings(
      paces: paces,
      pending: await _storage.read(key: _pendingKey) == 'true',
    );
  }

  Future<void> write(CorePaceSettings settings) async {
    await _storage.write(key: _pacesKey, value: jsonEncode(settings.paces.toJson()));
    await _storage.write(key: _pendingKey, value: '${settings.pending}');
  }
}

final corePacesStoreProvider = Provider<CorePacesStore>((ref) => CorePacesStore());

final corePacesControllerProvider = NotifierProvider<CorePacesController, CorePaceSettings>(
  CorePacesController.new,
);

/// The core paces, synced with `/me/settings` from API level 11 the same way
/// as the heart rate settings: a change is kept on the phone first, then
/// sent; the server's value wins on a refresh unless a change from here is
/// still waiting. Signed out or on an older server they're the phone's alone.
class CorePacesController extends Notifier<CorePaceSettings> {
  CorePacesStore get _store => ref.read(corePacesStoreProvider);

  bool _userHasChanged = false;
  final Completer<void> _loaded = Completer<void>();

  @override
  CorePaceSettings build() {
    unawaited(_load());
    return const CorePaceSettings();
  }

  /// Completes once the stored paces are read (not the server refresh), so
  /// run start never checks a plan against the empty default.
  Future<void> ensureLoaded() => _loaded.future;

  Future<void> _load() async {
    try {
      final stored = await _store.read();
      if (!_userHasChanged) state = stored;
    } on Object {
      // Keep the defaults: none set.
    } finally {
      if (!_loaded.isCompleted) _loaded.complete();
    }
    await refresh();
  }

  /// Sends a waiting change, then reloads the server's paces. Never throws:
  /// offline, the last known values stay.
  Future<void> refresh() async {
    try {
      final auth = await ref.read(authStateControllerProvider.future);
      if (!auth.isSignedIn || !auth.hasServerUrl) return;
      final api = ref.read(apiClientProvider);
      final info = await api.getServerInfo(baseUrl: auth.serverUrl!, token: auth.token!);
      if (info.apiLevel < ApiLevels.namedPaces) {
        state = state.copyWith(serverUnsupported: true);
        return;
      }
      final sent = state;
      if (sent.pending) {
        try {
          await api.patchMySettings(
            baseUrl: auth.serverUrl!,
            token: auth.token!,
            patch: UserSettingsPatchDto(hasCorePaces: true, corePaces: sent.paces),
          );
        } on ApiRejectedException {
          // Can never succeed as-is: the server's own values win below.
        }
      }
      final server = await api.getMySettings(baseUrl: auth.serverUrl!, token: auth.token!);
      // A change made while this was in flight stays waiting for next time.
      final changed = state.paces != sent.paces;
      state = CorePaceSettings(paces: changed ? state.paces : server.corePaces, pending: changed);
      await _store.write(state);
    } on ApiException {
      // Offline or unreachable: keep what we have.
    } on Object {
      // Unreadable auth or storage: the same. Tried again on the next refresh.
    }
  }

  /// Sets (or, with null, clears) one core pace, in m/s.
  Future<void> setPace(CorePace pace, double? mps) async {
    if (mps != null && !(mps.isFinite && mps > 0)) {
      throw ArgumentError.value(mps, 'mps', 'must be a positive speed');
    }
    _userHasChanged = true;
    state = state.copyWith(paces: state.paces.withValue(pace, mps), pending: true);
    await _store.write(state);
    await refresh();
  }
}
