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
    expect(find.textContaining('Not set.'), findsOneWidget);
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
}
