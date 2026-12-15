import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/api_exception.dart';
import 'package:simple_activity_tracker/core/api/dto/server_info_dto.dart';
import 'package:simple_activity_tracker/core/auth/auth_service.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_service.dart';
import 'package:simple_activity_tracker/core/training_plans/training_plan_store.dart';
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

/// A server that doesn't answer until the test says so: the real client
/// gives up after its request timeout.
class _SlowServer {
  Completer<ServerInfoDto>? _pending;

  Future<ServerInfoDto> handler({required String baseUrl, required String token}) =>
      (_pending = Completer<ServerInfoDto>()).future;

  void timeOut() => _pending!.completeError(const ApiTimeoutException('The server took too long.'));
}

void main() {
  late FakeApiClient api;
  late TrainingPlanService service;

  /// Built inside each test: futures made in setUp live outside the widget
  /// test's fake-async zone, and the store's would never complete in it.
  void setUpService() {
    api = FakeApiClient()..trainingPlansJson = trainingPlansJson();
    final connectivity = FakeConnectivityMonitor(connected: false);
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

  Future<void> pump(WidgetTester tester) => tester.pumpWidget(
    ProviderScope(
      overrides: [
        authServiceProvider.overrideWithValue(_SignedIn()),
        trainingPlanServiceProvider.overrideWithValue(service),
      ],
      child: const MaterialApp(home: TrainingPlansScreen()),
    ),
  );

  testWidgets('the saved plans show at once while the server is asked', (tester) async {
    setUpService();
    await service.load(); // A visit before, when the server answered.
    final server = _SlowServer();
    api.getServerInfoHandler = server.handler;

    await pump(tester);
    // The refresh starts once the first state is set.
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();

    expect(find.text('C25K'), findsOneWidget);
    expect(find.text('Updating from your server…'), findsOneWidget);

    server.timeOut();
    await tester.pump();

    expect(find.text('C25K'), findsOneWidget);
    expect(find.textContaining('Couldn\'t reach your server: showing'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('nothing saved and no answer: says so, and Retry asks again', (tester) async {
    setUpService();
    final server = _SlowServer();
    api.getServerInfoHandler = server.handler;

    await pump(tester);
    // The refresh starts once the first state is set.
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();

    expect(find.text('Getting your training plans from your server…'), findsOneWidget);
    expect(find.textContaining('No training plans yet'), findsNothing);

    server.timeOut();
    await tester.pump();

    expect(find.text('Couldn\'t reach your server: The server took too long.'), findsOneWidget);

    api.getServerInfoHandler = null; // Back up.
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(find.text('C25K'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
  });
}
