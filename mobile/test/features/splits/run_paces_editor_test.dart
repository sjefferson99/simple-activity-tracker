import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/api_client.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/auth/auth_state_controller.dart';
import 'package:simple_activity_tracker/core/tracking/core_paces_controller.dart';
import 'package:simple_activity_tracker/core/tracking/split_plan_controller.dart';
import 'package:simple_activity_tracker/domain/tracking/run_paces.dart';
import 'package:simple_activity_tracker/features/settings/core_paces_section.dart';
import 'package:simple_activity_tracker/features/splits/splits_screen.dart';

import '../../fakes/fake_api_client.dart';

class _NotSignedInAuthController extends AuthStateController {
  @override
  Future<AuthState> build() async => AuthState.empty;
}

const _customPlan = {
  'base': {'kind': 'timeMin', 'value': 1, 'timeSplitDisplayUnit': 'km'},
  'customSplits': [
    {'size': 90, 'targetSpeedMps': 2.5},
  ],
  'targetsAsPace': true,
};

Future<ProviderContainer> _pump(
  WidgetTester tester,
  Widget home, {
  Map<String, String> stored = const {},
}) async {
  FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({...stored});
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        authStateControllerProvider.overrideWith(_NotSignedInAuthController.new),
        apiClientProvider.overrideWithValue(FakeApiClient()),
      ],
      child: MaterialApp(home: Scaffold(body: home)),
    ),
  );
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(tester.element(find.byWidget(home)));
}

/// The screen's list builds lazily: scroll until [finder] is built.
Future<void> _reveal(WidgetTester tester, Finder finder, {double delta = 200}) async {
  await tester.scrollUntilVisible(finder, delta, scrollable: find.byType(Scrollable).first);
  await tester.pumpAndSettle();
}

Future<void> _choose(WidgetTester tester, String key, String option) async {
  await _reveal(tester, find.byKey(ValueKey(key)));
  await tester.tap(find.byKey(ValueKey(key)));
  await tester.pumpAndSettle();
  await tester.tap(find.textContaining(option).last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a split can follow a core pace; unset, it says so', (tester) async {
    final c = await _pump(
      tester,
      const SplitsScreen(),
      stored: {'split_plan': jsonEncode(_customPlan)},
    );

    await _choose(tester, 'custom_target_pace-0', 'Walk (not set)');

    final split = c.read(splitPlanControllerProvider).customSplits.single;
    expect(split.paceName, 'walk');
    expect(find.text("Walk isn't set: set it in Settings before you start"), findsOneWidget);
    // The number box is gone while the split follows a pace.
    expect(
      find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('custom_target-0-'),
      ),
      findsNothing,
    );

    await _choose(tester, 'custom_target_pace-0', 'Number');
    expect(c.read(splitPlanControllerProvider).customSplits.single.paceName, isNull);
  });

  testWidgets('a set core pace fills the split in', (tester) async {
    final c = await _pump(
      tester,
      const SplitsScreen(),
      stored: {
        'split_plan': jsonEncode(_customPlan),
        'core_paces': jsonEncode({'walk': 1.6667}),
      },
    );
    await _choose(tester, 'custom_target_pace-0', 'Walk ·');
    expect(find.textContaining("isn't set"), findsNothing);
    expect(c.read(splitPlanControllerProvider).customSplits.single.paceName, 'walk');
    // 1:30 at 10:00 /km. The stored number is filled in again at run start.
    expect(find.textContaining('= 150 m'), findsOneWidget);
  });

  testWidgets('a run plan pace is added, used, and can\'t be removed while used', (tester) async {
    final c = await _pump(
      tester,
      const SplitsScreen(),
      stored: {'split_plan': jsonEncode(_customPlan)},
    );

    await _reveal(tester, find.byKey(const ValueKey('add_run_pace')));
    await tester.tap(find.byKey(const ValueKey('add_run_pace')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('pace_dialog_name')), 'Slow run');
    await tester.enterText(find.byKey(const ValueKey('pace_dialog_value')), '6:40');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.textContaining('is a core pace'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('pace_dialog_name')), 'Stride');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(c.read(splitPlanControllerProvider).paces, [
      const RunPace(name: 'Stride', targetMps: 2.5),
    ]);

    await _choose(tester, 'custom_target_pace-0', 'Stride ·');
    expect(c.read(splitPlanControllerProvider).customSplits.single.paceName, 'Stride');

    await _reveal(tester, find.byTooltip('Remove pace'), delta: -200);
    await tester.tap(find.byTooltip('Remove pace'));
    await tester.pumpAndSettle();
    expect(find.textContaining('is still used by a target'), findsOneWidget);
    expect(c.read(splitPlanControllerProvider).paces, hasLength(1));
  });

  testWidgets('Settings sets and clears a core pace', (tester) async {
    final c = await _pump(tester, const SingleChildScrollView(child: CorePacesSection()));
    expect(find.text('Not set'), findsNWidgets(4));

    await tester.tap(find.byKey(const ValueKey('core_pace-walk')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('pace_dialog_value')), '10:00');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(c.read(corePacesControllerProvider).paces.of(CorePace.walk), closeTo(1000 / 600, 1e-9));
    expect(find.text('10:00 min/km'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('core_pace-walk')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    expect(c.read(corePacesControllerProvider).paces.of(CorePace.walk), isNull);
  });
}
