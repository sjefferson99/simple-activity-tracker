import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/api_client.dart';
import 'package:simple_activity_tracker/core/api/dto/longest_activity_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/server_info_dto.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/auth/auth_state_controller.dart';
import 'package:simple_activity_tracker/core/sync/file_run_store.dart';
import 'package:simple_activity_tracker/core/tracking/activity_mode_controller.dart';
import 'package:simple_activity_tracker/core/tracking/split_plan_controller.dart';
import 'package:simple_activity_tracker/core/version/api_compat.dart';
import 'package:simple_activity_tracker/domain/tracking/activity_mode.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/features/splits/longest_run_note.dart';
import 'package:simple_activity_tracker/features/splits/splits_screen.dart';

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

const _km = SplitPreference(kind: SplitKind.distanceKm, value: 1);

/// 10 km longest run on 6 Dec, and a plan of [plannedKm] km.
Future<ProviderContainer> _container({
  required double plannedKm,
  int serverApiLevel = ApiLevels.longestActivity,
  double? longestMeters = 10000,
  ActivityMode mode = ActivityMode.running,
  bool custom = true,
  bool signedIn = true,
  double? localMeters,
}) async {
  FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
  final api = FakeApiClient()
    ..longestActivity = LongestActivityDto(
      distanceMeters: longestMeters,
      startedAt: longestMeters == null ? null : DateTime(2026, 12, 6, 9),
    )
    ..getServerInfoHandler = ({required baseUrl, required token}) async =>
        ServerInfoDto(
          version: '1.6.0',
          apiLevel: serverApiLevel,
          minAppApiLevel: 0,
        );
  final c = ProviderContainer(
    overrides: [
      apiClientProvider.overrideWithValue(api),
      runStoreProvider.overrideWithValue(
        FakeRunStore()
          ..seed(recordOf('local', meters: localMeters ?? 0, daysAgo: 1)),
      ),
      authStateControllerProvider.overrideWith(
        signedIn ? _SignedIn.new : _SignedOut.new,
      ),
    ],
  );
  addTearDown(c.dispose);
  await c.read(activityModeControllerProvider.notifier).select(mode);
  await c
      .read(splitPlanControllerProvider.notifier)
      .select(
        custom
            ? SplitPlan(
                base: _km,
                customSplits: [PlannedSplit(size: plannedKm * 1000)],
              )
            : const SplitPlan(base: _km),
      );
  return c;
}

Future<void> _pumpSplits(WidgetTester tester, ProviderContainer c) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: SplitsScreen()),
    ),
  );
  await tester.pumpAndSettle();
  await tester.dragUntilVisible(
    find.text('Audio cues'),
    find.byType(ListView),
    const Offset(0, -200),
  );
  await tester.pumpAndSettle();
}

Future<void> _pumpLine(WidgetTester tester, ProviderContainer c) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: Scaffold(body: LongestRunWarningLine())),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('shows the longest run and warns about a plan over 10% longer', (
    tester,
  ) async {
    final c = await _container(plannedKm: 11.5);
    await _pumpSplits(tester, c);
    expect(
      find.text('Longest run in the last 30 days: 10 km (6 Dec)'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('longest_run_warning')), findsOneWidget);
    expect(find.textContaining('This plan is 15% longer'), findsOneWidget);
  });

  testWidgets('no warning within 10%', (tester) async {
    final c = await _container(plannedKm: 11);
    await _pumpSplits(tester, c);
    expect(
      find.text('Longest run in the last 30 days: 10 km (6 Dec)'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('longest_run_warning')), findsNothing);
  });

  testWidgets('a rolling plan shows the longest run but never warns', (
    tester,
  ) async {
    final c = await _container(plannedKm: 0, custom: false);
    await _pumpSplits(tester, c);
    expect(
      find.text('Longest run in the last 30 days: 10 km (6 Dec)'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('longest_run_warning')), findsNothing);
  });

  testWidgets('no runs in the window says so, without a warning', (
    tester,
  ) async {
    final c = await _container(plannedKm: 20, longestMeters: null);
    await _pumpSplits(tester, c);
    expect(find.text('No runs in the last 30 days.'), findsOneWidget);
    expect(find.byKey(const ValueKey('longest_run_warning')), findsNothing);
  });

  testWidgets('an older server: the runs on the phone, and says so', (
    tester,
  ) async {
    final c = await _container(
      plannedKm: 20,
      serverApiLevel: ApiLevels.longestActivity - 1,
      localMeters: 8000,
    );
    await _pumpSplits(tester, c);
    expect(
      find.textContaining(
        'Longest run on this phone in the last 30 days: 8 km',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('This plan is 150% longer'), findsOneWidget);
  });

  testWidgets('signed out: warns from the runs on the phone', (tester) async {
    final c = await _container(
      plannedKm: 12,
      signedIn: false,
      localMeters: 10000,
    );
    await _pumpSplits(tester, c);
    expect(
      find.textContaining(
        'Longest run on this phone in the last 30 days: 10 km',
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('longest_run_warning')), findsOneWidget);
  });

  testWidgets('signed out with no runs on the phone says so', (tester) async {
    final c = await _container(plannedKm: 12, signedIn: false);
    await _pumpSplits(tester, c);
    expect(
      find.text('No runs on this phone in the last 30 days.'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('longest_run_warning')), findsNothing);
  });

  testWidgets('walks show nothing', (tester) async {
    final c = await _container(plannedKm: 20, mode: ActivityMode.walking);
    await _pumpSplits(tester, c);
    expect(find.byKey(const ValueKey('longest_run_note')), findsNothing);
  });

  testWidgets('home screen line shows only over the guideline', (tester) async {
    final over = await _container(plannedKm: 12);
    await _pumpLine(tester, over);
    expect(
      find.text('20% longer than your longest run in 30 days'),
      findsOneWidget,
    );

    final within = await _container(plannedKm: 10.5);
    await _pumpLine(tester, within);
    expect(
      find.byKey(const ValueKey('longest_run_warning_line')),
      findsNothing,
    );
  });
}
