import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/auth/auth_service.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_service.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_store.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan_selection.dart';
import 'package:simple_activity_tracker/domain/training_plans/training_plan_tolerance.dart';
import 'package:simple_activity_tracker/features/live_run/live_run_state.dart';
import 'package:simple_activity_tracker/features/training_plans/training_plan_finish_section.dart';

import '../../fakes/fake_api_client.dart';
import '../../fakes/fake_connectivity_monitor.dart';
import '../../fakes/fake_run_store.dart';

class _SignedIn extends AuthService {
  _SignedIn() : super(apiClient: FakeApiClient());

  @override
  Future<AuthState> currentState() async =>
      const AuthState(serverUrl: 'https://runner.example.com', token: 't');
}

const _selection = TrainingPlanSelection(
  trainingPlanId: 'tp-c25k',
  trainingPlanName: 'C25K',
  attemptId: 'att-1',
  stepId: 'step-1',
  repeat: 1,
  repeats: 2,
  runTitle: 'Week 1, run 1 of 2',
  runPlan: SplitPlan.defaultPlan,
);

void main() {
  late TrainingPlanStore store;
  late TrainingPlanService service;

  /// Built inside each test: futures made in setUp live outside the widget
  /// test's fake-async zone, and the store's would never complete in it.
  void setUpService(WidgetTester tester) {
    store = TrainingPlanStore.inMemory();
    // Offline, so the queue stays put for the test to read.
    final connectivity = FakeConnectivityMonitor(connected: false);
    service = TrainingPlanService(
      apiClient: FakeApiClient(),
      authService: _SignedIn(),
      store: store,
      runStore: FakeRunStore(),
      connectivity: connectivity,
      periodicInterval: null,
    );
    addTearDown(() {
      service.dispose();
      connectivity.dispose();
    });
  }

  /// What LiveRunController does at the finish: the tick is queued first.
  Future<TrainingPlanRunResult> finished(ToleranceResult tolerance) async {
    final uid = await service.tick(
      trainingPlanId: 'tp-c25k',
      attemptId: 'att-1',
      stepId: 'step-1',
      repeat: 1,
      clientRunId: 'run-1',
      tolerance: ToleranceVerdictInfo(tolerance.verdict, tolerance.ratio),
    );
    return TrainingPlanRunResult(
      selection: _selection,
      tickUid: uid,
      tolerance: tolerance,
      clientRunId: 'run-1',
    );
  }

  Future<void> pump(WidgetTester tester, TrainingPlanRunResult result) => tester.pumpWidget(
    ProviderScope(
      overrides: [trainingPlanServiceProvider.overrideWithValue(service)],
      child: MaterialApp(
        home: Scaffold(body: TrainingPlanFinishSection(result: result)),
      ),
    ),
  );

  Future<List<PendingTick>> queue() async => (await store.read()).queue;

  const short = ToleranceResult(
    verdict: ToleranceVerdict.tooShort,
    planned: 1800,
    actual: 1584,
    unit: ToleranceUnit.seconds,
    ratio: 0.88,
  );

  testWidgets('in tolerance: says it counted, nothing to answer', (tester) async {
    setUpService(tester);
    final result = await finished(
      const ToleranceResult(
        verdict: ToleranceVerdict.inTolerance,
        planned: 1800,
        actual: 1800,
        ratio: 1,
      ),
    );
    await pump(tester, result);
    expect(find.text('Counted toward C25K, Week 1, run 1 of 2: matched the plan'), findsOneWidget);
    expect(find.text('Count'), findsNothing);
    expect(await queue(), hasLength(1));
  });

  testWidgets('a rolling run plan has nothing to check: counted', (tester) async {
    setUpService(tester);
    await pump(tester, await finished(const ToleranceResult(verdict: ToleranceVerdict.noCheck)));
    expect(find.text('Counted toward C25K, Week 1, run 1 of 2'), findsOneWidget);
  });

  testWidgets('short: asks, and Count keeps the tick', (tester) async {
    setUpService(tester);
    await pump(tester, await finished(short));
    expect(
      find.text(
        "This run didn't match the plan (12% short). Count it toward C25K, Week 1, run 1 of 2?",
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Count'));
    await tester.pump();
    expect(
      find.text('Counted toward C25K, Week 1, run 1 of 2, marked as not matching the plan'),
      findsOneWidget,
    );
    final tick = (await queue()).single as PendingTickPut;
    expect((tick.clientRunId, tick.tolerance), ('run-1', ToleranceVerdict.tooShort));
  });

  testWidgets('short, not answered: it still counts', (tester) async {
    setUpService(tester);
    await pump(tester, await finished(short));
    // Leaving the finish screen without answering.
    await tester.pumpWidget(const SizedBox());
    expect(await queue(), hasLength(1));
  });

  testWidgets("short: Don't count takes the tick back, Count it puts one back", (tester) async {
    setUpService(tester);
    await pump(tester, await finished(short));
    await tester.tap(find.text("Don't count"));
    await tester.pump();
    expect(find.text('Not counted toward C25K'), findsOneWidget);
    expect(await queue(), isEmpty);

    await tester.tap(find.text('Count it'));
    await tester.pump();
    final tick = (await queue()).single as PendingTickPut;
    expect((tick.stepId, tick.repeat, tick.clientRunId), ('step-1', 1, 'run-1'));
  });
}
