import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/api_client.dart';
import 'package:simple_activity_tracker/core/api/api_exception.dart';
import 'package:simple_activity_tracker/core/api/dto/server_info_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/user_settings_dto.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/auth/auth_state_controller.dart';
import 'package:simple_activity_tracker/core/heart_rate/max_heart_rate_controller.dart';
import 'package:simple_activity_tracker/core/version/api_compat.dart';

import '../../fakes/fake_api_client.dart';

class _SignedIn extends AuthStateController {
  @override
  Future<AuthState> build() async =>
      const AuthState(serverUrl: 'https://runner.example.com', token: 't', email: 'a@b.c');
}

class _SignedOut extends AuthStateController {
  @override
  Future<AuthState> build() async => const AuthState();
}

class _RejectingPatchApi extends FakeApiClient {
  @override
  Future<UserSettingsDto> patchMyMaxHeartRate({
    required String baseUrl,
    required String token,
    required int? maxHrBpm,
  }) async => throw const ApiRejectedException('no', statusCode: 422);
}

class _BrokenStore extends MaxHeartRateStore {
  @override
  Future<MaxHeartRateSettings> read() async => throw Exception('keystore unavailable');
}

/// A container whose controller has finished its startup load and refresh.
Future<ProviderContainer> _container(
  FakeApiClient api, {
  int serverApiLevel = ApiLevels.userSettings,
  bool signedIn = true,
  Map<String, String> storage = const {},
}) async {
  FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({...storage});
  api.getServerInfoHandler = ({required baseUrl, required token}) async => serverApiLevel == 0
      ? ServerInfoDto.legacy
      : ServerInfoDto(version: '1.5.0', apiLevel: serverApiLevel, minAppApiLevel: 0);
  final c = ProviderContainer(
    overrides: [
      apiClientProvider.overrideWithValue(api),
      maxHeartRateStoreProvider.overrideWithValue(
        MaxHeartRateStore(storage: const FlutterSecureStorage()),
      ),
      authStateControllerProvider.overrideWith(signedIn ? _SignedIn.new : _SignedOut.new),
    ],
  );
  addTearDown(c.dispose);
  c.read(maxHeartRateControllerProvider);
  await pumpEventQueue();
  return c;
}

