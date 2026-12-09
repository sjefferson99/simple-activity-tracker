import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/api_client.dart';
import 'package:simple_activity_tracker/core/api/api_exception.dart';
import 'package:simple_activity_tracker/core/api/dto/longest_activity_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/server_info_dto.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/auth/auth_state_controller.dart';
import 'package:simple_activity_tracker/core/sync/file_run_store.dart';
import 'package:simple_activity_tracker/core/sync/run_store.dart';
import 'package:simple_activity_tracker/core/tracking/longest_run_controller.dart';
import 'package:simple_activity_tracker/core/version/api_compat.dart';
import 'package:simple_activity_tracker/domain/models/run_record.dart';

import '../../fakes/fake_api_client.dart';
import '../../fakes/fake_run_store.dart';
import '../../fakes/run_records.dart';

class _SignedIn extends AuthStateController {
  @override
  Future<AuthState> build() async => const AuthState(
    serverUrl: 'https://runner.example.com',
    token: 't',
    email: 'a@b.c',
  );
}

class _SignedOut extends AuthStateController {
  @override
  Future<AuthState> build() async => const AuthState();
}

/// Signed in to one server until [switchServer] moves to another.
class _Switchable extends AuthStateController {
  @override
  Future<AuthState> build() async => const AuthState(
    serverUrl: 'https://a.example.com',
    token: 'a',
    email: 'a@b.c',
  );

  void switchServer() => state = const AsyncData(
    AuthState(serverUrl: 'https://b.example.com', token: 'b', email: 'a@b.c'),
  );
}

class _BrokenRunStore extends FakeRunStore {
  @override
  Future<List<RunRecord>> listAll() async => throw Exception('unreadable');
}

final _recent = DateTime.now().toUtc().subtract(const Duration(days: 3));

Future<ProviderContainer> _container(
  FakeApiClient api, {
  int serverApiLevel = ApiLevels.longestActivity,
  bool signedIn = true,
  List<RunRecord> local = const [],
  RunStore? store,
}) async {
  api.getServerInfoHandler = ({required baseUrl, required token}) async =>
      serverApiLevel == 0
      ? ServerInfoDto.legacy
      : ServerInfoDto(
          version: '1.6.0',
          apiLevel: serverApiLevel,
          minAppApiLevel: 0,
        );
  final runStore = store ?? FakeRunStore();
  if (runStore is FakeRunStore) local.forEach(runStore.seed);
  final c = ProviderContainer(
    overrides: [
      apiClientProvider.overrideWithValue(api),
      runStoreProvider.overrideWithValue(runStore),
      authStateControllerProvider.overrideWith(
        signedIn ? _SignedIn.new : _SignedOut.new,
      ),
    ],
  );
  addTearDown(c.dispose);
  c.read(longestRunControllerProvider);
  await pumpEventQueue();
  return c;
}

