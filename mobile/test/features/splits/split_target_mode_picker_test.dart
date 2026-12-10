import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/api_client.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/auth/auth_state_controller.dart';
import 'package:simple_activity_tracker/core/tracking/split_plan_controller.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';
import 'package:simple_activity_tracker/features/splits/splits_screen.dart';

import '../../fakes/fake_api_client.dart';

class _NotSignedInAuthController extends AuthStateController {
  @override
  Future<AuthState> build() async => AuthState.empty;
}

Future<ProviderContainer> _pump(WidgetTester tester, SplitPlan plan) async {
  final container = ProviderContainer(
    overrides: [
      authStateControllerProvider.overrideWith(_NotSignedInAuthController.new),
      apiClientProvider.overrideWithValue(FakeApiClient()),
    ],
  );
  addTearDown(container.dispose);
  FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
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

/// Issue #226: each target's mode is picked from a compact "@ / ≤ / ≥"
/// button beside the target field.
void main() {
  testWidgets('the rolling target can be made "no faster than"', (
    tester,
  ) async {
    final container = await _pump(
      tester,
      const SplitPlan(
        base: SplitPreference.defaultPreference,
        rollingTargetSpeedMps: 2.5,
      ),
    );
    final button = find.byKey(const ValueKey('rolling_target_mode'));
    await _reveal(tester, button);
    expect(
      find.descendant(of: button, matching: find.text('@')),
      findsOneWidget,
    );

    await tester.tap(button);
    await tester.pumpAndSettle();
    await tester.tap(find.text('No faster than (≥)').last);
    await tester.pumpAndSettle();

    expect(
      container.read(splitPlanControllerProvider).rollingTargetMode,
      SplitTargetMode.noFaster,
    );
    // Pace targets: no faster than means a pace at or above the number.
    expect(
      find.descendant(of: button, matching: find.text('≥')),
      findsOneWidget,
    );
    expect(find.text('red only when too fast'), findsOneWidget);
  });

  testWidgets('a custom split keeps its own mode', (tester) async {
    final container = await _pump(
      tester,
      const SplitPlan(
        base: SplitPreference.defaultPreference,
        customSplits: [
          PlannedSplit(size: 1000, targetSpeedMps: 3.5),
          PlannedSplit(size: 1000, targetSpeedMps: 2.5),
        ],
      ),
    );
    final button = find.byKey(const ValueKey('custom_target_mode-1'));
    await _reveal(tester, button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    await tester.tap(find.text('No slower than (≤)').last);
    await tester.pumpAndSettle();

    final splits = container.read(splitPlanControllerProvider).customSplits;
    expect(splits.map((s) => s.targetMode), [
      SplitTargetMode.exact,
      SplitTargetMode.noSlower,
    ]);
  });
}
