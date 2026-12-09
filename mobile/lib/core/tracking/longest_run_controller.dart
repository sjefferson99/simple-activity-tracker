import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/tracking/longest_run_guideline.dart';
import '../api/api_client.dart';
import '../auth/auth_state_controller.dart';
import '../sync/file_run_store.dart';
import '../version/api_compat.dart';

/// The longest run in the last 30 days (issue #227).
class LongestRun {
  /// Known at all: the runs on this phone were read, or the server said.
  /// False only before the first refresh, or if neither could be read.
  final bool known;

  /// The server's history was included. Without it (signed out, offline,
  /// or a server older than API level 10, `ApiLevels.longestActivity`) only
  /// the runs recorded on this phone count, and the app says so.
  final bool includesServer;

  /// The longest run's distance, or null when there was none in the window.
  final double? distanceMeters;

  /// When it started.
  final DateTime? startedAt;

  const LongestRun.unknown()
    : known = false,
      includesServer = false,
      distanceMeters = null,
      startedAt = null;

  const LongestRun({
    required this.distanceMeters,
    this.startedAt,
    this.includesServer = false,
  }) : known = true;

  @override
  bool operator ==(Object other) =>
      other is LongestRun &&
      other.known == known &&
      other.includesServer == includesServer &&
      other.distanceMeters == distanceMeters &&
      other.startedAt == startedAt;

  @override
  int get hashCode =>
      Object.hash(known, includesServer, distanceMeters, startedAt);
}

final longestRunControllerProvider =
    NotifierProvider<LongestRunController, LongestRun>(
      LongestRunController.new,
    );

/// Works out [LongestRun] when the app starts, when sign-in changes, and on
/// [refresh] (the Splits screen calls it as it opens, the home screen when a
/// run finishes): the longer of the runs recorded on this phone and, when
/// there's a server that can say, the server's history. The phone's runs
/// always count, so the warning works without a server (the app's basics
/// must), and a run that hasn't uploaded yet isn't missed.
///
/// The server's answer is kept in memory only: if a later refresh can't
/// reach it, the last one it gave still counts while it's within the
/// window, alongside a fresh read of the phone's runs.
class LongestRunController extends Notifier<LongestRun> {
  // Guards against an older, slower refresh overwriting a newer one.
  int _generation = 0;

  // The server's longest run from its last answer, and whether that answer
  // still applies (cleared on sign-out or an older server).
  _Run? _server;
  bool _serverKnown = false;

  // Bumped on every sign-in change, so an answer still in flight for the
  // previous account or server is never stored as this one's.
  int _authGeneration = 0;

  @override
  LongestRun build() {
    ref.listen(authStateControllerProvider, (previous, next) {
      if (previous?.value?.token != next.value?.token ||
          previous?.value?.serverUrl != next.value?.serverUrl) {
        _authGeneration++;
        _server = null;
        _serverKnown = false;
        unawaited(refresh());
      }
    });
    unawaited(refresh());
    return const LongestRun.unknown();
  }

  /// Never throws: whatever can't be read just doesn't count.
  Future<void> refresh() async {
    final generation = ++_generation;
    final since = DateTime.now().subtract(
      const Duration(days: kLongestRunWindowDays),
    );
    final local = await _localLongest(since);
    // Each await can outlive the provider (the app closing, a test's
    // container disposed while a run's stop() refresh is in flight).
    if (!ref.mounted) return;
    await _refreshServer();
    if (!ref.mounted || generation != _generation) return;

    final server =
        _serverKnown && _server != null && !_server!.startedAt.isBefore(since)
        ? _server
        : null;
    if (local == null && !_serverKnown) {
      state = const LongestRun.unknown();
      return;
    }
    var longest = local?.run;
    if (server != null && (longest == null || server.meters > longest.meters)) {
      longest = server;
    }
    state = LongestRun(
      distanceMeters: longest?.meters,
      startedAt: longest?.startedAt,
      includesServer: _serverKnown,
    );
  }

  /// The phone's longest run in the window, wrapped so "none" (a read that
  /// found nothing) differs from null (the store couldn't be read).
  Future<({_Run? run})?> _localLongest(DateTime since) async {
    try {
      final records = await ref.read(runStoreProvider).listAll();
      final longest = longestRunSince(records.map((r) => r.summary), since);
      return (
        run: longest == null
            ? null
            : _Run(longest.distanceMeters, longest.startedAt.toLocal()),
      );
    } on Object {
      return null;
    }
  }

  Future<void> _refreshServer() async {
    final authGeneration = _authGeneration;
    try {
      final auth = await ref.read(authStateControllerProvider.future);
      if (!ref.mounted || authGeneration != _authGeneration) return;
      if (!auth.isSignedIn || !auth.hasServerUrl) {
        _server = null;
        _serverKnown = false;
        return;
      }
      final api = ref.read(apiClientProvider);
      final info = await api.getServerInfo(
        baseUrl: auth.serverUrl!,
        token: auth.token!,
      );
      if (authGeneration != _authGeneration) return;
      if (info.apiLevel < ApiLevels.longestActivity) {
        _server = null;
        _serverKnown = false;
        return;
      }
      final longest = await api.getLongestActivity(
        baseUrl: auth.serverUrl!,
        token: auth.token!,
        days: kLongestRunWindowDays,
      );
      if (authGeneration != _authGeneration) return;
      final meters = longest.distanceMeters;
      final startedAt = longest.startedAt;
      _server = meters == null || startedAt == null
          ? null
          : _Run(meters, startedAt.toLocal());
      _serverKnown = true;
    } on Object {
      // Offline, unreachable or unreadable auth storage: keep the server's
      // last answer, if any.
    }
  }
}

class _Run {
  final double meters;
  final DateTime startedAt;

  const _Run(this.meters, this.startedAt);
}