void main() {
  test('loads the set and recorded max from the server', () async {
    final api = FakeApiClient()
      ..mySettings = const UserSettingsDto(maxHrBpm: null, observedMaxHrBpm: 187);
    final c = await _container(api);
    final settings = c.read(maxHeartRateControllerProvider);
    expect(settings.setBpm, isNull);
    expect(settings.observedBpm, 187);
    expect(settings.effectiveBpm, 187);
    expect(settings.pendingSync, isFalse);
  });

  test('a set value wins over the recorded one', () async {
    final api = FakeApiClient()
      ..mySettings = const UserSettingsDto(maxHrBpm: 192, observedMaxHrBpm: 187);
    final c = await _container(api);
    expect(c.read(maxHeartRateControllerProvider).effectiveBpm, 192);
  });

  test('setting a value sends it, and clearing sends null', () async {
    final api = FakeApiClient()..mySettings = const UserSettingsDto(observedMaxHrBpm: 180);
    final c = await _container(api);
    final controller = c.read(maxHeartRateControllerProvider.notifier);

    await controller.setMaxHeartRate(195);
    expect(api.maxHeartRatePatches, [195]);
    expect(c.read(maxHeartRateControllerProvider).effectiveBpm, 195);
    expect(c.read(maxHeartRateControllerProvider).pendingSync, isFalse);

    await controller.setMaxHeartRate(null);
    expect(api.maxHeartRatePatches, [195, null]);
    expect(c.read(maxHeartRateControllerProvider).effectiveBpm, 180);
  });

  test('rejects an implausible value without sending anything', () async {
    final api = FakeApiClient();
    final c = await _container(api);
    await expectLater(
      c.read(maxHeartRateControllerProvider.notifier).setMaxHeartRate(60),
      throwsArgumentError,
    );
    expect(api.maxHeartRatePatches, isEmpty);
  });

  test('offline, a change waits on the phone and is sent on the next refresh', () async {
    final api = FakeApiClient()..settingsFailure = const ApiNetworkException('offline');
    final c = await _container(api);
    final controller = c.read(maxHeartRateControllerProvider.notifier);

    await controller.setMaxHeartRate(190);
    expect(c.read(maxHeartRateControllerProvider).effectiveBpm, 190);
    expect(c.read(maxHeartRateControllerProvider).pendingSync, isTrue);

    api.settingsFailure = null;
    await controller.refresh();
    expect(api.maxHeartRatePatches, [190]);
    expect(c.read(maxHeartRateControllerProvider).pendingSync, isFalse);
  });

  test('a waiting change survives a restart', () async {
    final api = FakeApiClient()..mySettings = const UserSettingsDto(maxHrBpm: 170);
    final c = await _container(
      api,
      storage: {'max_hr_set_bpm': '188', 'max_hr_pending': 'true'},
    );
    // Sent at startup, and not overwritten by the server's older 170.
    expect(api.maxHeartRatePatches, [188]);
    expect(c.read(maxHeartRateControllerProvider).setBpm, 188);
  });

  test('without a waiting change, the server value wins (changed on the web)', () async {
    final api = FakeApiClient()..mySettings = const UserSettingsDto(maxHrBpm: 176);
    final c = await _container(api, storage: {'max_hr_set_bpm': '188'});
    expect(api.maxHeartRatePatches, isEmpty);
    expect(c.read(maxHeartRateControllerProvider).setBpm, 176);
  });

  test('a rejected change is dropped for the server value', () async {
    final api = _RejectingPatchApi()..mySettings = const UserSettingsDto(maxHrBpm: 176);
    final c = await _container(api);
    await c.read(maxHeartRateControllerProvider.notifier).setMaxHeartRate(190);
    expect(c.read(maxHeartRateControllerProvider).setBpm, 176);
    expect(c.read(maxHeartRateControllerProvider).pendingSync, isFalse);
  });

  for (final level in [0, ApiLevels.userSettings - 1]) {
    test('a level-$level server: kept on the phone, settings endpoints never called', () async {
      final api = FakeApiClient()..mySettings = const UserSettingsDto(observedMaxHrBpm: 180);
      final c = await _container(api, serverApiLevel: level);
      await c.read(maxHeartRateControllerProvider.notifier).setMaxHeartRate(185);

      final settings = c.read(maxHeartRateControllerProvider);
      expect(settings.serverUnsupported, isTrue);
      expect(settings.effectiveBpm, 185);
      expect(settings.observedBpm, isNull);
      expect(api.getMySettingsCallCount, 0);
      expect(api.maxHeartRatePatches, isEmpty);
    });
  }

  test('signed out: local only', () async {
    final api = FakeApiClient();
    final c = await _container(api, signedIn: false);
    await c.read(maxHeartRateControllerProvider.notifier).setMaxHeartRate(185);
    expect(c.read(maxHeartRateControllerProvider).effectiveBpm, 185);
    expect(api.getServerInfoCallCount, 0);
  });

  test('unreadable storage leaves the defaults instead of an uncaught error', () async {
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    final c = ProviderContainer(
      overrides: [
        maxHeartRateStoreProvider.overrideWithValue(_BrokenStore()),
        authStateControllerProvider.overrideWith(_SignedOut.new),
      ],
    );
    addTearDown(c.dispose);
    c.read(maxHeartRateControllerProvider);
    await pumpEventQueue();
    expect(c.read(maxHeartRateControllerProvider).effectiveBpm, isNull);
  });

  test('the settings response is read tolerantly', () {
    final dto = UserSettingsDto.fromJson({'max_hr_bpm': '190', 'observed_max_hr_bpm': 181.0});
    expect(dto.maxHrBpm, isNull);
    expect(dto.observedMaxHrBpm, 181);
    expect(UserSettingsDto.fromJson({}).observedMaxHrBpm, isNull);
  });
}
