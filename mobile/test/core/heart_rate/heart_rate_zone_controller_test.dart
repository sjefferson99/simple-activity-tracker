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
import 'package:simple_activity_tracker/core/heart_rate/heart_rate_zone_controller.dart';
import 'package:simple_activity_tracker/core/version/api_compat.dart';
import 'package:simple_activity_tracker/domain/tracking/heart_rate_zones.dart';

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
  Future<UserSettingsDto> patchMySettings({
    required String baseUrl,
    required String token,
    required UserSettingsPatchDto patch,
  }) async => throw const ApiRejectedException('no', statusCode: 422);
}

class _BrokenStore extends HeartRateZoneStore {
  @override
  Future<HeartRateZoneSettings> read() async => throw Exception('keystore unavailable');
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
      heartRateZoneStoreProvider.overrideWithValue(
        HeartRateZoneStore(storage: const FlutterSecureStorage()),
      ),
      authStateControllerProvider.overrideWith(signedIn ? _SignedIn.new : _SignedOut.new),
    ],
  );
  addTearDown(c.dispose);
  c.read(heartRateZoneControllerProvider);
  await pumpEventQueue();
  return c;
}

void main() {
  test('loads the set and recorded max from the server', () async {
    final api = FakeApiClient()
      ..mySettings = const UserSettingsDto(maxHrBpm: null, observedMaxHrBpm: 187);
    final c = await _container(api);
    final settings = c.read(heartRateZoneControllerProvider);
    expect(settings.setBpm, isNull);
    expect(settings.observedBpm, 187);
    expect(settings.effectiveBpm, 187);
    expect(settings.pendingSync, isFalse);
  });

  test('a set value wins over the recorded one', () async {
    final api = FakeApiClient()
      ..mySettings = const UserSettingsDto(maxHrBpm: 192, observedMaxHrBpm: 187);
    final c = await _container(api);
    expect(c.read(heartRateZoneControllerProvider).effectiveBpm, 192);
  });

  test('setting a value sends it, and clearing sends null', () async {
    final api = FakeApiClient()..mySettings = const UserSettingsDto(observedMaxHrBpm: 180);
    final c = await _container(api);
    final controller = c.read(heartRateZoneControllerProvider.notifier);

    await controller.setMaxHeartRate(195);
    expect(api.maxHeartRatePatches, [195]);
    expect(c.read(heartRateZoneControllerProvider).effectiveBpm, 195);
    expect(c.read(heartRateZoneControllerProvider).pendingSync, isFalse);

    await controller.setMaxHeartRate(null);
    expect(api.maxHeartRatePatches, [195, null]);
    expect(c.read(heartRateZoneControllerProvider).effectiveBpm, 180);
  });

  test('rejects an implausible value without sending anything', () async {
    final api = FakeApiClient();
    final c = await _container(api);
    await expectLater(
      c.read(heartRateZoneControllerProvider.notifier).setMaxHeartRate(60),
      throwsArgumentError,
    );
    expect(api.maxHeartRatePatches, isEmpty);
  });

  test('offline, a change waits on the phone and is sent on the next refresh', () async {
    final api = FakeApiClient()..settingsFailure = const ApiNetworkException('offline');
    final c = await _container(api);
    final controller = c.read(heartRateZoneControllerProvider.notifier);

    await controller.setMaxHeartRate(190);
    expect(c.read(heartRateZoneControllerProvider).effectiveBpm, 190);
    expect(c.read(heartRateZoneControllerProvider).pendingSync, isTrue);

    api.settingsFailure = null;
    await controller.refresh();
    expect(api.maxHeartRatePatches, [190]);
    expect(c.read(heartRateZoneControllerProvider).pendingSync, isFalse);
  });

  test('a waiting change survives a restart', () async {
    final api = FakeApiClient()..mySettings = const UserSettingsDto(maxHrBpm: 170);
    final c = await _container(api, storage: {'max_hr_set_bpm': '188', 'max_hr_pending': 'true'});
    // Sent at startup, and not overwritten by the server's older 170.
    expect(api.maxHeartRatePatches, [188]);
    expect(c.read(heartRateZoneControllerProvider).setBpm, 188);
  });

  test('without a waiting change, the server value wins (changed on the web)', () async {
    final api = FakeApiClient()..mySettings = const UserSettingsDto(maxHrBpm: 176);
    final c = await _container(api, storage: {'max_hr_set_bpm': '188'});
    expect(api.maxHeartRatePatches, isEmpty);
    expect(c.read(heartRateZoneControllerProvider).setBpm, 176);
  });

  test('a rejected change is dropped for the server value', () async {
    final api = _RejectingPatchApi()..mySettings = const UserSettingsDto(maxHrBpm: 176);
    final c = await _container(api);
    await c.read(heartRateZoneControllerProvider.notifier).setMaxHeartRate(190);
    expect(c.read(heartRateZoneControllerProvider).setBpm, 176);
    expect(c.read(heartRateZoneControllerProvider).pendingSync, isFalse);
  });

  for (final level in [0, ApiLevels.userSettings - 1]) {
    test('a level-$level server: kept on the phone, settings endpoints never called', () async {
      final api = FakeApiClient()..mySettings = const UserSettingsDto(observedMaxHrBpm: 180);
      final c = await _container(api, serverApiLevel: level);
      await c.read(heartRateZoneControllerProvider.notifier).setMaxHeartRate(185);

      final settings = c.read(heartRateZoneControllerProvider);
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
    await c.read(heartRateZoneControllerProvider.notifier).setMaxHeartRate(185);
    expect(c.read(heartRateZoneControllerProvider).effectiveBpm, 185);
    expect(api.getServerInfoCallCount, 0);
  });

  test('unreadable storage leaves the defaults instead of an uncaught error', () async {
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
    final c = ProviderContainer(
      overrides: [
        heartRateZoneStoreProvider.overrideWithValue(_BrokenStore()),
        authStateControllerProvider.overrideWith(_SignedOut.new),
      ],
    );
    addTearDown(c.dispose);
    c.read(heartRateZoneControllerProvider);
    await pumpEventQueue();
    expect(c.read(heartRateZoneControllerProvider).effectiveBpm, isNull);
  });

  test('the settings response is read tolerantly', () {
    final dto = UserSettingsDto.fromJson({'max_hr_bpm': '190', 'observed_max_hr_bpm': 181.0});
    expect(dto.maxHrBpm, isNull);
    expect(dto.observedMaxHrBpm, 181);
    expect(UserSettingsDto.fromJson({}).observedMaxHrBpm, isNull);
  });

  // --- issue #248: resting heart rate and zones --------------------------

  const bpmZones = HeartRateZoneScheme(
    basis: HeartRateZoneBasis.bpm,
    floors: [110, 130, 145, 160, 172],
  );
  const reserveZones = HeartRateZoneScheme(
    basis: HeartRateZoneBasis.percentHrReserve,
    floors: [60, 70, 80, 85, 90],
  );

  test('loads resting HR and zones from a level-9 server', () async {
    final api = FakeApiClient()
      ..mySettings = const UserSettingsDto(maxHrBpm: 190, restingHrBpm: 50, hrZones: reserveZones);
    final c = await _container(api, serverApiLevel: ApiLevels.heartRateZoneSettings);
    final settings = c.read(heartRateZoneControllerProvider);
    expect(settings.restingBpm, 50);
    expect(settings.scheme, reserveZones);
    expect(settings.floorsBpm!.first, closeTo(134, 1e-9));
    expect(settings.zonesServerUnsupported, isFalse);
  });

  test('sends only what changed here', () async {
    final api = FakeApiClient()..mySettings = const UserSettingsDto(maxHrBpm: 190);
    final c = await _container(api, serverApiLevel: ApiLevels.heartRateZoneSettings);
    final controller = c.read(heartRateZoneControllerProvider.notifier);

    await controller.setRestingHeartRate(48);
    await controller.setZones(bpmZones);
    expect(api.settingsPatches, [
      {'resting_hr_bpm': 48},
      {
        'hr_zones': {
          'basis': 'bpm',
          'floors': [110, 130, 145, 160, 172],
        },
      },
    ]);
    final settings = c.read(heartRateZoneControllerProvider);
    expect(settings.pendingSync, isFalse);
    expect(settings.scheme, bpmZones);

    await controller.setZones(HeartRateZoneScheme.defaults);
    expect(api.settingsPatches.last, {'hr_zones': null});
    expect(c.read(heartRateZoneControllerProvider).scheme.isDefault, isTrue);
  });

  test('without a waiting change, zones changed on the web win', () async {
    final api = FakeApiClient()..mySettings = const UserSettingsDto(hrZones: bpmZones);
    final c = await _container(
      api,
      serverApiLevel: ApiLevels.heartRateZoneSettings,
      storage: {'hr_zones': '{"basis":"percent_max_hr","floors":[55,65,75,85,95]}'},
    );
    expect(api.settingsPatches, isEmpty);
    expect(c.read(heartRateZoneControllerProvider).scheme, bpmZones);
  });

  test('waiting zones survive a restart and are sent at startup', () async {
    final api = FakeApiClient()..mySettings = const UserSettingsDto(maxHrBpm: 170);
    final c = await _container(
      api,
      serverApiLevel: ApiLevels.heartRateZoneSettings,
      storage: {
        'hr_zones': '{"basis":"bpm","floors":[110,130,145,160,172]}',
        'hr_zones_pending': 'true',
      },
    );
    expect(api.settingsPatches, [
      {
        'hr_zones': {
          'basis': 'bpm',
          'floors': [110, 130, 145, 160, 172],
        },
      },
    ]);
    expect(c.read(heartRateZoneControllerProvider).scheme, bpmZones);
    // The max HR wasn't touched, so the server's stands.
    expect(c.read(heartRateZoneControllerProvider).setBpm, 170);
  });

  test('a level-8 server: max HR syncs, zones and resting HR stay waiting here', () async {
    final api = FakeApiClient()..mySettings = const UserSettingsDto(observedMaxHrBpm: 180);
    final c = await _container(api, serverApiLevel: ApiLevels.heartRateZoneSettings - 1);
    final controller = c.read(heartRateZoneControllerProvider.notifier);

    await controller.setRestingHeartRate(48);
    await controller.setZones(bpmZones);
    await controller.setMaxHeartRate(190);
    expect(api.settingsPatches, [
      {'max_hr_bpm': 190},
    ]);
    final settings = c.read(heartRateZoneControllerProvider);
    expect(settings.zonesServerUnsupported, isTrue);
    expect(settings.restingBpm, 48);
    expect(settings.scheme, bpmZones);
    expect(settings.restingPending, isTrue);
    expect(settings.zonesPending, isTrue);
    expect(settings.maxPending, isFalse);
  });

  test('rejects an invalid resting HR or scheme without sending anything', () async {
    final api = FakeApiClient();
    final c = await _container(api, serverApiLevel: ApiLevels.heartRateZoneSettings);
    final controller = c.read(heartRateZoneControllerProvider.notifier);
    await expectLater(controller.setRestingHeartRate(120), throwsArgumentError);
    await expectLater(
      controller.setZones(
        const HeartRateZoneScheme(basis: HeartRateZoneBasis.bpm, floors: [110, 100, 145, 160, 172]),
      ),
      throwsArgumentError,
    );
    expect(api.settingsPatches, isEmpty);
  });

  test('bpm zones give a zone with no max heart rate', () async {
    final api = FakeApiClient()..mySettings = const UserSettingsDto(hrZones: bpmZones);
    final c = await _container(api, serverApiLevel: ApiLevels.heartRateZoneSettings);
    expect(c.read(heartRateZoneControllerProvider).effectiveBpm, isNull);
    expect(c.read(heartRateZoneControllerProvider).floorsBpm, [110, 130, 145, 160, 172]);
  });

  test('zones are read tolerantly', () {
    UserSettingsDto read(Object? zones) => UserSettingsDto.fromJson({'hr_zones': zones});
    expect(
      read({
        'basis': 'bpm',
        'floors': [110, 130, 145, 160, 172],
      }).hrZones,
      bpmZones,
    );
    expect(
      read({
        'basis': 'lactate',
        'floors': [1, 2, 3, 4, 5],
      }).hrZones,
      isNull,
    );
    expect(
      read({
        'basis': 'bpm',
        'floors': [110, 100, 145, 160, 172],
      }).hrZones,
      isNull,
    );
    expect(
      read({
        'basis': 'bpm',
        'floors': [110, 130.5, 145, 160, 172],
      }).hrZones,
      isNull,
    );
    expect(read('junk').hrZones, isNull);
    expect(UserSettingsDto.fromJson({'resting_hr_bpm': 'x'}).restingHrBpm, isNull);
  });
}
