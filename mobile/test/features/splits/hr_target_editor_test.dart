import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/api_client.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/auth/auth_state_controller.dart';
import 'package:simple_activity_tracker/core/tracking/split_plan_controller.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/features/splits/splits_screen.dart';

import '../../fakes/fake_api_client.dart';

class _NotSignedInAuthController extends AuthStateController {
  @override
  Future<AuthState> build() async => AuthState.empty;
}

Future<ProviderContainer> _pump(
  WidgetTester tester,
  SplitPlan plan, {
  Map<String, String> stored = const {},
}) async {
  FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({...stored});
  final container = ProviderContainer(
    overrides: [
      authStateControllerProvider.overrideWith(_NotSignedInAuthController.new),
      apiClientProvider.overrideWithValue(FakeApiClient()),
    ],
  );
  addTearDown(container.dispose);
  await container.read(splitPlanControllerProvider.notifier).select(plan);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: SplitsScreen()),
    ),
  );
  await tester.pumpAndSettle();
  return container;
}

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.dragUntilVisible(
    finder,
    find.byType(SingleChildScrollView).first,
    const Offset(0, -100),
  );
  await tester.pumpAndSettle();
}

/// Issue #249: each split's heart rate target is set from a button under its
/// pace target, opening a dialog.
void main() {
  testWidgets('the rolling target gets a zone, shown with the user\'s bpm', (tester) async {
    final container = await _pump(tester, SplitPlan.defaultPlan, stored: {'max_hr_set_bpm': '180'});
    final button = find.byKey(const ValueKey('rolling_hr_target'));
    await _reveal(tester, button);
    await tester.tap(button);
    await tester.pumpAndSettle();

    // With zones known, the dialog opens on Zone, showing each zone's bpm.
    expect(find.text('108–125 bpm'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('hr_target_zone-4')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('hr_target_bound')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('No more than').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Set'));
    await tester.pumpAndSettle();

    expect(
      container.read(splitPlanControllerProvider).rollingHrTarget,
      const HrTarget.zone(4, bound: HrZoneBound.atMost),
    );
    expect(find.text('≤ Z4 (161)'), findsOneWidget);
  });

  testWidgets('a custom split gets a bpm ± tolerance, then loses it', (tester) async {
    final container = await _pump(
      tester,
      const SplitPlan(
        base: SplitPreference.defaultPreference,
        customSplits: [PlannedSplit(size: 1000), PlannedSplit(size: 500)],
      ),
    );
    final button = find.byKey(const ValueKey('custom_hr_target-1'));
    await _reveal(tester, button);
    await tester.tap(button);
    await tester.pumpAndSettle();

    await tester.tap(find.text('bpm ±'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('hr_target_bpm')), '150');
    await tester.tap(find.text('Set'));
    await tester.pumpAndSettle();
    expect(
      container.read(splitPlanControllerProvider).customSplits[1].hrTarget,
      const HrTarget.range(minBpm: 145, maxBpm: 155),
    );
    expect(container.read(splitPlanControllerProvider).customSplits[0].hrTarget, isNull);

    await tester.tap(button);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(container.read(splitPlanControllerProvider).customSplits[1].hrTarget, isNull);
  });

  testWidgets('a range must have its lowest below its highest', (tester) async {
    final container = await _pump(tester, SplitPlan.defaultPlan);
    final button = find.byKey(const ValueKey('rolling_hr_target'));
    await _reveal(tester, button);
    await tester.tap(button);
    await tester.pumpAndSettle();

    // No zones without a max HR, so the dialog opens on Range.
    await tester.enterText(find.byKey(const ValueKey('hr_target_min')), '150');
    await tester.enterText(find.byKey(const ValueKey('hr_target_max')), '140');
    await tester.tap(find.text('Set'));
    await tester.pumpAndSettle();
    expect(find.text('The lowest heart rate must be below the highest'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('hr_target_min')), '');
    await tester.tap(find.text('Set'));
    await tester.pumpAndSettle();
    expect(
      container.read(splitPlanControllerProvider).rollingHrTarget,
      const HrTarget.range(maxBpm: 140),
    );
  });

  testWidgets('a zone target with no max HR is flagged', (tester) async {
    await _pump(
      tester,
      const SplitPlan(base: SplitPreference.defaultPreference, rollingHrTarget: HrTarget.zone(2)),
    );
    final button = find.byKey(const ValueKey('rolling_hr_target'));
    await _reveal(tester, button);
    expect(find.text('Z2 (no max HR)'), findsOneWidget);
  });

  testWidgets('apply target to all takes the heart rate target too', (tester) async {
    final container = await _pump(
      tester,
      const SplitPlan(
        base: SplitPreference.defaultPreference,
        customSplits: [
          PlannedSplit(size: 1000, hrTarget: HrTarget.range(maxBpm: 160)),
          PlannedSplit(size: 500),
        ],
      ),
    );
    final apply = find.text('Apply target to all');
    await _reveal(tester, apply);
    await tester.tap(apply);
    await tester.pumpAndSettle();
    expect(
      container.read(splitPlanControllerProvider).customSplits[1].hrTarget,
      const HrTarget.range(maxBpm: 160),
    );
  });
}
