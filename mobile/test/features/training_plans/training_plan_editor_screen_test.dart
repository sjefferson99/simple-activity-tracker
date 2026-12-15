import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/api_client.dart';
import 'package:simple_activity_tracker/core/api/api_exception.dart';
import 'package:simple_activity_tracker/core/api/dto/split_config_dto.dart';
import 'package:simple_activity_tracker/core/auth/auth_service.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_service.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_store.dart';
import 'package:simple_activity_tracker/features/training_plans/training_plan_editor_screen.dart';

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

void main() {
  testWidgets('the run plan picker says it is waiting on the server, and why it failed', (
    tester,
  ) async {
    final api = FakeApiClient();
    final connectivity = FakeConnectivityMonitor(connected: false);
    final service = TrainingPlanService(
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
    final pending = Completer<List<SplitConfigDto>>();
    api.listSplitConfigsHandler = ({required baseUrl, required token}) => pending.future;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiClientProvider.overrideWithValue(api),
          authServiceProvider.overrideWithValue(_SignedIn()),
          trainingPlanServiceProvider.overrideWithValue(service),
        ],
        child: const MaterialApp(home: TrainingPlanEditorScreen()),
      ),
    );
    await tester.tap(find.text('Add step'));
    // Not pumpAndSettle: the spinner never settles.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text('Getting your run plans from your server…'), findsOneWidget);

    pending.completeError(const ApiTimeoutException('The server took too long.'));
    await tester.pump();
    await tester.pump();

    expect(
      find.text('Couldn\'t reach your server to get your run plans: The server took too long.'),
      findsOneWidget,
    );

    api.listSplitConfigsHandler = ({required baseUrl, required token}) async => [
      SplitConfigDto.fromJson({...runPlanJson(), 'id': 'rp-1', 'name': 'Easy 5K'}),
    ];
    await tester.tap(find.text('Retry'));
    await tester.pump();
    await tester.pump();

    expect(find.text('Easy 5K'), findsOneWidget);
  });
}