void main() {
  test('loads the longest run from a level 10 server', () async {
    final api = FakeApiClient()
      ..longestActivity = LongestActivityDto(
        distanceMeters: 12000,
        startedAt: _recent,
      );
    final c = await _container(api);
    final longest = c.read(longestRunControllerProvider);
    expect(longest.known, isTrue);
    expect(longest.includesServer, isTrue);
    expect(longest.distanceMeters, 12000);
    expect(longest.startedAt, _recent.toLocal());
  });

  test('no run anywhere is known, with no distance', () async {
    final c = await _container(FakeApiClient());
    final longest = c.read(longestRunControllerProvider);
    expect(longest.known, isTrue);
    expect(longest.includesServer, isTrue);
    expect(longest.distanceMeters, isNull);
  });

  test("a longer run on the phone wins (it hasn't uploaded yet)", () async {
    final api = FakeApiClient()
      ..longestActivity = LongestActivityDto(
        distanceMeters: 8000,
        startedAt: _recent,
      );
    final c = await _container(
      api,
      local: [recordOf('a', meters: 9500, daysAgo: 1)],
    );
    final longest = c.read(longestRunControllerProvider);
    expect(longest.distanceMeters, 9500);
    expect(longest.includesServer, isTrue);
  });

  test("a longer run on the server wins", () async {
    final api = FakeApiClient()
      ..longestActivity = LongestActivityDto(
        distanceMeters: 15000,
        startedAt: _recent,
      );
    final c = await _container(
      api,
      local: [recordOf('a', meters: 9500, daysAgo: 1)],
    );
    expect(c.read(longestRunControllerProvider).distanceMeters, 15000);
  });

  test('signed out: the runs on the phone count', () async {
    final api = FakeApiClient();
    final c = await _container(
      api,
      signedIn: false,
      local: [
        recordOf('a', meters: 6000, daysAgo: 5),
        recordOf('b', meters: 9000, daysAgo: 45),
      ],
    );
    final longest = c.read(longestRunControllerProvider);
    expect(longest.known, isTrue);
    expect(longest.includesServer, isFalse);
    expect(longest.distanceMeters, 6000);
    expect(api.getLongestActivityCallCount, 0);
  });

  test('signed out with no runs on the phone: known, no distance', () async {
    final c = await _container(FakeApiClient(), signedIn: false);
    final longest = c.read(longestRunControllerProvider);
    expect(longest.known, isTrue);
    expect(longest.includesServer, isFalse);
    expect(longest.distanceMeters, isNull);
  });

  for (final level in [0, ApiLevels.longestActivity - 1]) {
    test(
      'a level $level server is never asked; the phone\'s runs count',
      () async {
        final api = FakeApiClient()
          ..longestActivity = const LongestActivityDto(distanceMeters: 1);
        final c = await _container(
          api,
          serverApiLevel: level,
          local: [recordOf('a', meters: 7000, daysAgo: 2)],
        );
        final longest = c.read(longestRunControllerProvider);
        expect(longest.includesServer, isFalse);
        expect(longest.distanceMeters, 7000);
        expect(api.getLongestActivityCallCount, 0);
      },
    );
  }

  test('offline keeps the server\'s last answer', () async {
    final api = FakeApiClient()
      ..longestActivity = LongestActivityDto(
        distanceMeters: 9000,
        startedAt: _recent,
      );
    final c = await _container(api);
    api.longestActivityFailure = const ApiNetworkException('offline');
    await c.read(longestRunControllerProvider.notifier).refresh();
    final longest = c.read(longestRunControllerProvider);
    expect(longest.distanceMeters, 9000);
    expect(longest.includesServer, isTrue);
  });

  test('offline on the first try: the phone\'s runs alone', () async {
    final api = FakeApiClient()
      ..longestActivityFailure = const ApiNetworkException('offline');
    final c = await _container(
      api,
      local: [recordOf('a', meters: 7000, daysAgo: 2)],
    );
    final longest = c.read(longestRunControllerProvider);
    expect(longest.distanceMeters, 7000);
    expect(longest.includesServer, isFalse);
  });

  test('refresh picks up a new longest run', () async {
    final api = FakeApiClient()
      ..longestActivity = LongestActivityDto(
        distanceMeters: 9000,
        startedAt: _recent,
      );
    final c = await _container(api);
    api.longestActivity = LongestActivityDto(
      distanceMeters: 15000,
      startedAt: _recent,
    );
    await c.read(longestRunControllerProvider.notifier).refresh();
    expect(c.read(longestRunControllerProvider).distanceMeters, 15000);
  });

  test('an unreadable run store and no server: nothing is known', () async {
    final c = await _container(
      FakeApiClient(),
      signedIn: false,
      store: _BrokenRunStore(),
    );
    expect(c.read(longestRunControllerProvider).known, isFalse);
  });

  test(
    "an answer in flight for the previous server isn't kept after a switch",
    () async {
      final release = Completer<void>();
      final api = FakeApiClient();
      api.getServerInfoHandler = ({required baseUrl, required token}) async {
        if (baseUrl.contains('b.example.com')) {
          throw const ApiNetworkException('offline');
        }
        await release.future;
        return const ServerInfoDto(
          version: '1.6.0',
          apiLevel: ApiLevels.longestActivity,
          minAppApiLevel: 0,
        );
      };
      api.longestActivity = LongestActivityDto(
        distanceMeters: 20000,
        startedAt: _recent,
      );
      final c = ProviderContainer(
        overrides: [
          apiClientProvider.overrideWithValue(api),
          runStoreProvider.overrideWithValue(FakeRunStore()),
          authStateControllerProvider.overrideWith(_Switchable.new),
        ],
      );
      addTearDown(c.dispose);
      c.read(longestRunControllerProvider);
      await c.read(authStateControllerProvider.future);
      await pumpEventQueue();
      // Switched to an unreachable server while the first one's answer is
      // still on its way; it arrives afterwards.
      (c.read(authStateControllerProvider.notifier) as _Switchable)
          .switchServer();
      await pumpEventQueue();
      release.complete();
      await pumpEventQueue();
      await c.read(longestRunControllerProvider.notifier).refresh();
      final longest = c.read(longestRunControllerProvider);
      expect(longest.includesServer, isFalse);
      expect(longest.distanceMeters, isNull);
    },
  );
}
