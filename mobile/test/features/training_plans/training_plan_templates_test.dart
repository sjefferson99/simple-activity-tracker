import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/auth/auth_service.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_service.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_store.dart';
import 'package:simple_activity_tracker/features/training_plans/training_plan_editor_screen.dart';
import 'package:simple_activity_tracker/features/training_plans/training_plan_screen.dart';
import 'package:simple_activity_tracker/features/training_plans/training_plans_screen.dart';

import '../../fakes/fake_api_client.dart';
import '../../fakes/fake_connectivity_monitor.dart';
import '../../fakes/fake_run_store.dart';
import '../../fakes/training_plans.dart';

class _SignedIn extends AuthService {
  _SignedIn() : super(apiClient: FakeApiClient());

  @override
  Future<AuthState> currentState() async =>
      const AuthState(serverUrl: 'https://runner.example.com', token: 't');
}

/// Library templates on the phone (issue #313): listed apart, read-only,
/// copied to change.
void main() {
  late FakeApiClient api;
  late TrainingPlanService service;

  void setUpService() {
    api = FakeApiClient()..trainingPlansJson = trainingPlansWithTemplateJson();
    final connectivity = FakeConnectivityMonitor();
    service = TrainingPlanService(
      apiClient: api,
      authService: _SignedIn(),
      store: TrainingPlanStore.inMemory(),
      runStore: FakeRunStore(),
      connectivity: connectivity,
      periodicInterval: null,
    );
    addTearDown(() {
      service.dispose();
      connectivity.dispose();
    });
  }

  Future<void> pump(WidgetTester tester, Widget home) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authServiceProvider.overrideWithValue(_SignedIn()),
          trainingPlanServiceProvider.overrideWithValue(service),
        ],
        child: MaterialApp(home: home),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('templates are listed from the library, apart from own plans', (
    tester,
  ) async {
    setUpService();
    await pump(tester, const TrainingPlansScreen());

    expect(find.text('Your training plans'), findsOneWidget);
    expect(find.text('From the library'), findsOneWidget);
    expect(find.text('Couch to 5K'), findsOneWidget);
    expect(find.text('Couch to 5K · 1 step · 3 runs'), findsOneWidget);
  });

  testWidgets('a template offers Copy, not Edit or Delete', (tester) async {
    setUpService();
    await pump(tester, const TrainingPlanScreen(planId: 'tp-template'));

    expect(
      find.textContaining(
        'Template: Couch to 5K, from Simple Activity Tracker',
      ),
      findsOneWidget,
    );
    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    expect(find.text('Copy to edit'), findsOneWidget);
    expect(find.text('Edit'), findsNothing);
    expect(find.text('Delete training plan'), findsNothing);

    await tester.tap(find.text('Copy to edit'));
    await tester.pumpAndSettle();
    expect(api.copiedTrainingPlans, ['tp-template']);
    expect(find.byType(TrainingPlanEditorScreen), findsOneWidget);
  });

  testWidgets('an own plan still offers Edit and Delete', (tester) async {
    setUpService();
    await pump(tester, const TrainingPlanScreen(planId: 'tp-c25k'));

    await tester.tap(find.byIcon(Icons.more_vert));
    await tester.pumpAndSettle();
    expect(find.text('Edit'), findsOneWidget);
    expect(find.text('Delete training plan'), findsOneWidget);
    expect(find.text('Copy to edit'), findsNothing);
  });
}
