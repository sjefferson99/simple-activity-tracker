import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/api_client.dart';
import 'package:simple_activity_tracker/core/api/dto/server_info_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/user_settings_dto.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/auth/auth_state_controller.dart';
import 'package:simple_activity_tracker/domain/tracking/heart_rate_zones.dart';
import 'package:simple_activity_tracker/features/settings/heart_rate_zones_section.dart';

import '../../fakes/fake_api_client.dart';

class _SignedIn extends AuthStateController {
  @override
  Future<AuthState> build() async =>
      const AuthState(serverUrl: 'https://runner.example.com', token: 't', email: 'a@b.c');
}

Future<FakeApiClient> _pump(
  WidgetTester tester, {
  UserSettingsDto settings = const UserSettingsDto(),
  int serverApiLevel = 6,
}) async {
  FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
  final api = FakeApiClient()
    ..mySettings = settings
    ..getServerInfoHandler = ({required baseUrl, required token}) async =>
        ServerInfoDto(version: '1.5.0', apiLevel: serverApiLevel, minAppApiLevel: 0);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiClientProvider.overrideWithValue(api),
        authStateControllerProvider.overrideWith(_SignedIn.new),
      ],
      child: const MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: HeartRateZonesSection())),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return api;
}

void main() {
  testWidgets('shows the recorded max and its zones', (tester) async {
    await _pump(tester, settings: const UserSettingsDto(observedMaxHrBpm: 190));
    expect(find.text('190 bpm, the highest held in the past year'), findsOneWidget);
    expect(find.text('95–113 bpm'), findsOneWidget);
    expect(find.text('171+ bpm'), findsOneWidget);
  });

  testWidgets('with no max, explains how to get one and shows no zones', (tester) async {
    await _pump(tester);
    expect(find.textContaining('Not set. Set it here'), findsOneWidget);
    expect(find.text('Zone 1'), findsNothing);
  });

  testWidgets('setting a value saves it to the server', (tester) async {
    final api = await _pump(tester, settings: const UserSettingsDto(observedMaxHrBpm: 190));
    await tester.tap(find.byKey(const Key('max_heart_rate_tile')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('max_heart_rate_field')), '200');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(api.maxHeartRatePatches, [200]);
    expect(find.text('200 bpm, set by you'), findsOneWidget);
    expect(find.text('180+ bpm'), findsOneWidget);
  });

  testWidgets('an out-of-range value is refused inline', (tester) async {
    final api = await _pump(tester);
    await tester.tap(find.byKey(const Key('max_heart_rate_tile')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('max_heart_rate_field')), '60');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(find.text('Enter a whole number from 100 to 240'), findsOneWidget);
    expect(api.maxHeartRatePatches, isEmpty);
  });

  testWidgets('an older server: says it is kept on the phone', (tester) async {
    await _pump(tester, serverApiLevel: 5);
    expect(find.textContaining('too old to sync'), findsOneWidget);
  });

  // --- issue #248 ------------------------------------------------------------

  testWidgets('sets a resting heart rate', (tester) async {
    final api = await _pump(tester, serverApiLevel: 9);
    await tester.tap(find.byKey(const Key('resting_heart_rate_tile')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('resting_heart_rate_field')), '48');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(api.settingsPatches, [
      {'resting_hr_bpm': 48},
    ]);
    expect(find.text('48 bpm'), findsOneWidget);
  });

  testWidgets('edits zones in bpm and shows them', (tester) async {
    final api = await _pump(
      tester,
      settings: const UserSettingsDto(observedMaxHrBpm: 200),
      serverApiLevel: 9,
    );
    await tester.tap(find.byKey(const Key('heart_rate_zones_tile')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('bpm'));
    await tester.pumpAndSettle();
    // Converted at the same bpm: 50-90 % of 200.
    expect(find.widgetWithText(TextField, '100'), findsOneWidget);
    expect(find.widgetWithText(TextField, '180'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('heart_rate_zone_floor_5')), '175');
    await tester.tap(find.byKey(const Key('heart_rate_zones_save')));
    await tester.pumpAndSettle();

    expect(api.settingsPatches.single, {
      'hr_zones': {
        'basis': 'bpm',
        'floors': [100, 120, 140, 160, 175],
      },
    });
    expect(find.text('From 100, 120, 140, 160, 175 bpm'), findsOneWidget);
    expect(find.text('175+ bpm'), findsOneWidget);
  });

  testWidgets('an invalid scheme is refused inline and nothing is sent', (tester) async {
    final api = await _pump(tester, serverApiLevel: 9);
    await tester.tap(find.byKey(const Key('heart_rate_zones_tile')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('heart_rate_zone_floor_2')), '45');
    await tester.tap(find.byKey(const Key('heart_rate_zones_save')));
    await tester.pumpAndSettle();
    expect(find.text('Each zone must start above the one before it'), findsOneWidget);
    expect(api.settingsPatches, isEmpty);
  });

  testWidgets('heart rate reserve needs a resting heart rate', (tester) async {
    await _pump(tester, serverApiLevel: 9);
    await tester.tap(find.byKey(const Key('heart_rate_zones_tile')));
    await tester.pumpAndSettle();
    expect(find.text('Set a resting heart rate to use heart rate reserve.'), findsOneWidget);
    await tester.tap(find.text('% reserve'));
    await tester.pumpAndSettle();
    // Still % of max: the segment is disabled.
    expect(find.textContaining('percentage of your max heart rate'), findsOneWidget);
  });

  testWidgets('reset to defaults sends null', (tester) async {
    final api = await _pump(
      tester,
      settings: const UserSettingsDto(
        observedMaxHrBpm: 190,
        hrZones: HeartRateZoneScheme(
          basis: HeartRateZoneBasis.bpm,
          floors: [110, 130, 145, 160, 172],
        ),
      ),
      serverApiLevel: 9,
    );
    expect(find.text('172+ bpm'), findsOneWidget);
    await tester.tap(find.byKey(const Key('heart_rate_zones_tile')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('heart_rate_zones_reset')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('heart_rate_zones_reset')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('heart_rate_zones_save')));
    await tester.pumpAndSettle();
    expect(api.settingsPatches.single, {'hr_zones': null});
    expect(find.text('171+ bpm'), findsOneWidget);
  });

  testWidgets('a level-8 server: says zones stay on the phone', (tester) async {
    await _pump(tester, serverApiLevel: 8);
    await tester.tap(find.byKey(const Key('resting_heart_rate_tile')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('resting_heart_rate_field')), '48');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.textContaining('too old to sync resting heart rate and zones'), findsOneWidget);
  });
}
